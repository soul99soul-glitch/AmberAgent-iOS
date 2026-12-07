import Foundation
import CryptoKit
import Shared

/// 从当前会话分支的助手正文与工具结果生成产物架索引，不读取存储或其他分支。
struct ConversationArtifactIndex: Equatable {
    struct Source: Equatable, Hashable, Sendable {
        let messageID: String
        let turn: Int
        /// 正文里的图片、生成式 UI 与小程序卡片没有工具调用，只定位到消息。
        let toolCallID: String?
    }

    struct Image: Equatable, Identifiable {
        let id: String
        let url: String
        let prompt: String?
        let source: Source
    }

    struct FileVersion: Equatable, Identifiable {
        let id: String
        let source: Source
        /// 仅保留本次工具明确提供的完整文本。
        let content: String?
    }

    struct FileGroup: Equatable, Identifiable {
        var id: String { path }
        let path: String
        var versions: [FileVersion]
    }

    struct WebPage: Equatable, Identifiable {
        let id: String
        let title: String
        let url: String?
        let preview: String?
        let source: Source
    }

    struct WebPageGroup: Equatable, Identifiable {
        var id: String { "web-turn-\(turn)" }
        let turn: Int
        let pages: [WebPage]

        var latestSource: Source? { pages.last?.source }
    }

    /// 助手产出的 HTML：正文里的生成式 UI（full_html / 幻灯片 / 图表 / 内联卡片）与小程序。
    struct HTMLPage: Equatable, Identifiable {
        enum Content: Equatable {
            case widget(IOSGenerativeWidget)
            case miniApp(id: String)
        }

        let id: String
        let title: String
        let content: Content
        let source: Source

        var widget: IOSGenerativeWidget? {
            if case .widget(let widget) = content { return widget }
            return nil
        }

        var miniAppID: String? {
            if case .miniApp(let id) = content { return id }
            return nil
        }

        var kindLabel: String {
            switch content {
            case .miniApp: "小程序"
            case .widget(let widget):
                switch widget.renderer {
                case IOSGuizangHtmlDeckValidator.renderer: "Live 网页"
                case "slides": "演示"
                case "vchart": "图表"
                default: "可视化卡片"
                }
            }
        }

        var systemImage: String {
            switch content {
            case .miniApp: "square.grid.2x2"
            case .widget(let widget):
                switch widget.renderer {
                case IOSGuizangHtmlDeckValidator.renderer: "play.rectangle"
                case "slides": "rectangle.on.rectangle"
                case "vchart": "chart.bar"
                default: "chevron.left.forwardslash.chevron.right"
                }
            }
        }

        /// 可在 App 外打开的 HTML 源码。幻灯片与图表的卡片代码只是静态预览，小程序源码在小程序库里，
        /// 三者都只写进报告。full_html 引用的 App 内运行时由导出时内联。
        var exportHTML: String? {
            guard let widget else { return nil }
            switch widget.renderer {
            case IOSGuizangHtmlDeckValidator.renderer:
                return widget.specJson.flatMap(IOSGuizangHtmlDeckValidator.normalizeSpecJson)?.html
            case "slides", "vchart":
                return nil
            default:
                guard let code = widget.widgetCode.nilIfBlank else { return nil }
                if code.range(of: "<html", options: .caseInsensitive) != nil { return code }
                return """
                <!DOCTYPE html>
                <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
                </head><body>
                \(code)
                </body></html>
                """
            }
        }
    }

    let images: [Image]
    let files: [FileGroup]
    let webPages: [WebPage]
    var htmlPages: [HTMLPage] = []
    let webPageGroups: [WebPageGroup]

    init(
        images: [Image],
        files: [FileGroup],
        webPages: [WebPage],
        htmlPages: [HTMLPage] = []
    ) {
        self.images = images
        self.files = files
        self.webPages = webPages
        self.htmlPages = htmlPages
        self.webPageGroups = Self.groupWebPagesByTurn(webPages)
    }

    /// 同一路径的多版文件、同一轮次的临时检索网页在产物架里各算一个逻辑项，
    /// 避免单轮或多轮检索的数十条原始链接把顶栏徽标与产物架计数无限撑大。
    var count: Int {
        images.count + files.count + webPageGroups.count + htmlPages.count
    }

    fileprivate struct BuilderState {
        var images: [Image] = []
        var imageIndicesByKey: [String: Int] = [:]
        var files: [FileGroup] = []
        var fileIndices: [String: Int] = [:]
        var webPages: [WebPage] = []
        var webPageIndices: [String: Int] = [:]
        var htmlPages: [HTMLPage] = []
        var miniAppIndices: [String: Int] = [:]
        var widgetIndices: [String: Int] = [:]
        var seenTools: Set<ToolIdentity> = []
        var turn = 0

        mutating func appendImage(_ item: ChatMediaItem, source: Source, id: String? = nil, prompt: String? = nil) {
            let resolvedPrompt = prompt ?? ConversationArtifactIndex.nonBlank(item.title)
            let canonical = ConversationArtifactIndex.canonicalImageIdentity(item.url)
            if let existingIndex = imageIndicesByKey[canonical.dedupKey] {
                let existing = images[existingIndex]
                let updatedURL = existing.url.lowercased().hasPrefix("https://")
                    ? existing.url
                    : canonical.displayURL
                let updatedPrompt = existing.prompt ?? resolvedPrompt
                if updatedURL != existing.url || updatedPrompt != existing.prompt {
                    images[existingIndex] = Image(
                        id: existing.id,
                        url: updatedURL,
                        prompt: updatedPrompt,
                        source: existing.source
                    )
                }
                return
            }
            let displayURL = canonical.displayURL
            let stableID = id ?? ConversationArtifactIndex.stableMediaID(displayURL: displayURL, dedupKey: canonical.dedupKey)
            imageIndicesByKey[canonical.dedupKey] = images.count
            images.append(Image(id: stableID, url: displayURL, prompt: resolvedPrompt, source: source))
        }

        mutating func process(
            _ message: UIMessage,
            widgetSettings: IOSGenerativeWidgetSettings,
            contentCache: ConversationArtifactContentCache?
        ) {
            guard ChatMessageProjector.isConversationMessage(message) else { return }
            if message.role == MessageRole.user {
                turn += 1
                return
            }
            guard message.role == MessageRole.assistant else { return }

            let messageID = ChatMessageProjector.messageId(for: message)
            let messageSource = Source(messageID: messageID, turn: max(turn, 1), toolCallID: nil)
            let parts = message.parts
            for (partIndex, part) in parts.enumerated() {
                if let miniApp = part as? UIMessagePart.MiniApp {
                    // 修改后的小程序沿用同一 appId，运行时总打开最新版；只保留最新卡片。
                    let page = HTMLPage(
                        id: "miniapp:\(miniApp.appId)",
                        title: ConversationArtifactIndex.nonBlank(miniApp.title) ?? "未命名小程序",
                        content: .miniApp(id: miniApp.appId),
                        source: messageSource
                    )
                    if let existing = miniAppIndices[miniApp.appId] {
                        htmlPages[existing] = page
                    } else {
                        miniAppIndices[miniApp.appId] = htmlPages.count
                        htmlPages.append(page)
                    }
                } else if let image = part as? UIMessagePart.Image {
                    appendImage(.image(image, id: ""), source: messageSource)
                } else if let text = part as? UIMessagePart.Text {
                    let media = contentCache?.images(
                        key: "\(messageID):\(partIndex)", text: text.text,
                        compute: { ConversationArtifactIndex.markdownImages(in: text.text) }
                    ) ?? ConversationArtifactIndex.markdownImages(in: text.text)
                    for image in media { appendImage(image, source: messageSource) }
                    guard widgetSettings.enabled else { continue }
                    let widgets = contentCache?.widgets(
                        key: "\(messageID):\(partIndex)", text: text.text, settings: widgetSettings,
                        compute: { ConversationArtifactIndex.openableWidgets(in: text.text, settings: widgetSettings) }
                    ) ?? ConversationArtifactIndex.openableWidgets(in: text.text, settings: widgetSettings)
                    for widget in widgets {
                        let page = HTMLPage(
                            id: "\(messageID):\(partIndex):\(widget.id)",
                            title: ConversationArtifactIndex.nonBlank(widget.title) ?? "未命名可视化",
                            content: .widget(widget),
                            source: messageSource
                        )
                        let widgetKey = "\(widget.renderer):\(page.title):\(widget.specJson ?? widget.widgetCode)"
                        if let existing = widgetIndices[widgetKey] {
                            htmlPages[existing] = page
                        } else {
                            widgetIndices[widgetKey] = htmlPages.count
                            htmlPages.append(page)
                        }
                    }
                }
            }
            for case let tool as UIMessagePart.Tool in parts {
                let identity = ToolIdentity(messageID: messageID, toolCallID: tool.toolCallId)
                guard !tool.toolCallId.isEmpty, seenTools.insert(identity).inserted else { continue }
                let source = Source(
                    messageID: messageID,
                    turn: max(turn, 1),
                    toolCallID: tool.toolCallId
                )
                let generated = tool.toolName == "generate_image"
                let prompt = generated ? (ConversationArtifactIndex.inputObject(tool.input)["prompt"] as? String)?.nilIfBlank : nil
                for (imageIndex, image) in ChatMediaItem.toolImages(tool.output).enumerated() {
                    appendImage(image, source: source,
                                id: generated ? "\(messageID):\(tool.toolCallId):image:\(imageIndex)" : nil,
                                prompt: prompt)
                }
                switch tool.toolName {
                case "workspace_file_write":
                    let input = ConversationArtifactIndex.inputObject(tool.input)
                    let output = ChatToolOutputFormatter.analysis(for: tool).firstJSONObject
                    guard let output, output["ok"] as? Bool == true,
                          let path = ConversationArtifactIndex.canonicalWorkspacePath(
                              output["path"] as? String ?? input["path"] as? String
                          ) else { continue }
                    let content: String?
                    if let candidate = input["content"] as? String,
                       let size = output["size_bytes"] as? Int,
                       candidate.utf8.count == size {
                        content = candidate
                    } else {
                        content = nil
                    }
                    ConversationArtifactIndex.appendFileVersion(
                        path: path,
                        content: content,
                        source: source,
                        files: &files,
                        fileIndices: &fileIndices
                    )
                case "workspace_file_edit":
                    let input = ConversationArtifactIndex.inputObject(tool.input)
                    let output = ChatToolOutputFormatter.analysis(for: tool).firstJSONObject
                    guard let output, output["ok"] as? Bool == true,
                          output["changed"] as? Bool == true,
                          let path = ConversationArtifactIndex.canonicalWorkspacePath(
                              output["path"] as? String ?? input["path"] as? String
                          ) else { continue }
                    // workspace 可被其他对话或终端改写，有限 diff 回执不足以证明全文。
                    ConversationArtifactIndex.appendFileVersion(
                        path: path,
                        content: nil,
                        source: source,
                        files: &files,
                        fileIndices: &fileIndices
                    )
                case "scrape_web":
                    let output = ChatToolOutputFormatter.analysis(for: tool).firstJSONObject
                    guard let output, ConversationArtifactIndex.isSuccessful(output),
                          let rawURL = ConversationArtifactIndex.nonBlank(output["url"] as? String) else { continue }
                    let canonical = ConversationArtifactIndex.canonicalWebIdentity(rawURL)
                    let title = ConversationArtifactIndex.nonBlank(output["title"] as? String) ?? canonical.displayURL
                    ConversationArtifactIndex.appendWebPage(WebPage(
                        id: "web:\(canonical.displayURL)",
                        title: title,
                        url: canonical.displayURL,
                        preview: ConversationArtifactIndex.nonBlank(output["content"] as? String).map(ConversationArtifactIndex.preview),
                        source: source
                    ), dedupKey: canonical.dedupKey, pages: &webPages, indices: &webPageIndices)
                case "wm_open", "wm_extract":
                    let output = ChatToolOutputFormatter.analysis(for: tool).firstJSONObject
                    guard let output, let page = ConversationArtifactIndex.webMountPage(output),
                          let rawURL = ConversationArtifactIndex.nonBlank(page.url) ?? ConversationArtifactIndex.nonBlank(page.currentURL),
                          ConversationArtifactIndex.isSuccessful(output) else { continue }
                    let canonical = ConversationArtifactIndex.canonicalWebIdentity(rawURL)
                    let title = ConversationArtifactIndex.nonBlank(page.title) ?? canonical.displayURL
                    ConversationArtifactIndex.appendWebPage(WebPage(
                        id: "web:\(canonical.displayURL)",
                        title: title,
                        url: canonical.displayURL,
                        preview: ConversationArtifactIndex.nonBlank(page.preview).map(ConversationArtifactIndex.preview),
                        source: source
                    ), dedupKey: canonical.dedupKey, pages: &webPages, indices: &webPageIndices)
                default:
                    continue
                }
            }
        }

        func build() -> ConversationArtifactIndex {
            ConversationArtifactIndex(images: images, files: files, webPages: webPages, htmlPages: htmlPages)
        }
    }

    /// `widgetSettings.enabled == false` 时与聊天气泡一致，不收录生成式 UI。
    static func make(
        from messages: [UIMessage],
        widgetSettings: IOSGenerativeWidgetSettings = IOSGenerativeWidgetSettings(),
        contentCache: ConversationArtifactContentCache? = nil
    ) -> ConversationArtifactIndex {
        if let contentCache {
            return contentCache.buildIndex(messages: messages, widgetSettings: widgetSettings)
        }
        var state = BuilderState()
        for message in messages {
            state.process(message, widgetSettings: widgetSettings, contentCache: nil)
        }
        return state.build()
    }

    private static func markdownImages(in text: String) -> [ChatMediaItem] {
        guard text.contains("![") else { return [] }
        return ChatMarkdownMediaParser.parse(text, completedUTF8Count: text.utf8.count).segments.flatMap { segment in
            if case .images(let images) = segment.kind { return images }
            return []
        }
    }

    /// 只收录聊天卡片能打开的 widget：净化未通过（气泡里显示为代码块）或缺 spec 的不算产物。
    private static func openableWidgets(in text: String, settings: IOSGenerativeWidgetSettings) -> [IOSGenerativeWidget] {
        guard IOSGenerativeWidgetPayloadDetector(text: text).mayContainPayload else { return [] }
        return IOSGenerativeWidgetParser.parse(text, streaming: false).compactMap { segment in
            guard case .widget(let widget) = segment,
                  IOSGenerativeWidgetExpandedTarget(widget: widget, settings: settings) != nil else { return nil }
            return widget
        }
    }

    /// 仅当消息和 tool part 仍在当前分支中时返回定位锚点。
    static func anchor(
        for source: Source,
        conversationID: String,
        messages: [UIMessage],
        requestToken: UUID? = nil
    ) -> ChatMessageAnchor? {
        guard let message = messages.first(where: {
            ChatMessageProjector.messageId(for: $0) == source.messageID
        }),
              source.toolCallID == nil || message.parts.contains(where: {
                  ($0 as? UIMessagePart.Tool)?.toolCallId == source.toolCallID
              }) else {
            return nil
        }
        return ChatMessageAnchor(
            conversationID: conversationID,
            messageID: source.messageID,
            toolCallID: source.toolCallID,
            requestToken: requestToken
        )
    }

    private struct WebMountPage {
        let url: String?
        let currentURL: String?
        let title: String?
        let preview: String?
    }

    fileprivate struct ToolIdentity: Hashable {
        let messageID: String
        let toolCallID: String
    }

    private static let trackingQueryParameterNames: Set<String> = [
        "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content", "utm_id",
        "gclid", "fbclid", "msclkid", "mc_cid", "mc_eid", "spm", "from", "isappinstalled",
        "share_token", "tt_from", "igshid", "si", "ref", "ref_src"
    ]

    private static func groupWebPagesByTurn(_ webPages: [WebPage]) -> [WebPageGroup] {
        guard !webPages.isEmpty else { return [] }
        var pagesByTurn: [Int: [WebPage]] = [:]
        for page in webPages {
            pagesByTurn[page.source.turn, default: []].append(page)
        }
        return pagesByTurn.keys.sorted(by: >).map { turn in
            WebPageGroup(turn: turn, pages: pagesByTurn[turn] ?? [])
        }
    }

    private static func canonicalWebIdentity(_ rawURL: String) -> (displayURL: String, dedupKey: String) {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return (trimmed, trimmed)
        }
        components.scheme = scheme
        components.host = host
        if (scheme == "http" && components.port == 80) || (scheme == "https" && components.port == 443) {
            components.port = nil
        }
        components.fragment = nil
        if !components.path.isEmpty {
            let collapsed = components.path
                .split(separator: "/", omittingEmptySubsequences: true)
                .joined(separator: "/")
            components.path = collapsed.isEmpty ? "" : "/" + collapsed
        }
        if let queryItems = components.queryItems {
            let filtered = queryItems
                .filter { !trackingQueryParameterNames.contains($0.name.lowercased()) }
                .sorted { lhs, rhs in
                    if lhs.name != rhs.name { return lhs.name < rhs.name }
                    return (lhs.value ?? "") < (rhs.value ?? "")
                }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }
        let displayURL = components.string ?? trimmed
        var dedupComponents = components
        dedupComponents.scheme = "https"
        if dedupComponents.port == 80 || dedupComponents.port == 443 {
            dedupComponents.port = nil
        }
        let dedupKey = dedupComponents.string ?? displayURL.lowercased()
        return (displayURL, dedupKey)
    }

    private static func canonicalImageIdentity(_ rawURL: String) -> (displayURL: String, dedupKey: String) {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixLower = trimmed.prefix(16).lowercased()
        if prefixLower.hasPrefix("http://") || prefixLower.hasPrefix("https://") {
            return canonicalWebIdentity(trimmed)
        }
        if prefixLower.hasPrefix("file://"),
           let fileURL = URL(string: trimmed) {
            let normalized = fileURL.standardizedFileURL.absoluteString
            return (normalized, normalized)
        }
        if prefixLower.hasPrefix("amber-blob://") {
            return (trimmed, trimmed)
        }
        if prefixLower.hasPrefix("data:") || trimmed.utf8.count > 512 {
            return (trimmed, sampledImageKey(for: trimmed))
        }
        return (trimmed, trimmed)
    }

    private static func sampledImageKey(for raw: String) -> String {
        let utf8Count = raw.utf8.count
        guard utf8Count > 512 else { return raw }
        let head = raw.prefix(64)
        let tail = raw.suffix(64)
        let midStart = raw.index(raw.startIndex, offsetBy: min(raw.count / 2, max(0, raw.count - 32)))
        let midEnd = raw.index(midStart, offsetBy: min(32, raw.distance(from: midStart, to: raw.endIndex)))
        let mid = raw[midStart..<midEnd]
        return "sample:\(utf8Count):\(head):\(mid):\(tail)"
    }

    fileprivate static func stableMediaID(displayURL: String, dedupKey: String) -> String {
        let prefixLower = displayURL.prefix(16).lowercased()
        if prefixLower.hasPrefix("amber-blob://") {
            return "media:\(displayURL)"
        }
        let hashInput = (prefixLower.hasPrefix("data:") || displayURL.utf8.count > 512)
            ? dedupKey
            : displayURL
        return "media:" + SHA256.hash(data: Data(hashInput.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func appendWebPage(
        _ page: WebPage,
        dedupKey: String,
        pages: inout [WebPage],
        indices: inout [String: Int]
    ) {
        if let index = indices[dedupKey] {
            let existing = pages[index]
            let resolvedURL: String?
            if let existingURL = existing.url, existingURL.lowercased().hasPrefix("https://") {
                resolvedURL = existingURL
            } else {
                resolvedURL = page.url ?? existing.url
            }
            let resolvedID = resolvedURL.map { "web:\($0)" } ?? page.id
            let hasMeaningfulNewTitle = !page.title.isEmpty && page.title != page.url
            let resolvedTitle = hasMeaningfulNewTitle ? page.title : existing.title
            let resolvedPreview = page.preview ?? existing.preview
            pages[index] = WebPage(
                id: resolvedID,
                title: resolvedTitle,
                url: resolvedURL,
                preview: resolvedPreview,
                source: page.source
            )
        } else {
            indices[dedupKey] = pages.count
            pages.append(page)
        }
    }

    private static func appendFileVersion(
        path: String,
        content: String?,
        source: Source,
        files: inout [FileGroup],
        fileIndices: inout [String: Int]
    ) {
        let version = FileVersion(
            id: "\(source.messageID):\(source.toolCallID ?? "")",
            source: source,
            content: content
        )
        if let index = fileIndices[path] {
            if let content,
               let last = files[index].versions.last,
               last.content == content {
                files[index].versions[files[index].versions.count - 1] = version
            } else {
                files[index].versions.append(version)
            }
        } else {
            fileIndices[path] = files.count
            files.append(FileGroup(path: path, versions: [version]))
        }
    }

    private static func canonicalWorkspacePath(_ rawPath: String?) -> String? {
        guard var path = nonBlank(rawPath) else { return nil }
        path = path.replacingOccurrences(of: "\\", with: "/")
        if path == "/workspace" {
            return nil
        } else if path.hasPrefix("/workspace/") {
            path.removeFirst("/workspace/".count)
        }
        guard !path.hasPrefix("/"), !path.contains(":") else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return parts.joined(separator: "/")
    }

    private static func inputObject(_ input: String) -> [String: Any] {
        guard let data = input.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return object
    }

    private static func isSuccessful(_ object: [String: Any]) -> Bool {
        if let ok = object["ok"] as? Bool { return ok }
        guard let status = (object["status"] as? String)?.lowercased() else { return false }
        return ["ok", "success", "succeeded", "completed"].contains(status)
    }

    private static func webMountPage(_ output: [String: Any]) -> WebMountPage? {
        let result: [String: Any]
        if let object = output["result"] as? [String: Any] {
            result = object
        } else if let raw = output["result"] as? String,
                  let data = raw.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            result = object
        } else {
            result = [:]
        }
        let page = (output["page"] as? [String: Any]) ?? (result["page"] as? [String: Any]) ?? [:]
        let state = (output["state"] as? [String: Any]) ?? [:]
        let resultState = (result["state"] as? [String: Any]) ?? [:]
        let url = page["url"] as? String ?? result["url"] as? String
        let currentURL = output["current_url"] as? String
            ?? output["url"] as? String
            ?? state["current_url"] as? String
            ?? resultState["current_url"] as? String
        let title = page["title"] as? String
            ?? output["title"] as? String
            ?? result["title"] as? String
            ?? state["title"] as? String
            ?? resultState["title"] as? String
        let preview = output["visible_text"] as? String
            ?? output["text"] as? String
            ?? result["visible_text"] as? String
            ?? result["text"] as? String
            ?? result["content"] as? String
        guard url != nil || currentURL != nil || title != nil else { return nil }
        return WebMountPage(url: url, currentURL: currentURL, title: title, preview: preview)
    }

    private static func nonBlank(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func preview(_ value: String) -> String {
        String(value.prefix(280))
    }
}

/// 全会话索引刷新时复用未改变正文的 Markdown 图片与生成式 UI 解析结果；加锁支持后台并发构建。
final class ConversationArtifactContentCache: @unchecked Sendable {
    private let lock = NSLock()
    private struct ImageEntry {
        let text: String
        let images: [ChatMediaItem]
    }
    private var imageEntries: [String: ImageEntry] = [:]

    fileprivate func buildIndex(
        messages: [UIMessage],
        widgetSettings: IOSGenerativeWidgetSettings
    ) -> ConversationArtifactIndex {
        lock.lock()
        defer { lock.unlock() }
        if let cached = incrementalBuild(messages: messages, widgetSettings: widgetSettings) {
            return cached
        }
        beginFullBuild()
        var state = ConversationArtifactIndex.BuilderState()
        var stateBeforeTail: ConversationArtifactIndex.BuilderState?
        let lastIndex = messages.count - 1
        for (index, message) in messages.enumerated() {
            if index == lastIndex {
                stateBeforeTail = state
            }
            state.process(message, widgetSettings: widgetSettings, contentCache: self)
        }
        let result = state.build()
        recordFullBuild(
            messages: messages,
            widgetSettings: widgetSettings,
            stateBeforeTail: stateBeforeTail,
            fullState: state,
            result: result
        )
        pruneUnlocked()
        return result
    }

    func images(key: String, text: String, compute: () -> [ChatMediaItem]) -> [ChatMediaItem] {
        touched.insert(key)
        if let entry = imageEntries[key], entry.text == text { return entry.images }
        let images = compute()
        imageEntries[key] = ImageEntry(text: text, images: images)
        return images
    }

    private struct Entry {
        let text: String
        let settings: IOSGenerativeWidgetSettings
        let widgets: [IOSGenerativeWidget]
    }

    private var entries: [String: Entry] = [:]
    private var touched: Set<String> = []

    func widgets(
        key: String,
        text: String,
        settings: IOSGenerativeWidgetSettings,
        compute: () -> [IOSGenerativeWidget]
    ) -> [IOSGenerativeWidget] {
        touched.insert(key)
        if let entry = entries[key], entry.settings == settings, entry.text == text {
            return entry.widgets
        }
        let widgets = compute()
        entries[key] = Entry(text: text, settings: settings, widgets: widgets)
        return widgets
    }

    private var lastMessages: [UIMessage] = []
    private var lastWidgetSettings: IOSGenerativeWidgetSettings?
    private var stateBeforeTail: ConversationArtifactIndex.BuilderState?
    private var fullState: ConversationArtifactIndex.BuilderState?
    private var lastResult: ConversationArtifactIndex?

    fileprivate func incrementalBuild(
        messages: [UIMessage],
        widgetSettings: IOSGenerativeWidgetSettings
    ) -> ConversationArtifactIndex? {
        guard lastWidgetSettings == widgetSettings, !lastMessages.isEmpty else { return nil }
        // Exact match: reuse the index after the message identity scan.
        if messages.count == lastMessages.count,
           Self.prefixIdentical(messages, lastMessages, count: messages.count),
           let lastResult {
            return lastResult
        }
        // Tail replacement (most frequent during toolResultAppended / assistantStreamClosed):
        // restore the COW snapshot right before the tail and process only the 1 updated tail message.
        if messages.count == lastMessages.count,
           messages.count >= 1,
           let beforeTail = stateBeforeTail,
           Self.prefixIdentical(messages, lastMessages, count: messages.count - 1) {
            var state = beforeTail
            state.process(messages[messages.count - 1], widgetSettings: widgetSettings, contentCache: self)
            let result = state.build()
            lastMessages = messages
            fullState = state
            lastResult = result
            return result
        }
        // Pure append: resume from fullState and process only appended tail messages.
        if messages.count > lastMessages.count,
           let baseState = fullState,
           Self.prefixIdentical(messages, lastMessages, count: lastMessages.count) {
            var state = baseState
            var nextBeforeTail = stateBeforeTail
            let lastIndex = messages.count - 1
            for index in lastMessages.count..<messages.count {
                if index == lastIndex {
                    nextBeforeTail = state
                }
                state.process(messages[index], widgetSettings: widgetSettings, contentCache: self)
            }
            let result = state.build()
            lastMessages = messages
            stateBeforeTail = nextBeforeTail
            fullState = state
            lastResult = result
            return result
        }
        return nil
    }

    fileprivate func recordFullBuild(
        messages: [UIMessage],
        widgetSettings: IOSGenerativeWidgetSettings,
        stateBeforeTail: ConversationArtifactIndex.BuilderState?,
        fullState: ConversationArtifactIndex.BuilderState,
        result: ConversationArtifactIndex
    ) {
        lastMessages = messages
        lastWidgetSettings = widgetSettings
        self.stateBeforeTail = stateBeforeTail
        self.fullState = fullState
        lastResult = result
    }

    private static func prefixIdentical(_ lhs: [UIMessage], _ rhs: [UIMessage], count: Int) -> Bool {
        for index in 0..<count {
            if lhs[index] !== rhs[index] {
                return false
            }
        }
        return true
    }

    fileprivate func beginFullBuild() {
        touched.removeAll(keepingCapacity: true)
    }

    /// 丢弃本轮未访问的条目（已删除的消息、切换后的分支或会话）。
    func prune() {
        lock.lock()
        defer { lock.unlock() }
        pruneUnlocked()
    }

    private func pruneUnlocked() {
        entries = entries.filter { touched.contains($0.key) }
        imageEntries = imageEntries.filter { touched.contains($0.key) }
        touched.removeAll(keepingCapacity: true)
    }
}

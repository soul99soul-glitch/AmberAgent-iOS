import SwiftUI

struct ChatMarkdownMediaSegment: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case text(String)
        case images([ChatMediaItem])
        case video(ChatVideoDescriptor)
        case audio(ChatAudioDescriptor)
    }
    let id: String
    var kind: Kind
}

struct ChatMarkdownMediaPlan: Equatable, Sendable {
    var segments: [ChatMarkdownMediaSegment] = []
    var consumedUTF8Count = 0
    var referenceContext = ""
}

/// The Markdown AST owns syntax recognition. Byte ranges are always sliced as UTF8,
/// including linked images whose complete outer link must leave the text together.
enum ChatMarkdownMediaParser {
    private static let audioExtensions = ["mp3", "m4a", "wav", "aac", "flac", "aiff", "caf"]
    private static let videoExtensions = ["mp4", "mov", "m4v", "m3u8"]
    private static let mediaSuffixes = (audioExtensions + videoExtensions).map { Array($0.utf8) }
    private static let plainURL = try! NSRegularExpression(pattern: #"(?i)https?://[^\s<>"\x27，。！？；、（）【】]+"#)
    private static let trailingPunctuation = CharacterSet(charactersIn: ".,!?:;)]}")

    static func requestsMedia(_ text: String) -> Bool {
        let lower = text.lowercased()
        return ["youtube", "youtu.be", "播放器", "视频", "音频", "图片", "video", "audio"].contains(where: lower.contains)
            || mayContainMediaSyntax(text)
    }

    /// Fast gate only. The AST below excludes code, HTML and image destinations.
    static func mayContainMediaSyntax(_ source: String) -> Bool {
        if let fast = source.utf8.withContiguousStorageIfAvailable({ buffer in
            scanMediaSyntaxBytes(buffer)
        }) {
            return fast
        }
        var copy = source
        copy.makeContiguousUTF8()
        return copy.utf8.withContiguousStorageIfAvailable { buffer in
            scanMediaSyntaxBytes(buffer)
        } ?? true
    }

    private static func scanMediaSyntaxBytes(_ buffer: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = buffer.count
        guard count >= 4 else { return false }
        var hasURL = false
        for i in 1..<count {
            let byte = buffer[i]
            if byte == 0x5B && buffer[i - 1] == 0x21 { return true } // ![
            if byte == 0x2F && buffer[i - 1] == 0x2F { hasURL = true }
            guard hasURL, i + 3 < count else { continue }
            if byte == 0x2E { // .extension
                for suffix in mediaSuffixes where i + suffix.count < count {
                    if suffix.indices.allSatisfy({ (buffer[i + 1 + $0] | 0x20) == suffix[$0] }) { return true }
                }
            } else if (byte | 0x20) == 0x79, (buffer[i + 1] | 0x20) == 0x6F,
                      (buffer[i + 2] | 0x20) == 0x75, (buffer[i + 3] | 0x20) == 0x74 { // yout
                return true
            }
        }
        return false
    }

    static func parse(_ source: String, completedUTF8Count: Int, isStreaming: Bool = false) -> ChatMarkdownMediaPlan {
        guard mayContainMediaSyntax(source) else { return .init() }
        let resolved = AmberMarkdownAstCache.shared.result(for: source)
        guard !resolved.failed else { return .init() }
        let utf8 = resolved.source.utf8
        let utf8Count = utf8.count
        let utf8Start = utf8.startIndex
        func slice(_ range: Range<Int>) -> String {
            guard range.lowerBound < range.upperBound, range.upperBound <= utf8Count else { return "" }
            let lower = utf8.index(utf8Start, offsetBy: range.lowerBound)
            let upper = utf8.index(utf8Start, offsetBy: range.upperBound)
            return String(resolved.source[lower..<upper])
        }
        func byte(at offset: Int) -> UInt8 {
            guard offset >= 0, offset < utf8Count else { return 0 }
            return utf8[utf8.index(utf8Start, offsetBy: offset)]
        }
        var gaps: [String] = []
        var previousEnd = 0
        for block in resolved.children {
            if previousEnd < block.startOffset { gaps.append(slice(previousEnd..<block.startOffset)) }
            previousEnd = block.endOffset
        }
        if previousEnd < utf8Count { gaps.append(slice(previousEnd..<utf8Count)) }
        // Reference definitions have no rendered AST node. Carry their unrendered
        // source gaps into every fragment so ordinary [label][ref] links still work.
        let referenceContext = gaps.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n")
        var result = ChatMarkdownMediaPlan(referenceContext: referenceContext)
        var cursor = 0
        var galleryBlockStart = 0

        func title(_ node: PackedAstNode) -> String {
            if node.type == .inlineCode {
                let raw = slice(node.startOffset..<node.endOffset)
                let fenceLength = raw.prefix { $0 == "`" }.count
                let code = String(raw.dropFirst(fenceLength).dropLast(fenceLength))
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                if code.hasPrefix(" "), code.hasSuffix(" "), code.contains(where: { $0 != " " }) {
                    return String(code.dropFirst().dropLast())
                }
                return code
            }
            if node.children.isEmpty {
                return node.type == .text ? slice(node.startOffset..<node.endOffset) : ""
            }
            return node.children.map { child in
                child.type == .softBreak || child.type == .hardBreak ? " " : title(child)
            }.joined()
        }
        func appendText(until end: Int, replacingImagesIn container: PackedAstNode? = nil) {
            guard cursor < end else { return }
            var content = ""
            var sourceCursor = cursor
            func appendDisplayText(_ node: PackedAstNode) {
                if node.type == .codeBlock || node.type == .inlineCode { return }
                if node.type == .image, let item = imageItem(node) {
                    content += slice(sourceCursor..<node.startOffset)
                    // The native card owns this image. Keep a literal alt label in
                    // its formatted container, without exposing image URL syntax.
                    let label = item.title.isEmpty ? "图片" : item.title
                    content += label.map { "\\`*_{}[]<>#+-.!|~".contains($0) ? "\\" + String($0) : String($0) }.joined()
                    sourceCursor = node.endOffset
                    return
                }
                node.children.forEach(appendDisplayText)
            }
            if let container { appendDisplayText(container) }
            content += slice(sourceCursor..<end)
            if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result.segments.append(.init(id: "text:\(cursor)", kind: .text(content)))
            }
            cursor = end
        }
        func imageItem(_ node: PackedAstNode) -> ChatMediaItem? {
            let linkedImage = node.type == .link && node.children.count == 1 && node.children[0].type == .image
            let imageNode = linkedImage ? node.children[0] : node
            guard imageNode.type == .image, let href = imageNode.linkHref(), validImageURL(href) else { return nil }
            var sourceURL = linkedImage ? node.linkHref() : nil
            var ancestor = node.parent
            while sourceURL == nil, let parent = ancestor {
                if parent.type == .link { sourceURL = parent.linkHref() }
                ancestor = parent.parent
            }
            return ChatMediaItem(id: "markdown:image:\(node.startOffset)", url: href,
                                     title: title(imageNode), sourceURL: sourceURL)
        }
        func videoItem(_ node: PackedAstNode) -> ChatVideoDescriptor? {
            guard node.type == .link, let href = node.linkHref(), isVideoURL(href),
                  byte(at: node.startOffset) == UInt8(ascii: "[") else { return nil }
            let id = "markdown:video:\(node.startOffset)"
            let label = title(node)
            return .init(id: id, url: href, title: label.isEmpty ? "视频" : label)
        }
        func visit(_ node: PackedAstNode) {
            if node.type == .codeBlock || node.type == .inlineCode { return }
            if let item = imageItem(node) {
                let between = slice(cursor..<node.startOffset)
                if between.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   result.segments.count > galleryBlockStart,
                   let last = result.segments.last, case .images(var items) = last.kind {
                    items.append(item)
                    result.segments[result.segments.count - 1].kind = .images(items)
                } else {
                    appendText(until: node.startOffset)
                    result.segments.append(.init(id: item.id, kind: .images([item])))
                }
                cursor = node.endOffset
            } else if let video = videoItem(node) {
                appendText(until: node.startOffset)
                result.segments.append(.init(id: video.id, kind: .video(video)))
                cursor = node.endOffset
            } else {
                node.children.forEach(visit)
            }
        }
        func containerMedia(_ node: PackedAstNode) -> [ChatMarkdownMediaSegment] {
            if node.type == .codeBlock || node.type == .inlineCode { return [] }
            if let item = imageItem(node) { return [.init(id: item.id, kind: .images([item]))] }
            if let video = videoItem(node) { return [.init(id: video.id, kind: .video(video))] }
            var media: [ChatMarkdownMediaSegment] = []
            for child in node.children {
                for segment in containerMedia(child) {
                    if case .images(let items) = segment.kind, let last = media.last, case .images(let previous) = last.kind {
                        media[media.count - 1].kind = .images(previous + items)
                    } else { media.append(segment) }
                }
            }
            return media
        }
        func requiresIntactParagraph(_ node: PackedAstNode) -> Bool {
            let pureLinkedImage = node.type == .link && node.children.count == 1 && node.children[0].type == .image
            if [.emphasis, .strong, .strikethrough, .link].contains(node.type), !pureLinkedImage,
               !node.children.flatMap(containerMedia).isEmpty {
                return true
            }
            return node.children.contains(where: requiresIntactParagraph)
        }
        // Keep the enclosing paragraph/list intact. Link labels and surrounding prose
        // remain selectable, and the card follows the complete block.
        var promoted = Set<String>()
        func linkedMedia(_ node: PackedAstNode) -> [ChatMarkdownMediaSegment] {
            func item(_ raw: String, label: String, offset: Int) -> ChatMarkdownMediaSegment? {
                let id = "markdown:media:\(offset)"
                if let video = ChatYouTubeVideo(raw) {
                    guard promoted.insert(video.id).inserted else { return nil }
                    return .init(id: id, kind: .video(.init(id: id, url: raw, title: label.isEmpty ? "视频" : label)))
                }
                guard let url = ChatMediaURL.external(raw), url.user == nil, url.password == nil,
                      audioExtensions.contains(url.pathExtension.lowercased()), promoted.insert(raw).inserted else { return nil }
                return .init(id: id, kind: .audio(.init(id: id, url: url, label: label)))
            }
            switch node.type {
            case .codeBlock, .inlineCode, .htmlBlock, .inlineHtml, .image, .mathBlock, .mathInline: return []
            case .link:
                guard let raw = node.linkHref() else { return [] }
                let label = title(node)
                return [item(raw, label: label == raw ? "" : label, offset: node.startOffset)].compactMap { $0 }
            case .text:
                let text = slice(node.startOffset..<node.endOffset)
                guard text.contains("://") else { return [] }
                return plainURL.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
                    guard let range = Range(match.range, in: text) else { return nil }
                    let raw = text[range].trimmingCharacters(in: trailingPunctuation)
                    return item(raw, label: "", offset: node.startOffset + text[..<range.lowerBound].utf8.count)
                }
            default: return node.children.flatMap(linkedMedia)
            }
        }
        for (blockIndex, block) in resolved.children.enumerated() where block.endOffset <= completedUTF8Count {
            // Keep containers and inline formatting across media intact. Native
            // media follows that complete block; ordinary paragraphs split inline.
            let intactParagraph = block.type == .paragraph && requiresIntactParagraph(block)
            if block.type == .paragraph && !intactParagraph {
                // A later paragraph cannot turn an already visible single image
                // into a narrower scrolling gallery while the answer grows.
                galleryBlockStart = result.segments.count
                visit(block)
            } else if intactParagraph || [.listOrdered, .listUnordered, .blockquote, .table, .heading].contains(block.type) {
                // A trailing list/quote may continue across blank lines. Wait for
                // the following root block or completion before promoting its media.
                if !intactParagraph && isStreaming && blockIndex == resolved.children.count - 1 { continue }
                let media = containerMedia(block)
                if !media.isEmpty {
                    appendText(until: block.endOffset, replacingImagesIn: block)
                    result.segments.append(contentsOf: media)
                }
            }
            let links = linkedMedia(block)
            if !links.isEmpty {
                appendText(until: block.endOffset)
                result.segments.append(contentsOf: links)
            }
        }
        result.consumedUTF8Count = cursor
        return result
    }

    static func validImageURL(_ raw: String) -> Bool {
        if raw.hasPrefix("data:image/") { return true }
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased() else { return false }
        return (scheme == "http" || scheme == "https") && url.host != nil
    }

    static func isVideoURL(_ raw: String) -> Bool {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"), url.host != nil else { return false }
        return videoExtensions.contains(url.pathExtension.lowercased())
    }
}

/// Only newly appended bytes are scanned on ordinary deltas. AST parsing is needed
/// when a candidate's paragraph ends, and once more for the authoritative final text.
struct ChatMarkdownMediaScan {
    private static let checkpointLength = 24
    private var processedUTF16Count = 0
    private var processedUTF8Count = 0
    private var checkpointUTF16: [UInt16] = []
    private var previousWasNewline = false
    private var lineContainsOnlyWhitespace = true
    private var previousWasBang = false
    private var hasImageCandidate = false
    private var previousWasSlash = false
    private var hasURL = false
    private(set) var hasCandidate = false
    private(set) var completedUTF8Count = 0
    private(set) var totalScannedUTF8Count = 0
    private(set) var didReset = false

    mutating func update(_ source: String, isStreaming: Bool) -> Bool {
        let ns = source as NSString
        let utf16Count = ns.length
        let isAppend = utf16Count >= processedUTF16Count && checkpointMatches(in: ns)
        didReset = !isAppend
        if !isAppend {
            processedUTF16Count = 0; processedUTF8Count = 0
            checkpointUTF16.removeAll(keepingCapacity: true)
            previousWasNewline = false; lineContainsOnlyWhitespace = true
            previousWasBang = false; hasImageCandidate = false
            previousWasSlash = false; hasURL = false
            hasCandidate = false; completedUTF8Count = 0
        }
        let oldCompleted = completedUTF8Count
        if utf16Count > processedUTF16Count {
            let delta = processedUTF16Count == 0 ? source : ns.substring(from: processedUTF16Count)
            for byte in delta.utf8 {
                processedUTF8Count += 1
                totalScannedUTF8Count += 1
                if byte == UInt8(ascii: "[") {
                    if previousWasBang { hasImageCandidate = true }
                } else if byte == 0x2F && previousWasSlash {
                    hasURL = true
                }
                previousWasSlash = byte == 0x2F
                previousWasBang = (byte == UInt8(ascii: "!"))
                if byte == 10 {
                    if previousWasNewline && lineContainsOnlyWhitespace { completedUTF8Count = processedUTF8Count }
                    previousWasNewline = true
                    lineContainsOnlyWhitespace = true
                } else if byte != 13 && byte != 32 && byte != 9 {
                    previousWasNewline = false
                    lineContainsOnlyWhitespace = false
                }
            }
            hasCandidate = hasImageCandidate || hasURL
            processedUTF16Count = utf16Count
            let length = min(utf16Count, Self.checkpointLength)
            checkpointUTF16 = Self.codeUnits(
                in: ns,
                range: NSRange(location: utf16Count - length, length: length)
            )
        }
        if !isStreaming { completedUTF8Count = processedUTF8Count }
        return hasCandidate && (!isStreaming || !isAppend || completedUTF8Count != oldCompleted)
    }

    private func checkpointMatches(in ns: NSString) -> Bool {
        guard processedUTF16Count > 0 else { return true }
        guard processedUTF16Count <= ns.length, checkpointUTF16.count <= processedUTF16Count else { return false }
        if let last = checkpointUTF16.last, (0xD800...0xDBFF).contains(last) { return false }
        return Self.codeUnits(
            in: ns,
            range: NSRange(location: processedUTF16Count - checkpointUTF16.count, length: checkpointUTF16.count)
        ) == checkpointUTF16
    }

    private static func codeUnits(in ns: NSString, range: NSRange) -> [UInt16] {
        guard range.length > 0 else { return [] }
        return [UInt16](unsafeUninitializedCapacity: range.length) { buffer, initializedCount in
            ns.getCharacters(buffer.baseAddress!, range: range)
            initializedCount = range.length
        }
    }
}

@MainActor
final class ChatMarkdownMediaController: ObservableObject {
    @Published private(set) var plan = ChatMarkdownMediaPlan()
    private var scan = ChatMarkdownMediaScan()
    private var pending: (String, Int, Int, Bool)?
    private var revision = 0
    private var lastParsedFinalText: String?
    private var task: Task<Void, Never>?
    init(text: String = "", isStreaming: Bool = true) {
        if !isStreaming, scan.update(text, isStreaming: false) {
            // StateObject's autoclosure runs once for a historical fragment. Its
            // first measured height already includes media, like the text renderer.
            plan = ChatMarkdownMediaParser.parse(text, completedUTF8Count: text.utf8.count)
            lastParsedFinalText = text
        }
    }

    deinit { task?.cancel() }

    func update(_ source: String, isStreaming: Bool) {
        if !isStreaming, lastParsedFinalText == source { return }
        lastParsedFinalText = isStreaming ? nil : source
        let shouldParse = scan.update(source, isStreaming: isStreaming)
        if scan.didReset {
            revision += 1
            pending = nil
            if plan != ChatMarkdownMediaPlan() { plan = .init() }
        }
        guard shouldParse else { return }
        pending = (source, scan.completedUTF8Count, revision, isStreaming)
        guard task == nil else { return }
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { task = nil }
            while let next = pending, !Task.isCancelled {
                pending = nil
                let parsed = await Task.detached(priority: .userInitiated) {
                    ChatMarkdownMediaParser.parse(next.0, completedUTF8Count: next.1, isStreaming: next.3)
                }.value
                guard !Task.isCancelled else { return }
                if next.2 == revision, parsed != plan { plan = parsed }
            }
        }
    }
}

struct ChatMarkdownMediaContent<TextContent: View>: View {
    let text: String
    let isStreaming: Bool
    @ViewBuilder var renderText: (String, String) -> TextContent
    @StateObject private var controller: ChatMarkdownMediaController

    init(text: String, isStreaming: Bool, @ViewBuilder renderText: @escaping (String, String) -> TextContent) {
        self.text = text
        self.isStreaming = isStreaming
        self.renderText = renderText
        _controller = StateObject(wrappedValue: ChatMarkdownMediaController(text: text, isStreaming: isStreaming))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(displaySegments) { segment in
                switch segment.kind {
                case .text(let content): renderText(withReferences(content), segment.id)
                case .images(let items): ChatMediaGallery(items: items)
                case .video(let video): ChatVideoCard(video: video)
                case .audio(let audio): ChatAudioAttachmentCard(audio: audio)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { controller.update(text, isStreaming: isStreaming) }
        .onChange(of: text) { _, value in controller.update(value, isStreaming: isStreaming) }
        .onChange(of: isStreaming) { _, value in controller.update(text, isStreaming: value) }
    }

    private var displaySegments: [ChatMarkdownMediaSegment] {
        if controller.plan.consumedUTF8Count == 0, controller.plan.segments.isEmpty {
            guard text.contains(where: { !$0.isWhitespace }) else { return [] }
            return [.init(id: "text:0", kind: .text(text))]
        }
        var segments = controller.plan.segments
        let consumed = min(controller.plan.consumedUTF8Count, text.utf8.count)
        let tail = consumed == 0 ? text : String(decoding: text.utf8.dropFirst(consumed), as: UTF8.self)
        if tail.contains(where: { !$0.isWhitespace }) {
            segments.append(.init(id: "text:\(consumed)", kind: .text(tail)))
        }
        return segments
    }

    private func withReferences(_ content: String) -> String {
        guard controller.plan.consumedUTF8Count > 0, !controller.plan.referenceContext.isEmpty else { return content }
        return content + "\n\n" + controller.plan.referenceContext
    }
}

/// Normalize only completed top-level show-widget duplicates in the display snapshot.
/// Require a real link outside the fence, and never load or interpolate the model's HTML.
enum ChatLegacyYouTubeWidget {
    private static let iframe = try! NSRegularExpression(
        pattern: #"(?i)<iframe\b[^<>]*?\ssrc\s*=\s*(['"])(https?://[^\s'"<>]+)\1[^<>]*>\s*</iframe\s*>"#
    )

    static func removingDuplicates(from text: String) -> String {
        guard text.utf8.contains(0x60) || text.utf8.contains(0x7E),
              text.contains("show-widget"), text.localizedCaseInsensitiveContains("youtu") else { return text }
        let plan = ChatMarkdownMediaParser.parse(text, completedUTF8Count: text.utf8.count)
        let videos = Set(plan.segments.compactMap { segment -> String? in
            guard case .video(let descriptor) = segment.kind else { return nil }
            return ChatYouTubeVideo(descriptor.url)?.id
        })
        guard !videos.isEmpty else { return text }
        let ast = AmberMarkdownAstCache.shared.result(for: text)
        guard !ast.failed else { return text }
        let bytes = ast.source.utf8
        var result = ast.source
        for node in ast.children.reversed() where node.type == .codeBlock {
            let start = bytes.index(bytes.startIndex, offsetBy: node.startOffset)
            let end = bytes.index(bytes.startIndex, offsetBy: node.endOffset)
            let lines = ast.source[start..<end].split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            guard let first = lines.first, let opening = GenUISegmentedFenceFilter.parseOpeningFence(first),
                  opening.genUITag == .showWidget, let close = lines.lastIndex(where: { !$0.isEmpty }), close > 1,
                  GenUISegmentedFenceFilter.isClosingFence(lines[close], marker: opening.marker, minLength: opening.runLength),
                  let object = jsonObject(lines[1..<close].joined(separator: "\n")),
                  let html = playerMarkup(in: object),
                  let id = embeddedID(in: html), videos.contains(id) else { continue }
            result.removeSubrange(start..<end)
        }
        return result
    }

    private static func playerMarkup(in object: [String: Any]) -> String? {
        let renderer = object.string("renderer")?.lowercased() ?? "html"
        guard renderer == "html" || IOSGuizangHtmlDeckValidator.isRenderer(renderer),
              object["actions"] == nil || (object["actions"] as? [Any])?.isEmpty == true else { return nil }
        // Same HTML locations as IOSGenerativeWidgetParser. Never discard a second payload.
        let spec = object["spec"] as? [String: Any]
        let candidates = [spec?.string("html"), object.string("html"), object.string("widget_code")]
            .compactMap { $0?.nilIfBlank }
        return candidates.count == 1 ? candidates[0] : nil
    }

    private static func embeddedID(in markup: String) -> String? {
        // Compare inert text only. Ignore document metadata and CSS before looking for
        // the iframe so a URL mentioned only in a title or stylesheet can't match.
        let html = markup.replacing(pattern: #"<(style|title)\b[^<>]*>[^<]*</\1\s*>"#, with: "")
        let matches = iframe.matches(in: html, range: NSRange(html.startIndex..., in: html))
        guard matches.count == 1, let match = matches.first, let src = Range(match.range(at: 2), in: html),
              let video = ChatYouTubeVideo(String(html[src])), video.original.path == "/embed/\(video.id)",
              let frame = Range(match.range, in: html) else { return nil }
        let rest = html.replacingCharacters(in: frame, with: "")
        let remainder = rest.replacing(
            pattern: #"<!doctype\s+html\s*>|<meta\s[^<>]*>|</?(?:div|section|html|head|body)(?:\s[^<>]*)?>"#,
            with: ""
        )
        return remainder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? video.id : nil
    }
}

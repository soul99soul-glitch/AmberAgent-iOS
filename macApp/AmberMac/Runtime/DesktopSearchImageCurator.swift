import CoreGraphics
import Foundation

extension DesktopSearchURLIdentity {
    private static let ignoredImageQueryKeys: Set<String> = [
        "w", "h", "width", "height", "q", "quality", "fit", "auto", "format", "fm", "f",
        "dpr", "crop", "resize", "impolicy", "imwidth", "imheight", "scale", "s", "size", "sz",
        "maxwidth", "maxheight", "mw", "mh", "fl", "c", "g", "ar", "aspect", "bg", "blur",
        "sharp", "strip", "lossless", "webp", "avif", "compress", "cs", "ixlib", "ixid",
        "v", "ver", "version", "t", "ts", "cb", "cache", "_", "ref", "src", "source",
        "fbclid", "gclid", "spm", "from", "share", "pad", "upscale", "downscale",
        "output", "output-format", "output-quality", "ext", "rect", "sig", "expires", "x-expires"
    ]

    private static let ignoredImageQueryPrefixes: [String] = [
        "utm_", "x-oss-", "imageview", "imagemogr", "x-amz-", "imgeng", "io_"
    ]

    private static let genericImageFilenameStems: Set<String> = [
        "image", "img", "photo", "picture", "pic", "cover", "hero", "banner", "thumb",
        "thumbnail", "default", "index", "og", "share", "card", "file", "media", "asset",
        "upload", "untitled", "download", "preview", "header", "main", "featured",
        "post", "article", "news", "content", "original", "large", "medium", "small"
    ]

    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "avif", "gif", "jfif", "pjpeg", "heic", "heif"
    ]

    /// Image-specific URL normalization key used strictly for image deduplication.
    /// Leaves general webpage `dedupeKey(for:)` semantics untouched.
    static func imageDedupeKey(for rawURL: String) -> String {
        let unwrapped = unwrapImageProxyURL(rawURL)
        let trimmed = unwrapped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let rawScheme = components.scheme?.lowercased(),
              rawScheme == "http" || rawScheme == "https",
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty else {
            return trimmed
        }

        let host = normalizedImageHost(rawHost)
        let portPart: String
        if let port = components.port,
           !((rawScheme == "http" && port == 80) || (rawScheme == "https" && port == 443)) {
            portPart = ":\(port)"
        } else {
            portPart = ""
        }

        var path = components.percentEncodedPath
        path = stripCDNPathTransformSuffix(from: path)
        while path.contains("//") {
            path = path.replacingOccurrences(of: "//", with: "/")
        }
        if path == "/" {
            path = ""
        } else {
            while path.count > 1 && path.hasSuffix("/") {
                path.removeLast()
            }
        }

        let keptQueryItems: [String] = (components.queryItems ?? []).compactMap { item in
            let lowerName = item.name.lowercased()
            if ignoredImageQueryKeys.contains(lowerName) { return nil }
            if ignoredImageQueryPrefixes.contains(where: { lowerName.hasPrefix($0) }) { return nil }
            let value = (item.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty { return nil }
            return "\(lowerName)=\(value)"
        }.sorted()

        if keptQueryItems.isEmpty {
            return "\(host)\(portPart)\(path)"
        }
        return "\(host)\(portPart)\(path)?\(keptQueryItems.joined(separator: "&"))"
    }

    /// Secondary dedupe key combining normalized host and canonicalized filename stem
    /// (stripping size suffixes like `-1200x675`, `_w800`, `@2x` and image extensions).
    static func imageFilenameDedupeKey(for rawURL: String) -> String? {
        let unwrapped = unwrapImageProxyURL(rawURL)
        guard let components = URLComponents(string: unwrapped.trimmingCharacters(in: .whitespacesAndNewlines)),
              let rawScheme = components.scheme?.lowercased(),
              rawScheme == "http" || rawScheme == "https",
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty else {
            return nil
        }

        let host = normalizedImageHost(rawHost)
        let cleanedPath = stripCDNPathTransformSuffix(from: components.path)
        guard let lastComponent = cleanedPath.split(separator: "/").last.map(String.init),
              !lastComponent.isEmpty else {
            return nil
        }

        var stem = lastComponent.lowercased()
        if let dotIndex = stem.lastIndex(of: ".") {
            let ext = String(stem[stem.index(after: dotIndex)...])
            if imageExtensions.contains(ext) {
                stem = String(stem[..<dotIndex])
            }
        }

        // Strip repeated trailing resolution/variant tokens (e.g. -1200x675, _w800, @2x, -scaled, _thumb).
        let suffixPatterns = [
            #"[@_-](?:[1-9]\d{1,3}x[1-9]\d{1,3})$"#,
            #"[@_-](?:w|h|width|height)?\d{2,4}w?$"#,
            #"@[1-4]x$"#,
            #"[_-](?:scaled|large|medium|small|thumb|thumbnail|orig|original|full|preview|cropped|resized|compressed|hd|sd)$"#
        ]
        var changed = true
        while changed {
            changed = false
            for pattern in suffixPatterns {
                if let range = stem.range(of: pattern, options: .regularExpression) {
                    let candidate = String(stem[..<range.lowerBound])
                    if !candidate.isEmpty {
                        stem = candidate
                        changed = true
                    }
                }
            }
        }

        let normalizedStem = stem
            .replacingOccurrences(of: #"[^a-z0-9\p{Han}]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        guard normalizedStem.count >= 6,
              !genericImageFilenameStems.contains(normalizedStem),
              !(normalizedStem.allSatisfy(\.isNumber) && normalizedStem.count <= 5) else {
            return nil
        }
        return "\(host)/\(normalizedStem)"
    }

    static func normalizedImageHost(from rawURL: String) -> String? {
        let unwrapped = unwrapImageProxyURL(rawURL)
        guard let host = URLComponents(string: unwrapped.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        return normalizedImageHost(host)
    }

    static func unwrapImageProxyURL(_ rawURL: String, depth: Int = 0) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard depth < 2,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return trimmed
        }

        let lowerPath = components.path.lowercased()
        // Next.js / common image proxy query wrappers: /_next/image?url=... or /image?url=...
        if lowerPath.contains("/_next/image")
            || lowerPath.contains("/image-proxy")
            || lowerPath.contains("/imgproxy")
            || lowerPath.hasSuffix("/image")
            || lowerPath.hasSuffix("/img") {
            if let nested = components.queryItems?.first(where: {
                let k = $0.name.lowercased()
                return k == "url" || k == "src" || k == "img" || k == "image"
            })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
               !nested.isEmpty {
                let decoded = nested.removingPercentEncoding ?? nested
                if decoded.lowercased().hasPrefix("http://") || decoded.lowercased().hasPrefix("https://") {
                    return unwrapImageProxyURL(decoded, depth: depth + 1)
                }
                if decoded.hasPrefix("/"), let host = components.host {
                    let rebuilt = "\(scheme)://\(host)\(decoded)"
                    return unwrapImageProxyURL(rebuilt, depth: depth + 1)
                }
            }
        }

        // Cloudflare image resizing: /cdn-cgi/image/<options>/<target>
        if let range = lowerPath.range(of: "/cdn-cgi/image/") {
            let tail = String(components.path[range.upperBound...])
            if let slash = tail.firstIndex(of: "/") {
                let target = String(tail[tail.index(after: slash)...])
                if target.lowercased().hasPrefix("http://") || target.lowercased().hasPrefix("https://") {
                    return unwrapImageProxyURL(target, depth: depth + 1)
                }
                if !target.isEmpty, let host = components.host {
                    let rebuilt = "\(scheme)://\(host)/\(target.trimmingCharacters(in: CharacterSet(charactersIn: "/")))"
                    return unwrapImageProxyURL(rebuilt, depth: depth + 1)
                }
            }
        }

        return trimmed
    }

    private static func stripCDNPathTransformSuffix(from path: String) -> String {
        var result = path
        if let atIndex = result.firstIndex(of: "@") {
            let suffix = result[result.index(after: atIndex)...]
            if suffix.contains("_") || suffix.lowercased().hasSuffix("w") || suffix.lowercased().contains(".webp") || suffix.lowercased().contains(".avif") {
                result = String(result[..<atIndex])
            }
        }
        if let bangIndex = result.firstIndex(of: "!") {
            result = String(result[..<bangIndex])
        }
        return result
    }

    private static func normalizedImageHost(_ rawHost: String) -> String {
        var host = rawHost.lowercased()
        if host.hasPrefix("www."), host.count > 4 {
            host = String(host.dropFirst(4))
        } else if host.hasPrefix("m."), host.count > 2 {
            host = String(host.dropFirst(2))
        }
        return host
    }
}

/// Curates search reference images: filters low-information URLs, deduplicates across search steps,
/// scores relevance against user/search queries, enforces per-host diversity, and caps total count.
enum DesktopSearchImageCurator {
    static let searchToolNames: Set<String> = [
        "search_web", "exa_search", "exa_contents", "exa_answer", "exa_find_similar", "scrape_web"
    ]

    static let defaultTurnMaxCount = 8
    static let defaultMaxPerHost = 2

    private static let blockedExtensions: Set<String> = [
        "svg", "ico", "cur", "bmp", "tif", "tiff", "eps", "pdf", "js", "css", "html", "htm"
    ]

    private static let lowQualitySubstrings: [String] = [
        "favicon", "apple-touch-icon", "mstile", "site-icon", "siteicon",
        "gravatar", "spritesheet", "placeholder", "doubleclick", "googlesyndication",
        "adserver", "tracking", "beacon", "1x1", "spacer", "blank.gif", "blank.png",
        "transparent.gif", "transparent.png", "no-image", "noimage", "no_image",
        "default-share", "og-default", "default-og", "share-icon", "social-icon",
        "brand-logo", "header-logo", "footer-logo", "nav-logo", "site-logo",
        "userpic", "profile-pic", "profile_pic", "loading", "spinner",
        "emoticon", "smilies", "pixel.gif", "pixel.png", "clear.gif"
    ]

    private static let lowQualityTokens: Set<String> = [
        "logo", "logos", "icon", "icons", "avatar", "avatars",
        "sprite", "sprites", "badge", "badges", "emoji", "emojis",
        "pixel", "ads", "advert", "adunit"
    ]

    private static let englishStopwords: Set<String> = [
        "the", "and", "for", "with", "that", "this", "from", "are", "was", "were",
        "have", "has", "had", "what", "which", "when", "where", "how", "who", "why",
        "about", "into", "over", "after", "before", "all", "new", "list", "full",
        "http", "https", "www", "com", "org", "net", "html", "jpg", "png", "webp"
    ]

    private static let chineseStopwords: Set<String> = [
        "看看", "今天", "一下", "哪些", "什么", "怎么", "可以", "帮我", "请问", "一下",
        "出了", "都有", "一个", "这个", "那个", "一下", "最近", "现在", "一下"
    ]

    static func isSearchToolName(_ name: String) -> Bool {
        searchToolNames.contains(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    static func isLowQualityImageURL(_ rawURL: String) -> Bool {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DesktopExaClient.isValidHTTPURL(trimmed) else { return true }

        let unwrapped = DesktopSearchURLIdentity.unwrapImageProxyURL(trimmed)
        for candidate in (unwrapped == trimmed ? [trimmed] : [trimmed, unwrapped]) {
            if matchesLowQualityURLRules(candidate) {
                return true
            }
        }
        return false
    }

    private static func matchesLowQualityURLRules(_ rawURL: String) -> Bool {
        guard let components = URLComponents(string: rawURL) else { return true }
        let lowerPath = components.path.lowercased()
        let lowerHost = (components.host ?? "").lowercased()
        let lowerFull = "\(lowerHost)\(lowerPath)"

        // Blocked extensions (.svg, .ico, etc.)
        if let last = lowerPath.split(separator: "/").last,
           let dot = last.lastIndex(of: ".") {
            let ext = String(last[last.index(after: dot)...])
                .split(separator: "@").first.map(String.init) ?? ""
            if blockedExtensions.contains(ext) {
                return true
            }
        }

        // Known low-information substrings
        if lowQualitySubstrings.contains(where: { lowerFull.contains($0) }) {
            return true
        }

        // Path & filename segment tokens (logo, icon, avatar, sprite, badge, etc.)
        let pathTokens = lowerPath
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        if pathTokens.contains(where: { lowQualityTokens.contains($0) }) {
            return true
        }

        // Explicit tiny dimension hints in query parameters (e.g. w=32, width=64, size=48x48)
        if let items = components.queryItems {
            for item in items {
                let key = item.name.lowercased()
                guard let rawVal = item.value?.trimmingCharacters(in: .whitespacesAndNewlines), !rawVal.isEmpty else { continue }
                if ["w", "width", "imwidth", "maxwidth", "mw"].contains(key),
                   let px = parsePositiveInt(rawVal), px < DesktopSearchImageQualityEvaluator.minimumPixelWidth {
                    return true
                }
                if ["h", "height", "imheight", "maxheight", "mh"].contains(key),
                   let px = parsePositiveInt(rawVal), px < DesktopSearchImageQualityEvaluator.minimumPixelHeight {
                    return true
                }
                if ["s", "size", "sz", "resize"].contains(key),
                   let dims = parseDimensionPair(rawVal),
                   dims.width < DesktopSearchImageQualityEvaluator.minimumPixelWidth
                       || dims.height < DesktopSearchImageQualityEvaluator.minimumPixelHeight {
                    return true
                }
            }
        }

        // Explicit tiny WxH in path/filename (e.g. /32x32/, icon-64x64.png)
        if let regex = try? NSRegularExpression(pattern: #"(?:^|[^0-9])(\d{1,4})x(\d{1,4})(?:[^0-9]|$)"#) {
            let ns = lowerPath as NSString
            let matches = regex.matches(in: lowerPath, range: NSRange(location: 0, length: ns.length))
            for match in matches where match.numberOfRanges == 3 {
                if let w = Int(ns.substring(with: match.range(at: 1))),
                   let h = Int(ns.substring(with: match.range(at: 2))),
                   w > 0, h > 0,
                   (w < DesktopSearchImageQualityEvaluator.minimumPixelWidth
                        || h < DesktopSearchImageQualityEvaluator.minimumPixelHeight) {
                    return true
                }
            }
        }

        return false
    }

    static func extractQueryContext(from tools: [DesktopToolCall], userPrompt: String? = nil) -> String {
        var parts: [String] = []
        if let prompt = userPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            parts.append(prompt)
        }
        for tool in tools where isSearchToolName(tool.name) {
            if let data = tool.input.data(using: .utf8),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                for key in ["query", "q", "summary_query", "highlights_query"] {
                    if let val = (obj[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                        parts.append(val)
                    }
                }
                if let additional = obj["additional_queries"] as? [String] {
                    parts.append(contentsOf: additional.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
                }
            } else {
                let raw = tool.input.trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty && !raw.hasPrefix("{") {
                    parts.append(raw)
                }
            }
        }
        return parts.joined(separator: " ")
    }

    static func tokenize(_ text: String) -> [String] {
        let lower = text.lowercased()
        var tokens: [String] = []
        var seen = Set<String>()

        // Latin / alphanumeric tokens
        let latinParts = lower.components(separatedBy: CharacterSet.alphanumerics.inverted)
        for part in latinParts {
            let cleaned = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleaned.count >= 2,
                  cleaned.unicodeScalars.allSatisfy({ $0.isASCII }),
                  !englishStopwords.contains(cleaned) else { continue }
            if seen.insert(cleaned).inserted {
                tokens.append(cleaned)
            }
        }

        // CJK runs and 2-char shingles
        var cjkRun: [Character] = []
        func flushCJKRun() {
            guard cjkRun.count >= 2 else { cjkRun.removeAll(); return }
            let whole = String(cjkRun)
            if whole.count <= 6, !chineseStopwords.contains(whole), seen.insert(whole).inserted {
                tokens.append(whole)
            }
            for i in 0..<(cjkRun.count - 1) {
                let bigram = String(cjkRun[i...(i + 1)])
                if !chineseStopwords.contains(bigram), seen.insert(bigram).inserted {
                    tokens.append(bigram)
                }
            }
            cjkRun.removeAll()
        }

        for ch in lower {
            let isCJK = ch.unicodeScalars.contains { scalar in
                (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
            }
            if isCJK {
                cjkRun.append(ch)
            } else {
                flushCJKRun()
            }
        }
        flushCJKRun()

        return tokens
    }

    /// Aggregates, filters, deduplicates across multiple search steps, scores relevance,
    /// enforces per-host diversity, and caps the final list for display in an assistant turn.
    static func curateTurnImages(
        from candidates: [DesktopMessageImage],
        queryContext: String,
        maxPerHost: Int = defaultMaxPerHost,
        maxCount: Int = defaultTurnMaxCount
    ) -> [DesktopMessageImage] {
        guard maxCount > 0, !candidates.isEmpty else { return [] }

        struct Entry {
            var image: DesktopMessageImage
            let originalIndex: Int
        }

        var entries: [Entry] = []
        var indexByURLKey: [String: Int] = [:]
        var indexByFilenameKey: [String: Int] = [:]
        var indexBySourceTitleKey: [String: Int] = [:]

        func merge(_ incoming: DesktopMessageImage, into existingIndex: Int) {
            var current = entries[existingIndex].image
            let currentTitle = current.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let incomingTitle = incoming.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if currentTitle.isEmpty && !incomingTitle.isEmpty {
                current.title = incomingTitle
            }
            let currentSource = current.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let incomingSource = incoming.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if currentSource.isEmpty && !incomingSource.isEmpty {
                current.sourceURL = incomingSource
            }
            if (current.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
               let newName = incoming.name?.trimmingCharacters(in: .whitespacesAndNewlines),
               !newName.isEmpty {
                current = DesktopMessageImage(
                    url: current.url,
                    name: newName,
                    title: current.title,
                    sourceURL: current.sourceURL
                )
            }
            entries[existingIndex].image = current
        }

        for (idx, image) in candidates.enumerated() {
            let trimmedURL = image.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !isLowQualityImageURL(trimmedURL) else { continue }

            let urlKey = DesktopSearchURLIdentity.imageDedupeKey(for: trimmedURL)
            let filenameKey = DesktopSearchURLIdentity.imageFilenameDedupeKey(for: trimmedURL)
            let sourceTitleKey = Self.sourceTitleDedupeKey(for: image)

            if let existing = indexByURLKey[urlKey] {
                merge(image, into: existing)
                continue
            }
            if let filenameKey, let existing = indexByFilenameKey[filenameKey] {
                merge(image, into: existing)
                indexByURLKey[urlKey] = existing
                continue
            }
            if let sourceTitleKey, let existing = indexBySourceTitleKey[sourceTitleKey] {
                merge(image, into: existing)
                indexByURLKey[urlKey] = existing
                if let filenameKey { indexByFilenameKey[filenameKey] = existing }
                continue
            }

            let newIndex = entries.count
            entries.append(Entry(image: image, originalIndex: idx))
            indexByURLKey[urlKey] = newIndex
            if let filenameKey { indexByFilenameKey[filenameKey] = newIndex }
            if let sourceTitleKey { indexBySourceTitleKey[sourceTitleKey] = newIndex }
        }

        guard !entries.isEmpty else { return [] }

        let queryTokens = tokenize(queryContext)
        let scored: [(entry: Entry, score: Double, host: String)] = entries.map { entry in
            let score = relevanceScore(for: entry.image, queryTokens: queryTokens, originalIndex: entry.originalIndex)
            let host = hostBucket(for: entry.image)
            return (entry, score, host)
        }.sorted { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.001 {
                return lhs.score > rhs.score
            }
            return lhs.entry.originalIndex < rhs.entry.originalIndex
        }

        let effectiveMaxPerHost = max(1, maxPerHost)
        var selectedIndices = Set<Int>()
        var hostCounts: [String: Int] = [:]
        var result: [DesktopMessageImage] = []

        // Pass 1: maximize source diversity (at most 1 image per host).
        for (idx, item) in scored.enumerated() {
            guard result.count < maxCount else { break }
            let count = hostCounts[item.host, default: 0]
            if count < 1 {
                hostCounts[item.host] = count + 1
                selectedIndices.insert(idx)
                result.append(item.entry.image)
            }
        }

        // Pass 2: fill remaining slots up to maxPerHost per host in score order.
        if result.count < maxCount && effectiveMaxPerHost > 1 {
            for (idx, item) in scored.enumerated() {
                guard result.count < maxCount else { break }
                guard !selectedIndices.contains(idx) else { continue }
                let count = hostCounts[item.host, default: 0]
                if count < effectiveMaxPerHost {
                    hostCounts[item.host] = count + 1
                    selectedIndices.insert(idx)
                    result.append(item.entry.image)
                }
            }
        }

        return result
    }

    static func relevanceScore(
        for image: DesktopMessageImage,
        queryTokens: [String],
        originalIndex: Int
    ) -> Double {
        var score: Double = max(0, 2.0 - Double(originalIndex) * 0.12)

        let title = (image.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (image.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let source = (image.sourceURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let primaryLabel = [title, name].filter { !$0.isEmpty }.joined(separator: " ").lowercased()
        let urlLower = "\(source) \(image.url)".lowercased()

        if !title.isEmpty && title != "图片" && title != "搜索图片" && title != "网页图片" {
            score += 1.5
        }
        if !name.isEmpty && name != title && name != "图片" && name != "搜索图片" {
            score += 0.8
        }
        if !source.isEmpty {
            score += 0.8
        }

        if !queryTokens.isEmpty {
            var labelHits = 0
            var urlHits = 0
            for token in queryTokens {
                if !primaryLabel.isEmpty && primaryLabel.contains(token) {
                    labelHits += 1
                } else if urlLower.contains(token) {
                    urlHits += 1
                }
            }
            score += min(12.0, Double(labelHits) * 3.0)
            score += min(4.0, Double(urlHits) * 1.0)
        }

        let lowerImageURL = image.url.lowercased()
        if lowerImageURL.contains("thumb") || lowerImageURL.contains("small") || lowerImageURL.contains("tiny") {
            score -= 1.5
        }

        return score
    }

    private static func hostBucket(for image: DesktopMessageImage) -> String {
        if let source = image.sourceURL,
           let host = DesktopSearchURLIdentity.normalizedImageHost(from: source) {
            return host
        }
        if let host = DesktopSearchURLIdentity.normalizedImageHost(from: image.url) {
            return host
        }
        return "unknown"
    }

    static func sourceTitleDedupeKey(for image: DesktopMessageImage) -> String? {
        let labelCandidate: String
        let trimmedName = image.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedTitle = image.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // If `name` (typically alt caption) differs from article `title` and is descriptive, include it
        // so two genuinely distinct captioned figures on the same page stay distinct.
        if !trimmedName.isEmpty && trimmedName.lowercased() != trimmedTitle.lowercased() {
            labelCandidate = "\(trimmedTitle)|\(trimmedName)"
        } else {
            labelCandidate = trimmedTitle.isEmpty ? trimmedName : trimmedTitle
        }

        let normalizedTitle = labelCandidate
            .lowercased()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedTitle.count >= 6,
              !["图片", "搜索图片", "网页图片"].contains(normalizedTitle) else {
            return nil
        }

        let sourceKey: String
        if let sourceURL = image.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sourceURL.isEmpty {
            sourceKey = DesktopSearchURLIdentity.dedupeKey(for: sourceURL)
        } else if let host = DesktopSearchURLIdentity.normalizedImageHost(from: image.url) {
            sourceKey = host
        } else {
            return nil
        }

        return "\(sourceKey)::\(normalizedTitle)"
    }

    private static func parsePositiveInt(_ raw: String) -> Int? {
        let digits = raw.prefix { $0.isNumber }
        guard !digits.isEmpty, let value = Int(digits), value > 0 else { return nil }
        return value
    }

    private static func parseDimensionPair(_ raw: String) -> (width: Int, height: Int)? {
        let parts = raw.lowercased().split(separator: "x")
        guard parts.count == 2,
              let w = parsePositiveInt(String(parts[0])),
              let h = parsePositiveInt(String(parts[1])) else {
            return nil
        }
        return (w, h)
    }
}

/// Evaluates decoded search images to silently reject tiny icons, extreme aspect-ratio banners,
/// pure-white placeholders, pure-transparent images, and near-solid-color blank tiles.
enum DesktopSearchImageQualityEvaluator {
    static let minimumPixelWidth = 120
    static let minimumPixelHeight = 80
    static let maximumAspectRatio: CGFloat = 4.0

    static func isAcceptableDimensions(width: Int, height: Int) -> Bool {
        guard width >= minimumPixelWidth, height >= minimumPixelHeight else { return false }
        let ratio = max(CGFloat(width) / CGFloat(height), CGFloat(height) / CGFloat(width))
        return ratio <= maximumAspectRatio
    }

    static func isAcceptableSearchImage(
        _ cgImage: CGImage,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil
    ) -> Bool {
        let width = pixelWidth ?? cgImage.width
        let height = pixelHeight ?? cgImage.height
        guard isAcceptableDimensions(width: width, height: height) else { return false }

        let sampleSide = 16
        let pixelCount = sampleSide * sampleSide
        var bytes = [UInt8](repeating: 0, count: pixelCount * 4)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: &bytes,
                  width: sampleSide,
                  height: sampleSide,
                  bitsPerComponent: 8,
                  bytesPerRow: sampleSide * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return true
        }
        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleSide, height: sampleSide))

        var transparentCount = 0
        var nearWhiteCount = 0
        var opaqueCount = 0

        var sumR = 0.0, sumG = 0.0, sumB = 0.0
        var sumSqR = 0.0, sumSqG = 0.0, sumSqB = 0.0
        var minR: UInt8 = 255, maxR: UInt8 = 0
        var minG: UInt8 = 255, maxG: UInt8 = 0
        var minB: UInt8 = 255, maxB: UInt8 = 0

        for idx in 0..<pixelCount {
            let offset = idx * 4
            let a = bytes[offset + 3]
            if a < 16 {
                transparentCount += 1
                continue
            }
            // Un-premultiply RGB approximately for accurate color variance/whiteness check
            let scale = a == 255 ? 1.0 : (255.0 / Double(a))
            let r = UInt8(min(255, Int((Double(bytes[offset]) * scale).rounded())))
            let g = UInt8(min(255, Int((Double(bytes[offset + 1]) * scale).rounded())))
            let b = UInt8(min(255, Int((Double(bytes[offset + 2]) * scale).rounded())))

            opaqueCount += 1
            if r >= 245 && g >= 245 && b >= 245 {
                nearWhiteCount += 1
            }

            minR = min(minR, r); maxR = max(maxR, r)
            minG = min(minG, g); maxG = max(maxG, g)
            minB = min(minB, b); maxB = max(maxB, b)

            let dr = Double(r), dg = Double(g), db = Double(b)
            sumR += dr; sumG += dg; sumB += db
            sumSqR += dr * dr; sumSqG += dg * dg; sumSqB += db * db
        }

        // Pure transparent or nearly transparent image
        if Double(transparentCount) / Double(pixelCount) >= 0.90 || opaqueCount == 0 {
            return false
        }

        // Pure white / blank white box
        if Double(nearWhiteCount) / Double(opaqueCount) >= 0.95 {
            return false
        }

        // Near-solid color blank tile (e.g. uniform gray/black/beige placeholder)
        let n = Double(opaqueCount)
        let varR = max(0.0, (sumSqR / n) - pow(sumR / n, 2))
        let varG = max(0.0, (sumSqG / n) - pow(sumG / n, 2))
        let varB = max(0.0, (sumSqB / n) - pow(sumB / n, 2))
        let maxStdDev = max(sqrt(varR), max(sqrt(varG), sqrt(varB)))
        let maxRange = max(Int(maxR - minR), max(Int(maxG - minG), Int(maxB - minB)))
        if maxStdDev < 4.5 && maxRange < 14 {
            return false
        }

        return true
    }
}

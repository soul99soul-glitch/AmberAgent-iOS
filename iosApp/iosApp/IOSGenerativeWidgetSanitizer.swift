import Foundation
#if canImport(Shared)
@preconcurrency import Shared
#endif

enum IOSGenerativeWidgetSanitizeStatus: Equatable {
    case ready
    case empty
    case tooLarge
    case unsafe
}

struct IOSSanitizedGenerativeWidget: Equatable {
    let status: IOSGenerativeWidgetSanitizeStatus
    var html: String = ""
    var reason: String?
}

struct IOSGenerativeWidgetSettings: Equatable, Hashable {
    var enabled = true
    var maxWidgetCodeChars = 12_000
    var maxWidgetHeight = 720
    var enableActions = true
    var enableStructuredRenderers = true
    var enableInteractiveCharts = true

    init() {}

    #if canImport(Shared)
    init(_ shared: GenerativeUiSetting?) {
        guard let shared else { return }
        enabled = shared.enabled
        maxWidgetCodeChars = Int(shared.maxWidgetCodeChars)
        maxWidgetHeight = Int(shared.maxWidgetHeightDp)
        enableActions = shared.enableActions
        enableStructuredRenderers = shared.enableStructuredRenderers
        enableInteractiveCharts = shared.enableInteractiveCharts
    }
    #endif
}

private final class IOSGenerativeWidgetSanitizeCacheKey: NSObject {
    let code: String
    let maxWidgetCodeChars: Int

    init(code: String, maxWidgetCodeChars: Int) {
        self.code = code
        self.maxWidgetCodeChars = maxWidgetCodeChars
    }

    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(maxWidgetCodeChars)
        hasher.combine(code)
        return hasher.finalize()
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? IOSGenerativeWidgetSanitizeCacheKey else { return false }
        return maxWidgetCodeChars == other.maxWidgetCodeChars && code == other.code
    }
}

private final class IOSSanitizedGenerativeWidgetBox {
    let value: IOSSanitizedGenerativeWidget
    init(_ value: IOSSanitizedGenerativeWidget) { self.value = value }
}

private final class IOSGenerativeWidgetRegexCache: @unchecked Sendable {
    static let shared = IOSGenerativeWidgetRegexCache()
    private struct Key: Hashable {
        let pattern: String
        let options: UInt
    }
    private let lock = NSLock()
    private var storage: [Key: NSRegularExpression] = [:]

    func regex(pattern: String, options: NSRegularExpression.Options) -> NSRegularExpression? {
        let key = Key(pattern: pattern, options: options.rawValue)
        lock.lock()
        if let cached = storage[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        guard let compiled = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        lock.lock()
        if storage.count > 256 { storage.removeAll(keepingCapacity: true) }
        storage[key] = compiled
        lock.unlock()
        return compiled
    }
}

enum IOSGenerativeWidgetSanitizer {
    private static let maxTagCount = 420
    private static let maxTextChars = 10_000
    private nonisolated(unsafe) static let resultCache: NSCache<IOSGenerativeWidgetSanitizeCacheKey, IOSSanitizedGenerativeWidgetBox> = {
        let cache = NSCache<IOSGenerativeWidgetSanitizeCacheKey, IOSSanitizedGenerativeWidgetBox>()
        cache.countLimit = 128
        return cache
    }()

    static func clearMemoryCache() {
        resultCache.removeAllObjects()
    }

    static func sanitize(
        _ code: String,
        setting: IOSGenerativeWidgetSettings = IOSGenerativeWidgetSettings()
    ) -> IOSSanitizedGenerativeWidget {
        let maxChars = max(setting.maxWidgetCodeChars, 1_000)
        let cacheKey = IOSGenerativeWidgetSanitizeCacheKey(code: code, maxWidgetCodeChars: maxChars)
        if let cached = resultCache.object(forKey: cacheKey) {
            return cached.value
        }
        let result = computeSanitized(code, maxChars: maxChars)
        resultCache.setObject(IOSSanitizedGenerativeWidgetBox(result), forKey: cacheKey)
        return result
    }

    private static func computeSanitized(
        _ code: String,
        maxChars: Int
    ) -> IOSSanitizedGenerativeWidget {
        if code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return IOSSanitizedGenerativeWidget(status: .empty)
        }
        if code.count > maxChars {
            return IOSSanitizedGenerativeWidget(status: .tooLarge, reason: "code length")
        }

        var sanitized = code
        sanitized = sanitized.replacing(pattern: #"<script\b[\s\S]*?</script\s*>"#, with: "")
        sanitized = sanitized.replacing(pattern: #"<script\b[^>]*>"#, with: "")
        sanitized = sanitized.replacing(pattern: #"<\s*(iframe|object|embed|form|foreignObject)\b[\s\S]*?</\s*\1\s*>"#, with: "")
        sanitized = sanitized.replacing(pattern: #"<\s*(iframe|object|embed|meta|link|base|foreignObject)\b[^>]*\/?>"#, with: "")
        sanitized = sanitized.replacing(pattern: #"\s+on[a-z]+\s*=\s*("[^"]*"|'[^']*'|[^\s>"']*)"#, with: "")
        sanitized = sanitized.replacing(pattern: #"@font-face\s*\{[\s\S]*?\}"#, with: "")
        sanitized = sanitized.replacing(pattern: #"@import\s+[^;]+;?"#, with: "")
        sanitized = sanitized.replacing(pattern: #"url\(\s*(['"]?)\s*javascript:[^)]+\)"#, with: "none")
        sanitized = sanitized.replacing(pattern: #"url\(\s*(['"]?)\s*(https?:|//)[^)]+\)"#, with: "none")
        sanitized = sanitized.replacing(pattern: #"url\(\s*(?!\s*['"]?\s*(?:data:image/|#))[^)]+\)"#, with: "none")
        sanitized = sanitized.replacing(pattern: #"position\s*:\s*(fixed|-webkit-sticky|sticky)\s*;?"#, with: "position:relative;")
        sanitized = stripUnsafeURLAttributes(sanitized)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if sanitized.matchCount(pattern: #"<\s*[a-zA-Z][^>]*>"#) > maxTagCount {
            return IOSSanitizedGenerativeWidget(status: .tooLarge, reason: "tag count")
        }
        if sanitized.replacing(pattern: #"<[^>]+>"#, with: "").count > maxTextChars {
            return IOSSanitizedGenerativeWidget(status: .tooLarge, reason: "text length")
        }
        if let reason = safetyViolation(sanitized) {
            return IOSSanitizedGenerativeWidget(status: .unsafe, reason: reason)
        }
        if sanitized.isEmpty {
            return IOSSanitizedGenerativeWidget(status: .empty)
        }
        return IOSSanitizedGenerativeWidget(status: .ready, html: sanitized)
    }

    private static func stripUnsafeURLAttributes(_ html: String) -> String {
        html.replacingMatches(pattern: #"\s+(href|xlink:href|src|srcset|poster|background|action|srcdoc)\s*=\s*("[^"]*"|'[^']*'|[^\s>"']*)"#) { match, source in
            guard match.numberOfRanges >= 3,
                  let attrRange = Range(match.range(at: 1), in: source),
                  let valueRange = Range(match.range(at: 2), in: source) else {
                return ""
            }
            let attr = source[attrRange].lowercased()
            let rawValue = source[valueRange].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = rawValue.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")).trimmingCharacters(in: .whitespacesAndNewlines)
            let safe: Bool
            switch attr {
            case "href":
                safe = value.hasPrefix("#") ||
                    value.lowercased().hasPrefix("https://") ||
                    value.lowercased().hasPrefix("http://")
            case "xlink:href":
                safe = value.hasPrefix("#")
            case "src":
                safe = isSafeDataImage(value)
            default:
                safe = false
            }
            return safe ? String(source[Range(match.range, in: source)!]) : ""
        }
    }

    private static func safetyViolation(_ html: String) -> String? {
        let decoded = decodeHTMLEntities(html.lowercased())
        let compact = String(decoded.unicodeScalars.filter { scalar in
            let value = scalar.value
            if value <= 0x1f || value == 0x00a0 || value == 0xfeff { return false }
            if (0x2000...0x200f).contains(value) { return false }
            return !CharacterSet.whitespacesAndNewlines.contains(scalar)
        })
        if compact.contains("<script") { return "script" }
        if html.containsMatch(pattern: #"<\s*(iframe|object|embed|form|meta|link|base|foreignobject)\b"#) {
            return "dangerous tag"
        }
        if html.containsMatch(pattern: #"\son[a-z]+\s*="#) { return "event handler" }
        if compact.containsMatch(pattern: #"attributename\s*=\s*["']?\s*on[a-z]+"#) {
            return "event handler"
        }
        if compact.contains("javascript:") { return "javascript url" }
        if compact.contains("data:text/html") { return "html data url" }
        if html.containsMatch(pattern: #"\s(srcdoc|action|srcset|poster|background)\s*="#) {
            return "external resource"
        }
        if html.containsMatch(pattern: #"\ssrc\s*=\s*(?!["']?data:image/(png|jpeg|jpg|gif|webp);base64,)"#) {
            return "external resource"
        }
        if compact.contains("data:image/svg") { return "svg data image" }
        if html.containsMatch(pattern: #"url\("#),
           !html.containsMatch(pattern: #"url\(\s*(['"]?)\s*data:image/(png|jpeg|jpg|gif|webp);base64,"#),
           !html.containsMatch(pattern: #"url\(\s*(['"]?)\s*#"#) {
            return "css url"
        }
        return nil
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        var result = text.replacingMatches(pattern: #"&#(x[0-9a-f]+|[0-9]+);?"#) { match, source in
            guard let range = Range(match.range(at: 1), in: source) else { return "" }
            let token = source[range]
            let value = token.hasPrefix("x") ? UInt32(token.dropFirst(), radix: 16) : UInt32(token)
            guard let value, let scalar = Unicode.Scalar(value) else { return "" }
            return String(scalar)
        }
        result = result.replacingMatches(pattern: #"&(colon|tab|newline|sol);"#) { match, source in
            guard let range = Range(match.range(at: 1), in: source) else { return "" }
            switch source[range] {
            case "colon": return ":"
            case "sol": return "/"
            case "tab": return "\t"
            default: return "\n"
            }
        }
        return result
    }

    private static func isSafeDataImage(_ value: String) -> Bool {
        value.containsMatch(pattern: #"^data:image/(png|jpeg|jpg|gif|webp);base64,[a-z0-9+/=\s]+$"#)
    }
}

extension String {
    func containsMatch(pattern: String, options: NSRegularExpression.Options = [.caseInsensitive, .dotMatchesLineSeparators]) -> Bool {
        guard let regex = IOSGenerativeWidgetRegexCache.shared.regex(pattern: pattern, options: options) else { return false }
        return regex.firstMatch(in: self, range: NSRange(startIndex..., in: self)) != nil
    }

    func matchCount(pattern: String, options: NSRegularExpression.Options = [.caseInsensitive, .dotMatchesLineSeparators]) -> Int {
        guard let regex = IOSGenerativeWidgetRegexCache.shared.regex(pattern: pattern, options: options) else { return 0 }
        return regex.numberOfMatches(in: self, range: NSRange(startIndex..., in: self))
    }

    func replacing(
        pattern: String,
        with replacement: String,
        options: NSRegularExpression.Options = [.caseInsensitive, .dotMatchesLineSeparators]
    ) -> String {
        guard let regex = IOSGenerativeWidgetRegexCache.shared.regex(pattern: pattern, options: options) else { return self }
        return regex.stringByReplacingMatches(in: self, range: NSRange(startIndex..., in: self), withTemplate: replacement)
    }

    func replacingMatches(
        pattern: String,
        options: NSRegularExpression.Options = [.caseInsensitive, .dotMatchesLineSeparators],
        transform: (NSTextCheckingResult, String) -> String
    ) -> String {
        guard let regex = IOSGenerativeWidgetRegexCache.shared.regex(pattern: pattern, options: options) else { return self }
        let matches = regex.matches(in: self, range: NSRange(startIndex..., in: self))
        guard !matches.isEmpty else { return self }
        var output = ""
        var cursor = startIndex
        for match in matches {
            guard let range = Range(match.range, in: self) else { continue }
            output += self[cursor..<range.lowerBound]
            output += transform(match, self)
            cursor = range.upperBound
        }
        output += self[cursor..<endIndex]
        return output
    }
}

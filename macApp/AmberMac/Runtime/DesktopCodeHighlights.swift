import AppKit
import Foundation

enum DesktopCodeHighlights {
    private static let warm = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.85, green: 0.75, blue: 0.60, alpha: 1) : NSColor(red: 0.48, green: 0.35, blue: 0.23, alpha: 1)
    }

    private struct CacheKey: Hashable {
        let source: String
        let language: String
        let fontSize: Double
    }

    private static let regexByLanguage: [String: NSRegularExpression] = {
        let specs: [(String, String, String)] = [
            ("swift", "actor|async|await|break|case|catch|class|continue|default|defer|do|else|enum|extension|false|for|func|guard|if|import|in|init|is|let|nil|private|protocol|public|return|self|some|static|struct|switch|throw|throws|true|try|var|while", #"//[^\n]*|/\*[\s\S]*?\*/"#),
            ("js", "async|await|break|case|catch|class|const|continue|default|delete|else|export|extends|false|for|from|function|if|import|in|instanceof|let|new|null|of|return|static|super|switch|this|throw|true|try|typeof|undefined|var|void|while|yield", #"//[^\n]*|/\*[\s\S]*?\*/"#),
            ("python", "and|as|assert|async|await|break|class|continue|def|del|elif|else|except|False|finally|for|from|global|if|import|in|is|lambda|None|not|or|pass|raise|return|True|try|while|with|yield", #"#[^\n]*"#),
            ("bash", "case|do|done|elif|else|esac|export|fi|for|function|if|in|local|return|then|while", #"#[^\n]*"#),
            ("json", "true|false|null", #"(?!)"#),
        ]
        var compiled: [String: NSRegularExpression] = [:]
        for (lang, keywords, comment) in specs {
            let pattern = "(?<comment>" + comment + #")|(?<string>"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')|(?<keyword>\b(?:"# + keywords + #")\b)|(?<number>\b\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\b)"#
            if let regex = try? NSRegularExpression(pattern: pattern) {
                compiled[lang] = regex
            }
        }
        return compiled
    }()

    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cache: [CacheKey: AttributedString] = [:]
    private nonisolated(unsafe) static var cacheOrder: [CacheKey] = []
    private static let cacheLimit = 64

    private static func canonicalLanguage(_ raw: String) -> String {
        let token = raw.lowercased().split(separator: " ").first.map(String.init) ?? ""
        switch token {
        case "swift": return "swift"
        case "js", "javascript", "ts", "typescript": return "js"
        case "python", "py": return "python"
        case "bash", "sh", "zsh": return "bash"
        case "json": return "json"
        default: return ""
        }
    }

    static func highlight(_ source: String, language: String, fontSize: Double, streaming: Bool = false) -> AttributedString {
        let canonical = canonicalLanguage(language)
        let key = CacheKey(source: source, language: canonical, fontSize: fontSize)
        if !streaming, source.utf8.count <= 32_768 {
            cacheLock.lock()
            let hit = cache[key]
            cacheLock.unlock()
            if let hit { return hit }
        }

        let result = NSMutableAttributedString(string: source, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular), .foregroundColor: NSColor.labelColor,
        ])
        guard let regex = regexByLanguage[canonical] else {
            return AttributedString(result)
        }
        // Ink-and-amber palette: keywords carry weight, strings carry the warm tone.
        let colors: [(String, NSColor)] = [("comment", .tertiaryLabelColor), ("string", Self.warm), ("keyword", .labelColor), ("number", Self.warm)]
        let bold = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .semibold)
        regex.enumerateMatches(in: source, range: NSRange(location: 0, length: (source as NSString).length)) { match, _, _ in
            guard let match else { return }
            for (name, color) in colors {
                let range = match.range(withName: name)
                if range.location != NSNotFound {
                    result.addAttribute(.foregroundColor, value: color, range: range)
                    if name == "keyword" { result.addAttribute(.font, value: bold, range: range) }
                }
            }
        }
        let attributed = AttributedString(result)
        if !streaming, source.utf8.count <= 32_768 {
            cacheLock.lock()
            if cache[key] == nil {
                if cacheOrder.count >= cacheLimit, let evicted = cacheOrder.first {
                    cacheOrder.removeFirst()
                    cache.removeValue(forKey: evicted)
                }
                cacheOrder.append(key)
            }
            cache[key] = attributed
            cacheLock.unlock()
        }
        return attributed
    }
}

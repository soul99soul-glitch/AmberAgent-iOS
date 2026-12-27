import Foundation

enum DesktopProviderFailure: Equatable, Sendable {
    case moderation
    case rateLimited
    case invalidImageURL

    var message: String {
        switch self {
        case .moderation: "服务商拦下了这轮内容。可以换个说法，或缩小任务范围再试。"
        case .rateLimited: "服务商当前请求较多或额度已用完，请稍后再试。"
        case .invalidImageURL: "服务商无法读取对话中的图片地址。请重新附上图片，或在新对话中重试。"
        }
    }

    private static let statusPattern = try! NSRegularExpression(
        pattern: #"^\s*(?:[a-z0-9._ -]*?\b(?:http|request failed:|invalid:|status(?: code)?:?)\s+)?([45][0-9]{2})\b"#,
        options: [.caseInsensitive]
    )

    static func transportStatus(in raw: String) -> Int? {
        let header = raw.prefix { $0 != "{" && $0 != "[" && !$0.isNewline }
        let value = String(header)
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        guard let match = statusPattern.firstMatch(in: value, range: range),
              let number = Range(match.range(at: 1), in: value) else { return nil }
        return Int(value[number])
    }

    static func classify(_ raw: String, status: Int? = nil) -> Self? {
        let lower = raw.lowercased()
        let status = status ?? transportStatus(in: raw)
        if (status == nil || status == 400) && (raw == Self.invalidImageURL.message || lower.contains("invalid_image_url")
            || lower.contains("invalid image url")
            || (lower.contains("invalid 'input[") && lower.contains(".image_url'"))) {
            return .invalidImageURL
        }
        if let status {
            switch status {
            case 422: return .moderation
            case 429: return .rateLimited
            default: return nil
            }
        }
        if raw == Self.moderation.message { return .moderation }
        if raw == Self.rateLimited.message { return .rateLimited }
        if lower.contains("nsurlerrordomain") { return nil }
        if lower.contains("new_sensitive") || lower.contains("content_filter") || lower.contains("content moderation")
            || lower.range(of: #"(?<![0-9])1027(?![0-9])"#, options: .regularExpression) != nil {
            return .moderation
        }
        if ["rate limit", "rate_limit", "too many requests", "resource_exhausted", "quota exceeded"]
            .contains(where: lower.contains) { return .rateLimited }
        return nil
    }
}

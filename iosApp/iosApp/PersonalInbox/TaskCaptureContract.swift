import Foundation

struct TaskCaptureCandidate: Equatable, Sendable {
    let title: String
    let quote: String
    let explicit: Bool
    let isAction: Bool
}

enum TaskCaptureBucket: Equatable, Sendable {
    case todo
    case suggested
    case drop
}

/// 统一任务沉淀三档合同（文字端 + 语音端共享）与 E1 语音「没想起来」触发词。
/// 确定性锚点：模型不能在没有明确指令词的情况下把条目升级成待办。
enum TaskCaptureContract {
    static let explicitCues: [String] = [
        "提醒我", "待会儿提醒我", "一会儿提醒我", "待会提醒我", "回头提醒我",
        "帮我记个待办", "记个待办", "加个待办", "记一下待办",
        "remind me to", "todo:", "add a todo"
    ]

    static let implicitCues: [String] = [
        "明天要", "明天记得", "后天要", "下周要", "回头要", "一会儿要", "待会儿要", "别忘了"
    ]

    static let interrogativeSuffixes: [String] = [
        "吗", "呢", "么", "什么", "哪个", "哪里", "哪儿", "谁", "多少", "是不是", "对不对", "有没有"
    ]

    static let recallGapCues: [String] = [
        "不记得", "想不起来", "记不清", "忘了是", "忘了叫", "叫什么来着", "是什么来着", "后边不知道", "后面不知道", "后边就不知道", "后面就不知道"
    ]

    private static let recallGapRegexPattern = #"不记得|想不起来|记不清|忘了(?:是|叫)|(?:叫|是)什么来着|后[边面]的?就?不知道了"#

    private static let explicitNegations: [String] = [
        "不", "没", "不用", "不要", "不必", "无需", "不需要", "不用再", "不要再", "不再", "别", "别再",
        "取消", "停止", "don't", "don’t", "do not", "never", "no need to"
    ]

    private static let explicitCuePattern = explicitCues.sorted { $0.count > $1.count }
        .map(NSRegularExpression.escapedPattern(for:))
        .joined(separator: "|")

    private static let leadingDirectivePrefixes: [String] = (
        explicitCues + ["别忘了", "请帮我", "帮我", "请"]
    ).sorted { $0.count > $1.count }

    static func classify(_ candidate: TaskCaptureCandidate) -> TaskCaptureBucket {
        let cleanTitle = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !candidate.isAction || isQuestion(candidate.quote) || cleanTitle.count < 4 {
            return .drop
        }
        if candidate.explicit && containsExplicitCue(candidate.quote) {
            return .todo
        }
        return .suggested
    }

    static func isQuestion(_ text: String) -> Bool {
        let compact = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !compact.isEmpty else { return false }
        if compact.hasSuffix("?") || compact.hasSuffix("？") {
            return true
        }
        let strippedTrailing = compact.trimmingCharacters(in: CharacterSet(charactersIn: "。.！!，,、；; "))
        guard !strippedTrailing.isEmpty else { return false }
        return interrogativeSuffixes.contains { strippedTrailing.hasSuffix($0) }
    }

    static func containsExplicitCue(_ quote: String) -> Bool {
        let trimmed = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var searchStart = trimmed.startIndex
        while searchStart < trimmed.endIndex,
              let range = trimmed.range(of: explicitCuePattern, options: [.regularExpression, .caseInsensitive],
                                        range: searchStart..<trimmed.endIndex) {
            let lead = trimmed[..<range.lowerBound].trimmingCharacters(in: .whitespaces).lowercased()
            if !explicitNegations.contains(where: { lead.hasSuffix($0) }) {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    static func containsRecallGapCue(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.range(of: recallGapRegexPattern, options: .regularExpression) != nil {
            return true
        }
        return recallGapCues.contains { trimmed.contains($0) }
    }

    /// 先剥掉开头的指令词，再调用 `AmberIntentInboxStore.deduplicationFingerprint`，只做精确匹配。
    static func fingerprint(_ text: String) -> String {
        var working = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimChars = CharacterSet(charactersIn: "：:，,。！!？? \t\n")
        var didStrip = true
        while didStrip {
            didStrip = false
            for prefix in leadingDirectivePrefixes {
                if let range = working.range(of: prefix, options: [.anchored, .caseInsensitive]) {
                    let remainder = String(working[range.upperBound...]).trimmingCharacters(in: trimChars)
                    if !remainder.isEmpty {
                        working = remainder
                        didStrip = true
                        break
                    }
                }
            }
        }
        return AmberIntentInboxStore.deduplicationFingerprint(working)
    }
}

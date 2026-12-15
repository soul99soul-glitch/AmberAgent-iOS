import Foundation

struct IOSToolOutputSpillPointer: Equatable, Sendable {
    let workspacePath: String
    let totalChars: Int
    let totalLines: Int

    var readHint: String {
        "Use workspace_file_read(path: \"\(workspacePath)\", start_line: 1, end_line: 200) to read the full spilled output."
    }
}

enum IOSToolOutputLimits {
    enum Category: Equatable, Sendable {
        /// Standard tool outputs (search summaries, structured metadata, status): 64K–80K chars.
        case standard
        /// File, webpage, DOM, session transcript, and terminal outputs: 160K–240K chars (scaled down to 64K floor when window is tight).
        case richContent
    }

    /// 默认上下文窗口 token 估算值（与 `ChatContextSnapshot.defaultContextWindowTokens` 保持一致，供 iOS/macOS 共享编译）。
    static let defaultContextWindowTokens = 200_000
    /// 常规工具输出默认下限（64K 字符，取代旧 12K 硬顶）。
    static let maxOutputChars = 64_000
    /// 常规工具动态预算区间：64K–80K。
    static let minStandardOutputChars = 64_000
    static let maxStandardOutputChars = 80_000
    /// 文件/网页/DOM/终端类工具动态预算区间：160K–240K（窗口紧张时平滑回落至 64K 地板）。
    static let minRichOutputChars = 160_000
    static let maxRichOutputChars = 240_000
    /// 搜索结果单条 snippet 上限。
    static let maxSnippetChars = 4_000
    /// 与 IOSContextCompactionCoordinator.compactedToolOutputMarker 同文的压缩占位
    /// 标记（压缩处理过的输出豁免收口截断，避免二次截断）。
    static let compactedToolOutputMarker = "[tool output compacted]"

    private static let richContentToolNames: Set<String> = [
        "scrape_web",
        "workspace_file_read",
        "workspace_artifact_read",
        "file_read_selected",
        "wm_extract",
        "wm_observe",
        "wm_get",
        "wm_state",
        "wm_find",
        "session_read",
        "history_fetch",
        "episode_recall",
        "terminal_execute",
        "exec",
    ]

    static func category(forToolName toolName: String?) -> Category {
        guard let normalized = toolName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return .standard
        }
        if richContentToolNames.contains(normalized) || normalized.hasPrefix("wm_") {
            return .richContent
        }
        return .standard
    }

    /// Computes a dynamic single-tool output character budget in [64K, 240K] based on
    /// tool category and the active model's context window (plus optional current occupancy).
    static func maxOutputChars(
        forToolName toolName: String?,
        contextWindowTokens: Int?,
        usedContextTokens: Int = 0
    ) -> Int {
        let window = (contextWindowTokens.flatMap { $0 > 0 ? $0 : nil })
            ?? Self.defaultContextWindowTokens
        let remainingTokens = max(window - max(usedContextTokens, 0), 32_000)

        switch category(forToolName: toolName) {
        case .standard:
            // 128K -> 64K, 200K+ -> 80K; degrades smoothly to 64K floor when window is full.
            let scaled = Int(Double(remainingTokens) * 0.4)
            return min(maxStandardOutputChars, max(minStandardOutputChars, scaled))
        case .richContent:
            // Scale target across [160K, 240K] with model window (128K -> 160K, 200K -> 180K, 267K+ -> 240K),
            // while respecting remaining headroom down to the 64K floor.
            let windowTarget = min(maxRichOutputChars, max(minRichOutputChars, Int(Double(window) * 0.9)))
            let headroomCap = max(minStandardOutputChars, Int(Double(remainingTokens) * 1.3))
            return min(windowTarget, headroomCap)
        }
    }

    /// 截断标记：`\n…[truncated N chars]`（落盘时附工作区产物路径与读取提示）。
    static func truncationMarker(droppedChars: Int, spill: IOSToolOutputSpillPointer? = nil) -> String {
        guard let spill else {
            return "\n…[truncated \(droppedChars) chars]"
        }
        return "\n…[truncated \(droppedChars) chars; full output (\(spill.totalChars) chars, \(spill.totalLines) lines) saved to \(spill.workspacePath). \(spill.readHint)]"
    }
}


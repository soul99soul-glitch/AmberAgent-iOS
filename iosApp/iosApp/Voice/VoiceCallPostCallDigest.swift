import CoreFoundation
import Foundation
import os
@preconcurrency import Shared

private let voiceDigestLogger = Logger(subsystem: "app.amber.ios", category: "VoiceCallPostCallDigest")

// MARK: - 7. Post-Call Summary, Quick Todos & Long-Term Memory Digest

struct VoiceCallPostCallTodoCandidate: Equatable, Sendable {
    let title: String
    let explicit: Bool
}

struct VoiceCallPostCallMemoryCandidate: Equatable, Sendable {
    let content: String
    let kind: String // "user" | "feedback" | "note"
}

struct VoiceCallPostCallDigestResult: Equatable, Sendable {
    let summaryPoints: [String]
    let todos: [VoiceCallPostCallTodoCandidate]
    let memories: [VoiceCallPostCallMemoryCandidate]

    var isEmpty: Bool {
        summaryPoints.isEmpty && todos.isEmpty && memories.isEmpty
    }
}

struct VoiceCallAuxRecallGap: Equatable, Sendable {
    let question: String
    let answer: String
    let confident: Bool
}

struct VoiceCallAuxDigestResponse: Equatable, Sendable {
    let summaryPoints: [String]
    let todos: [TaskCaptureCandidate]?
    let recallGap: VoiceCallAuxRecallGap?
}

/// Pure extractor producing concise call summary bullets (2–4 for short calls,
/// 4–8 grouped by topic for longer calls), explicit quick todos,
/// and clear long-term preferences/facts from the user's own speech.
enum VoiceCallPostCallExtractor {
    static let shortCallMaxSummaryPoints = 4
    static let maxSummaryPoints = 8
    static let singlePassMaxChars = 12_000
    static let mapChunkTargetChars = 6_000
    static let maxMapChunks = 8
    static let maxTodos = 2
    static let maxAuxTodos = 3
    static let maxMemories = 3

    /// Computes dynamic summary bullet limit scaled by call turns, duration, and transcript length.
    /// Short calls return up to 4 bullets; medium calls up to 6; long calls up to 8.
    static func recommendedSummaryPointLimit(
        entryCount: Int,
        durationSeconds: Int? = nil,
        totalChars: Int = 0
    ) -> Int {
        let duration = max(0, durationSeconds ?? 0)
        if entryCount >= 18 || duration >= 360 || totalChars >= 4_500 {
            return maxSummaryPoints
        }
        if entryCount >= 9 || duration >= 120 || totalChars >= 1_500 {
            return 6
        }
        return shortCallMaxSummaryPoints
    }

    static func formattedTranscriptLines(entries: [VoiceCallTranscriptEntry]) -> [String] {
        entries.compactMap { entry in
            let speaker = entry.isUser ? "用户" : "Amber"
            let clean = sanitizedTranscriptText(entry.text)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return nil }
            let timestamp = (entry.timestampLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if timestamp.isEmpty {
                return "\(speaker)：\(clean)"
            }
            return "[\(timestamp)] \(speaker)：\(clean)"
        }
    }

    static func totalTranscriptChars(entries: [VoiceCallTranscriptEntry]) -> Int {
        formattedTranscriptLines(entries: entries).reduce(0) { $0 + $1.count + 1 }
    }

    private static func sanitizedTranscriptText(_ text: String) -> String {
        let redacted = IOSCredentialRedactor.redactCredentials(text)
        return redacted.replacingOccurrences(
            of: #"(?i)((?:密码|口令|验证码|私钥|密钥|verification code|passcode)(?>(?:\s*(?:是|为|叫|is|[:：=]))?\s*))(?!\[REDACTED\])[^\s，。；、！？,;!?]+"#,
            with: "$1[REDACTED]", options: .regularExpression
        )
    }

    /// Preserves chronological order and splits oversized turns on Character boundaries.
    static func chunkTranscriptEntries(
        _ entries: [VoiceCallTranscriptEntry],
        maxChunkChars: Int = mapChunkTargetChars
    ) -> [[VoiceCallTranscriptEntry]] {
        let budget = max(1_000, maxChunkChars)
        var chunks: [[VoiceCallTranscriptEntry]] = []
        var current: [VoiceCallTranscriptEntry] = []
        var used = 0

        for entry in entries {
            let clean = sanitizedTranscriptText(entry.text).trimmingCharacters(in: .whitespacesAndNewlines)
            let stamp = entry.timestampLabel.map { String($0.prefix(32)) }
            let overhead = (stamp?.count ?? 0) + 10
            var remaining = clean[...]
            var index = 0
            while !remaining.isEmpty {
                let text = remaining.prefix(budget - overhead)
                let length = text.count + overhead
                if !current.isEmpty, used + length > budget {
                    chunks.append(current)
                    current = []
                    used = 0
                }
                current.append(.init(id: "\(entry.id)-\(index)", isUser: entry.isUser,
                                     text: String(text), timestampLabel: stamp))
                used += length
                remaining = remaining.dropFirst(text.count)
                index += 1
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    private static var explicitTodoPrefixes: [String] { TaskCaptureContract.explicitCues }
    private static var implicitTodoPrefixes: [String] { TaskCaptureContract.implicitCues }
    private static var allTodoPrefixes: [String] { explicitTodoPrefixes + implicitTodoPrefixes }

    private static let clauseTerminators: Set<Character> = ["。", "！", "？", "!", "?", ";", "\n", "；"]

    private struct ClauseSegment {
        let text: String
        let terminator: Character?
    }

    private static let memoryPreferenceMarkers: [String] = [
        "我喜欢", "我不喜欢", "我偏好", "我习惯", "我平时", "我以后都", "以后请", "以后不要",
        "记住我", "请记住", "我过敏", "我住在",
        "i prefer", "i like", "i don't like", "remember that", "from now on"
    ]

    /// Builds a full-transcript prompt for an auxiliary model to return structured JSON.
    /// Does not truncate turn count or per-turn character length; callers with extra-long calls
    /// (> `singlePassMaxChars`) should use `summarizeWithAuxModel` for automatic Map-Reduce chunking.
    static func buildAuxPrompt(
        entries: [VoiceCallTranscriptEntry],
        durationSeconds: Int? = nil,
        maxSummaryPoints: Int? = nil
    ) -> String {
        let lines = formattedTranscriptLines(entries: entries)
        let transcript = lines.joined(separator: "\n")
        let pointLimit = max(
            shortCallMaxSummaryPoints,
            min(
                self.maxSummaryPoints,
                maxSummaryPoints ?? recommendedSummaryPointLimit(
                    entryCount: lines.count,
                    durationSeconds: durationSeconds,
                    totalChars: transcript.count
                )
            )
        )
        let summarySpec: String = pointLimit <= shortCallMaxSummaryPoints
            ? "2到\(pointLimit)条精炼通话要点，完整覆盖通话内容，每条不超过36字"
            : "4到\(pointLimit)条按主题归类的精炼通话要点，必须完整覆盖开场、中段与收尾议题，每条不超过42字"

        return """
        请把下面这段完整语音通话记录精炼为严格的 JSON（不要输出 Markdown 代码块或任何多余解释）：
        {
          "summary_points": ["\(summarySpec)"],
          "todos": [{"title": "简洁行动项", "quote": "用户原话片段", "explicit": true, "is_action": true}],
          "recall_gap": {"question": "用户没想起来的具体问题", "answer": "直接给出答案，不超过120字", "confident": true}
        }
        规则：
        - summary_points 需覆盖完整通话，不可遗漏前中后段的关键议题与结论。
        - todos 最多 3 条；没有行动项时返回 []；quote 必须逐字摘自用户原话。
        - recall_gap 只在用户明说没想起来、并且 Amber 在通话中没补上时才填，否则返回 null。

        完整通话记录：
        \(transcript)
        """
    }

    /// Builds a Map-phase prompt for one chronological segment of an extra-long call.
    static func buildMapChunkPrompt(
        entries: [VoiceCallTranscriptEntry],
        chunkIndex: Int,
        totalChunks: Int
    ) -> String {
        let transcript = formattedTranscriptLines(entries: entries).joined(separator: "\n")
        return """
        这是一段超长语音通话的第 \(chunkIndex + 1)/\(totalChunks) 段记录。请提炼本段核心内容并返回严格 JSON（不要输出 Markdown 代码块或任何多余解释）：
        {
          "summary_points": ["2到4条本段核心议题、决定或关键信息，每条不超过42字"],
          "todos": [{"title": "简洁行动项", "quote": "用户原话片段", "explicit": true, "is_action": true}],
          "recall_gap": {"question": "用户没想起来的具体问题", "answer": "直接给出答案，不超过120字", "confident": true}
        }
        规则：
        - todos 最多 3 条；没有行动项时返回 []；quote 必须逐字摘自本段用户原话。
        - recall_gap 只在本段用户明说没想起来且 Amber 未补上时才填，否则返回 null。

        第 \(chunkIndex + 1)/\(totalChunks) 段通话记录：
        \(transcript)
        """
    }

    /// Builds a Reduce-phase prompt merging chronological chunk summaries into final topic-grouped bullets.
    static func buildReducePrompt(
        chunkSummaries: [[String]],
        targetSummaryPoints: Int
    ) -> String {
        let limit = max(shortCallMaxSummaryPoints, min(maxSummaryPoints, targetSummaryPoints))
        let sections = chunkSummaries.enumerated().map { index, points in
            let body = points.map { "- \($0)" }.joined(separator: "\n")
            return "【第 \(index + 1)/\(chunkSummaries.count) 段】\n\(body)"
        }.joined(separator: "\n\n")

        return """
        下面是一场长语音通话按时间顺序拆分的各段纪要，请合并去重、按主题归类为最终通话纪要，返回严格 JSON（不要输出 Markdown 代码块或任何多余解释）：
        {
          "summary_points": ["4到\(limit)条按主题归类的最终通话要点，完整保留开场、中段与收尾的重要内容，每条不超过42字"]
        }
        规则：
        - 必须兼顾通话开头、中段和结尾的关键议题，不要只保留结尾。
        - 合并重复表达，按主题清晰归纳，总数控制在 4 到 \(limit) 条。

        分段纪要：
        \(sections)
        """
    }

    /// Runs single-pass auxiliary summarization for normal calls (<= `singlePassMaxChars`),
    /// or automatic Map-Reduce chunked summarization for extra-long calls.
    @MainActor
    static func summarizeWithAuxModel(
        entries: [VoiceCallTranscriptEntry],
        durationSeconds: Int? = nil,
        singlePassMaxChars: Int = VoiceCallPostCallExtractor.singlePassMaxChars,
        mapChunkTargetChars: Int = VoiceCallPostCallExtractor.mapChunkTargetChars,
        auxSummarizer: @escaping @MainActor (String) async -> String?
    ) async -> VoiceCallAuxDigestResponse? {
        let totalChars = totalTranscriptChars(entries: entries)
        let targetLimit = recommendedSummaryPointLimit(
            entryCount: entries.count,
            durationSeconds: durationSeconds,
            totalChars: totalChars
        )

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(30)
        func request(_ prompt: String) async -> String? {
            let budget = min(.seconds(10), clock.now.duration(to: deadline))
            guard budget > .zero, !Task.isCancelled else { return nil }
            let (results, continuation) = AsyncStream<String?>.makeStream(bufferingPolicy: .bufferingOldest(1))
            let generation = Task { @MainActor in
                continuation.yield(await auxSummarizer(prompt))
                continuation.finish()
            }
            let timeout = Task {
                try? await Task.sleep(for: budget)
                continuation.finish()
            }
            defer {
                generation.cancel()
                timeout.cancel()
            }
            for await result in results { return result }
            return nil
        }

        if totalChars <= singlePassMaxChars {
            let prompt = buildAuxPrompt(entries: entries, durationSeconds: durationSeconds, maxSummaryPoints: targetLimit)
            guard let raw = await request(prompt) else { return nil }
            return parseAuxResponse(raw, maxSummaryPoints: targetLimit)
        }

        let chunks = chunkTranscriptEntries(entries, maxChunkChars: mapChunkTargetChars)
        // Beyond the remote request budget, the local extractor still sees the entire call.
        guard !chunks.isEmpty, chunks.count <= maxMapChunks else { return nil }
        var chunkSummaries: [[String]] = []
        var aggregatedTodos: [TaskCaptureCandidate] = []
        var sawValidTodosArray = false
        var firstConfidentRecallGap: VoiceCallAuxRecallGap?

        for (index, chunk) in chunks.enumerated() {
            let prompt = buildMapChunkPrompt(entries: chunk, chunkIndex: index, totalChunks: chunks.count)
            guard let raw = await request(prompt),
                  let parsed = parseAuxResponse(raw, maxSummaryPoints: 4),
                  !parsed.summaryPoints.isEmpty else { return nil }
            chunkSummaries.append(parsed.summaryPoints)
            if let todos = parsed.todos {
                sawValidTodosArray = true
                aggregatedTodos.append(contentsOf: todos)
            }
            if firstConfidentRecallGap == nil, let gap = parsed.recallGap, gap.confident {
                firstConfidentRecallGap = gap
            }
        }

        let prompt = buildReducePrompt(chunkSummaries: chunkSummaries, targetSummaryPoints: targetLimit)
        guard let raw = await request(prompt),
              let reduced = parseAuxResponse(raw, maxSummaryPoints: targetLimit),
              reduced.summaryPoints.count >= 2 else { return nil }
        return VoiceCallAuxDigestResponse(
            summaryPoints: reduced.summaryPoints,
            todos: sawValidTodosArray ? aggregatedTodos : nil,
            recallGap: firstConfidentRecallGap
        )
    }

    /// Parses structured JSON returned by an auxiliary model.
    static func parseAuxResponse(
        _ raw: String,
        maxSummaryPoints: Int = VoiceCallPostCallExtractor.maxSummaryPoints
    ) -> VoiceCallAuxDigestResponse? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}"), start < end,
              let data = String(trimmed[start...end]).data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let cappedLimit = max(1, min(self.maxSummaryPoints, maxSummaryPoints))
        let points = (obj["summary_points"] as? [String]).map {
            deduplicateStrings($0.map { sanitizeBullet($0, maxLength: 56) }, limit: cappedLimit)
        } ?? []

        let parsedTodos: [TaskCaptureCandidate]? = {
            guard let items = obj["todos"] as? [[String: Any]] else { return nil }
            var todos: [TaskCaptureCandidate] = []
            for item in items.prefix(maxAuxTodos) {
                guard let title = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !title.isEmpty,
                      let quote = (item["quote"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !quote.isEmpty,
                      let explicit = item["explicit"] as? NSNumber, CFGetTypeID(explicit) == CFBooleanGetTypeID(),
                      let isAction = item["is_action"] as? NSNumber, CFGetTypeID(isAction) == CFBooleanGetTypeID() else {
                    return nil
                }
                todos.append(TaskCaptureCandidate(title: title, quote: quote,
                                                  explicit: explicit.boolValue, isAction: isAction.boolValue))
            }
            return todos
        }()

        let parsedRecallGap: VoiceCallAuxRecallGap? = {
            guard let dict = obj["recall_gap"] as? [String: Any],
                  let rawQuestion = dict["question"] as? String, let rawAnswer = dict["answer"] as? String,
                  let question = sanitizedTranscriptText(rawQuestion).nilIfBlank,
                  let answer = sanitizedTranscriptText(rawAnswer).nilIfBlank,
                  !question.contains(IOSCredentialRedactor.redactionMask),
                  !answer.contains(IOSCredentialRedactor.redactionMask) else {
                return nil
            }
            let confident = dict["confident"] as? Bool ?? false
            return VoiceCallAuxRecallGap(question: question, answer: answer, confident: confident)
        }()

        return VoiceCallAuxDigestResponse(
            summaryPoints: points,
            todos: parsedTodos,
            recallGap: parsedRecallGap
        )
    }

    /// Parses optional JSON returned by an auxiliary model. Returns `[]` on invalid JSON.
    static func parseAuxSummary(_ raw: String) -> [String] {
        parseAuxResponse(raw)?.summaryPoints ?? []
    }

    /// Validates auxiliary model todo candidates against user transcript and applies `TaskCaptureContract`.
    static func resolveAuxTodoCandidates(
        _ candidates: [TaskCaptureCandidate],
        entries: [VoiceCallTranscriptEntry]
    ) -> [VoiceCallPostCallTodoCandidate] {
        guard !candidates.isEmpty else { return [] }
        let userClauses = entries.filter(\.isUser).flatMap { entry in
            splitClauses(sanitizedTranscriptText(entry.text))
        }.flatMap { clause in
            // A comma can precede a separate question in the same transcript line.
            guard isInterrogativeClause(clause) else { return [clause] }
            let punctuation = clause.terminator.map(String.init) ?? ""
            return splitClauses(clause.text + punctuation, splitAtCommas: true)
        }
        let groundedFingerprints = userClauses.compactMap { clause -> String? in
            // The model may clip a question mark or a negation out of its quote.
            guard !isInterrogativeClause(clause), !clause.text.contains(IOSCredentialRedactor.redactionMask) else { return nil }
            if TaskCaptureContract.explicitCues.contains(where: { clause.text.localizedCaseInsensitiveContains($0) }),
               !TaskCaptureContract.containsExplicitCue(clause.text) { return nil }
            return AmberIntentInboxStore.deduplicationFingerprint(clause.text).nilIfBlank
        }

        var resolved: [VoiceCallPostCallTodoCandidate] = []
        for candidate in candidates.prefix(maxAuxTodos) {
            let quoteFp = AmberIntentInboxStore.deduplicationFingerprint(candidate.quote)
            guard !quoteFp.isEmpty, groundedFingerprints.contains(where: { $0.contains(quoteFp) }) else {
                continue
            }
            let bucket = TaskCaptureContract.classify(candidate)
            guard bucket != .drop else { continue }
            let cleanTitle = sanitizeBullet(candidate.title, maxLength: 60)
            guard !cleanTitle.isEmpty, !cleanTitle.contains(IOSCredentialRedactor.redactionMask) else { continue }
            resolved.append(VoiceCallPostCallTodoCandidate(
                title: cleanTitle,
                explicit: bucket == .todo
            ))
        }
        return deduplicateTodoCandidates(resolved, limit: maxTodos)
    }

    /// Deterministic zero-network local extraction used directly or as graceful fallback.
    /// Evenly samples opening, middle, and closing turns across the entire call instead of taking only the first few turns.
    static func extractLocally(
        from entries: [VoiceCallTranscriptEntry],
        durationSeconds: Int? = nil
    ) -> VoiceCallPostCallDigestResult {
        let cleanEntries = entries.compactMap { entry -> (isUser: Bool, text: String)? in
            let cleaned = sanitizedTranscriptText(entry.text)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return nil }
            return (entry.isUser, cleaned)
        }
        guard !cleanEntries.isEmpty else {
            return VoiceCallPostCallDigestResult(summaryPoints: [], todos: [], memories: [])
        }

        let totalChars = cleanEntries.reduce(0) { $0 + $1.text.count }
        let summaryLimit = recommendedSummaryPointLimit(
            entryCount: cleanEntries.count,
            durationSeconds: durationSeconds,
            totalChars: totalChars
        )

        // 1. Summary points scaled by call length, evenly sampled across start/middle/end segments.
        let meaningful = cleanEntries.filter { entry in
            entry.text.count >= 4 && !VoiceBargeInPolicy.isLightweightBackchannel(entry.text)
        }
        let candidates = meaningful.isEmpty ? cleanEntries : meaningful

        let formattedCandidates = candidates.flatMap { item -> [String] in
            let prefix = item.isUser ? "聊到：" : "结论："
            // Long single turns must contribute evidence beyond their first excerpt.
            let isLong = item.text.count > 240
            var remaining = item.text[...]
            var points: [String] = []
            repeat {
                let snippet = sanitizeBullet(String(remaining.prefix(44)), maxLength: 44)
                if snippet.count >= 4 { points.append(prefix + snippet) }
                if !isLong { break }
                remaining = remaining.dropFirst(44)
            } while !remaining.isEmpty
            return points
        }
        let summaryPoints = sampleSummaryPointsEvenly(formattedCandidates, limit: summaryLimit)

        // 2. Casual todos from user turns (split into explicit directives vs implicit mentions).
        var rawTodos: [VoiceCallPostCallTodoCandidate] = []
        for item in cleanEntries where item.isUser {
            for clause in splitClauses(item.text) {
                if let todo = extractTodoClause(clause) {
                    rawTodos.append(todo)
                }
            }
        }
        let todos = deduplicateTodoCandidates(rawTodos, limit: maxTodos)

        // 3. Clear long-term preferences / facts from user turns.
        var rawMemories: [String] = []
        for item in cleanEntries where item.isUser {
            for clause in splitClauses(item.text) {
                if let memory = extractMemoryClause(clause) {
                    rawMemories.append(memory)
                }
            }
        }
        let memories = deduplicateStrings(rawMemories, limit: maxMemories)
            .map { VoiceCallPostCallMemoryCandidate(content: $0, kind: classifyMemoryKind($0)) }

        return VoiceCallPostCallDigestResult(
            summaryPoints: summaryPoints,
            todos: todos,
            memories: memories
        )
    }

    static func normalizedDeduplicationKey(_ text: String) -> String {
        let stripped = text
            .replacingOccurrences(of: #"[，。！？、；：""''（）\(\)\[\]【】,\.!?;:\s]"#, with: "", options: .regularExpression)
            .lowercased()
        return stripped
    }

    static func isDuplicateText(_ candidate: String, against existingTexts: [String]) -> Bool {
        let key = normalizedDeduplicationKey(candidate)
        guard key.count >= 3 else { return true }
        for existing in existingTexts {
            let existingKey = normalizedDeduplicationKey(existing)
            guard existingKey.count >= 3 else { continue }
            if key == existingKey { return true }
            if key.count >= 6 && existingKey.count >= 6 && (existingKey.contains(key) || key.contains(existingKey)) {
                return true
            }
        }
        return false
    }

    private static func isInterrogativeClause(_ clause: ClauseSegment) -> Bool {
        if clause.terminator == "?" || clause.terminator == "？" {
            return true
        }
        return TaskCaptureContract.isQuestion(clause.text)
    }

    private static func extractTodoClause(_ clause: ClauseSegment) -> VoiceCallPostCallTodoCandidate? {
        guard !isInterrogativeClause(clause), !clause.text.contains(IOSCredentialRedactor.redactionMask) else { return nil }
        let trimmed = clause.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 5 else { return nil }
        let taggedPrefixes: [(String, Bool)] = explicitTodoPrefixes.map { ($0, true) }
            + implicitTodoPrefixes.map { ($0, false) }
        let match = taggedPrefixes.compactMap { entry -> (prefix: String, explicit: Bool, range: Range<String.Index>)? in
            trimmed.range(of: entry.0, options: .caseInsensitive).map { (entry.0, entry.1, $0) }
        }.min { lhs, rhs in
            if lhs.range.lowerBound != rhs.range.lowerBound {
                return lhs.range.lowerBound < rhs.range.lowerBound
            }
            return lhs.prefix.count > rhs.prefix.count
        }
        guard let (prefix, explicit, range) = match else { return nil }
        let lead = trimmed[..<range.lowerBound].trimmingCharacters(in: .whitespaces).lowercased()
        let negations = ["不", "没", "不用", "不要", "不必", "无需", "不需要", "不用再", "不要再", "不再", "别", "别再",
                         "取消", "停止", "don't", "don’t", "do not", "never", "no need to"]
        guard !negations.contains(where: { lead.hasSuffix($0) }) else { return nil }
        let keepsTime = prefix.hasPrefix("明天") || prefix.hasPrefix("后天") || prefix.hasPrefix("下周")
        let tail = trimmed[(keepsTime ? range.lowerBound : range.upperBound)...]
            .trimmingCharacters(in: CharacterSet(charactersIn: "：:，,。！!？? "))
        guard tail.count >= 3 else { return nil }
        let cleanTitle = sanitizeBullet(tail, maxLength: 60)
        guard !cleanTitle.isEmpty else { return nil }
        return VoiceCallPostCallTodoCandidate(title: cleanTitle, explicit: explicit)
    }

    private static func extractMemoryClause(_ clause: ClauseSegment) -> String? {
        guard !clause.text.contains(IOSCredentialRedactor.redactionMask) else { return nil }
        let trimmed = clause.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 6,
              clause.terminator != "?",
              clause.terminator != "？",
              !trimmed.hasSuffix("?"),
              !trimmed.hasSuffix("？") else { return nil }
        let lowered = trimmed.lowercased()
        // Exclude transient todo statements so reminders don't pollute long-term memory.
        if allTodoPrefixes.contains(where: { lowered.contains($0) })
            || ["不要记住", "不用记住", "别记住", "忘掉刚才", "don't remember", "do not remember"].contains(where: lowered.contains) {
            return nil
        }
        if IOSExplicitMemoryIntentDetector.containsExplicitDirective(trimmed) {
            let cleaned = trimmed
                .replacingOccurrences(of: #"^(请)?(帮我)?(记住|记下来)[，,：:\s]*"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.count >= 4 ? sanitizeBullet(cleaned, maxLength: 90) : nil
        }
        if memoryPreferenceMarkers.contains(where: { lowered.contains($0) }) {
            return sanitizeBullet(trimmed, maxLength: 90)
        }
        return nil
    }

    private static func classifyMemoryKind(_ text: String) -> String {
        let lowered = text.lowercased()
        if lowered.contains("以后不要") || lowered.contains("以后请") || lowered.contains("不要再") || lowered.contains("更正") {
            return "feedback"
        }
        return "user"
    }

    private static func splitClauses(_ text: String, splitAtCommas: Bool = false) -> [ClauseSegment] {
        var segments: [ClauseSegment] = []
        var buffer = ""
        for char in text {
            if clauseTerminators.contains(char) || (splitAtCommas && (char == "," || char == "，")) {
                let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    segments.append(ClauseSegment(text: trimmed, terminator: char))
                }
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer.append(char)
            }
        }
        let remainder = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remainder.isEmpty {
            segments.append(ClauseSegment(text: remainder, terminator: nil))
        }
        return segments
    }

    private static func sanitizeBullet(_ text: String, maxLength: Int) -> String {
        let singleLine = VoiceDualTrackFormatter.stripFormatting(sanitizedTranscriptText(text))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-*•· 　"))
        guard !singleLine.isEmpty else { return "" }
        guard singleLine.count > maxLength else { return singleLine }
        return String(singleLine.prefix(max(8, maxLength - 1))) + "…"
    }

    private static func deduplicateStrings(_ items: [String], limit: Int) -> [String] {
        var result: [String] = []
        for item in items {
            guard !item.isEmpty, result.count < limit else { continue }
            if !isDuplicateText(item, against: result) {
                result.append(item)
            }
        }
        return result
    }

    private static func sampleSummaryPointsEvenly(_ items: [String], limit: Int) -> [String] {
        guard items.count > limit, limit > 1 else { return deduplicateStrings(items, limit: limit) }
        var sampled: [String] = []
        for bucket in 0..<limit {
            let start = bucket * items.count / limit
            let end = (bucket + 1) * items.count / limit
            let center = bucket == 0 ? start : bucket == limit - 1 ? end - 1 : (start + end) / 2
            let best = items[center]
            if !isDuplicateText(best, against: sampled) {
                sampled.append(best)
            } else if let alternate = items[start..<end].first(where: { !isDuplicateText($0, against: sampled) }) {
                sampled.append(alternate)
            }
        }
        return sampled
    }

    private static func deduplicateTodoCandidates(
        _ items: [VoiceCallPostCallTodoCandidate],
        limit: Int
    ) -> [VoiceCallPostCallTodoCandidate] {
        var result: [VoiceCallPostCallTodoCandidate] = []
        for item in items {
            guard !item.title.isEmpty else { continue }
            if let index = result.firstIndex(where: { isDuplicateText(item.title, against: [$0.title]) }) {
                if item.explicit && !result[index].explicit {
                    result[index] = item
                }
            } else if result.count < limit {
                result.append(item)
            }
        }
        return result
    }
}

/// Runs best-effort asynchronous post-call digestion after hang-up:
/// 1. Generates 2–4 concise call summary bullets and updates the timeline summary card.
/// 2. Persists explicit quick todos into `PersonalTodoStore` with deduplication.
/// 3. Persists clear long-term facts/preferences into local memory store (respecting hub isolation & settings).
@MainActor
enum VoiceCallPostCallDigestCoordinator {
    struct PersistOutcome: Equatable, Sendable {
        let summaryPoints: [String]
        let savedTodos: [String]
        let savedMemories: [String]
    }

    /// Merges full persisted conversation messages with in-memory live messages so paginated/trimmed
    /// in-memory windows never drop earlier turns of the same voice call.
    static func mergeTranscriptMessages(
        persisted: [UIMessage]?,
        live: [UIMessage]
    ) -> [UIMessage] {
        guard let persisted, !persisted.isEmpty else { return live }
        guard !live.isEmpty else { return persisted }

        var indexById: [String: Int] = [:]
        var merged: [UIMessage] = []
        merged.reserveCapacity(persisted.count + live.count)

        for message in persisted {
            let id = ChatMessageProjector.messageId(for: message)
            if let existingIndex = indexById[id] {
                merged[existingIndex] = message
            } else {
                indexById[id] = merged.count
                merged.append(message)
            }
        }
        for message in live {
            let id = ChatMessageProjector.messageId(for: message)
            if let existingIndex = indexById[id] {
                merged[existingIndex] = message
            } else {
                indexById[id] = merged.count
                merged.append(message)
            }
        }
        return merged
    }

    static func runPostCallDigest(
        callId: String,
        summaryMessageId: String,
        entries: [VoiceCallTranscriptEntry],
        durationSeconds: Int? = nil,
        conversationId: String?,
        conversation: ChatConversationRunState,
        viewModel: ChatViewModel,
        sharedSettings: IOSSharedSettingsStore,
        todoStore: PersonalTodoStore = .shared,
        notesStore: AgentNotesStore = .shared,
        allowsGlobalMemory: Bool? = nil,
        nowMs: Int64? = nil,
        auxSummarizer: (@MainActor (String) async -> String?)? = nil
    ) async -> PersistOutcome {
        guard !entries.isEmpty else {
            return PersistOutcome(summaryPoints: [], savedTodos: [], savedMemories: [])
        }

        let localDigest = VoiceCallPostCallExtractor.extractLocally(
            from: entries,
            durationSeconds: durationSeconds
        )
        var summaryPoints = localDigest.summaryPoints
        var todoCandidates = localDigest.todos
        var auxRecallGap: VoiceCallAuxRecallGap? = nil

        if let auxSummarizer,
           let parsed = await VoiceCallPostCallExtractor.summarizeWithAuxModel(
               entries: entries,
               durationSeconds: durationSeconds,
               auxSummarizer: auxSummarizer
           ) {
            if !parsed.summaryPoints.isEmpty { summaryPoints = parsed.summaryPoints }
            if let auxTodos = parsed.todos {
                todoCandidates = VoiceCallPostCallExtractor.resolveAuxTodoCandidates(auxTodos, entries: entries)
            }
            auxRecallGap = parsed.recallGap
        }
        guard conversation.messages.contains(where: { ChatMessageProjector.messageId(for: $0) == summaryMessageId }),
              viewModel.conversationStore?.isImportingConversationDocuments != true,
              conversation.conversationId.map({ viewModel.conversationStore?.isDeletedConversation($0) != true }) != false else {
            return PersistOutcome(summaryPoints: [], savedTodos: [], savedMemories: [])
        }

        let resolvedNowMs = nowMs ?? Int64((Date().timeIntervalSince1970 * 1_000).rounded())

        // Only candidates evidenced by the user's transcript can write to the stores.
        let savedTodos = persistTodos(
            todoCandidates,
            conversationId: conversationId,
            todoStore: todoStore,
            nowMs: resolvedNowMs
        )

        if let auxRecallGap {
            _ = persistVoiceRecallGapIfEligible(
                auxRecallGap,
                callId: callId,
                entries: entries,
                conversationId: conversationId,
                notesStore: notesStore,
                nowMs: resolvedNowMs
            )
        }

        // 2. Save deduplicated long-term memories (respecting hub isolation & runtime switch).
        let memoryAllowed = allowsGlobalMemory ?? AmberHubStore.shared.allowsGlobalMemory(conversationId: conversationId)
        let savedMemories = persistMemories(
            localDigest.memories,
            conversationId: conversationId,
            runtime: sharedSettings.agentRuntime,
            allowsGlobalMemory: memoryAllowed
        )

        // 3. Update the summary card in place with summary bullets and saved counts/labels.
        await viewModel.updateVoiceCallSummaryMarker(
            messageId: summaryMessageId,
            callId: callId,
            summaryPoints: summaryPoints,
            extractedTodos: savedTodos,
            extractedMemories: savedMemories,
            in: conversation
        )

        return PersistOutcome(
            summaryPoints: summaryPoints,
            savedTodos: savedTodos,
            savedMemories: savedMemories
        )
    }

    @discardableResult
    static func persistVoiceRecallGapIfEligible(
        _ recallGap: VoiceCallAuxRecallGap,
        callId: String,
        entries: [VoiceCallTranscriptEntry],
        conversationId: String?,
        notesStore: AgentNotesStore = .shared,
        nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1_000).rounded()),
        calendar: Calendar = .current
    ) -> AgentNoteItem? {
        guard recallGap.confident else { return nil }
        let cleanQuestion = recallGap.question.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAnswer = recallGap.answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuestion.isEmpty, !cleanAnswer.isEmpty else { return nil }

        let userHasRecallGapCue = entries.contains { entry in
            entry.isUser && TaskCaptureContract.containsRecallGapCue(VoiceDualTrackFormatter.stripFormatting(entry.text))
        }
        guard userHasRecallGapCue else { return nil }

        let nowDate = Date(timeIntervalSince1970: Double(nowMs) / 1_000)
        let alreadyHasTodayRecallNote = notesStore.state.notes.contains { note in
            guard note.id.hasPrefix("voice-recall:"), note.createdAtMs > 0 else { return false }
            let noteDate = Date(timeIntervalSince1970: Double(note.createdAtMs) / 1_000)
            return calendar.isDate(noteDate, inSameDayAs: nowDate)
        }
        guard !alreadyHasTodayRecallNote else { return nil }

        let title = "通话里没接上的：\(String(cleanQuestion.prefix(14)))"
        let trimmedAnswer = String(cleanAnswer.prefix(120))
        let suffix = ProactiveP1Policy.voiceRecallGapMarkUnverified
            ? "（通话后整理，未联网核对）"
            : "（通话后整理）"
        let body = trimmedAnswer.hasSuffix(suffix) ? trimmedAnswer : "\(trimmedAnswer)\(suffix)"
        do {
            return try notesStore.add(
                title: title,
                body: body,
                authorName: AgentSoulStore.shared.displayName,
                isMainPersona: true,
                conversationId: conversationId,
                sourceKind: .botNote,
                id: "voice-recall:\(callId)"
            )
        } catch {
            voiceDigestLogger.warning("Failed to save voice recall gap note: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    @discardableResult
    static func persistTodos(
        _ candidates: [VoiceCallPostCallTodoCandidate],
        conversationId: String?,
        todoStore: PersonalTodoStore,
        nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
    ) -> [String] {
        guard !candidates.isEmpty else { return [] }
        var saved: [String] = []
        for candidate in candidates {
            let bucket: TaskCaptureBucket = candidate.explicit ? .todo : .suggested
            if let item = todoStore.capture(
                candidate.title,
                bucket: bucket,
                conversationId: conversationId,
                sourceLabel: "语音通话",
                note: candidate.explicit ? "来自语音通话自动沉淀" : "来自语音通话，待你确认",
                nowMs: nowMs
            ) {
                saved.append(item.title)
            }
        }
        return saved
    }

    @discardableResult
    static func persistMemories(
        _ candidates: [VoiceCallPostCallMemoryCandidate],
        conversationId: String?,
        runtime: AgentRuntimeSetting,
        allowsGlobalMemory: Bool,
        persistence: IOSMemoryPersistence = .shared
    ) -> [String] {
        guard !candidates.isEmpty, allowsGlobalMemory, runtime.enableLongTermMemory else {
            return []
        }
        if persistence.loadState == .notLoaded {
            persistence.load()
        }
        let existingActive = IosMemoryFactory.shared.getAllRecords()
            .filter { !$0.archived }
            .map(\.content)

        var existingPool = existingActive
        var toPersist: [VoiceCallPostCallMemoryCandidate] = []
        for candidate in candidates {
            guard !VoiceCallPostCallExtractor.isDuplicateText(candidate.content, against: existingPool) else { continue }
            toPersist.append(candidate)
            existingPool.append(candidate.content)
        }
        guard !toPersist.isEmpty else { return [] }

        let previousRecords = IosMemoryFactory.shared.snapshotRecords()
        var addedContents: [String] = []
        for candidate in toPersist {
            let kind: MemoryKind = candidate.kind == "feedback" ? .feedback : .user
            let record = IosMemoryFactory.shared.addDetailedMemory(
                scope: .longTerm,
                kind: kind,
                content: candidate.content,
                assistantId: IosMemoryFactory.shared.LONG_TERM_MEMORY_ID,
                sourceConversationId: conversationId,
                sourceMessageIds: [],
                supersedesIds: [],
                expiresAt: nil,
                confidence: 0.85,
                pinned: false,
                archived: false
            )
            addedContents.append(record.content)
        }

        guard persistence.persist(previousRecords: previousRecords) else {
            voiceDigestLogger.warning("Failed to persist post-call memories; degraded silently.")
            return []
        }
        return addedContents
    }
}

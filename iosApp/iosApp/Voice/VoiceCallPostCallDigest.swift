import Foundation
import os
@preconcurrency import Shared

private let voiceDigestLogger = Logger(subsystem: "app.amber.ios", category: "VoiceCallPostCallDigest")

// MARK: - 7. Post-Call Summary, Quick Todos & Long-Term Memory Digest

struct VoiceCallPostCallMemoryCandidate: Equatable, Sendable {
    let content: String
    let kind: String // "user" | "feedback" | "note"
}

struct VoiceCallPostCallDigestResult: Equatable, Sendable {
    let summaryPoints: [String]
    let todos: [String]
    let memories: [VoiceCallPostCallMemoryCandidate]

    var isEmpty: Bool {
        summaryPoints.isEmpty && todos.isEmpty && memories.isEmpty
    }
}

/// Pure extractor producing 2–4 concise call summary bullets, explicit quick todos,
/// and clear long-term preferences/facts from the user's own speech.
enum VoiceCallPostCallExtractor {
    static let maxSummaryPoints = 4
    static let maxTodos = 3
    static let maxMemories = 3

    private static let todoPrefixes: [String] = [
        "提醒我", "待会儿提醒我", "一会儿提醒我", "待会提醒我", "回头提醒我",
        "记得", "别忘了", "帮我记个待办", "记个待办", "加个待办", "记一下待办",
        "明天要", "明天记得", "后天要", "下周要", "回头要", "一会儿要", "待会儿要",
        "remind me to", "todo:", "add a todo"
    ]

    private static let memoryPreferenceMarkers: [String] = [
        "我喜欢", "我不喜欢", "我偏好", "我习惯", "我平时", "我以后都", "以后请", "以后不要",
        "记住我", "请记住", "我过敏", "我住在",
        "i prefer", "i like", "i don't like", "remember that", "from now on"
    ]

    /// Builds a compact prompt for an auxiliary model to return structured JSON.
    static func buildAuxPrompt(entries: [VoiceCallTranscriptEntry]) -> String {
        let transcript = entries.suffix(24).map { entry in
            let speaker = entry.isUser ? "用户" : "Amber"
            let clean = VoiceDualTrackFormatter.stripFormatting(entry.text)
            return "\(speaker)：\(String(clean.prefix(240)))"
        }.joined(separator: "\n")

        return """
        请把下面这段语音通话记录精炼为严格的 JSON（不要输出 Markdown 代码块或任何多余解释）：
        {
          "summary_points": ["2到4条精炼通话要点，每条不超过32字"]
        }

        通话记录：
        \(transcript)
        """
    }

    /// Parses optional JSON returned by an auxiliary model. Returns `nil` on invalid JSON.
    static func parseAuxSummary(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}"), start < end,
              let data = String(trimmed[start...end]).data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let points = obj["summary_points"] as? [String] else { return [] }
        return deduplicateStrings(points.map { sanitizeBullet($0, maxLength: 56) }, limit: maxSummaryPoints)
    }

    /// Deterministic zero-network local extraction used directly or as graceful fallback.
    static func extractLocally(from entries: [VoiceCallTranscriptEntry]) -> VoiceCallPostCallDigestResult {
        let cleanEntries = entries.compactMap { entry -> (isUser: Bool, text: String)? in
            let cleaned = VoiceDualTrackFormatter.stripFormatting(entry.text)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return nil }
            return (entry.isUser, cleaned)
        }
        guard !cleanEntries.isEmpty else {
            return VoiceCallPostCallDigestResult(summaryPoints: [], todos: [], memories: [])
        }

        // 1. Summary points (2–4 concise bullets from meaningful turns).
        var rawPoints: [String] = []
        let meaningful = cleanEntries.filter { entry in
            entry.text.count >= 4 && !VoiceBargeInPolicy.isLightweightBackchannel(entry.text)
        }
        let candidates = meaningful.isEmpty ? cleanEntries : meaningful

        // Pair user requests and assistant conclusions concisely.
        for item in candidates {
            let prefix = item.isUser ? "聊到：" : "结论："
            let snippet = sanitizeBullet(item.text, maxLength: 44)
            guard snippet.count >= 4 else { continue }
            rawPoints.append("\(prefix)\(snippet)")
        }
        let summaryPoints = deduplicateStrings(rawPoints, limit: maxSummaryPoints)

        // 2. Explicit casual todos from user turns.
        var rawTodos: [String] = []
        for item in cleanEntries where item.isUser {
            for clause in splitClauses(item.text) {
                if let todo = extractTodoClause(clause) {
                    rawTodos.append(todo)
                }
            }
        }
        let todos = deduplicateStrings(rawTodos, limit: maxTodos)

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

    private static func extractTodoClause(_ clause: String) -> String? {
        let trimmed = clause.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 5 else { return nil }
        let match = todoPrefixes.compactMap { prefix -> (String, Range<String.Index>)? in
            trimmed.range(of: prefix, options: .caseInsensitive).map { (prefix, $0) }
        }.min { $0.1.lowerBound < $1.1.lowerBound }
        guard let (prefix, range) = match else { return nil }
        let lead = trimmed[..<range.lowerBound].trimmingCharacters(in: .whitespaces).lowercased()
        let negations = ["不", "没", "不用", "不要", "不必", "无需", "不需要", "不用再", "不要再", "不再", "别", "别再",
                         "取消", "停止", "don't", "don’t", "do not", "never", "no need to"]
        guard !negations.contains(where: { lead.hasSuffix($0) }) else { return nil }
        let keepsTime = prefix.hasPrefix("明天") || prefix.hasPrefix("后天") || prefix.hasPrefix("下周")
        let tail = trimmed[(keepsTime ? range.lowerBound : range.upperBound)...]
            .trimmingCharacters(in: CharacterSet(charactersIn: "：:，,。！!？? "))
        return tail.count >= 3 ? sanitizeBullet(tail, maxLength: 60) : nil
    }

    private static func extractMemoryClause(_ clause: String) -> String? {
        let trimmed = clause.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 6, !trimmed.hasSuffix("?"), !trimmed.hasSuffix("？") else { return nil }
        let lowered = trimmed.lowercased()
        // Exclude transient todo statements so reminders don't pollute long-term memory.
        if todoPrefixes.contains(where: { lowered.contains($0) })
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

    private static func splitClauses(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: "。！？!?;\n；"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func sanitizeBullet(_ text: String, maxLength: Int) -> String {
        let singleLine = text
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

    static func runPostCallDigest(
        callId: String,
        summaryMessageId: String,
        entries: [VoiceCallTranscriptEntry],
        conversationId: String?,
        conversation: ChatConversationRunState,
        viewModel: ChatViewModel,
        sharedSettings: IOSSharedSettingsStore,
        todoStore: PersonalTodoStore = .shared,
        allowsGlobalMemory: Bool? = nil,
        auxSummarizer: (@MainActor (String) async -> String?)? = nil
    ) async -> PersistOutcome {
        guard !entries.isEmpty else {
            return PersistOutcome(summaryPoints: [], savedTodos: [], savedMemories: [])
        }

        let localDigest = VoiceCallPostCallExtractor.extractLocally(from: entries)
        var summaryPoints = localDigest.summaryPoints
        if let auxSummarizer, let raw = await auxSummarizer(VoiceCallPostCallExtractor.buildAuxPrompt(entries: entries)) {
            let parsed = VoiceCallPostCallExtractor.parseAuxSummary(raw)
            if !parsed.isEmpty { summaryPoints = parsed }
        }
        guard conversation.messages.contains(where: { ChatMessageProjector.messageId(for: $0) == summaryMessageId }),
              viewModel.conversationStore?.isImportingConversationDocuments != true,
              conversation.conversationId.map({ viewModel.conversationStore?.isDeletedConversation($0) != true }) != false else {
            return PersistOutcome(summaryPoints: [], savedTodos: [], savedMemories: [])
        }

        // Only candidates evidenced by the user's transcript can write to the stores.
        let savedTodos = persistTodos(
            localDigest.todos,
            conversationId: conversationId,
            todoStore: todoStore
        )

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
    static func persistTodos(
        _ titles: [String],
        conversationId: String?,
        todoStore: PersonalTodoStore
    ) -> [String] {
        guard !titles.isEmpty else { return [] }
        var existingTitles = todoStore.list()
            .filter { !$0.isDoneBucket }
            .map(\.title)
        var saved: [String] = []
        for title in titles {
            guard !VoiceCallPostCallExtractor.isDuplicateText(title, against: existingTitles) else { continue }
            do {
                let item = try todoStore.add(
                    title: title,
                    note: "来自语音通话自动沉淀",
                    kind: .todo,
                    conversationId: conversationId,
                    sourceLabel: "语音通话"
                )
                saved.append(item.title)
                existingTitles.append(item.title)
            } catch {
                voiceDigestLogger.warning("Failed to save post-call todo: \(error.localizedDescription, privacy: .public)")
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

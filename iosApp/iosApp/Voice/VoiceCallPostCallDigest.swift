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

extension VoiceCallPostCallExtractor {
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

    /// Only grounded local tasks and memories may be persisted.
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
            summaryPoints: [],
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
        manual: Bool = false,
        auxSummarizer: (@MainActor (String) async -> String?)? = nil
    ) async -> PersistOutcome {
        var minutes = VoiceCallMinutes.initial(entries, available: auxSummarizer != nil)
        if manual { minutes.digestStatus = .generating }

        let localDigest = VoiceCallPostCallExtractor.extractLocally(
            from: entries,
            durationSeconds: durationSeconds
        )
        var todoCandidates = localDigest.todos
        var auxRecallGap: VoiceCallAuxRecallGap? = nil

        if minutes.digestStatus == .generating, let auxSummarizer,
           let parsed = await VoiceCallPostCallExtractor.summarizeWithAuxModel(
               entries: entries,
               durationSeconds: durationSeconds,
               auxSummarizer: auxSummarizer
           ) {
            minutes = parsed.minutes
            if let auxTodos = parsed.todos {
                todoCandidates = VoiceCallPostCallExtractor.resolveAuxTodoCandidates(auxTodos, entries: entries)
            }
            auxRecallGap = parsed.recallGap
        }
        if minutes.digestStatus == .generating { minutes = .init(digestStatus: .failed) }
        guard !Task.isCancelled, conversation.messages.contains(where: { ChatMessageProjector.messageId(for: $0) == summaryMessageId }),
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
            minutes: minutes,
            extractedTodos: savedTodos,
            extractedMemories: savedMemories,
            in: conversation
        )

        return PersistOutcome(
            summaryPoints: minutes.keyPoints,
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
        let agent = SpecialistBotStore.shared.memoryAgentId(for: conversationId)
        let existingActive = IosMemoryFactory.shared.getAllRecords()
            .filter { $0.syncAgentId == agent && ($0.originDeviceId ?? "").isEmpty && !$0.archived }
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
                assistantId: agent == "global" ? IosMemoryFactory.shared.LONG_TERM_MEMORY_ID : agent,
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

extension ChatViewModel {
    func voiceSummarizer(for id: KotlinUuid?) -> (@MainActor (String) async -> String?)? {
        let settings = sharedSettings.snapshot
        guard let model = resolveAuxModel(settings.suggestionModelId),
              let provider = ChatProviderConfiguration.provider(for: model, providers: settings.providers),
              ChatProviderConfiguration.issue(for: model, provider: provider) == nil else { return nil }
        return { [weak self] prompt in
            await self?.runAuxModel(model: model, prompt: prompt, conversationId: id,
                                    maxTokens: KotlinInt(value: 1600), temperature: KotlinFloat(value: 0.2))
        }
    }
}

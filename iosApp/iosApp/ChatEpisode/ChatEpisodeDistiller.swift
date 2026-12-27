import Foundation
@preconcurrency import Shared

/// Silent, low-priority background pipeline triggered when a substantive Episode (`>= 2` Q&A turns) is sealed:
/// 1. Refines the Episode's 1-line high-density summary (`ChatEpisodeStore`).
/// 2. Distills `0~3` durable user facts, preferences, or active project topics, normalizes & semantically
///    deduplicates against `IosMemoryFactory`, persists via `IOSMemoryPersistence`, and refreshes the
///    Embodiment Home「记忆」3D portrait cache without appending raw dialogue logs or duplicate bloat.
@MainActor
final class ChatEpisodeDistiller {
    static let shared = ChatEpisodeDistiller()

    struct CandidateMemory: Codable, Equatable, Sendable {
        let scope: String?
        let kind: String?
        let content: String
    }

    struct ModelDistillationPayload: Codable, Equatable, Sendable {
        let title: String?
        let summary: String?
        let memories: [CandidateMemory]?
    }

    struct DeduplicationSummary: Equatable, Sendable {
        var addedCount = 0
        var reinforcedCount = 0
        var supersededCount = 0
        var skippedCount = 0

        var totalMutated: Int {
            addedCount + reinforcedCount + supersededCount
        }
    }

    private static let portraitCacheKey = "app.amber.ios.agentSoul.memoryPortrait.v1"

    private let episodeStore: ChatEpisodeStore
    private let memoryPersistence: IOSMemoryPersistence
    private let auditStore: IOSMemoryWriteAuditStore
    private let textProvider: any IOSAgentTextProvider
    private let extraction: IOSMemoryExtractionCoordinator
    private let defaults: UserDefaults
    private var inFlightEpisodeIds: Set<String> = []

    init(
        episodeStore: ChatEpisodeStore = .shared,
        memoryPersistence: IOSMemoryPersistence = .shared,
        auditStore: IOSMemoryWriteAuditStore = .shared,
        textProvider: any IOSAgentTextProvider = OpenAIKmpProviderAdapter(),
        extraction: IOSMemoryExtractionCoordinator = .shared,
        defaults: UserDefaults = .standard
    ) {
        self.episodeStore = episodeStore
        self.memoryPersistence = memoryPersistence
        self.auditStore = auditStore
        self.textProvider = textProvider
        self.extraction = extraction
        self.defaults = defaults
    }

    /// Fires a non-blocking `.utility` background task for substantive Episodes (`turnCount >= 2`).
    func scheduleDistillationIfEligible(
        episode: ChatEpisodeRecord,
        episodeMessages: [UIMessage],
        sharedSettings: IOSSharedSettingsStore?,
        conversationMemoryMode: ConversationMemoryMode = .enabled,
        onDigestUpdated: (@MainActor () -> Void)? = nil
    ) {
        guard episode.minimumSubstantiveTurnsMet else { return }
        let flightKey = "\(episode.conversationId)::\(episode.id)"
        guard inFlightEpisodeIds.insert(flightKey).inserted else { return }

        nonisolated(unsafe) let capturedMessages = episodeMessages
        Task(priority: .utility) { @MainActor [weak self] in
            guard let self else { return }
            defer { self.inFlightEpisodeIds.remove(flightKey) }
            await self.distill(
                episode: episode,
                episodeMessages: capturedMessages,
                sharedSettings: sharedSettings,
                conversationMemoryMode: conversationMemoryMode
            )
            onDigestUpdated?()
        }
    }

    /// Direct async entrypoint used by background tasks and deterministic unit tests.
    @discardableResult
    func distill(
        episode: ChatEpisodeRecord,
        episodeMessages: [UIMessage],
        sharedSettings: IOSSharedSettingsStore?,
        conversationMemoryMode: ConversationMemoryMode = .enabled,
        nowMillis: Int64 = Int64(Date().timeIntervalSince1970 * 1_000.0)
    ) async -> DeduplicationSummary {
        guard episode.minimumSubstantiveTurnsMet else {
            episodeStore.updateEpisodeDigest(
                conversationId: episode.conversationId,
                episodeId: episode.id,
                title: nil,
                summary: nil,
                status: .skippedShort
            )
            return DeduplicationSummary()
        }

        let extractMemories = conversationMemoryMode == .enabled
            && extraction.episodeExtractionRuntime(for: episode.conversationId) != nil
        let safeMessages = episodeMessages.filter { message in
            guard !IOSChatSync.isRemote(message) else { return false }
            let text = message.toText()
            return IOSContextCompactionFidelity.redactCredentials(text) == text
        }
        let modelOutput = await requestModelDistillation(
            messages: safeMessages,
            settings: sharedSettings?.snapshot,
            extractMemories: extractMemories
        )

        if let modelOutput {
            episodeStore.updateEpisodeDigest(
                conversationId: episode.conversationId,
                episodeId: episode.id,
                title: modelOutput.title,
                summary: modelOutput.summary,
                status: .completedModel
            )
        } else {
            episodeStore.updateEpisodeDigest(
                conversationId: episode.conversationId,
                episodeId: episode.id,
                title: nil,
                summary: nil,
                status: .completedDeterministic
            )
        }

        // The model may have suspended while the user changed the Hub or permissions.
        guard extractMemories, let runtime = extraction.episodeExtractionRuntime(for: episode.conversationId) else {
            return DeduplicationSummary()
        }

        let userMessages = safeMessages.filter {
            $0.role == .user && !ChatMessageProjector.isSubAgentResult($0)
                && !IOSAgentExperienceStore.isInherited($0)
                && !ChatRuntimeContextBuilder.isScheduledWakeConversation([$0])
        }
        let rawCandidates: [CandidateMemory]
        if let modelMemories = modelOutput?.memories {
            rawCandidates = Array(modelMemories.prefix(3))
        } else {
            rawCandidates = Self.extractDeterministicCandidates(from: userMessages)
        }

        guard !rawCandidates.isEmpty, !userMessages.isEmpty else {
            return DeduplicationSummary()
        }

        return applyDeduplicatedCandidates(
            rawCandidates,
            conversationId: episode.conversationId,
            userMessages: userMessages,
            runtime: runtime,
            nowMillis: nowMillis
        )
    }

    // MARK: - Semantic Deduplication & Profile Persistence

    private func applyDeduplicatedCandidates(
        _ candidates: [CandidateMemory],
        conversationId: String,
        userMessages: [UIMessage],
        runtime: AgentRuntimeSetting,
        nowMillis: Int64 = Int64(Date().timeIntervalSince1970 * 1_000.0)
    ) -> DeduplicationSummary {
        var outcome = DeduplicationSummary()
        let cappedCandidates = Array(candidates.prefix(3))
        guard !cappedCandidates.isEmpty else { return outcome }
        let sourceMessageIds = userMessages.suffix(4).map { $0.id.toHexDashString() }

        let previousRecords = memoryPersistence.records
        guard let agent = IOSMemoryToolExecutor.allowedAgentId(for: conversationId) else { return outcome }
        var liveRecords = IosMemoryFactory.shared.snapshotRecords().filter {
            $0.syncAgentId == agent && ($0.originDeviceId ?? "").isEmpty && !$0.archived && $0.kind != .topic
        }

        var reinforcedIds: [Int32] = []
        var addedRecords: [MemoryRecord] = []
        var supersededPairs: [(old: MemoryRecord, replacement: MemoryRecord)] = []
        var batchContents = Set<String>()

        for candidate in cappedCandidates {
            let cleaned = Self.normalizeMemorySentence(candidate.content)
            guard Self.isValidDurableCandidate(cleaned) else {
                outcome.skippedCount += 1
                continue
            }

            let candidateFp = AgentMemoryPortraitBuilder.fingerprint(cleaned)
            guard !candidateFp.isEmpty else {
                outcome.skippedCount += 1
                continue
            }

            guard let scope = Self.resolveScope(candidate.scope, runtime: runtime),
                  batchContents.insert(cleaned).inserted else {
                outcome.skippedCount += 1
                continue
            }
            let kind = Self.resolveKind(candidate.kind, content: cleaned)

            switch Self.matchExistingRecord(cleaned, candidateFingerprint: candidateFp, in: liveRecords, userMessages: userMessages) {
            case .exactDuplicate(let existing):
                guard existing.scope == scope else { outcome.skippedCount += 1; continue }
                if !reinforcedIds.contains(existing.id) {
                    reinforcedIds.append(existing.id)
                    outcome.reinforcedCount += 1
                }

            case .supersedeOutdated(let existing):
                if !existing.pinned,
                   existing.scope == scope,
                   IosMemoryFactory.shared.setArchived(id: existing.id, archived: true) != nil {
                    let replacement = IosMemoryFactory.shared.addDetailedMemory(
                        scope: existing.scope,
                        kind: kind,
                        content: cleaned,
                        assistantId: existing.assistantId,
                        sourceConversationId: conversationId,
                        sourceMessageIds: sourceMessageIds,
                        supersedesIds: [KotlinInt(value: existing.id)],
                        expiresAt: existing.expiresAt,
                        confidence: existing.confidence,
                        pinned: false,
                        archived: false
                    )
                    IosMemoryFactory.shared.replaceTopicMember(oldId: existing.id, newId: replacement.id)
                    liveRecords.removeAll { $0.id == existing.id }
                    liveRecords.append(replacement)
                    supersededPairs.append((existing, replacement))
                    outcome.supersededCount += 1
                } else {
                    outcome.skippedCount += 1
                }

            case .none:
                let assistantId = scope == .shortTerm
                    ? IosMemoryFactory.shared.SHORT_TERM_MEMORY_ID : IosMemoryFactory.shared.LONG_TERM_MEMORY_ID
                let created = IosMemoryFactory.shared.addDetailedMemory(
                    scope: scope,
                    kind: kind,
                    content: cleaned,
                    assistantId: agent == "global" ? assistantId : agent,
                    sourceConversationId: conversationId,
                    sourceMessageIds: sourceMessageIds,
                    supersedesIds: [],
                    expiresAt: nil,
                    confidence: 1,
                    pinned: false,
                    archived: false
                )
                liveRecords.append(created)
                addedRecords.append(created)
                outcome.addedCount += 1
            }
        }

        if !reinforcedIds.isEmpty {
            IosMemoryFactory.shared.reinforceMemories(
                ids: reinforcedIds.map { KotlinInt(value: $0) },
                timestamp: nowMillis
            )
        }

        guard outcome.totalMutated > 0 else { return outcome }
        guard memoryPersistence.persist(previousRecords: previousRecords) else {
            return DeduplicationSummary(skippedCount: cappedCandidates.count)
        }

        for (old, replacement) in supersededPairs {
            auditStore.record(
                action: "edit",
                status: "auto_saved",
                reason: "Episode 封存静默更新取代 #\(old.id)",
                memoryId: Int(replacement.id),
                scope: replacement.scope.wireName,
                kind: replacement.kind.wireName,
                contentPreview: IOSMemoryLibrary.preview(replacement.content)
            )
        }
        for added in addedRecords {
            auditStore.record(
                action: "create",
                status: "auto_saved",
                reason: "Episode 封存静默提纯",
                memoryId: Int(added.id),
                scope: added.scope.wireName,
                kind: added.kind.wireName,
                contentPreview: IOSMemoryLibrary.preview(added.content)
            )
        }

        // Refresh cached 3D portrait summary so Embodiment Home「记忆」Tab immediately reflects new insights.
        refreshCachedEmbodimentPortrait()
        return outcome
    }

    private func refreshCachedEmbodimentPortrait() {
        let active = memoryPersistence.records.filter { !$0.archived && $0.kind != .topic }
        guard !active.isEmpty else {
            defaults.removeObject(forKey: Self.portraitCacheKey)
            return
        }
        let deterministic = AgentMemoryPortraitBuilder.buildDeterministic(from: active)
        if let encoded = try? JSONEncoder().encode(deterministic) {
            defaults.set(encoded, forKey: Self.portraitCacheKey)
        }
    }

    // MARK: - Lightweight Background Model Call

    private func requestModelDistillation(
        messages: [UIMessage],
        settings: Settings?,
        extractMemories: Bool
    ) async -> ModelDistillationPayload? {
        guard let settings else { return nil }
        let model = settings.findModelById(uuid: settings.compressModelId) ?? settings.getCurrentChatModel()
        guard let model,
              let provider = ChatProviderConfiguration.provider(for: model, providers: settings.providers),
              ChatProviderConfiguration.issue(for: model, provider: provider) == nil else {
            return nil
        }

        let transcriptExcerpt = Self.compactEpisodeExcerpt(from: messages, maxChars: 3_600)
        guard !transcriptExcerpt.isEmpty else { return nil }

        let assistant = settings.getCurrentAssistant()
        let baseParams = ChatViewModel.makeAuxiliaryTextGenerationParams(
            model: model,
            assistantHeaders: ChatProviderConfiguration.requestHeaders(
                for: provider,
                assistant: assistant.customHeaders,
                model: model.customHeaders,
                conversationId: nil
            ),
            assistantBodies: assistant.customBodies
        )
        let params = TextGenerationParams(
            model: baseParams.model,
            temperature: KotlinFloat(value: 0.1),
            topP: baseParams.topP,
            maxTokens: KotlinInt(value: 512),
            tools: [],
            reasoningLevel: .off,
            customHeaders: baseParams.customHeaders,
            customBody: baseParams.customBody
        )

        let prompt = extractMemories ? """
        你是对话归档与用户画像提纯器。请阅读下面刚结束的一段话题对话，完成两件事：
        1. 生成高密度单行话题索引：`title`（不超过 14 字主题词）与 `summary`（不超过 48 字，保留核心实体、关键数字/金额/时间、明确结论或待办）。
        2. 提炼 0~3 条值得长期跨话题记住的「用户事实、明确偏好/禁忌、正在推进的重点项目/议题」放入 `memories`。
           - 严禁抄录原始对话流水账、临时寒暄、一次性指令、密码/Token/密钥等敏感信息。
           - 没有新增长期价值信息时，`memories` 必须返回空数组 `[]`。
           - 每条 `content` 必须是一句独立完整的陈述句（12~56 字）。
           - `scope` 取 `"LONG_TERM"` 或 `"SHORT_TERM"`；`kind` 取 `"USER"`、`"FEEDBACK"`、`"PROJECT"` 或 `"REFERENCE"`。

        对话片段：
        \(transcriptExcerpt)

        只输出严格 JSON 对象，不要任何解释或 Markdown 围栏：
        {"title":"...","summary":"...","memories":[{"scope":"LONG_TERM","kind":"PROJECT","content":"..."}]}
        """ : """
        请仅生成这段对话的单行话题索引，标题不超过 14 字，摘要不超过 48 字。
        对话片段：
        \(transcriptExcerpt)
        只输出严格 JSON 对象：{"title":"...","summary":"..."}
        """

        let providerAdapter = textProvider
        do {
            let chunk = try await withThrowingTaskGroup(of: MessageChunk.self) { group in
                group.addTask {
                    try await providerAdapter.generateText(
                        providerSetting: provider,
                        messages: [UIMessage.companion.user(prompt: prompt)],
                        params: params
                    )
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(20))
                    throw CancellationError()
                }
                guard let first = try await group.next() else {
                    throw CancellationError()
                }
                group.cancelAll()
                return first
            }
            guard let rawText = chunk.choices.first?.message?.toText() else { return nil }
            return Self.decodePayload(from: rawText)
        } catch {
            return nil
        }
    }

    static func decodePayload(from rawText: String) -> ModelDistillationPayload? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"),
              let end = trimmed.lastIndex(of: "}"),
              start < end else {
            return nil
        }
        let jsonSlice = String(trimmed[start...end])
        guard let data = jsonSlice.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(ModelDistillationPayload.self, from: data) else {
            return nil
        }
        return decoded
    }

    // MARK: - Similarity & Deterministic Fallback Helpers

    private enum ExistingMatch {
        case none
        case exactDuplicate(MemoryRecord)
        case supersedeOutdated(MemoryRecord)
    }

    private static func matchExistingRecord(
        _ candidateText: String,
        candidateFingerprint: String,
        in records: [MemoryRecord],
        userMessages: [UIMessage]
    ) -> ExistingMatch {
        if let exact = records.first(where: { $0.content.trimmingCharacters(in: .whitespacesAndNewlines) == candidateText }) {
            return .exactDuplicate(exact)
        }

        // Similarity only narrows the search. A different number is not evidence
        // of a correction: the same subject and unit must survive the change,
        // and the user must have stated the revised value in an explicit update.
        let numbers = numericTokens(in: candidateText)
        guard numbers.count == 1 else { return .none }
        let revised = comparableFact(candidateText)
        let confirmed = userMessages.contains { message in
            message.toText().components(separatedBy: CharacterSet(charactersIn: "。！？!?；;\n")).contains { sentence in
                let statement = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
                let fact = statement.replacingOccurrences(
                    of: #"^(?:最新|更正|更新)[^，,]*[，,]"#, with: "", options: .regularExpression
                )
                guard fact != statement || fact.range(of: #"更正为|更新为|改为|调整为|核定为"#, options: .regularExpression) != nil else { return false }
                return comparableFact(fact) == revised
            }
        }
        guard confirmed else { return .none }

        let subject = comparableFact(candidateText, omitValue: true)
        let matches = records.filter { record in
            let existing = record.content
            let fp = AgentMemoryPortraitBuilder.fingerprint(existing)
            guard combinedSimilarity(fpA: fp, fpB: candidateFingerprint, textA: existing, textB: candidateText) >= 0.44 else {
                return false
            }
            let oldNumbers = numericTokens(in: existing)
            return oldNumbers.count == 1 && oldNumbers != numbers
                && comparableFact(existing, omitValue: true) == subject
        }
        guard matches.count == 1, let matched = matches.first else { return .none }
        return .supersedeOutdated(matched)
    }

    private static func comparableFact(_ text: String, omitValue: Bool = false) -> String {
        let fact = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"暂估为|核定为|定在|更新为|更正为|调整为|改为"#, with: "为", options: .regularExpression)
        return omitValue ? fact.replacingOccurrences(of: #"\d+(?:[.,]\d+)*"#, with: "#", options: .regularExpression) : fact
    }

    static func combinedSimilarity(fpA: String, fpB: String, textA: String, textB: String) -> Double {
        let bigram = bigramJaccard(fpA, fpB)
        let token = recallTokenJaccard(textA, textB)
        return max(bigram, (bigram * 0.55) + (token * 0.45))
    }

    private static func bigramJaccard(_ a: String, _ b: String) -> Double {
        let charsA = Array(a)
        let charsB = Array(b)
        guard charsA.count >= 2, charsB.count >= 2 else { return a == b ? 1.0 : 0.0 }
        var setA = Set<String>()
        for i in 0..<(charsA.count - 1) { setA.insert(String([charsA[i], charsA[i + 1]])) }
        var setB = Set<String>()
        for i in 0..<(charsB.count - 1) { setB.insert(String([charsB[i], charsB[i + 1]])) }
        let union = setA.union(setB).count
        guard union > 0 else { return 0 }
        return Double(setA.intersection(setB).count) / Double(union)
    }

    private static func recallTokenJaccard(_ a: String, _ b: String) -> Double {
        let tokensA = ChatEpisodeTextNormalizer.searchTokens(in: a)
        let tokensB = ChatEpisodeTextNormalizer.searchTokens(in: b)
        let union = tokensA.union(tokensB).count
        guard union > 0 else { return 0 }
        return Double(tokensA.intersection(tokensB).count) / Double(union)
    }

    private static func numericTokens(in text: String) -> Set<String> {
        guard let regex = try? NSRegularExpression(pattern: #"\d+(?:[.,]\d+)*"#) else { return [] }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var tokens = Set<String>()
        for match in regex.matches(in: text, range: nsRange) {
            if let range = Range(match.range, in: text) {
                tokens.insert(text[range].replacingOccurrences(of: ",", with: ""))
            }
        }
        return tokens
    }

    static func normalizeMemorySentence(_ raw: String) -> String {
        let redacted = IOSContextCompactionFidelity.redactCredentials(raw)
        return AgentMemoryPortraitBuilder.cleanBulletText(redacted)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isValidDurableCandidate(_ text: String) -> Bool {
        guard text.count >= 8, text.count <= 80 else { return false }
        if text.contains("[REDACTED]") { return false }
        let lowered = text.lowercased()
        let sensitiveMarkers = [
            "api key", "apikey", "secret", "password", "passwd", "bearer ", "sk-",
            "助记词", "私钥", "验证码", "身份证号", "银行卡号", "cvv"
        ]
        if sensitiveMarkers.contains(where: { lowered.contains($0) }) {
            return false
        }
        return true
    }

    private static func resolveScope(_ rawScope: String?, runtime: AgentRuntimeSetting) -> MemoryScope? {
        let upper = rawScope?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? "LONG_TERM"
        if upper == "LONG_TERM" && runtime.enableLongTermMemory { return .longTerm }
        if upper == "SHORT_TERM" && runtime.enableShortTermMemory { return .shortTerm }
        return nil
    }

    private static func resolveKind(_ rawKind: String?, content: String) -> MemoryKind {
        switch rawKind?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "USER": return .user
        case "FEEDBACK": return .feedback
        case "PROJECT": return .project
        case "REFERENCE": return .reference
        case "ROUTINE": return .routine
        default:
            let lowered = content.lowercased()
            let prefKeywords = [
                "偏好", "习惯", "喜欢", "讨厌", "严禁", "禁止", "不要", "不接受", "绝不",
                "铁律", "规则", "必须", "风格", "语气", "字号", "配色", "遵循"
            ]
            if prefKeywords.contains(where: { lowered.contains($0) }) {
                return .feedback
            }
            let focusKeywords = [
                "正在推进", "项目", "仓库", "工程", "开发", "我是", "身份", "负责", "主业",
                "架构", "部署", "服务器", "云端", "worktree", "分支", "四端"
            ]
            if focusKeywords.contains(where: { lowered.contains($0) }) {
                return .project
            }
            return .note
        }
    }

    /// Conservative offline fallback: only extracts explicit user self-statements / durable preferences.
    static func extractDeterministicCandidates(from messages: [UIMessage]) -> [CandidateMemory] {
        let explicitMarkers = [
            "记住", "我喜欢", "我不喜欢", "我偏好", "我的习惯", "不要用", "严禁", "禁止",
            "我正在开发", "我正在推进", "我负责", "我是"
        ]
        var found: [CandidateMemory] = []
        for message in messages where message.role == MessageRole.user && !ChatMessageProjector.isSubAgentResult(message) {
            let text = message.toText()
            let clauses = text.components(separatedBy: CharacterSet(charactersIn: "。！？!?\n；;"))
            for clause in clauses {
                let trimmed = normalizeMemorySentence(clause)
                guard trimmed.count >= 8, trimmed.count <= 68 else { continue }
                if explicitMarkers.contains(where: { trimmed.contains($0) }) {
                    found.append(CandidateMemory(scope: "LONG_TERM", kind: nil, content: trimmed))
                    if found.count >= 2 { return found }
                }
            }
        }
        return found
    }

    private static func compactEpisodeExcerpt(from messages: [UIMessage], maxChars: Int) -> String {
        var chunks: [String] = []
        var used = 0
        for message in messages {
            guard message.role != MessageRole.system,
                  !IOSOrchestrationConfigurationCodec.isOrchestrationConfigurationMessage(message) else {
                continue
            }
            let role = message.role == MessageRole.user ? "用户" : "助手"
            let rawText = ChatMessageProjector.isSubAgentResult(message)
                ? (ChatEpisodeTextNormalizer.mailboxBody(of: message) ?? message.toText())
                : message.parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined(separator: " ")
            let clean = ChatEpisodeTextNormalizer.singleLine(rawText, maxChars: 420)
            guard !clean.isEmpty else { continue }
            let line = "\(role)：\(clean)"
            if used + line.count > maxChars { break }
            chunks.append(line)
            used += line.count + 1
        }
        return chunks.joined(separator: "\n")
    }
}

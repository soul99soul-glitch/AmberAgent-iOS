import Foundation
import Observation
#if !AMBER_MAC_PREVIEW
@preconcurrency import Shared
#endif

/// One volatile status + parallel immediate-ack bypass owner per running reply.
@MainActor @Observable final class DesktopPersonaStatus {
    let owner = PersonaStatusOwner()
    private(set) var toolActive = false
    private var waiting = false
    @ObservationIgnored private var lastText = ""
    private let generate: @MainActor (String) async -> String?
    private let generateImmediateAck: (@MainActor (String) async -> String?)?
    #if AMBER_MAC_PREVIEW
    private(set) var previewImmediateAckText: String?
    @ObservationIgnored private var previewAckTask: Task<Void, Never>?
    @ObservationIgnored private var previewAckSuppressed = false
    #endif

    init(
        generate: @escaping @MainActor (String) async -> String?,
        generateImmediateAck: (@MainActor (String) async -> String?)? = nil
    ) {
        self.generate = generate
        self.generateImmediateAck = generateImmediateAck
    }

    var phrase: String? { waiting && !toolActive ? owner.phrase : nil }

    var immediateAckText: String? {
        #if AMBER_MAC_PREVIEW
        previewImmediateAckText
        #else
        owner.immediateAckText
        #endif
    }

    func refresh(soul: DesktopAgentSoulStore, systemPrompt: String, history: [DesktopMessage],
                 latest: String, isAddition: Bool) {
        guard !latest.isEmpty else { clear(); return }
        waiting = true
        let recent = Self.recentDialogueLines(from: history)
        let persona = Self.personaSummary(soul: soul, systemPrompt: systemPrompt)
        owner.refresh(assistant: soul.displayName, persona: persona, recent: recent, latest: latest,
                      isAddition: isAddition, generate: generate)
    }

    /// Launches the R3 parallel immediate-ack bypass (first-to-arrive wins, 2000ms timeout
    /// falling back silently to single-line status). Reuses KMP `SoulPromptV2Catalog.IMMEDIATE_ACK_CONTRACT`
    /// and `PersonaStatus.cleanImmediateAck` via `PersonaStatusOwner` / `ImmediateAckController`.
    func refreshImmediateAck(
        soul: DesktopAgentSoulStore,
        systemPrompt: String,
        history: [DesktopMessage],
        latest: String,
        enabledCapabilityDomains: [String],
        isAddition: Bool,
        onPublish: @escaping @MainActor (String) -> Void
    ) {
        guard let generateImmediateAck else { return }
        let trimmedLatest = latest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLatest.isEmpty else { return }
        let recent = Self.recentDialogueLines(from: history)
        let persona = Self.personaSummary(soul: soul, systemPrompt: systemPrompt)
        #if !AMBER_MAC_PREVIEW
        owner.refreshImmediateAck(
            contract: DesktopSoulPromptV2Catalog.immediateAckContract,
            assistant: soul.displayName,
            persona: persona,
            recent: recent,
            latest: trimmedLatest,
            enabledCapabilityDomains: enabledCapabilityDomains,
            isAddition: isAddition,
            onPublish: onPublish,
            generate: generateImmediateAck
        )
        #else
        if !isAddition && previewAckSuppressed { return }
        if isAddition { previewAckSuppressed = false }
        previewAckTask?.cancel()
        let prompt = [
            DesktopSoulPromptV2Catalog.immediateAckContract,
            "角色：\(soul.displayName)",
            persona.isEmpty ? "" : "人设：\(persona)",
            enabledCapabilityDomains.isEmpty ? "" : "可用能力域：\(enabledCapabilityDomains.joined(separator: " / "))",
            (isAddition ? "用户刚刚追加：" : "用户最新消息：") + trimmedLatest,
        ].filter { !$0.isEmpty }.joined(separator: "\n")
        previewAckTask = Task { @MainActor [weak self] in
            let raw = await withTaskGroup(of: String?.self) { group in
                group.addTask { await generateImmediateAck(prompt) }
                group.addTask {
                    try? await Task.sleep(for: .milliseconds(2_000))
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            guard let self, !Task.isCancelled, isAddition || !self.previewAckSuppressed,
                  let clean = Self.cleanImmediateAckFallback(raw), !clean.isEmpty else { return }
            if !isAddition {
                self.previewImmediateAckText = clean
            }
            onPublish(clean)
        }
        #endif
    }

    /// Cancels any in-flight immediate-ack bypass as soon as main body text arrives (first-to-arrive wins).
    func markMainBodyArrived() {
        #if AMBER_MAC_PREVIEW
        previewAckSuppressed = true
        previewAckTask?.cancel()
        previewAckTask = nil
        #endif
        owner.markMainBodyArrived()
    }

    /// Consumes the shown immediate-ack once so Step 0 writes it into the assistant prefix.
    func consumeImmediateAck() -> String? {
        #if AMBER_MAC_PREVIEW
        let value = previewImmediateAckText
        previewImmediateAckText = nil
        return value
        #else
        owner.consumeImmediateAck()
        #endif
    }

    func clearPhraseOnly() {
        waiting = false
        owner.clearPhraseOnly()
    }

    func publishPhrase(_ value: String) {
        waiting = true
        owner.publishPhrase(value)
    }

    func received(text: String, tools: [DesktopToolCall]) {
        let hasTool = tools.contains { $0.status == .running || $0.status == .pending }
        if toolActive != hasTool { toolActive = hasTool }
        if waiting, !text.isEmpty, lastText != text { clearPhraseOnly() }
        lastText = text
    }

    func clear() {
        waiting = false
        #if AMBER_MAC_PREVIEW
        previewAckSuppressed = false
        previewImmediateAckText = nil
        previewAckTask?.cancel()
        previewAckTask = nil
        #endif
        owner.clear()
    }

    static func cleanImmediateAck(_ raw: String?) -> String? {
        #if !AMBER_MAC_PREVIEW
        return PersonaStatusKt.cleanImmediateAck(raw: raw)
        #else
        return cleanImmediateAckFallback(raw)
        #endif
    }

    private static func recentDialogueLines(from history: [DesktopMessage]) -> [String] {
        Array(history.reversed().lazy.compactMap { message -> String? in
            guard message.role == .user || message.role == .assistant else { return nil }
            let text = message.textForEditing.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return "\(message.role.rawValue): \(text)"
        }.prefix(4).reversed())
    }

    private static func personaSummary(soul: DesktopAgentSoulStore, systemPrompt: String) -> String {
        [soul.tagline, soul.soulMarkdown, systemPrompt].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    #if AMBER_MAC_PREVIEW
    private static let immediateAckEmptySentinels: Set<String> = [
        "null", "none", "empty", "empty string", "empty_string", "empty-string", "emptystring", "n/a", "na", "skip",
        "无", "空", "空字符串", "空字串", "无需应承", "不应承", "跳过",
    ]

    private static func cleanImmediateAckFallback(_ raw: String?) -> String? {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let lines = raw.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard lines.count == 1 else { return nil }
        let candidate = lines[0]
        // Match KMP's empty markers without changing the published line.
        let wrappers = "\"'`「」『』“”‘’《》（）()"
        let labels = ["应承", "即时应承", "接话", "回复", "输出", "ack", "reply", "output"]
        var key = candidate.lowercased()[...]
        while true {
            key = key.drop { $0.isWhitespace || wrappers.contains($0) || "-*•·".contains($0) }
            guard let colon = key.firstIndex(where: { $0 == ":" || $0 == "：" }),
                  labels.contains(key[..<colon].trimmingCharacters(in: .whitespaces)) else { break }
            key = key[key.index(after: colon)...]
        }
        let endings = wrappers + "。.！!？?，,；;：:…~～"
        while let last = key.last, last.isWhitespace || endings.contains(last) { key.removeLast() }
        let sentinelKey = key.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if sentinelKey.isEmpty || immediateAckEmptySentinels.contains(sentinelKey) { return nil }
        if candidate.contains("```") || candidate.contains("<amber-") { return nil }
        if candidate.range(of: #"\d+"#, options: .regularExpression) != nil { return nil }
        if candidate.range(of: #"[a-z]+_[a-z0-9_]+"#, options: .regularExpression) != nil { return nil }
        return candidate.count >= 3 && candidate.count <= 120 ? candidate : nil
    }
    #endif
}

extension DesktopWorkspace {
    func makePersonaStatus(configuration: DesktopProviderConfiguration, apiKey: String) -> DesktopPersonaStatus? {
        guard let statusProvider else { return nil }
        let resolvedRequest: @MainActor () -> (DesktopProviderConfiguration, String)? = { [weak self] in
            guard let self, !Task.isCancelled else { return nil }
            var request = (configuration, apiKey)
            if let title = settings.configuredAuxiliaryModel(for: .title) {
                guard let resolved = try? validatedRequest(title) else { return nil }
                request = resolved
            }
            return request
        }
        return DesktopPersonaStatus(
            generate: { prompt in
                guard var request = resolvedRequest(),
                      let index = request.0.models.firstIndex(where: { $0.id == request.0.selectedModel?.id }) else { return nil }
                request.0.models[index].maxOutputTokens = 24
                request.0.models[index].temperature = 0.6
                request.0.models[index].reasoning = .off
                request.0.models[index].customBody = nil
                let input = [DesktopMessage(role: .user, text: prompt)]
                guard let run = try? statusProvider.start(configuration: request.0, apiKey: request.1,
                                                          messages: input, responseID: UUID()) else { return nil }
                return await run.firstStatusLine()
            },
            generateImmediateAck: { prompt in
                guard var request = resolvedRequest(),
                      let index = request.0.models.firstIndex(where: { $0.id == request.0.selectedModel?.id }) else { return nil }
                request.0.models[index].maxOutputTokens = 64
                request.0.models[index].temperature = 0.5
                request.0.models[index].reasoning = .off
                request.0.models[index].customBody = nil
                let input = [DesktopMessage(role: .user, text: prompt)]
                guard let run = try? statusProvider.start(configuration: request.0, apiKey: request.1,
                                                          messages: input, responseID: UUID()) else { return nil }
                return await run.firstImmediateAckLine()
            }
        )
    }
}

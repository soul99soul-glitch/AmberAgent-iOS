import Observation
#if !AMBER_MAC_PREVIEW
@preconcurrency import Shared
#endif

/// Transient, main-actor state owned by one conversation run.
@MainActor @Observable
final class PersonaStatusOwner {
    private(set) var phrase: String?
    private(set) var immediateAckText: String?
    #if !AMBER_MAC_PREVIEW
    @ObservationIgnored private let controller = PersonaStatusController()
    @ObservationIgnored private let ackController = ImmediateAckController()
    #endif
    @ObservationIgnored private var ackSuppressedByMainBody = false

    func refresh(assistant: String, persona: String, recent: [String], latest: String,
                 isAddition: Bool, generate: @escaping @MainActor (String) async -> String?) {
        #if !AMBER_MAC_PREVIEW
        controller.refresh(
            assistant: assistant, persona: persona, recent: recent, latest: latest,
            isAddition: isAddition, request: ProviderRequest(generate: generate) { [weak self] value in
                if self?.phrase != value { self?.phrase = value }
            }
        )
        #endif
    }

    /// Launches the parallel immediate-ack bypass for this run (first-to-arrive wins).
    /// If main body text has already arrived for a non-addition turn, this is a no-op.
    func refreshImmediateAck(
        contract: String,
        assistant: String,
        persona: String,
        recent: [String],
        latest: String,
        enabledCapabilityDomains: [String],
        isAddition: Bool,
        onPublish: @escaping @MainActor (String) -> Void,
        generate: @escaping @MainActor (String) async -> String?
    ) {
        if !isAddition && ackSuppressedByMainBody { return }
        if isAddition { ackSuppressedByMainBody = false }
        #if !AMBER_MAC_PREVIEW
        ackController.refresh(
            contract: contract,
            assistant: assistant,
            persona: persona,
            recent: recent,
            latest: latest,
            enabledCapabilityDomains: enabledCapabilityDomains,
            isAddition: isAddition,
            request: ProviderRequest(generate: generate) { [weak self] value in
                guard let self, let clean = value, !clean.isEmpty else { return }
                guard isAddition || !self.ackSuppressedByMainBody else { return }
                if !isAddition {
                    self.immediateAckText = clean
                }
                onPublish(clean)
            }
        )
        #endif
    }

    /// Called as soon as the main model emits its first visible body text: cancels any
    /// in-flight immediate-ack request so a late ack can never interrupt or insert after the main body.
    func markMainBodyArrived() {
        ackSuppressedByMainBody = true
        #if !AMBER_MAC_PREVIEW
        ackController.clear()
        #endif
    }

    /// Consumes the shown immediate ack once so Step 0 writes it cleanly before tool_calls.
    func consumeImmediateAck() -> String? {
        let value = immediateAckText
        immediateAckText = nil
        return value
    }

    /// Clears only the single-line status phrase (e.g., when >3s thinking summary takes over).
    func clearPhraseOnly() {
        #if !AMBER_MAC_PREVIEW
        controller.clear()
        #endif
        if phrase != nil { phrase = nil }
    }

    func publishPhrase(_ value: String) {
        if phrase != value { phrase = value }
    }

    func clear() {
        #if !AMBER_MAC_PREVIEW
        controller.clear()
        ackController.clear()
        #endif
        ackSuppressedByMainBody = false
        immediateAckText = nil
        if phrase != nil { phrase = nil }
    }

    /// Return the first non-empty status chunk as soon as a newline arrives or length reaches `maxCharacters`.
    nonisolated static func earlyStopChunk(from accumulated: String, maxCharacters: Int = 32) -> String? {
        let trimmedStart = accumulated.drop(while: \.isWhitespace)
        guard !trimmedStart.isEmpty else { return nil }
        if let newline = trimmedStart.firstIndex(where: \.isNewline) {
            return String(trimmedStart[..<newline])
        }
        if trimmedStart.count >= maxCharacters {
            return String(trimmedStart)
        }
        return nil
    }

    /// Early stop for immediate-ack streams when providers ignore `max_tokens: 64`.
    nonisolated static func earlyStopImmediateAckChunk(from accumulated: String, maxCharacters: Int = 96) -> String? {
        earlyStopChunk(from: accumulated, maxCharacters: maxCharacters)
    }
}

#if !AMBER_MAC_PREVIEW
@MainActor private final class ProviderRequest: @preconcurrency PersonaStatusRequest {
    private let generate: @MainActor (String) async -> String?
    private let update: @MainActor (String?) -> Void
    private var task: Task<Void, Never>?

    init(generate: @escaping @MainActor (String) async -> String?, update: @escaping @MainActor (String?) -> Void) {
        self.generate = generate
        self.update = update
    }

    func start(prompt: String, reply: PersonaStatusReply) {
        task = Task {
            let raw = await generate(prompt)
            if !Task.isCancelled { reply.submit(raw: raw) }
        }
    }

    func cancel() { task?.cancel(); task = nil }
    func publish(phrase: String?) { update(phrase) }
}
#endif

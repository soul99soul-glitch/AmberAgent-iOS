import Foundation
@preconcurrency import Shared

struct StreamStepFailure: Error, @unchecked Sendable {
    let underlying: Error
    let assistant: UIMessage?
}

private final class StreamStepState: @unchecked Sendable {
    struct AssistantUpdate {
        let text: String?
        let reasoning: String?
        let stage: AgentActivityStage?
    }

    let accumulator: MessageStreamAccumulator
    private let lock = NSRecursiveLock()
    private var assistantText = ""
    private var assistantReasoning = ""
    private var assistantStage: AgentActivityStage?
    private var finishReason: String?
    private var continuation: CheckedContinuation<MessageChunk, Error>?
    private var job: Kotlinx_coroutines_coreJob?
    private var cancellationRequested = false
    private var resumed = false
    private var lastAssistantSnapshotAt: UInt64?
    private var pendingSnapshotVersion: UInt64 = 0
    private var snapshotFlushScheduled = false

    init(accumulator: MessageStreamAccumulator) { self.accumulator = accumulator }

    func append(_ chunk: MessageChunk, tracker: IOSMemoryCitationTracker?) -> MessageChunk? {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed, !cancellationRequested else { return nil }
        let stripped = tracker?.stripped(chunk) ?? chunk
        accumulator.append(chunk: stripped)
        return stripped
    }

    func assistantSnapshot() -> UIMessage? {
        lock.lock()
        defer { lock.unlock() }
        guard let last = accumulator.snapshot().last,
              last.role == MessageRole.assistant else { return nil }
        return last
    }

    /// Coalesce rapid chunks, but publish the last chunk even when the stream pauses.
    /// The lock also orders the trailing callback before completion or cancellation.
    func publishAssistantSnapshot(hook: @escaping @Sendable (UIMessage) -> Void,
                                  minimumInterval: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed, !cancellationRequested else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let due = (lastAssistantSnapshotAt ?? 0) &+ minimumInterval
        if lastAssistantSnapshotAt == nil || now >= due {
            pendingSnapshotVersion &+= 1
            snapshotFlushScheduled = false
            lastAssistantSnapshotAt = now
            if let last = accumulator.snapshot().last, last.role == MessageRole.assistant {
                hook(last)
            }
        } else if !snapshotFlushScheduled {
            snapshotFlushScheduled = true
            pendingSnapshotVersion &+= 1
            let version = pendingSnapshotVersion
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + .nanoseconds(Int(due - now))
            ) { [self] in
                lock.lock()
                defer { lock.unlock() }
                guard !resumed, !cancellationRequested, snapshotFlushScheduled,
                      version == pendingSnapshotVersion else { return }
                snapshotFlushScheduled = false
                lastAssistantSnapshotAt = DispatchTime.now().uptimeNanoseconds
                if let last = accumulator.snapshot().last, last.role == MessageRole.assistant {
                    hook(last)
                }
            }
        }
    }

    func finishWithoutContinuation() {
        lock.lock()
        resumed = true
        lock.unlock()
    }

    func appendAssistantDelta(
        from chunk: MessageChunk,
        collectText: Bool = true,
        collectReasoning: Bool = true
    ) -> AssistantUpdate {
        // The accumulator remains the source of truth for the final message
        // and optional snapshots. Only callbacks that actually consume
        // cumulative text need a second growing String here; otherwise each
        // chunk would maintain an unused duplicate of the response.
        lock.lock()
        defer { lock.unlock() }
        var textChanged = false
        var reasoningChanged = false
        var hasReasoningDelta = false
        var hasTextDelta = false
        for choice in chunk.choices {
            if let reason = choice.finishReason {
                finishReason = reason
            }
            if let delta = choice.delta, delta.role == MessageRole.assistant {
                let hasReasoning = Self.hasReasoning(in: delta)
                hasReasoningDelta = hasReasoningDelta || hasReasoning
                let hasText = Self.hasText(in: delta)
                hasTextDelta = hasTextDelta || hasText
                if hasReasoning {
                    if collectReasoning {
                        assistantReasoning += Self.reasoning(in: delta)
                    }
                    reasoningChanged = true
                }
                if hasText {
                    if collectText {
                        assistantText += Self.text(in: delta)
                    }
                    textChanged = true
                }
            } else if let message = choice.message, message.role == MessageRole.assistant {
                let hasReasoning = Self.hasReasoning(in: message)
                hasReasoningDelta = hasReasoningDelta || hasReasoning
                let hasText = Self.hasText(in: message)
                hasTextDelta = hasTextDelta || hasText
                if hasReasoning {
                    if collectReasoning {
                        assistantReasoning = Self.reasoning(in: message)
                    }
                    reasoningChanged = true
                }
                if hasText {
                    if collectText {
                        assistantText = Self.text(in: message)
                    }
                    textChanged = true
                }
            }
        }
        var publishedStage: AgentActivityStage?
        if let candidate = AgentActivityResponseStagePolicy.updatedStage(
            hasReasoningDelta: hasReasoningDelta,
            hasTextDelta: hasTextDelta
        ), let nextStage = AgentActivityResponseStagePolicy.nextPublishedStage(
            current: assistantStage,
            candidate: candidate
        ) {
            assistantStage = nextStage
            publishedStage = nextStage
        }
        return AssistantUpdate(
            text: collectText && textChanged && !assistantText.isEmpty ? assistantText : nil,
            reasoning: collectReasoning && reasoningChanged && !assistantReasoning.isEmpty ? assistantReasoning : nil,
            stage: publishedStage
        )
    }

    func terminalFinishReason() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return finishReason
    }

    func install(continuation: CheckedContinuation<MessageChunk, Error>) {
        lock.lock()
        if cancellationRequested {
            resumed = true
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func install(job: Kotlinx_coroutines_coreJob?) {
        guard let job else { return }
        lock.lock()
        let shouldCancel = cancellationRequested
        if !shouldCancel, !resumed {
            self.job = job
        }
        lock.unlock()
        if shouldCancel {
            job.cancel(cause: nil)
        }
    }

    func resume(returning chunk: MessageChunk) {
        let continuation: CheckedContinuation<MessageChunk, Error>?
        lock.lock()
        if !resumed {
            resumed = true
            continuation = self.continuation
            self.continuation = nil
            job = nil
        } else {
            continuation = nil
        }
        lock.unlock()
        continuation?.resume(returning: chunk)
    }

    func resume(throwing error: Error) {
        let continuation: CheckedContinuation<MessageChunk, Error>?
        lock.lock()
        if !resumed {
            resumed = true
            continuation = self.continuation
            self.continuation = nil
            job = nil
        } else {
            continuation = nil
        }
        lock.unlock()
        continuation?.resume(throwing: error)
    }

    func cancel() {
        let continuation: CheckedContinuation<MessageChunk, Error>?
        let job: Kotlinx_coroutines_coreJob?
        lock.lock()
        cancellationRequested = true
        job = self.job
        self.job = nil
        if !resumed, self.continuation != nil {
            resumed = true
            continuation = self.continuation
            self.continuation = nil
        } else {
            continuation = nil
        }
        lock.unlock()
        job?.cancel(cause: nil)
        continuation?.resume(throwing: CancellationError())
    }

    private static func text(in message: UIMessage) -> String {
        message.parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined()
    }

    private static func hasText(in message: UIMessage) -> Bool {
        message.parts.contains {
            guard let text = $0 as? UIMessagePart.Text else { return false }
            return !text.text.isEmpty
        }
    }

    private static func hasReasoning(in message: UIMessage) -> Bool {
        message.parts.contains {
            guard let reasoning = $0 as? UIMessagePart.Reasoning else { return false }
            return !reasoning.reasoning.isEmpty
        }
    }

    private static func reasoning(in message: UIMessage) -> String {
        message.parts.compactMap { ($0 as? UIMessagePart.Reasoning)?.reasoning }.joined()
    }
}


#if os(macOS)
protocol MacOSAsyncStreamingProvider: Sendable {
    func supportsAsyncStreaming(providerSetting: ProviderSetting) -> Bool
    func streamTextAsync(
        providerSetting: ProviderSetting,
        messages: UncheckedUIMessageBox,
        params: TextGenerationParams,
        onChunk: @escaping @Sendable (MessageChunk) -> Void
    ) async throws
}
#endif

struct IOSAgentProviderStep: Sendable {
    private let provider: any IOSAgentTextProvider

    init(provider: any IOSAgentTextProvider) {
        self.provider = provider
    }

    private static let assistantSnapshotPublishInterval: UInt64 = 48_000_000

    enum PreparedStepMode {
        #if os(iOS)
        case grokWeb
        #endif
        #if os(macOS)
        case macOSAsyncStreaming
        #endif
        case gemini
        case blocking
        case streaming
    }

    struct PreparedStepRequest {
        let providerSetting: ProviderSetting
        let params: TextGenerationParams
        let mode: PreparedStepMode
    }

    /// Resolve the same provider/params pair that the transport will consume.
    /// Keeping preparation ahead of the durable snapshot means a failed
    /// prepare never leaves an event that claims a request was sent.
    func prepareStepRequest(
        providerSetting: ProviderSetting,
        params: TextGenerationParams
    ) async throws -> PreparedStepRequest {
        #if os(iOS)
        if let openAI = providerSetting as? ProviderSetting.OpenAI,
           IOSGrokWebProviderResolver.isGrokWebConfiguration(openAI) {
            return PreparedStepRequest(providerSetting: providerSetting, params: params, mode: .grokWeb)
        }
        #endif
        #if os(macOS)
        if let asyncProvider = provider as? MacOSAsyncStreamingProvider {
            let (requestProvider, requestParams): (ProviderSetting, TextGenerationParams)
            if providerSetting is ProviderSetting.Google {
                (requestProvider, requestParams) = (providerSetting, params)
            } else if let streaming = provider as? IOSAgentStreamingProvider {
                (requestProvider, requestParams) = try await streaming.prepareRequest(
                    providerSetting: providerSetting,
                    params: params
                )
            } else {
                (requestProvider, requestParams) = (providerSetting, params)
            }
            if asyncProvider.supportsAsyncStreaming(providerSetting: requestProvider) {
                return PreparedStepRequest(providerSetting: requestProvider, params: requestParams, mode: .macOSAsyncStreaming)
            }
        }
        #endif
        if let google = providerSetting as? ProviderSetting.Google,
           IOSGeminiProviderResolver.supportsChat(google) {
            return PreparedStepRequest(providerSetting: providerSetting, params: params, mode: .gemini)
        }
        guard let streaming = provider as? IOSAgentStreamingProvider else {
            return PreparedStepRequest(providerSetting: providerSetting, params: params, mode: .blocking)
        }
        let (requestProvider, requestParams) = try await streaming.prepareRequest(
            providerSetting: providerSetting,
            params: params
        )
        guard streaming.supportsStreaming(providerSetting: requestProvider) else {
            // Preserve the provider's blocking fallback contract: it receives
            // the original pair, exactly as before request snapshots existed.
            return PreparedStepRequest(providerSetting: providerSetting, params: params, mode: .blocking)
        }
        return PreparedStepRequest(providerSetting: requestProvider, params: requestParams, mode: .streaming)
    }

    private static func deliverAssistantSnapshotIfDue(
        state: StreamStepState,
        hook: (@Sendable (UIMessage) -> Void)?
    ) {
        guard let hook else { return }
        state.publishAssistantSnapshot(hook: hook, minimumInterval: assistantSnapshotPublishInterval)
    }

    /// Streams one model turn, accumulating chunks via the shared (500-fixed)
    /// MessageStreamAccumulator and surfacing the accumulating assistant text to
    /// [onAssistantText] token-by-token. Returns a MessageChunk wrapping the final
    /// assistant message so the rest of the loop stays unchanged.
    ///
    /// - Parameter citationTracker: P2-c. When non-nil, every incoming chunk is
    ///   passed through `IOSMemoryCitationTracker.stripped` BEFORE the
    ///   accumulator sees it (same semantics as the foreground sink: only
    ///   assistant Text deltas are stripped; tool output / harness text never
    ///   is), so the terminal snapshot carries no `<amber-mem-cite>` markers.
    ///   Default nil keeps every existing caller (SubAgent, Novel) byte-identical.
    func streamStep(
        request: PreparedStepRequest,
        messages: [UIMessage],
        citationTracker: IOSMemoryCitationTracker?,
        onAssistantStage: (@Sendable (AgentActivityStage) -> Void)?,
        onAssistantText: (@Sendable (String) -> Void)?,
        onAssistantReasoning: (@Sendable (String) -> Void)?,
        onAssistantMessageSnapshot: (@Sendable (UIMessage) -> Void)?
    ) async throws -> MessageChunk {
        // Register only memory ids carried by this exact provider request. The
        // tracker reads request metadata and successful memory_tool outputs;
        // ordinary system/user text is never treated as an authorization source.
        citationTracker?.allowCitationIds(from: messages)
        let messages = try await OutboundMedia.generatedImages(messages, model: request.params.model)
        switch request.mode {
        #if os(iOS)
        case .grokWeb:
            guard let openAI = request.providerSetting as? ProviderSetting.OpenAI else {
                throw NSError(domain: "IOSAgentToolEngine.PreparedRequest", code: 1)
            }
            let providerKey = IOSGrokWebProviderResolver.providerKey(openAI)
            return try await streamNativeStep(
                params: request.params,
                messages: messages,
                citationTracker: citationTracker,
                onAssistantStage: onAssistantStage,
                onAssistantText: onAssistantText,
                onAssistantReasoning: onAssistantReasoning,
                onAssistantMessageSnapshot: onAssistantMessageSnapshot
            ) { boxedMessages, params, onChunk in
                try await IOSGrokWebClient(providerId: providerKey).streamText(
                    messages: boxedMessages,
                    params: params,
                    onChunk: onChunk
                )
            }
        #endif
        #if os(macOS)
        case .macOSAsyncStreaming:
            guard let asyncProvider = provider as? MacOSAsyncStreamingProvider else {
                throw NSError(domain: "IOSAgentToolEngine.PreparedRequest", code: 2)
            }
            return try await streamNativeStep(
                params: request.params,
                messages: messages,
                citationTracker: citationTracker,
                onAssistantStage: onAssistantStage,
                onAssistantText: onAssistantText,
                onAssistantReasoning: onAssistantReasoning,
                onAssistantMessageSnapshot: onAssistantMessageSnapshot
            ) { boxedMessages, params, onChunk in
                try await asyncProvider.streamTextAsync(
                    providerSetting: request.providerSetting,
                    messages: UncheckedUIMessageBox(boxedMessages),
                    params: params,
                    onChunk: onChunk
                )
            }
        #endif
        case .gemini:
            guard let google = request.providerSetting as? ProviderSetting.Google else {
                throw NSError(domain: "IOSAgentToolEngine.PreparedRequest", code: 2)
            }
            return try await streamNativeStep(
                params: request.params,
                messages: messages,
                citationTracker: citationTracker,
                onAssistantStage: onAssistantStage,
                onAssistantText: onAssistantText,
                onAssistantReasoning: onAssistantReasoning,
                onAssistantMessageSnapshot: onAssistantMessageSnapshot
            ) { boxedMessages, params, onChunk in
                try await IOSGeminiClient(provider: google).streamText(
                    messages: boxedMessages,
                    params: params,
                    onChunk: onChunk
                )
            }
        case .blocking:
            return try await Self.generatePreparedTextCancellably(
                provider: provider,
                providerSetting: request.providerSetting,
                messages: messages,
                params: request.params
            )
        case .streaming:
            break
        }
        #if os(iOS)
        return try await IOSMagpieGatewayRouter.routed(request.providerSetting) { routed in
            try await streamPreparedStep(
                request: PreparedStepRequest(providerSetting: routed, params: request.params, mode: .streaming),
                messages: messages, citationTracker: citationTracker,
                onAssistantStage: onAssistantStage, onAssistantText: onAssistantText,
                onAssistantReasoning: onAssistantReasoning, onAssistantMessageSnapshot: onAssistantMessageSnapshot
            )
        }
        #else
        // DesktopEngineTransport owns Magpie routing on macOS.
        return try await streamPreparedStep(
            request: request, messages: messages, citationTracker: citationTracker,
            onAssistantStage: onAssistantStage, onAssistantText: onAssistantText,
            onAssistantReasoning: onAssistantReasoning, onAssistantMessageSnapshot: onAssistantMessageSnapshot
        )
        #endif
    }

    private func streamPreparedStep(
        request: PreparedStepRequest,
        messages: [UIMessage],
        citationTracker: IOSMemoryCitationTracker?,
        onAssistantStage: (@Sendable (AgentActivityStage) -> Void)?,
        onAssistantText: (@Sendable (String) -> Void)?,
        onAssistantReasoning: (@Sendable (String) -> Void)?,
        onAssistantMessageSnapshot: (@Sendable (UIMessage) -> Void)?
    ) async throws -> MessageChunk {
        let streaming = provider as! IOSAgentStreamingProvider
        let state = Self.makeStepState()
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MessageChunk, Error>) in
                    state.install(continuation: continuation)
                    guard !Task.isCancelled else {
                        state.cancel()
                        return
                    }
                    let job = streaming.streamText(
                        providerSetting: request.providerSetting,
                        messages: messages,
                        params: request.params,
                        onChunk: { chunk in
                            Self.processStreamChunk(
                                chunk,
                                state: state,
                                citationTracker: citationTracker,
                                onAssistantStage: onAssistantStage,
                                onAssistantText: onAssistantText,
                                onAssistantReasoning: onAssistantReasoning,
                                onAssistantMessageSnapshot: onAssistantMessageSnapshot
                            )
                        },
                        onComplete: {
                            state.resume(returning: Self.makeTerminalChunk(state: state, model: ""))
                        },
                        onError: { error in
                            state.resume(throwing: NSError(
                                domain: "AmberAgent.SubAgentStream",
                                code: 1,
                                userInfo: [NSLocalizedDescriptionKey: error.message ?? "stream failed"]
                            ))
                        }
                    )
                    state.install(job: job)
                }
            } onCancel: {
                state.cancel()
            }
        } catch {
            state.cancel()
            throw StreamStepFailure(underlying: error, assistant: state.assistantSnapshot())
        }
    }

    private struct UncheckedMessageChunkBox: @unchecked Sendable {
        let value: MessageChunk
    }

    private func streamNativeStep(
        params: TextGenerationParams,
        messages: [UIMessage],
        citationTracker: IOSMemoryCitationTracker?,
        onAssistantStage: (@Sendable (AgentActivityStage) -> Void)?,
        onAssistantText: (@Sendable (String) -> Void)?,
        onAssistantReasoning: (@Sendable (String) -> Void)?,
        onAssistantMessageSnapshot: (@Sendable (UIMessage) -> Void)?,
        run: @escaping @MainActor ([UIMessage], TextGenerationParams, @escaping @Sendable (MessageChunk) -> Void) async throws -> Void
    ) async throws -> MessageChunk {
        let state = Self.makeStepState()
        let boxed = UncheckedUIMessageBox(messages)
        // Offload per-chunk KMP accumulation & citation stripping off @MainActor while preserving strict FIFO order.
        let chunkQueue = DispatchQueue(label: "app.amber.ios.native-stream-step", qos: .userInitiated)
        let task = Task { @MainActor in
            try await run(boxed.value, params) { chunk in
                let chunkBox = UncheckedMessageChunkBox(value: chunk)
                chunkQueue.async {
                    Self.processStreamChunk(
                        chunkBox.value,
                        state: state,
                        citationTracker: citationTracker,
                        onAssistantStage: onAssistantStage,
                        onAssistantText: onAssistantText,
                        onAssistantReasoning: onAssistantReasoning,
                        onAssistantMessageSnapshot: onAssistantMessageSnapshot
                    )
                }
            }
        }
        let completion = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            chunkQueue.async { state.cancel() }
            task.cancel()
        }
        // The provider may fail immediately after handing over its final partial chunk.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            chunkQueue.async { continuation.resume() }
        }
        state.finishWithoutContinuation()
        if Task.isCancelled {
            throw StreamStepFailure(underlying: CancellationError(), assistant: state.assistantSnapshot())
        }
        if case .failure(let error) = completion {
            throw StreamStepFailure(underlying: error, assistant: state.assistantSnapshot())
        }
        return Self.makeTerminalChunk(state: state, model: params.model.modelId)
    }

    private static func makeStepState() -> StreamStepState {
        // Seed with a single NON-assistant placeholder so the streamed turn
        // forms exactly one fresh assistant message (returned as `.last`).
        let seed = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.user,
            parts: [],
            annotations: [],
            createdAt: IOSAgentToolEngine.nowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        return StreamStepState(accumulator: MessageStreamAccumulator(initialMessages: [seed], model: nil))
    }

    private static func processStreamChunk(
        _ chunk: MessageChunk,
        state: StreamStepState,
        citationTracker: IOSMemoryCitationTracker?,
        onAssistantStage: (@Sendable (AgentActivityStage) -> Void)?,
        onAssistantText: (@Sendable (String) -> Void)?,
        onAssistantReasoning: (@Sendable (String) -> Void)?,
        onAssistantMessageSnapshot: (@Sendable (UIMessage) -> Void)?
    ) {
        guard let strippedChunk = state.append(chunk, tracker: citationTracker) else { return }
        let update = state.appendAssistantDelta(
            from: strippedChunk,
            collectText: onAssistantText != nil,
            collectReasoning: onAssistantReasoning != nil
        )
        if let stage = update.stage { onAssistantStage?(stage) }
        if let reasoning = update.reasoning { onAssistantReasoning?(reasoning) }
        if let text = update.text { onAssistantText?(text) }
        deliverAssistantSnapshotIfDue(state: state, hook: onAssistantMessageSnapshot)
    }

    private static func makeTerminalChunk(state: StreamStepState, model: String) -> MessageChunk {
        let last = state.assistantSnapshot()
        let finalMessage: UIMessage
        if let last, last.role == MessageRole.assistant {
            if last.finishedAt == nil {
                finalMessage = UIMessage(
                    id: last.id,
                    role: last.role,
                    parts: last.parts,
                    annotations: last.annotations,
                    createdAt: last.createdAt,
                    finishedAt: IOSAgentToolEngine.nowLocalDateTime(),
                    modelId: last.modelId,
                    usage: last.usage,
                    translation: last.translation
                )
            } else {
                finalMessage = last
            }
        } else {
            finalMessage = emptyAssistant()
        }
        return MessageChunk(
            id: "",
            model: model,
            choices: [UIMessageChoice(
                index: 0,
                delta: nil,
                message: finalMessage,
                finishReason: state.terminalFinishReason() ?? "stop"
            )],
            usage: nil
        )
    }

    private static func emptyAssistant() -> UIMessage {
        UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [],
            annotations: [],
            createdAt: IOSAgentToolEngine.nowLocalDateTime(),
            finishedAt: IOSAgentToolEngine.nowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
    }

    // Background text requests never upload generated previews. Foreground blocking
    // steps already projected their messages for the selected model in streamStep.
    static func generateTextCancellably(
        provider: any IOSAgentTextProvider,
        providerSetting: ProviderSetting,
        messages: [UIMessage],
        params: TextGenerationParams
    ) async throws -> MessageChunk {
        let input = try await OutboundMedia.generatedImages(messages, vision: false)
        return try await generatePreparedTextCancellably(
            provider: provider, providerSetting: providerSetting, messages: input, params: params
        )
    }

    /// Races a blocking `IOSAgentTextProvider.generateText` call against Swift Task
    /// cancellation so KMP suspend bridges (which ignore Swift cancellation) cannot
    /// stall cancellation until network timeout.
    private static func generatePreparedTextCancellably(
        provider: any IOSAgentTextProvider,
        providerSetting: ProviderSetting,
        messages: [UIMessage],
        params: TextGenerationParams
    ) async throws -> MessageChunk {
        try Task.checkCancellation()
        final class BlockingBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<MessageChunk, Error>?
            private var task: Task<Void, Never>?
            private var cancelled = false

            // Install the waiter before starting the provider. A synchronous
            // provider can otherwise finish before there's anyone to resume.
            func start(_ waiter: CheckedContinuation<MessageChunk, Error>, operation: () -> Task<Void, Never>) {
                let started = lock.withLock {
                    guard !cancelled else { return false }
                    continuation = waiter
                    task = operation()
                    return true
                }
                if !started { waiter.resume(throwing: CancellationError()) }
            }

            func finish(_ result: sending Result<MessageChunk, Error>) {
                let waiter = lock.withLock {
                    defer { continuation = nil; task = nil }
                    return continuation
                }
                waiter?.resume(with: result)
            }

            func cancel() {
                let (waiter, worker) = lock.withLock {
                    cancelled = true
                    defer { continuation = nil; task = nil }
                    return (continuation, task)
                }
                waiter?.resume(throwing: CancellationError())
                worker?.cancel()
            }
        }
        let box = BlockingBox()
        let boxedSetting = UncheckedProviderSettingBox(providerSetting)
        let boxedMessages = UncheckedUIMessageBox(messages)
        let boxedParams = UncheckedTextGenerationParamsBox(params)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.start(continuation) {
                    Task {
                        do {
                            try Task.checkCancellation()
                            let chunk = try await provider.generateText(
                                providerSetting: boxedSetting.value,
                                messages: boxedMessages.value,
                                params: boxedParams.value
                            )
                            box.finish(.success(chunk))
                        } catch {
                            box.finish(.failure(error))
                        }
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    private struct UncheckedProviderSettingBox: @unchecked Sendable {
        let value: ProviderSetting
        init(_ value: ProviderSetting) { self.value = value }
    }

    private struct UncheckedTextGenerationParamsBox: @unchecked Sendable {
        let value: TextGenerationParams
        init(_ value: TextGenerationParams) { self.value = value }
    }

}

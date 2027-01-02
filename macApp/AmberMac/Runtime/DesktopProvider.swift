import Foundation
@preconcurrency import Shared

@MainActor final class DesktopKMPProvider: DesktopTextProvider {
    var supportsDeferredCredentialLoading: Bool { true }
    private let openAI = OpenAIKmpProvider()
    private let claude = ClaudeKmpProvider()
    private let settings: DesktopSettings?
    #if DEBUG
    var testStreamingProvider: (any IOSAgentTextProvider & IOSAgentStreamingProvider)?
    #endif

    init(settings: DesktopSettings? = nil) { self.settings = settings }

    func userMessage(id: UUID, text: String, attachments: [DesktopMessageAttachment]) throws -> DesktopMessage {
        try DesktopJSON.decode(DesktopMessage.self, from: DesktopProviderBridge.shared.userMessage(
            id: id.uuidString, text: text, attachmentsJSON: DesktopJSON.encode(attachments)))
    }

    private struct PreparedKMPRequest: @unchecked Sendable {
        let params: TextGenerationParams
        let input: [UIMessage]
        let apiKey: String
    }

    nonisolated static func validateLoadedAPIKey(_ key: String, for configuration: DesktopProviderConfiguration) throws {
        if configuration.usesMagpie {
            do {
                _ = try DesktopMagpieRoutes(configuration, key: key)
            } catch {
                throw DesktopPreflightCredentialError(message: error.localizedDescription)
            }
        } else if configuration.authMode == .apiKey, key.isEmpty, !configuration.baseURL.hasPrefix("http://") {
            throw DesktopPreflightCredentialError(message: "请先在服务商设置中填写 API Key。本机模型可留空。")
        }
    }

    func start(configuration: DesktopProviderConfiguration, apiKey: String,
        messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
        try start(configuration: configuration, apiKey: apiKey, messages: messages, responseID: responseID, loadAPIKey: nil)
    }

    func start(configuration: DesktopProviderConfiguration, apiKey: String,
        messages: [DesktopMessage], responseID: UUID, context: DesktopRunContext) throws -> DesktopGeneration {
        guard context.autonomous == nil else { throw CancellationError() }
        return try start(configuration: configuration, apiKey: apiKey, messages: messages, responseID: responseID, loadAPIKey: context.loadAPIKey)
    }

    private func start(configuration: DesktopProviderConfiguration, apiKey: String,
        messages: [DesktopMessage], responseID: UUID, loadAPIKey: (@Sendable () throws -> String)?) throws -> DesktopGeneration {
        guard !messages.isEmpty else { throw DesktopRuntimeError.message("请先提供用户消息再开始生成。") }
        guard let model = configuration.selectedModel else { throw DesktopRuntimeError.message("请先选择已启用的模型。") }
        let bridge = DesktopProviderBridge.shared
        let prepareRequest: @Sendable () async throws -> PreparedKMPRequest = {
            let worker = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                let resolvedKey: String
                if let loadAPIKey {
                    resolvedKey = try loadAPIKey()
                    try Self.validateLoadedAPIKey(resolvedKey, for: configuration)
                } else {
                    resolvedKey = apiKey
                }
                try Task.checkCancellation()
                let b = DesktopProviderBridge.shared
                let params = try b.paramsFromJSON(json: DesktopJSON.encode(model))
                try Task.checkCancellation()
                let input = try b.messages(json: DesktopJSON.encode(messages))
                return PreparedKMPRequest(params: params, input: input, apiKey: resolvedKey)
            }
            return try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
        }
        let run = DesktopGeneration()
        if configuration.authMode == .codexOAuth {
            let accumulatorSlot = DesktopKMPAccumulatorSlot()
            let task = Task {
                do {
                    let prepared = try await prepareRequest()
                    try Task.checkCancellation()
                    let providerID = configuration.id.uuidString.lowercased()
                    let token = try await IOSCodexOAuthClient(providerId: providerID).getValidAccessToken()
                    try Task.checkCancellation()
                    let provider = try bridge.configurationWithAuth(kind: "responses", id: configuration.id.uuidString,
                        name: configuration.name, baseUrl: IOSCodexOAuthConstants.codexBackendBaseUrl,
                        apiKey: token, authMode: configuration.authMode.rawValue)
                    let codexParams = bridge.withCodexHeaders(params: prepared.params,
                        accountID: IOSCodexAuthStore.load(providerId: providerID)?.accountId,
                        originator: IOSCodexOAuthConstants.originator)
                    try await self.startKMP(provider: provider, messages: prepared.input, params: codexParams, responseID: responseID, run: run, accumulatorSlot: accumulatorSlot)
                } catch is CancellationError {
                    _ = accumulatorSlot.flushAndStop()
                    run.yield(.cancelled)
                } catch {
                    _ = accumulatorSlot.flushAndStop()
                    Self.publishFailure(error.localizedDescription, run: run)
                }
            }
            run.installCancellation({ task.cancel() }, flushBeforeCancellation: { _ = accumulatorSlot.flushAndStop() })
            return run
        }
        if configuration.authMode == .chatgptSiwc {
            let accumulatorSlot = DesktopKMPAccumulatorSlot()
            let task = Task {
                do {
                    let prepared = try await prepareRequest()
                    try Task.checkCancellation()
                    let providerID = configuration.id.uuidString.lowercased()
                    let token = try await DesktopChatGPTSIWCClient(providerId: providerID).getValidAccessToken()
                    try Task.checkCancellation()
                    let provider = try bridge.configurationWithAuth(kind: "responses", id: configuration.id.uuidString,
                        name: configuration.name, baseUrl: DesktopChatGPTSIWCConstants.apiBaseURL,
                        apiKey: token, authMode: configuration.authMode.rawValue)
                    try await self.startKMP(provider: provider, messages: prepared.input, params: prepared.params, responseID: responseID, run: run, accumulatorSlot: accumulatorSlot)
                } catch is CancellationError {
                    _ = accumulatorSlot.flushAndStop()
                    run.yield(.cancelled)
                } catch let siwcError as DesktopSIWCError {
                    _ = accumulatorSlot.flushAndStop()
                    run.yield(.failed(siwcError.localizedDescription))
                } catch {
                    _ = accumulatorSlot.flushAndStop()
                    Self.publishFailure(error.localizedDescription, run: run)
                }
            }
            run.installCancellation({ task.cancel() }, flushBeforeCancellation: { _ = accumulatorSlot.flushAndStop() })
            return run
        }
        if configuration.authMode == .grokOAuth {
            let accumulatorSlot = DesktopKMPAccumulatorSlot()
            let task = Task {
                do {
                    let prepared = try await prepareRequest()
                    try Task.checkCancellation()
                    let providerID = configuration.id.uuidString.lowercased()
                    guard IOSGrokOAuthAuthStore.load(providerId: providerID) != nil else { throw IOSGrokWebError.notSignedIn }
                    let provider = try await IOSGrokWebProviderResolver.resolved(try bridge.configurationWithAuth(
                        kind: configuration.kind.rawValue, id: configuration.id.uuidString, name: configuration.name,
                        baseUrl: IOSGrokOAuthConstants.cliProxyBaseUrl, apiKey: "", authMode: configuration.authMode.rawValue))
                    try Task.checkCancellation()
                    try await self.startKMP(provider: provider, messages: prepared.input,
                        params: IOSGrokWebProviderResolver.augmentParamsForGrok(prepared.params, provider: provider),
                        responseID: responseID, run: run, accumulatorSlot: accumulatorSlot)
                } catch is CancellationError {
                    _ = accumulatorSlot.flushAndStop()
                    run.yield(.cancelled)
                } catch {
                    _ = accumulatorSlot.flushAndStop()
                    Self.publishFailure(error.localizedDescription, run: run)
                }
            }
            run.installCancellation({ task.cancel() }, flushBeforeCancellation: { _ = accumulatorSlot.flushAndStop() })
            return run
        }
        let accumulatorSlot = DesktopKMPAccumulatorSlot()
        let task = Task {
            do {
                let prepared = try await prepareRequest()
                try Task.checkCancellation()
                let routes = configuration.usesMagpie ? try DesktopMagpieRoutes(configuration, key: prepared.apiKey) : nil
                let provider = try bridge.configurationWithAuth(kind: configuration.kind.rawValue,
                    id: configuration.id.uuidString, name: configuration.name,
                    baseUrl: configuration.baseURL, apiKey: prepared.apiKey, authMode: configuration.authMode.rawValue)
                // Claude sends `cache_control` only when the provider setting asks for it; the prefix is stable per turn
                // (see DesktopContextBudget.prefixFingerprint) so it can be reused.
                if let claude = provider as? ProviderSetting.Claude, configuration.kind == .claude {
                    claude.promptCaching = configuration.promptCaching
                }
                if let google = provider as? ProviderSetting.Google {
                    let acc = DesktopKMPAccumulator(messages: prepared.input, model: prepared.params.model, responseID: responseID, run: run)
                    accumulatorSlot.install(acc)
                    if Task.isCancelled {
                        _ = accumulatorSlot.flushAndStop()
                        run.yield(.cancelled)
                        return
                    }
                    let preparedInput = try await Self.prepareInput(prepared.input, model: prepared.params.model, provider: provider,
                        localOnly: self.settings?.voiceSettings.mediaAsrMode == .localOnly)
                    try Task.checkCancellation()
                    let retryPolicy = self.settings?.modelNoResponseRetryPolicy ?? .default
                    let requestEpoch = run.beginModelRequest(trackMessageID: false)
                    defer { run.endModelRequest(epoch: requestEpoch) }
                    try await Self.streamGeminiWithNoResponseRetry(
                        google: google,
                        messages: preparedInput,
                        params: prepared.params,
                        policy: retryPolicy,
                        onFirstResponse: { run.noteModelRequestResponseReceived(epoch: requestEpoch) },
                        onRetry: { attempt, maxRetries in
                            run.noteModelRequestRetrying(attempt: attempt, maxRetries: maxRetries, epoch: requestEpoch)
                        },
                        onChunk: { acc.append($0) }
                    )
                    if accumulatorSlot.flushAndStop() { run.yield(.complete) }
                } else {
                    let target = try await routes?.provider(name: configuration.name) ?? provider
                    try await self.startKMP(provider: target, messages: prepared.input, params: prepared.params, responseID: responseID, run: run, accumulatorSlot: accumulatorSlot, magpie: routes)
                }
            } catch is CancellationError {
                _ = accumulatorSlot.flushAndStop()
                run.yield(.cancelled)
            } catch let credError as DesktopPreflightCredentialError {
                _ = accumulatorSlot.flushAndStop()
                run.failWithPreflightCredential(credError.message)
            } catch {
                _ = accumulatorSlot.flushAndStop()
                let status: Int?
                if case .httpStatus(let code, _) = error as? IOSGeminiError { status = code }
                else { status = nil }
                Self.publishFailure(error.localizedDescription, status: status, run: run)
            }
        }
        run.installCancellation({ task.cancel() }, flushBeforeCancellation: { _ = accumulatorSlot.flushAndStop() })
        return run
    }

    static func prepareInput(_ messages: [UIMessage], model: Model, provider: ProviderSetting, localOnly: Bool = false) async throws -> [UIMessage] {
        // KMP messages are immutable. The background preview pass creates request-only copies.
        nonisolated(unsafe) let input = try await OutboundMedia.prepare(messages, model: model, provider: provider, localOnly: localOnly)
        return try await OutboundMedia.generatedImages(input, model: model)
    }

    private func startKMP(provider: ProviderSetting, messages: [UIMessage], params: TextGenerationParams,
        responseID: UUID, run: DesktopGeneration, accumulatorSlot: DesktopKMPAccumulatorSlot, magpie: DesktopMagpieRoutes? = nil) async throws {
        let input = try await Self.prepareInput(messages, model: params.model, provider: provider,
            localOnly: settings?.voiceSettings.mediaAsrMode == .localOnly)
        try Task.checkCancellation()
        // Kotlin invokes these callbacks on its own threads; they must not inherit MainActor isolation.
        let accumulator = DesktopKMPAccumulator(messages: input, model: params.model, responseID: responseID, run: run)
        accumulatorSlot.install(accumulator)
        try Task.checkCancellation()
        let retryPolicy = settings?.modelNoResponseRetryPolicy ?? .default
        let requestEpoch = run.beginModelRequest(trackMessageID: false)
        let underlying: any IOSAgentTextProvider
        #if DEBUG
        underlying = testStreamingProvider ?? DesktopKMPSingleStreamAdapter(openAI: openAI, claude: claude, magpie: magpie)
        #else
        underlying = DesktopKMPSingleStreamAdapter(openAI: openAI, claude: claude, magpie: magpie)
        #endif
        let retryTransport = DesktopModelRequestRetryTransport(
            underlying: underlying,
            policy: retryPolicy,
            onFirstResponse: { run.noteModelRequestResponseReceived(epoch: requestEpoch) },
            onRetry: { attempt, maxRetries in
                run.noteModelRequestRetrying(attempt: attempt, maxRetries: maxRetries, epoch: requestEpoch)
            }
        )
        let siwc = (provider as? ProviderSetting.OpenAI)?.authMode == .chatgptSiwc
        do {
            try await retryTransport.streamTextAsync(
                providerSetting: provider,
                messages: UncheckedUIMessageBox(input),
                params: params,
                onChunk: { chunk in accumulator.append(chunk) }
            )
            run.endModelRequest(epoch: requestEpoch)
            if accumulatorSlot.flushAndStop() { run.yield(.complete) }
        } catch is CancellationError {
            run.endModelRequest(epoch: requestEpoch)
            _ = accumulatorSlot.flushAndStop()
            run.yield(.cancelled)
        } catch {
            run.endModelRequest(epoch: requestEpoch)
            _ = accumulatorSlot.flushAndStop()
            let message = error.localizedDescription
            let planError = siwc ? DesktopSIWCError.planError(in: message) : nil
            if let planError { run.yield(.failed(planError.localizedDescription)) }
            else { Self.publishFailure(message, run: run) }
        }
    }

    private static func streamGeminiWithNoResponseRetry(
        google: ProviderSetting.Google,
        messages: [UIMessage],
        params: TextGenerationParams,
        policy: DesktopModelNoResponseRetryPolicy,
        onFirstResponse: @escaping @Sendable () -> Void,
        onRetry: @escaping @Sendable (Int, Int) -> Void,
        onChunk: @escaping @Sendable (MessageChunk) -> Void
    ) async throws {
        let retryTransport = DesktopModelRequestRetryTransport(
            underlying: DesktopEngineTransport(),
            policy: policy,
            onFirstResponse: onFirstResponse,
            onRetry: onRetry
        )
        try await retryTransport.streamTextAsync(
            providerSetting: google,
            messages: UncheckedUIMessageBox(messages),
            params: params,
            onChunk: onChunk
        )
    }

    nonisolated private static func publishFailure(_ raw: String, status: Int? = nil, run: DesktopGeneration) {
        if let failure = DesktopProviderFailure.classify(raw, status: status) {
            run.failWithProviderFailure(failure)
        } else {
            run.yield(.failed(failureMessage(raw, status: status)))
        }
    }

    nonisolated private static func failureMessage(_ raw: String, status: Int?) -> String {
        // Provider bodies can echo credentials; present classified status, never raw bodies.
        switch status ?? DesktopProviderFailure.transportStatus(in: raw) {
        case 401, 403: return "服务商拒绝认证，请检查 API Key 与账号权限后重试。"
        case 404: return "服务商未找到模型或 API 路径，请检查地址与 Model ID。"
        default: break
        }
        if DesktopContextBudget.isContextOverflow(raw) {
            return "本轮内容超出模型上下文窗口。Amber 已省略最早的部分消息并把摘要保留在上下文面板；仍失败时请先「压缩上下文」或换用更大窗口的模型。"
        }
        return "生成失败，请检查网络、API 地址与模型设置，然后重试。已收到的内容已保留。"
    }
}

private struct DesktopKMPSingleStreamAdapter: IOSAgentTextProvider, IOSAgentStreamingProvider {
    let openAI: OpenAIKmpProvider
    let claude: ClaudeKmpProvider
    let magpie: DesktopMagpieRoutes?

    func generateText(providerSetting: ProviderSetting, messages: [UIMessage], params: TextGenerationParams) async throws -> MessageChunk {
        throw DesktopRuntimeError.message("仅支持流式路径。")
    }

    func streamText(
        providerSetting: ProviderSetting,
        messages: [UIMessage],
        params: TextGenerationParams,
        onChunk: @escaping @Sendable (MessageChunk) -> Void,
        onComplete: @escaping @Sendable () -> Void,
        onError: @escaping @Sendable (KotlinThrowable) -> Void
    ) -> Kotlinx_coroutines_coreJob? {
        let job: Kotlinx_coroutines_coreJob?
        if let value = providerSetting as? ProviderSetting.OpenAI {
            let stream = magpie.map { $0.transport().streamTextCancellable } ?? openAI.streamTextCancellable
            job = stream(value, messages, params, onChunk, onComplete, onError)
        } else if let value = providerSetting as? ProviderSetting.Claude {
            job = claude.streamTextCancellable(
                providerSetting: value, messages: messages, params: params,
                onChunk: onChunk, onComplete: onComplete, onError: onError
            )
        } else {
            onError(KotlinThrowable(message: "此服务商协议尚未接入桌面版。"))
            return nil
        }
        return job
    }
}

final class DesktopKMPAccumulatorSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var accumulator: DesktopKMPAccumulator?
    private var flushedBeforeInstall = false

    func install(_ accumulator: DesktopKMPAccumulator) {
        let shouldFlushImmediately = lock.withLock { () -> Bool in
            self.accumulator = accumulator
            return flushedBeforeInstall
        }
        if shouldFlushImmediately {
            _ = accumulator.flushAndStop()
        }
    }

    @discardableResult
    func flushAndStop() -> Bool {
        let current = lock.withLock { () -> DesktopKMPAccumulator? in
            flushedBeforeInstall = true
            return accumulator
        }
        return current?.flushAndStop() ?? true
    }
}

final class DesktopKMPAccumulator: @unchecked Sendable {
    private static let publishIntervalNanoseconds: UInt64 = 33_000_000
    private let lock = NSLock()
    private let accumulator: MessageStreamAccumulator
    private let run: DesktopGeneration
    private let responseID: UUID
    private let timerQueue = DispatchQueue(label: "app.amber.mac.kmp-snapshot", qos: .userInitiated)
    private var timer: DispatchWorkItem?
    private var dirty = false
    private var stopped = false
    private var lastPublishedUptime: UInt64?

    init(messages: [UIMessage], model: Model, responseID: UUID, run: DesktopGeneration) {
        accumulator = MessageStreamAccumulator(initialMessages: messages, model: model)
        self.run = run
        self.responseID = responseID
    }

    func append(_ chunk: MessageChunk) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        accumulator.append(chunk: chunk)
        dirty = true
        let now = DispatchTime.now().uptimeNanoseconds
        scheduleFlushLocked(now: now, lastPublishedUptime: lastPublishedUptime)
        lock.unlock()
    }

    @discardableResult
    func flushAndStop() -> Bool {
        lock.lock()
        stopped = true
        timer?.cancel()
        timer = nil
        lock.unlock()
        return timerQueue.sync { publishCurrent() }
    }

    private func scheduleFlushLocked(now: UInt64, lastPublishedUptime: UInt64?) {
        guard timer == nil, !stopped else { return }
        let elapsed = lastPublishedUptime.map { now >= $0 ? now - $0 : 0 } ?? Self.publishIntervalNanoseconds
        let delay = Self.publishIntervalNanoseconds - min(Self.publishIntervalNanoseconds, elapsed)
        let work = DispatchWorkItem { [weak self] in _ = self?.publishCurrent() }
        timer = work
        timerQueue.asyncAfter(deadline: .now() + .nanoseconds(Int(delay)), execute: work)
    }

    @discardableResult
    private func publishCurrent() -> Bool {
        lock.lock()
        timer?.cancel()
        timer = nil
        guard dirty else {
            lock.unlock()
            return true
        }
        dirty = false
        lastPublishedUptime = DispatchTime.now().uptimeNanoseconds
        let input = Array(accumulator.snapshot().suffix(1))
        lock.unlock()
        do {
            let json = try DesktopProviderBridge.shared.snapshot(messages: input, assistantId: responseID.uuidString)
            let messages = try DesktopJSON.decode([DesktopMessage].self, from: json)
            if let last = messages.last, last.role == .assistant {
                run.yield(.snapshot(text: last.text, reasoning: last.reasoning,
                    canonicalJSON: last.canonicalJSON, unsupportedPartCount: last.unsupportedPartCount, tools: last.tools))
            }
            return true
        } catch {
            run.yield(.failed("无法读取服务商返回的消息，请重试。"))
            return false
        }
    }
}

extension DesktopMagpieRoutes {
    func provider(name: String) async throws -> ProviderSetting {
        let node = try await DesktopMagpieGatewayRouter.shared.resolve(self).node
        try Task.checkCancellation()
        return try DesktopProviderBridge.shared.configurationWithAuth(kind: "openai", id: id.uuidString,
            name: name, baseUrl: node.base, apiKey: key, authMode: "apiKey")
    }

    func transport() -> DesktopMagpieOpenAI {
        DesktopMagpieOpenAI { @Sendable base, resume in
            let callback = RetryCallback(resume: resume)
            Task { @MainActor in
                let router = DesktopMagpieGatewayRouter.shared
                router.failed(base, id: id)
                let next = try? await router.resolve(self, after: base).node.base
                _ = callback.resume(next)
            }
        }
    }

    // Kotlin's cancellable continuation is thread-safe but the generated block lacks Sendable.
    private struct RetryCallback: @unchecked Sendable {
        let resume: (String?) -> KotlinUnit
    }
}

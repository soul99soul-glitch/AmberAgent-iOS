import Foundation
@preconcurrency import Shared

final class ChatKernelDurableTextProvider: IOSAgentTextProvider, IOSAgentStreamingProvider, @unchecked Sendable {
    struct ResponseCursor: Sendable {
        let responseId: String
        let sequenceNumber: Int64
    }

    private let base = OpenAIKmpProviderAdapter()
    private let onCheckpoint: @Sendable (String, Int64, UUID) -> Void
    private let onDurableDisconnect: @Sendable (String, UUID, ResponseCursor) -> Void
    private let lock = NSLock()
    private var activeJob: Kotlinx_coroutines_coreJob?
    private var activeOnError: (@Sendable (KotlinThrowable) -> Void)?
    private var latestCheckpoint: ResponseCursor?
    private var requestToken = UUID()

    init(
        onCheckpoint: @escaping @Sendable (String, Int64, UUID) -> Void,
        onDurableDisconnect: @escaping @Sendable (String, UUID, ResponseCursor) -> Void
    ) {
        self.onCheckpoint = onCheckpoint
        self.onDurableDisconnect = onDurableDisconnect
    }

    func generateText(
        providerSetting: ProviderSetting,
        messages: [UIMessage],
        params: TextGenerationParams
    ) async throws -> MessageChunk {
        try await base.generateText(
            providerSetting: providerSetting,
            messages: messages,
            params: params
        )
    }

    func prepareRequest(
        providerSetting: ProviderSetting,
        params: TextGenerationParams
    ) async throws -> (ProviderSetting, TextGenerationParams) {
        try await base.prepareRequest(providerSetting: providerSetting, params: params)
    }

    func supportsStreaming(providerSetting: ProviderSetting) -> Bool {
        if let openAI = providerSetting as? ProviderSetting.OpenAI,
           Self.usesBackgroundResponses(openAI) {
            return true
        }
        return base.supportsStreaming(providerSetting: providerSetting)
    }

    func streamText(
        providerSetting: ProviderSetting,
        messages: [UIMessage],
        params: TextGenerationParams,
        onChunk: @escaping @Sendable (MessageChunk) -> Void,
        onComplete: @escaping @Sendable () -> Void,
        onError: @escaping @Sendable (KotlinThrowable) -> Void
    ) -> Kotlinx_coroutines_coreJob? {
        guard let openAI = providerSetting as? ProviderSetting.OpenAI,
              Self.usesBackgroundResponses(openAI) else {
            return base.streamText(
                providerSetting: providerSetting,
                messages: messages,
                params: params,
                onChunk: onChunk,
                onComplete: onComplete,
                onError: onError
            )
        }

        lock.lock()
        latestCheckpoint = nil
        let token = UUID()
        requestToken = token
        activeOnError = onError
        lock.unlock()
        do {
            let job = try IOSSharedKmpProviders.openAIBackgroundTransport.startBackground(
                providerSetting: openAI,
                messages: messages,
                params: params,
                onChunk: onChunk,
                onCheckpoint: { [weak self] responseId, sequenceNumber in
                    guard let self else { return }
                    guard self.lock.withLock({
                        guard self.requestToken == token else { return false }
                        self.latestCheckpoint = ResponseCursor(
                            responseId: responseId, sequenceNumber: sequenceNumber.int64Value
                        )
                        return true
                    }) else { return }
                    self.onCheckpoint(responseId, sequenceNumber.int64Value, token)
                },
                onComplete: { [weak self] in
                    self?.clearActiveJob(token: token)
                    onComplete()
                },
                onDisconnected: { [weak self] error in
                    guard let self else { return }
                    let checkpoint = self.lock.withLock {
                        self.requestToken == token ? self.latestCheckpoint : nil
                    }
                    if let checkpoint {
                        self.onDurableDisconnect(error.message ?? String(describing: error), token, checkpoint)
                    } else {
                        self.clearActiveJob(token: token)
                        onError(KotlinThrowable(message: error.message ?? String(describing: error)))
                    }
                },
                onFailure: { [weak self] error in
                    self?.clearActiveJob(token: token)
                    onError(KotlinThrowable(message: error.message ?? String(describing: error)))
                }
            )
            lock.lock()
            if requestToken == token { activeJob = job }
            lock.unlock()
            return job
        } catch {
            clearActiveJob(token: token)
            onError(KotlinThrowable(message: (error as NSError).localizedDescription))
            return nil
        }
    }

#if DEBUG
    var requestTokenForTesting: UUID { lock.withLock { requestToken } }
#endif

    func isCurrentRequest(_ token: UUID) -> Bool {
        lock.withLock { requestToken == token }
    }

    var latestResponseId: String? {
        lock.withLock { latestCheckpoint?.responseId }
    }

    func invalidateCompletedRequest() {
        lock.withLock {
            requestToken = UUID()
            latestCheckpoint = nil
        }
    }

    func cancelLocalStream() {
        lock.lock()
        let job = activeJob
        activeJob = nil
        activeOnError = nil
        lock.unlock()
        job?.cancel(cause: nil)
    }

    /// 服务端已有 checkpoint、但本地持久化/接管失败时，必须恢复 Engine 的
    /// continuation；否则 provider 已断线而 Host 又没有后台 owner，run 会挂住。
    func failLocalStream(message: String) {
        lock.lock()
        let job = activeJob
        let onError = activeOnError
        activeJob = nil
        activeOnError = nil
        lock.unlock()
        job?.cancel(cause: nil)
        onError?(KotlinThrowable(message: message))
    }

    private func clearActiveJob(token: UUID) {
        lock.withLock {
            guard requestToken == token else { return }
            activeJob = nil
            activeOnError = nil
        }
    }

    private static func usesBackgroundResponses(_ provider: ProviderSetting.OpenAI) -> Bool {
        guard provider.useResponseApi,
              provider.authMode != OpenAIAuthMode.codexOauth,
              provider.authMode != OpenAIAuthMode.chatgptSiwc,
              let url = URL(string: provider.baseUrl),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "api.openai.com",
              url.port == nil,
              url.user == nil,
              url.password == nil else {
            return false
        }
        return true
    }
}

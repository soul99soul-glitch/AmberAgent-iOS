import Foundation
@preconcurrency import Shared

@MainActor final class DesktopKMPProvider: DesktopTextProvider {
    private let openAI = OpenAIKmpProvider()
    private let claude = ClaudeKmpProvider()

    func userMessage(id: UUID, text: String, attachments: [DesktopMessageAttachment]) throws -> DesktopMessage {
        try DesktopJSON.decode(DesktopMessage.self, from: DesktopProviderBridge.shared.userMessage(
            id: id.uuidString, text: text, attachmentsJSON: DesktopJSON.encode(attachments)))
    }

    func start(configuration: DesktopProviderConfiguration, apiKey: String,
        messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
        guard !messages.isEmpty else { throw DesktopRuntimeError.message("请先提供用户消息再开始生成。") }
        guard let model = configuration.selectedModel else { throw DesktopRuntimeError.message("请先选择已启用的模型。") }
        let bridge = DesktopProviderBridge.shared
        let params = try bridge.paramsFromJSON(json: DesktopJSON.encode(model))
        let input = try bridge.messages(json: DesktopJSON.encode(messages))
        let run = DesktopGeneration()
        if configuration.authMode == .codexOAuth {
            let task = Task {
                do {
                    let providerID = configuration.id.uuidString.lowercased()
                    let token = try await IOSCodexOAuthClient(providerId: providerID).getValidAccessToken()
                    try Task.checkCancellation()
                    let provider = try bridge.configurationWithAuth(kind: "responses", id: configuration.id.uuidString,
                        name: configuration.name, baseUrl: IOSCodexOAuthConstants.codexBackendBaseUrl,
                        apiKey: token, authMode: configuration.authMode.rawValue)
                    let codexParams = bridge.withCodexHeaders(params: params,
                        accountID: IOSCodexAuthStore.load(providerId: providerID)?.accountId,
                        originator: IOSCodexOAuthConstants.originator)
                    try self.startKMP(provider: provider, messages: input, params: codexParams, responseID: responseID, run: run)
                } catch is CancellationError { run.yield(.cancelled) }
                catch { Self.publishFailure(error.localizedDescription, run: run) }
            }
            run.installCancellation { task.cancel() }
            return run
        }
        if configuration.authMode == .chatgptSiwc {
            let task = Task {
                do {
                    let providerID = configuration.id.uuidString.lowercased()
                    let token = try await DesktopChatGPTSIWCClient(providerId: providerID).getValidAccessToken()
                    try Task.checkCancellation()
                    let provider = try bridge.configurationWithAuth(kind: "responses", id: configuration.id.uuidString,
                        name: configuration.name, baseUrl: DesktopChatGPTSIWCConstants.apiBaseURL,
                        apiKey: token, authMode: configuration.authMode.rawValue)
                    try self.startKMP(provider: provider, messages: input, params: params, responseID: responseID, run: run)
                } catch is CancellationError { run.yield(.cancelled) }
                catch let siwcError as DesktopSIWCError { run.yield(.failed(siwcError.localizedDescription)) }
                catch { Self.publishFailure(error.localizedDescription, run: run) }
            }
            run.installCancellation { task.cancel() }
            return run
        }
        if configuration.authMode == .grokOAuth {
            let task = Task {
                do {
                    let providerID = configuration.id.uuidString.lowercased()
                    guard IOSGrokOAuthAuthStore.load(providerId: providerID) != nil else { throw IOSGrokWebError.notSignedIn }
                    let provider = try await IOSGrokWebProviderResolver.resolved(try bridge.configurationWithAuth(
                        kind: configuration.kind.rawValue, id: configuration.id.uuidString, name: configuration.name,
                        baseUrl: IOSGrokOAuthConstants.cliProxyBaseUrl, apiKey: "", authMode: configuration.authMode.rawValue))
                    try Task.checkCancellation()
                    try self.startKMP(provider: provider, messages: input,
                        params: IOSGrokWebProviderResolver.augmentParamsForGrok(params, provider: provider),
                        responseID: responseID, run: run)
                } catch is CancellationError { run.yield(.cancelled) }
                catch { Self.publishFailure(error.localizedDescription, run: run) }
            }
            run.installCancellation { task.cancel() }
            return run
        }
        let provider = try bridge.configurationWithAuth(kind: configuration.kind.rawValue,
            id: configuration.id.uuidString, name: configuration.name,
            baseUrl: configuration.baseURL, apiKey: apiKey, authMode: configuration.authMode.rawValue)
        // Claude sends `cache_control` only when the provider setting asks for it; the prefix is stable per turn
        // (see DesktopContextBudget.prefixFingerprint) so it can be reused.
        if let claude = provider as? ProviderSetting.Claude, configuration.kind == .claude {
            claude.promptCaching = configuration.promptCaching
        }
        let preparedInput = try DesktopMediaRequestPreparation.prepareForOutbound(
            input,
            model: params.model,
            provider: provider
        )
        if let google = provider as? ProviderSetting.Google {
            let accumulator = DesktopKMPAccumulator(messages: preparedInput, model: params.model, responseID: responseID, run: run)
            let task = Task {
                do {
                    try await IOSGeminiClient(provider: google).streamText(messages: preparedInput, params: params) {
                        accumulator.append($0)
                    }
                    if accumulator.flushAndStop() { run.yield(.complete) }
                } catch is CancellationError { run.yield(.cancelled) }
                catch {
                    _ = accumulator.flushAndStop()
                    let status: Int?
                    if case .httpStatus(let code, _) = error as? IOSGeminiError { status = code }
                    else { status = nil }
                    Self.publishFailure(error.localizedDescription, status: status, run: run)
                }
            }
            run.installCancellation({ task.cancel() }, flushBeforeCancellation: { _ = accumulator.flushAndStop() })
        } else {
            try startKMP(provider: provider, messages: preparedInput, params: params, responseID: responseID, run: run)
        }
        return run
    }

    private func startKMP(provider: ProviderSetting, messages: [UIMessage], params: TextGenerationParams,
        responseID: UUID, run: DesktopGeneration) throws {
        let input = try DesktopMediaRequestPreparation.prepareForOutbound(messages, model: params.model, provider: provider)
        // Kotlin invokes these callbacks on its own threads; they must not inherit MainActor isolation.
        let accumulator = DesktopKMPAccumulator(messages: input, model: params.model, responseID: responseID, run: run)
        let job: Kotlinx_coroutines_coreJob
        if let value = provider as? ProviderSetting.OpenAI {
            let siwc = value.authMode == .chatgptSiwc
            job = openAI.streamTextCancellable(providerSetting: value, messages: input, params: params,
                onChunk: { @Sendable in accumulator.append($0) },
                onComplete: { @Sendable in if accumulator.flushAndStop() { run.yield(.complete) } },
                onError: { @Sendable in
                    _ = accumulator.flushAndStop()
                    let message = $0.message ?? ""
                    let planError = siwc ? DesktopSIWCError.planError(in: message) : nil
                    if let planError { run.yield(.failed(planError.localizedDescription)) }
                    else { Self.publishFailure(message, run: run) }
                })
        } else if let value = provider as? ProviderSetting.Claude {
            job = claude.streamTextCancellable(providerSetting: value, messages: input, params: params,
                onChunk: { @Sendable in accumulator.append($0) },
                onComplete: { @Sendable in if accumulator.flushAndStop() { run.yield(.complete) } },
                onError: { @Sendable in
                    _ = accumulator.flushAndStop()
                    Self.publishFailure($0.message ?? "", run: run)
                })
        } else { throw DesktopRuntimeError.message("此服务商协议尚未接入桌面版。") }
        let box = DesktopKMPJob(job)
        run.installCancellation({ box.cancel() }, flushBeforeCancellation: { _ = accumulator.flushAndStop() })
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

/// Outbound-only media preparation for macOS providers (Contract §1.2, §2.1, §2.2.4, §3.3).
/// Downgrades older turns (> last 2 user turns), missing files/blobs, and incompatible protocols
/// to text placeholders, and reads surviving `file://` media on-demand into `data:` base64 with
/// a 15 MB pre-check (never mutating persisted conversation history).
enum DesktopMediaRequestPreparation {
    static let maxLocalInlineMediaBytes = 15 * 1_024 * 1_024
    static let keepRecentUserTurns = 2

    static func prepareForOutbound(
        _ messages: [UIMessage],
        model: Model,
        provider: ProviderSetting
    ) throws -> [UIMessage] {
        let hasMedia = messages.contains { msg in
            msg.parts.contains { $0 is UIMessagePart.Video || $0 is UIMessagePart.Audio }
        }
        guard hasMedia else { return messages }

        let modalities = Set(model.inputModalities.map(\.name))
        let allowModelVideo = modalities.contains("VIDEO")
        let allowModelAudio = modalities.contains("AUDIO")

        let providerSupportsVideo: Bool
        let providerSupportsAudio: Bool
        let isOfficialOpenAI: Bool
        if provider is ProviderSetting.Claude {
            providerSupportsVideo = false
            providerSupportsAudio = false
            isOfficialOpenAI = false
        } else if let openAI = provider as? ProviderSetting.OpenAI {
            let wireId = model.modelId.split(separator: "/").last.map(String.init)?.lowercased() ?? model.modelId.lowercased()
            let usesResponses = openAI.useResponseApi
                || openAI.authMode == OpenAIAuthMode.codexOauth
                || openAI.authMode == OpenAIAuthMode.chatgptSiwc
                || wireId.hasPrefix("muse-spark")
            let host = URL(string: openAI.baseUrl)?.host?.lowercased() ?? ""
            isOfficialOpenAI = host == "api.openai.com"
            providerSupportsAudio = !usesResponses
            providerSupportsVideo = !usesResponses && !isOfficialOpenAI
        } else {
            providerSupportsVideo = true
            providerSupportsAudio = true
            isOfficialOpenAI = false
        }

        let allowVideo = allowModelVideo && providerSupportsVideo
        let allowAudio = allowModelAudio && providerSupportsAudio
        let userIndices = messages.enumerated().compactMap { $0.element.role == MessageRole.user ? $0.offset : nil }
        let keptIndices = Set(userIndices.suffix(keepRecentUserTurns))
        let lastUserIndex = userIndices.last

        return try messages.enumerated().map { index, message in
            guard message.parts.contains(where: { $0 is UIMessagePart.Video || $0 is UIMessagePart.Audio }) else {
                return message
            }
            let isKept = keptIndices.contains(index)
            let isLatest = (index == lastUserIndex)
            let newParts: [UIMessagePart] = try message.parts.map { part in
                if let video = part as? UIMessagePart.Video {
                    if video.url == "amber-missing-blob://video" {
                        return UIMessagePart.Text(text: video.historicalPlaceholderText(earlier: false), metadata: nil)
                    }
                    if !isKept {
                        return UIMessagePart.Text(text: video.historicalPlaceholderText(earlier: true), metadata: nil)
                    }
                    if !allowVideo {
                        return UIMessagePart.Text(text: video.historicalPlaceholderText(earlier: false), metadata: nil)
                    }
                    if video.url.hasPrefix("data:") || video.url.hasPrefix("http://") || video.url.hasPrefix("https://") {
                        return video
                    }
                    if let fileURL = URL(string: video.url), fileURL.isFileURL {
                        guard FileManager.default.fileExists(atPath: fileURL.path) else {
                            return UIMessagePart.Text(text: video.historicalPlaceholderText(earlier: false), metadata: nil)
                        }
                        do {
                            let dataURL = try encodeLocalFile(
                                fileURL: fileURL,
                                mimeType: video.mime.isEmpty ? "video/mp4" : video.mime,
                                displayName: video.displayFileName()
                            )
                            return video.withUrl(newUrl: dataURL)
                        } catch {
                            if isLatest { throw error }
                            return UIMessagePart.Text(text: video.historicalPlaceholderText(earlier: false), metadata: nil)
                        }
                    }
                    return UIMessagePart.Text(text: video.historicalPlaceholderText(earlier: false), metadata: nil)
                }
                if let audio = part as? UIMessagePart.Audio {
                    if audio.url == "amber-missing-blob://audio" {
                        return UIMessagePart.Text(text: audio.historicalPlaceholderText(earlier: false), metadata: nil)
                    }
                    if !isKept {
                        return UIMessagePart.Text(text: audio.historicalPlaceholderText(earlier: true), metadata: nil)
                    }
                    let fmt = DesktopAuxiliaryRouting.normalizedAudioFormat(mimeType: audio.mime, name: audio.fileName)
                    let formatAllowed = !isOfficialOpenAI || fmt == "wav" || fmt == "mp3"
                    if !allowAudio || !formatAllowed {
                        return UIMessagePart.Text(text: audio.historicalPlaceholderText(earlier: false), metadata: nil)
                    }
                    if audio.url.hasPrefix("data:") {
                        return audio
                    }
                    if let fileURL = URL(string: audio.url), fileURL.isFileURL {
                        guard FileManager.default.fileExists(atPath: fileURL.path) else {
                            return UIMessagePart.Text(text: audio.historicalPlaceholderText(earlier: false), metadata: nil)
                        }
                        do {
                            let dataURL = try encodeLocalFile(
                                fileURL: fileURL,
                                mimeType: audio.mime.isEmpty ? "audio/mpeg" : audio.mime,
                                displayName: audio.displayFileName()
                            )
                            return audio.withUrl(newUrl: dataURL)
                        } catch {
                            if isLatest { throw error }
                            return UIMessagePart.Text(text: audio.historicalPlaceholderText(earlier: false), metadata: nil)
                        }
                    }
                    return UIMessagePart.Text(text: audio.historicalPlaceholderText(earlier: false), metadata: nil)
                }
                return part
            }
            return UIMessage(
                id: message.id,
                role: message.role,
                parts: newParts,
                annotations: message.annotations,
                createdAt: message.createdAt,
                finishedAt: message.finishedAt,
                modelId: message.modelId,
                usage: message.usage,
                translation: message.translation
            )
        }
    }

    private static func encodeLocalFile(fileURL: URL, mimeType: String, displayName: String) throws -> String {
        let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey])
        if let size = values?.fileSize, size > maxLocalInlineMediaBytes {
            throw DesktopRuntimeError.message("媒体附件「\(displayName)」超过 15 MB 上限，无法发送。")
        }
        let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
        guard !data.isEmpty else {
            throw DesktopRuntimeError.message("媒体附件「\(displayName)」内容为空，无法发送。")
        }
        guard data.count <= maxLocalInlineMediaBytes else {
            throw DesktopRuntimeError.message("媒体附件「\(displayName)」超过 15 MB 上限，无法发送。")
        }
        let cleanMime = mimeType.split(separator: ";").first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? mimeType
        return "data:\(cleanMime);base64,\(data.base64EncodedString())"
    }
}

private final class DesktopKMPJob: @unchecked Sendable {
    let value: Kotlinx_coroutines_coreJob
    init(_ value: Kotlinx_coroutines_coreJob) { self.value = value }
    func cancel() { value.cancel(cause: nil) }
}

private final class DesktopKMPAccumulator: @unchecked Sendable {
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

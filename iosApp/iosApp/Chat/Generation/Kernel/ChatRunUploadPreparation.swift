import Foundation
@preconcurrency import Shared

/// KMP RecallResult 未声明 Sendable；并行任务只跨边界传 Void，结果留在主 actor。
@MainActor
private final class JevRecallResultBox {
    var value: ChatMemoryContextBuilder.RecallResult?
}

@MainActor
final class ChatRunUploadPreparation {
    let quoteReply: IOSQuoteReply?
    let runId: String
    let conversationId: KotlinUuid?
    let settings: Settings
    let toolExposureBridge: IosToolExposureBridge
    let mcpEnabled: () -> Bool
    let bindings: ChatGenerationBindings
    let fastFirstRound: Bool
    let transientInternalUserPrompt: String?
    let suppressTools: Bool
    let excludedToolNames: Set<String>
    let crossDeviceRoundtripSystemPrompt: String?
    let crossDeviceRoundtripContinuity: PendingCrossDeviceContinuityContext?
    let isCurrentRun: () -> Bool
    let onPreparedUpload: @MainActor (ProviderSetting, TextGenerationParams, [UIMessage]) async throws -> Void
    var requirement: IOSGenerativeUiRequirement = .none
    var fallbackAttempted = false
    var retryIssue: String?
    private var uploadRoundIndex = 0
    private var recallWarmup: (userID: String?, task: Task<Void, Never>)?

    init(
        quoteReply: IOSQuoteReply? = nil,
        runId: String,
        conversationId: KotlinUuid?,
        settings: Settings,
        toolExposureBridge: IosToolExposureBridge,
        mcpEnabled: @escaping () -> Bool,
        bindings: ChatGenerationBindings,
        fastFirstRound: Bool = false,
        transientInternalUserPrompt: String? = nil,
        suppressTools: Bool = false,
        excludedToolNames: Set<String> = [],
        crossDeviceRoundtripSystemPrompt: String? = nil,
        crossDeviceRoundtripContinuity: PendingCrossDeviceContinuityContext? = nil,
        isCurrentRun: @escaping () -> Bool,
        onPreparedUpload: @escaping @MainActor (ProviderSetting, TextGenerationParams, [UIMessage]) async throws -> Void
    ) {
        self.quoteReply = quoteReply
        self.runId = runId
        self.conversationId = conversationId
        self.settings = settings
        self.toolExposureBridge = toolExposureBridge
        self.mcpEnabled = mcpEnabled
        self.bindings = bindings
        self.fastFirstRound = fastFirstRound
        self.transientInternalUserPrompt = transientInternalUserPrompt
        self.suppressTools = suppressTools
        self.excludedToolNames = excludedToolNames
        self.crossDeviceRoundtripSystemPrompt = crossDeviceRoundtripSystemPrompt
        self.crossDeviceRoundtripContinuity = crossDeviceRoundtripContinuity
        self.isCurrentRun = isCurrentRun
        self.onPreparedUpload = onPreparedUpload
    }

    func cancelRecallWarmup() {
        recallWarmup?.task.cancel()
        recallWarmup = nil
    }

    private func messagesByInjectingRuntimeContext(
        _ messages: [UIMessage],
        memoryRecallOverride: ChatMemoryContextBuilder.RecallResult?,
        recordRuleHits: Bool,
        capture: IOSMemoryPromptCapture
    ) -> [UIMessage] {
        capture.commit = nil
        var result = IOSMemoryPromptCapture.$current.withValue(capture) {
            bindings.messagesByInjectingRuntimeContextForRun?(messages, mcpEnabled(), memoryRecallOverride, recordRuleHits)
                ?? bindings.messagesByInjectingRuntimeContext(messages)
        }
        if let roundtripPrompt = crossDeviceRoundtripSystemPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
           !roundtripPrompt.isEmpty {
            let section = PromptTranscript.shared.sectionMessage(
                name: "crossDeviceRoundtrip",
                text: roundtripPrompt
            )
            if IOSPromptRendererSettings.currentVersion() == .v2 {
                let insertIdx = result.firstIndex { $0.role != MessageRole.system } ?? result.endIndex
                result.insert(section, at: insertIdx)
            } else {
                result = [section] + result
            }
        }
        guard let conversationId else { return result }
        let continuity = if crossDeviceRoundtripSystemPrompt != nil {
            crossDeviceRoundtripContinuity
        } else {
            IOSCrossDeviceContinuityStore.shared.active(for: conversationId.toHexDashString())
        }
        guard let continuity else { return result }
        let isCompacted = IOSContextCompactionCoordinator.shared.hasCompletedCompaction(conversationId: conversationId)
        let continuityBlock = continuity.renderSystemContextBlock(compact: isCompacted)
        if IOSPromptRendererSettings.currentVersion() == .v2 {
            return ChatRuntimeContextBuilder.foldingDynamicEnvelope(
                into: result,
                sections: [continuityBlock]
            )
        }
        return [PromptTranscript.shared.sectionMessage(
            name: "crossDeviceContinuity",
            text: continuityBlock
        )] + result
    }

    /// 每轮上传前的完整准备。压缩失败抛错,沿引擎
    /// 通用 catch 以 providerFailure 收口(CG-C 压缩失败 → presentStreamError
    /// 语义),错误串带「上下文压缩失败：」前缀。
    func prepareUploadMessages(
        _ messages: [UIMessage],
        provider: ProviderSetting,
        params: TextGenerationParams
    ) async throws -> [UIMessage] {
        var prepareInterval = ChatPerfTrace.begin("PrepareUpload")
        defer { ChatPerfTrace.end(&prepareInterval) }
        if uploadRoundIndex == 0, let initialSoulSync = MacGatewayStore.shared.initialCloudSoulSync {
            try await Self.awaitCancellably(initialSoulSync)
        }
        try Task.checkCancellation()
        guard isCurrentRun() else { return messages }
        let expandedMessages = await bindings.expandColdStartContextMessages(messages)
        try Task.checkCancellation()
        guard isCurrentRun() else { return messages }
        // A wake marker identifies the request even when UI or the entire tool list is disabled.
        let scheduled = ChatRuntimeContextBuilder.isScheduledWakeConversation(expandedMessages)
        let messages = scheduled ? ChatRuntimeContextBuilder.wakeRequestMessages(expandedMessages)
            : ChatEpisodeContextSupport.activeEpisodeMessages(
                from: expandedMessages, conversationId: conversationId?.toHexDashString())
        let isFastFirstUpload = fastFirstRound && uploadRoundIndex == 0
        uploadRoundIndex += 1
        let visibleTools: [Tool]
        if suppressTools {
            visibleTools = []
        } else if excludedToolNames.isEmpty {
            visibleTools = toolExposureBridge.visibleTools()
        } else {
            visibleTools = toolExposureBridge.visibleTools().filter { !excludedToolNames.contains($0.name) }
        }
        let effectiveParams = params.replacingTools(visibleTools)
        let plan = IOSGenerativeUiRequestPolicy.plan(
            setting: settings.agentRuntime.generativeUi,
            messages: messages,
            params: effectiveParams,
            suppressForMiniApp: scheduled || suppressTools
                || (settings.agentRuntime.miniApp.enabled
                    && ChatRuntimeContextBuilder.miniAppTurnContext(in: messages) != nil)
        )
        if !fallbackAttempted {
            requirement = plan.requirement
        }
        var requestMessages: [UIMessage]
        if let issue = retryIssue {
            requestMessages = IOSGenerativeUiRequestPolicy.retryMessages(
                plan.uploadMessages,
                requirement: requirement,
                issue: issue
            )
        } else {
            requestMessages = plan.uploadMessages
        }
        if let transientPrompt = transientInternalUserPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
           !transientPrompt.isEmpty {
            requestMessages.append(UIMessage.companion.user(prompt: transientPrompt))
        }
        // 记忆候选只依赖本轮 canonical 用户输入；尽早启动，使网络等待与
        // 压缩、上下文投影、图片准备重叠。本轮选择仍只在注入前读取一次。
        let recallBox = JevRecallResultBox()
        let prepareRecall = bindings.prepareJevMemoryRecall
        let recallRunID = runId
        let userID = requestMessages.last(where: { $0.role == .user })?.id.toHexDashString()
        let memoryRecallTask: Task<Void, Never>?
        if isFastFirstUpload {
            let task = Task { @MainActor in
                guard !Task.isCancelled else { return }
                _ = await prepareRecall(requestMessages, recallRunID)
            }
            recallWarmup = (userID, task)
            memoryRecallTask = nil
        } else {
            if let warmup = recallWarmup, warmup.userID != userID { cancelRecallWarmup() }
            let warmTask = recallWarmup?.task
            memoryRecallTask = Task { @MainActor in
                if let warmTask {
                    await withTaskCancellationHandler { await warmTask.value } onCancel: { warmTask.cancel() }
                }
                guard !Task.isCancelled else { return }
                // Re-enter the service so changed memory/settings invalidate its cached key.
                recallBox.value = await prepareRecall(requestMessages, recallRunID)
            }
        }
        var completedFastFirstUpload = false
        defer {
            memoryRecallTask?.cancel()
            if isFastFirstUpload && !completedFastFirstUpload { cancelRecallWarmup() }
        }

        // 每轮组装前先刷新编排链接缓存(CG-C :2022-2024)，使第 1 遍基线注入即包含最新编排语境，
        // 从而普通路径（无压缩、无 Jev 改写、无生图提示插入）可直接复用第 1 遍注入结果。
        await bindings.refreshOrchestrationLinks()
        try Task.checkCancellation()

        let conversationIdHex = conversationId?.toHexDashString()
        let hadCompactionBefore = conversationId.map {
            IOSContextCompactionCoordinator.shared.hasCompletedCompaction(conversationId: $0)
        } ?? false
        let continuityBefore: PendingCrossDeviceContinuityContext? = if crossDeviceRoundtripSystemPrompt != nil {
            crossDeviceRoundtripContinuity
        } else {
            conversationIdHex.flatMap { IOSCrossDeviceContinuityStore.shared.active(for: $0) }
        }

        // 基线注入用于压缩预算估算；预先包含生图路由提示（若当前可见工具含 generate_image），
        // 使普通路径（无压缩、无 Jev 改写）可直接复用第 1 遍注入结果与 fallbackMemoryRecallResult，
        // 消除同一轮内的第 2 遍重复拼装。
        let imageGenPromptMessage = Self.imageGenerationPromptMessageIfNeeded(params: effectiveParams)
        let baselineInputMessages = imageGenPromptMessage.map { [$0] + requestMessages } ?? requestMessages
        let fallbackMemoryRecallResult = bindings.memoryRecallResultForRun(requestMessages)

        // 注入开销估算基于 canonical 输入（无投影），保证压缩预算口径与
        // 原行为一致（等价于 Phase 1 之前 Host 的估算方式）。
        let memoryUsage = IOSMemoryPromptCapture()
        let runtimeBaseline = messagesByInjectingRuntimeContext(
            baselineInputMessages,
            memoryRecallOverride: fallbackMemoryRecallResult,
            recordRuleHits: false, capture: memoryUsage
        )
        let transcriptCapabilities = PromptTranscriptCapabilities.companion.resolve(
            setting: provider,
            model: effectiveParams.model
        )
        let runtimeOverheadTokens = max(
            IOSContextCompactionCoordinator.estimatedTokensForRequest(runtimeBaseline) -
                IOSContextCompactionCoordinator.estimatedTokensForRequest(requestMessages),
            0
        )
        let requestSystemIds = Set(requestMessages.filter { $0.role == MessageRole.system }.map { $0.id })
        let runtimeFragments = runtimeBaseline.filter {
            $0.role == MessageRole.system && !requestSystemIds.contains($0.id)
        }
        let historyOverhead: (([UIMessage]) -> Int)? = transcriptCapabilities.systemUpdates ? { retained in
            let fresh = runtimeFragments + retained
            let replayed = PromptTranscript.shared.prepare(
                canonicalMessages: messages, preparedMessages: fresh, tools: effectiveParams.tools
            ).messages
            return max(IOSContextCompactionCoordinator.estimatedTokensForRequest(replayed)
                - IOSContextCompactionCoordinator.estimatedTokensForRequest(fresh), 0)
        } : nil

        let preparedUploadMessages: [UIMessage]
        do {
            preparedUploadMessages = try await IOSContextCompactionCoordinator.shared.prepareMessagesForRequest(
                uploadMessages: requestMessages,
                conversationId: scheduled ? nil : conversationId,
                settings: settings,
                params: effectiveParams,
                fallbackProvider: provider,
                promptOverheadTokens: runtimeOverheadTokens,
                additionalHistoryOverhead: historyOverhead,
                onEvent: { [weak self] event in
                    guard let self,
                          ChatContextCompactEventRouter.shouldApply(
                            event: event,
                            eventRunId: runId,
                            currentRunId: self.isCurrentRun() ? self.runId : nil
                          ) else { return }
                    self.applyCompactEvent(event)
                }
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            if isCurrentRun() {
                applyCompactEvent(.failed(message: (error as NSError).localizedDescription))
            }
            throw Self.uploadPrepError(IOSAppLocalization.formatted(
                "上下文压缩失败：%@",
                defaultValue: "上下文压缩失败：%@",
                arguments: [(error as NSError).localizedDescription]
            ))
        }
        try Task.checkCancellation()
        guard isCurrentRun() else { return messages }
        let promptedUploadMessages = imageGenPromptMessage.map { [$0] + preparedUploadMessages } ?? preparedUploadMessages

        // Jev Phase 2（上下文筛选）：投影放在压缩之后——压缩摘要的来源始终是
        // canonical 原文（P0），且压缩的预算截断不会伤及省略 marker；同时投影
        // 只作用于请求副本，canonical 历史/持久化不受影响。off/shadow/失败
        // 返回原数组。
        let projectedMessages: [UIMessage]
        if isFastFirstUpload {
            projectedMessages = promptedUploadMessages
        } else {
            projectedMessages = await IOSJevContextSelectionService.shared.projectedMessages(
                promptedUploadMessages,
                identity: IOSJevContextSelectionService.RunIdentity(
                    runId: runId,
                    conversationId: conversationId?.toHexDashString()
                )
            )
        }
        try Task.checkCancellation()

        // Jev Phase 1（记忆召回）：在注入前计算本轮统一选中集合，显式持有并
        // 传给后续注入与 usage marking——中途的 await（图片识别等）不会
        // 导致注入与标记各拿一份结果。off/shadow 返回 nil，走同步原行为。
        if let memoryRecallTask {
            await withTaskCancellationHandler {
                await memoryRecallTask.value
            } onCancel: {
                memoryRecallTask.cancel()
            }
            recallWarmup = nil
        }
        try Task.checkCancellation()

        let hadCompactionAfter = conversationId.map {
            IOSContextCompactionCoordinator.shared.hasCompletedCompaction(conversationId: $0)
        } ?? false
        let continuityAfter: PendingCrossDeviceContinuityContext? = if crossDeviceRoundtripSystemPrompt != nil {
            crossDeviceRoundtripContinuity
        } else {
            conversationIdHex.flatMap { IOSCrossDeviceContinuityStore.shared.active(for: $0) }
        }
        let messagesUnchanged = projectedMessages.count == baselineInputMessages.count
            && zip(projectedMessages, baselineInputMessages).allSatisfy(===)
        let canReuseRuntimeBaseline = messagesUnchanged
            && recallBox.value == nil
            && hadCompactionAfter == hadCompactionBefore
            && continuityAfter == continuityBefore

        let memoryRecallOverride: ChatMemoryContextBuilder.RecallResult
        var runtimeInjectedMessages: [UIMessage]
        if canReuseRuntimeBaseline {
            memoryRecallOverride = fallbackMemoryRecallResult
            runtimeInjectedMessages = runtimeBaseline
            if AmberHubStore.shared.allowsGlobalMemory(conversationId: conversationIdHex),
               !IOSProceduralRuleStore.shared.rules.isEmpty {
                _ = IOSProceduralRuleStore.shared.selectActiveForInjection(
                    conversationId: conversationIdHex,
                    recordHit: true
                )
            }
        } else {
            // 压缩/投影/Jev 召回/生图提示或连续性状态变化时走第 2 遍注入，确保最新结果生效。
            memoryRecallOverride = isFastFirstUpload
                ? fallbackMemoryRecallResult : (recallBox.value ?? bindings.memoryRecallResultForRun(projectedMessages))
            runtimeInjectedMessages = messagesByInjectingRuntimeContext(
                projectedMessages,
                memoryRecallOverride: memoryRecallOverride,
                recordRuleHits: true, capture: memoryUsage
            )
        }
        if effectiveParams.tools.contains(where: { $0.name == IOSQuoteReply.name }),
           let index = quoteReply?.index(in: projectedMessages) {
            runtimeInjectedMessages.insert(PromptTranscript.shared.sectionMessage(name: "quoteIndex", text: index), at: 0)
        }
        let rawPreparedMessages = try await bindings.prepareImageAttachments(
            runtimeInjectedMessages,
            effectiveParams.model,
            settings,
            conversationId
        )
        // Safety net for custom test bindings: ensure no lazy `amber-blob://` URL reaches a provider.
        let runtimePreparedMessages: [UIMessage]
        if IOSConversationBlobResolver.containsBlobURL(in: rawPreparedMessages) {
            nonisolated(unsafe) let source = rawPreparedMessages
            runtimePreparedMessages = await Task.detached(priority: .userInitiated) {
                IOSConversationBlobResolver.hydrateMessagesForUpload(source)
            }.value
        } else {
            runtimePreparedMessages = rawPreparedMessages
        }
        try Task.checkCancellation()
        guard isCurrentRun() else { throw CancellationError() }
        let selectedMemoryIds = bindings.memoryRecordIdsForRuntimeContext(
            promptedUploadMessages,
            memoryRecallOverride
        )
        let finalizedUploadMessages: [UIMessage]
        do {
            let transitionOverhead: Int
            if transcriptCapabilities.systemUpdates {
                let transcriptMessages = PromptTranscript.shared.prepare(
                    canonicalMessages: messages,
                    preparedMessages: runtimePreparedMessages,
                    tools: effectiveParams.tools
                ).messages
                transitionOverhead = max(
                    IOSContextCompactionCoordinator.estimatedTokensForRequest(transcriptMessages)
                        - IOSContextCompactionCoordinator.estimatedTokensForRequest(runtimePreparedMessages),
                    0
                )
            } else {
                transitionOverhead = 0
            }
            finalizedUploadMessages = try IOSContextCompactionCoordinator.shared.finalizedMessagesForRequest(
                runtimePreparedMessages,
                settings: settings,
                params: effectiveParams,
                additionalOverheadTokens: transitionOverhead
            )
            if transcriptCapabilities.systemUpdates {
                // Rebuild after fitting so covered transitions become a checkpoint.
                // Validate without allowing the fitter to move inline system events.
                _ = try IOSContextCompactionCoordinator.shared.finalizedMessagesForRequest(
                    PromptTranscript.shared.prepare(
                        canonicalMessages: messages,
                        preparedMessages: finalizedUploadMessages,
                        tools: effectiveParams.tools
                    ).messages,
                    settings: settings,
                    params: effectiveParams,
                    preserveMessageOrder: true
                )
            }
        } catch {
            if isCurrentRun() {
                applyCompactEvent(.failed(message: (error as NSError).localizedDescription))
            }
            throw Self.uploadPrepError(IOSAppLocalization.formatted(
                "上下文压缩失败：%@",
                defaultValue: "上下文压缩失败：%@",
                arguments: [(error as NSError).localizedDescription]
            ))
        }
        // Native transcript endpoints need named system sections intact so the
        // engine can emit only the changed section. Legacy/custom endpoints
        // keep the historical single-system-message shape.
        let finalUploadMessages = transcriptCapabilities.systemUpdates
            ? finalizedUploadMessages
            : ChatRuntimeContextBuilder.coalescingSystemMessages(finalizedUploadMessages)
        // 召回标记(P2-b):不 force,去抖生效(CG-C :2049-2050)。
        memoryUsage.commit?(finalizedUploadMessages)
        bindings.recordMemoryUsage(selectedMemoryIds, false)
        try await onPreparedUpload(provider, effectiveParams, finalUploadMessages)
        completedFastFirstUpload = true
        return finalUploadMessages
    }

    private static func awaitCancellably(_ task: Task<Void, Never>) async throws {
        try Task.checkCancellation()
        final class WaitBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Error>?
            private var resumed = false
            private var cancelled = false

            func install(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if cancelled || resumed { return false }
                self.continuation = continuation
                return true
            }

            func resumeSuccess() {
                let target: CheckedContinuation<Void, Error>?
                lock.lock()
                if !resumed {
                    resumed = true
                    target = continuation
                    continuation = nil
                } else {
                    target = nil
                }
                lock.unlock()
                target?.resume()
            }

            func resumeCancelled() {
                let target: CheckedContinuation<Void, Error>?
                lock.lock()
                cancelled = true
                if !resumed {
                    resumed = true
                    target = continuation
                    continuation = nil
                } else {
                    target = nil
                }
                lock.unlock()
                target?.resume(throwing: CancellationError())
            }
        }
        let box = WaitBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard box.install(continuation) else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard !Task.isCancelled else {
                    box.resumeCancelled()
                    return
                }
                Task {
                    await task.value
                    box.resumeSuccess()
                }
            }
        } onCancel: {
            box.resumeCancelled()
        }
    }

    private static func uploadPrepError(_ message: String) -> NSError {
        NSError(
            domain: "AmberAgent.ChatKernelRunHost",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    /// CG-C :2098-2118 同款:generate_image 在目录时前置路由指引系统消息。
    private static func imageGenerationPromptMessageIfNeeded(
        params: TextGenerationParams
    ) -> UIMessage? {
        guard params.tools.contains(where: { $0.name == "generate_image" }) else {
            return nil
        }
        let prompt = ChatImageGenerationReference.routingGuidancePrompt
        return UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.system,
            parts: [UIMessagePart.Text(text: prompt, metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
    }

    /// CG-C applyCompactEvent :2067-2096 同款映射。
    private func applyCompactEvent(_ event: IOSContextCompactionEvent) {
        switch event {
        case .planning:
            bindings.setContextCompactState(ChatContextCompactState(status: .planning, summary: "", updatedAt: Date()))
        case .compacting:
            bindings.setContextCompactState(ChatContextCompactState(status: .compacting, summary: "", updatedAt: Date()))
        case .completed(let summary):
            bindings.setContextCompactState(ChatContextCompactState(status: .completed, summary: summary, updatedAt: Date()))
        case .failed(let message):
            bindings.setContextCompactState(ChatContextCompactState(status: .failed, summary: message, updatedAt: Date()))
        case .idle:
            bindings.setContextCompactState(.idle)
        }
    }

}

import Foundation
@preconcurrency import Shared

/// One signal per task slot. A revision covers the gap between draining input and
/// installing a provider cancellation handler. Tools only read the revision.
public final class IOSLiveInterjectionSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0
    private var toolInterruptGeneration = 0
    private var cancelProvider: (@Sendable () -> Void)?
    var revision: Int { lock.withLock { generation } }
    var toolInterruptRevision: Int { lock.withLock { toolInterruptGeneration } }
    @TaskLocal static var toolPlanIsStale: (@Sendable () -> Bool)?

    /// Explicit stop / topic-switch / urgent redirect: interrupts both in-flight
    /// model streaming AND marks remaining calls in an active tool batch stale.
    func signal() {
        let cancel = lock.withLock {
            generation &+= 1
            toolInterruptGeneration &+= 1
            let current = cancelProvider
            cancelProvider = nil
            return current
        }
        cancel?()
    }

    /// Gentle supplemental constraint: wakes an active model stream without
    /// aborting or marking an in-flight tool batch stale.
    func signalModelBoundaryOnly() {
        let cancel = lock.withLock {
            generation &+= 1
            let current = cancelProvider
            cancelProvider = nil
            return current
        }
        cancel?()
    }

    struct Superseded: Error {}

    private struct UncheckedChunkBox: @unchecked Sendable {
        let value: MessageChunk
        init(_ value: MessageChunk) { self.value = value }
    }

    func stream(at revision: Int, operation: @escaping @Sendable () async throws -> MessageChunk) async throws -> MessageChunk {
        let (results, completion) = AsyncThrowingStream<MessageChunk, Error>.makeStream()
        let provider = Task<UncheckedChunkBox, Error> {
            do {
                try Task.checkCancellation()
                guard self.revision == revision else { throw Superseded() }
                let chunk = try await operation()
                completion.yield(chunk)
                completion.finish()
                return UncheckedChunkBox(chunk)
            } catch {
                completion.finish(throwing: error)
                throw error
            }
        }
        let cancel: @Sendable () -> Void = {
            provider.cancel()
            completion.finish(throwing: Superseded())
        }
        let installed = lock.withLock {
            guard generation == revision else { return false }
            cancelProvider = cancel
            return true
        }
        defer {
            lock.withLock { if generation == revision { cancelProvider = nil } }
            provider.cancel()
        }
        guard installed else { throw Superseded() }
        return try await withTaskCancellationHandler {
            do {
                for try await chunk in results {
                    try Task.checkCancellation()
                    guard self.revision == revision else { throw Superseded() }
                    return chunk
                }
                if self.revision != revision { throw Superseded() }
                // Outer task cancellation terminates `AsyncThrowingStream` before the
                // cancelled provider finishes throwing `StreamStepFailure` with the partial
                // assistant snapshot. Await the already-cancelled provider to preserve it.
                return try await provider.value.value
            } catch let failure as StreamStepFailure {
                // The cancelled provider can finish its wrapped failure before the supersession
                // signal finishes the result stream. A real stop still owns the partial snapshot.
                if !Task.isCancelled, self.revision != revision { throw Superseded() }
                throw failure
            } catch {
                if self.revision != revision { throw Superseded() }
                if Task.isCancelled {
                    return try await provider.value.value
                }
                throw error
            }
        } onCancel: {
            provider.cancel()
        }
    }
}

/// Runs one cancellable model/tool loop at a time. The run owns its transcript,
/// tool-loop guard and current executor registry; provider steps and batches
/// receive only the state needed for that round.
public final class IOSAgentToolEngine: @unchecked Sendable {

    public struct Configuration: Sendable {
        public static let defaultMaxSteps = 128
        public let maxSteps: Int
        /// When true, tools returning `.needsApproval` pause the loop and
        /// surface `pendingApproval`. When false, an approval request is
        /// treated as a denial (engine does not block).
        public let honorApprovalPause: Bool
        /// Silent workers have no user-facing summary and must not exceed their provider turn budget.
        var summarizeLoopGuardStop = true
        var resumingApproval = false
        public let fastFirstReasoning: Bool
        public let routerReasoningName: String?
        public let workerReasoningName: String?
        public let resumesWorker: Bool
        let includesCurrentTimeContext: Bool

        public init(maxSteps: Int = Configuration.defaultMaxSteps, honorApprovalPause: Bool = true, fastFirstReasoning: Bool = false,
                    routerReasoningName: String? = nil, workerReasoningName: String? = nil,
                    resumesWorker: Bool = false, includesCurrentTimeContext: Bool = false) {
            self.maxSteps = maxSteps
            self.honorApprovalPause = honorApprovalPause
            self.fastFirstReasoning = fastFirstReasoning
            self.routerReasoningName = routerReasoningName
            self.workerReasoningName = workerReasoningName
            self.resumesWorker = resumesWorker
            self.includesCurrentTimeContext = includesCurrentTimeContext
        }
    }

    private let providerStep: IOSAgentProviderStep
    private let automationModel: (@MainActor @Sendable (AutomationModelRoute.Input) -> AutomationModelRoute?)?
    /// Executor table. Frozen by default (SubAgent/Novel paths). M2: when the
    /// run carries `toolExposureBridge` + `executorRebuilder` (chat background
    /// only), the table is rebuilt from the CURRENT round's effective params
    /// after every executed batch — a tool_search hit from this round gets an
    /// executor for the next round, so exposed tools are never "declared but
    /// not executable".
    private var executors: [String: any IOSToolExecutor]
    /// M2: rebuilds `executors` from a params snapshot (same registration entry
    /// point the caller used at init — see the background coordinator). Nil
    /// keeps the frozen-table behavior for every existing caller.
    private let executorRebuilder: (@MainActor (TextGenerationParams) -> [String: any IOSToolExecutor])?
    /// The factory hands the registry back to this run's single owner. Executor
    /// calls keep their own async isolation; the protocol existential itself
    /// does not declare Sendable, so only this ownership transfer is boxed.
    private struct RebuiltExecutors: @unchecked Sendable {
        let value: [String: any IOSToolExecutor]
    }
    private let configuration: Configuration
    private var batchExecutor: IOSAgentToolBatchExecutor {
        IOSAgentToolBatchExecutor(executors: executors, ledger: ledger, ledgerRunId: ledgerRunId)
    }
    // W1 durable ledger (I-1), optional and off by default so every existing
    // caller/test keeps building an engine with zero ledger traffic. Only
    // `IOSChatBackgroundGenerationCoordinator` passes one, reusing the SAME
    // runId the foreground run already started under — a background-continued
    // tool execution should account itself against that run, not a new one.
    // `SubAgentRunner` and the (currently unused) novel-discussion executor set
    // deliberately do NOT: their inner loop has no surfaced "run" a user can
    // recover — a crash there is invisible to the user, so the durable writes
    // would buy nothing. See docs/IOS_AGENT_HARDENING_PLAN_2026-07-29.md §W1.
    private let ledger: IOSAgentRunLedgering?
    private let ledgerRunId: String?
    private let phoneAutomaticReasoning: Bool
    private let phoneSessionIsActive: (@MainActor @Sendable (String) -> Bool)?

    private func requestMessagesWithCurrentTime(_ messages: [UIMessage]) -> [UIMessage] {
        #if os(iOS)
        // Upload preparation has already captured the background checkpoint.
        // Only the copy being sent to the provider gets the device timestamp.
        if configuration.includesCurrentTimeContext {
            return IOSCurrentTimeContextInjector.injectingCurrentTime(into: messages)
        }
        #endif
        return messages
    }

    public init(
        provider: any IOSAgentTextProvider,
        executors: [String: any IOSToolExecutor],
        configuration: Configuration = .init(),
        ledger: IOSAgentRunLedgering? = nil,
        ledgerRunId: String? = nil,
        automationModel: (@MainActor @Sendable (AutomationModelRoute.Input) -> AutomationModelRoute?)? = nil,
        phoneAutomaticReasoning: Bool = false,
        phoneSessionIsActive: (@MainActor @Sendable (String) -> Bool)? = nil,
        executorRebuilder: (@MainActor (TextGenerationParams) -> [String: any IOSToolExecutor])? = nil
    ) {
        self.providerStep = IOSAgentProviderStep(provider: provider)
        self.automationModel = automationModel
        self.executors = executors
        self.configuration = configuration
        self.ledger = ledger
        self.ledgerRunId = ledgerRunId
        self.phoneAutomaticReasoning = phoneAutomaticReasoning
        self.phoneSessionIsActive = phoneSessionIsActive
        self.executorRebuilder = executorRebuilder
    }

    private func phoneRequestParams(
        _ params: TextGenerationParams, providerSetting: ProviderSetting, messages: [UIMessage]
    ) async -> TextGenerationParams {
        #if os(iOS)
        guard phoneAutomaticReasoning, let runId = ledgerRunId else { return params }
        let active = await MainActor.run {
            self.phoneSessionIsActive?(runId) ?? false
        }
        return IOSPhoneAutomationRequestPolicy.requestParams(
            params, provider: providerSetting,
            automaticReasoning: phoneAutomaticReasoning, activePhoneSession: active, messages: messages
        )
        #else
        return params
        #endif
    }

    /// B2 前台内核投影:按节拍推送在途 assistant 的累加器快照。快照只在
    /// hook 非 nil(前台 kernel run)时生成——后台/子代理/小说流保持零快照
    /// 开销;48ms 与 CGC 的 streamSnapshotFlushDelayNanos 同一发布节拍,
    /// 快照成本与前台现状同阶(不是逐 chunk)。
    private static func uniqueMailboxMessages(
        _ messages: [UIMessage],
        excluding existing: [UIMessage]
    ) -> [UIMessage] {
        var seen = Set(existing.map { $0.id.toHexDashString().lowercased() })
        return messages.filter { message in
            seen.insert(message.id.toHexDashString().lowercased()).inserted
        }
    }

    /// `wait_agent` uses a strict JSON control marker for the foreground root
    /// only. Keep this recognition local to the engine: ordinary background
    /// wait results (timeout/activity/interruption) remain normal tool output
    /// and continue through the provider loop.
    private static func isForegroundYield(
        tool: UIMessagePart.Tool,
        parts: [UIMessagePart]
    ) -> Bool {
        guard tool.toolName == "wait_agent" else { return false }
        return parts.contains { part in
            guard let text = (part as? UIMessagePart.Text)?.text,
                  let data = text.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return false }
            return object["ok"] as? Bool == true
                && object["tool"] as? String == "wait_agent"
                && object["yielded"] as? Bool == true
        }
    }

    /// Runs the loop to completion (or until approval is required / the step
    /// limit is hit). Pure function over `messages`: returns the new list,
    /// never mutates the caller's array.
    ///
    /// - Parameter toolExposureBridge: P0-a Fix C. When non-nil, each executed
    ///   batch is followed by `params.replacingTools(bridge.visibleTools())`
    ///   before the NEXT model step — a `tool_search` hit expanded inside one
    ///   round becomes declared on the next. Default nil keeps every existing
    ///   caller (SubAgent, Novel) on the frozen-params behavior.
    /// - Parameter mailboxDrain: P1-d. When non-nil, after each executed batch
    ///   (same point as the toolExposureBridge refresh, before the next
    ///   `streamStep`) or before a no-tool final return, the engine calls this
    ///   closure and appends the returned messages (rendered mailbox envelopes)
    ///   to the working list for the next round's upload; persisting the drained
    ///   envelopes into the conversation is the closure's job (background runs
    ///   have no UI, so fold = persist + working copy only). No input parameter:
    ///   KMP `UIMessage` is
    ///   non-Sendable, so the closure only ever RETURNS messages (wrapped in an
    ///   @unchecked Sendable box, same precedent as
    ///   `IOSChatBackgroundRetryMessages`) and never receives them. Default nil
    ///   keeps every existing caller (SubAgent, Novel) behavior unchanged.
    /// - Parameter refreshToolExposure: Runs after an executed batch and before
    ///   the next round reads `visibleTools()`. Chat uses this to publish
    ///   Recipe lifecycle changes into the existing run-scoped bridge.
    /// - Parameter citationTracker: P2-c. When non-nil, every streamed chunk in
    ///   every step is stripped of `<amber-mem-cite>` markers before
    ///   accumulation (see `streamStep`), and the run-terminal `finish()` flush
    ///   merges any unclosed-tag remainder into the final messages — one
    ///   per-run tracker, so the caller reads `citationIds` after `run`
    ///   returns. Default nil keeps every existing caller (SubAgent, Novel)
    ///   behavior byte-identical.
    public func run(
        providerSetting: ProviderSetting,
        messages: [UIMessage],
        params: TextGenerationParams,
        citationTracker: IOSMemoryCitationTracker? = nil,
        toolExposureBridge: IosToolExposureBridge? = nil,
        refreshToolExposure: (@MainActor @Sendable () async -> Void)? = nil,
        mailboxDrain: (@Sendable () async -> IOSMailboxDrainResult)? = nil,
        drainSteer: (@Sendable () async -> [UIMessage])? = nil,
        interjections: IOSLiveInterjectionSignal? = nil,
        consumeEmittedImmediateAck: (@MainActor @Sendable () async -> String?)? = nil,
        prepareRequestMessages: (@Sendable ([UIMessage]) async throws -> [UIMessage])? = nil,
        sortPendingToolCalls: (@Sendable ([UIMessagePart.Tool]) -> [UIMessagePart.Tool])? = nil,
        preemptToolBatch: (@Sendable ([UIMessagePart.Tool]) async -> String?)? = nil,
        resolveUnexposedToolCall: (@Sendable (UIMessagePart.Tool) async -> [UIMessagePart]?)? = nil,
        onAssistantTurnStarted: (@MainActor @Sendable () async -> Void)? = nil,
        onAssistantTurnSuperseded: (@MainActor @Sendable () -> Void)? = nil,
        onAssistantTurnCompleted: (@Sendable ([UIMessage]) async -> Bool)? = nil,
        onAssistantProgressPlan: (@MainActor @Sendable ([String]) async -> Void)? = nil,
        onToolExecutionStarted: (@MainActor @Sendable (String, String) async -> Void)? = nil,
        onAssistantStage: (@Sendable (AgentActivityStage) -> Void)? = nil,
        onAssistantText: (@Sendable (String) -> Void)? = nil,
        onAssistantReasoning: (@Sendable (String) -> Void)? = nil,
        onAssistantMessageSnapshot: (@Sendable (UIMessage) -> Void)? = nil,
        onToolBatchProgress: (@Sendable ([UIMessage]) async -> Void)? = nil,
        onMessagesUpdated: (@Sendable ([UIMessage]) -> Void)? = nil
    ) async -> IOSAgentToolEngineResult {
        let result = await runInternal(
            providerSetting: providerSetting,
            messages: messages,
            params: params,
            citationTracker: citationTracker,
            toolExposureBridge: toolExposureBridge,
            refreshToolExposure: refreshToolExposure,
            mailboxDrain: mailboxDrain,
            drainSteer: drainSteer,
            interjections: interjections,
            consumeEmittedImmediateAck: consumeEmittedImmediateAck,
            prepareRequestMessages: prepareRequestMessages,
            sortPendingToolCalls: sortPendingToolCalls,
            preemptToolBatch: preemptToolBatch,
            resolveUnexposedToolCall: resolveUnexposedToolCall,
            onAssistantTurnStarted: onAssistantTurnStarted,
            onAssistantTurnSuperseded: onAssistantTurnSuperseded,
            onAssistantTurnCompleted: onAssistantTurnCompleted,
            onAssistantProgressPlan: onAssistantProgressPlan,
            onToolExecutionStarted: onToolExecutionStarted,
            onAssistantStage: onAssistantStage,
            onAssistantText: onAssistantText,
            onAssistantReasoning: onAssistantReasoning,
            onAssistantMessageSnapshot: onAssistantMessageSnapshot,
            onToolBatchProgress: onToolBatchProgress,
            onMessagesUpdated: onMessagesUpdated
        )
        return Self.finishingCitation(result, tracker: citationTracker)
    }

    private func providerErrorText(_ error: Error, for setting: ProviderSetting, fallback: String? = nil) -> String {
        #if os(macOS)
        let generic = "模型请求失败，请检查网络、认证与模型配置后重试。"
        let isSIWC = (setting as? ProviderSetting.OpenAI)?.authMode == .chatgptSiwc
        if isSIWC, let planError = DesktopSIWCError.planError(in: error.localizedDescription) {
            return planError.localizedDescription
        }
        if let failure = DesktopProviderFailure.classify(engineError: error) {
            return failure.message
        }
        return isSIWC ? generic : (fallback ?? generic)
        #else
        return error.localizedDescription
        #endif
    }

    private func providerFailureResult(
        _ error: Error,
        providerSetting: ProviderSetting,
        working: [UIMessage],
        steps: Int,
        onMessagesUpdated: (@Sendable ([UIMessage]) -> Void)?
    ) -> IOSAgentToolEngineResult {
        let message = providerErrorText(error, for: providerSetting)
        let failureMessage = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: "[engine] provider error: \(message)", metadata: nil)],
            annotations: [],
            createdAt: Self.nowLocalDateTime(),
            finishedAt: Self.nowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let failedMessages = working + [failureMessage]
        onMessagesUpdated?(failedMessages)
        return IOSAgentToolEngineResult(
            messages: failedMessages,
            stepsExecuted: steps,
            pendingApproval: nil,
            hitStepLimit: false,
            providerFailureMessage: message
        )
    }

    /// The loop body; every terminal return path funnels through the `run`
    /// wrapper's `finishingCitation` so the citation flush (P2-c) happens
    /// exactly once per run regardless of how the run ended.
    private func runInternal(
        providerSetting: ProviderSetting,
        messages: [UIMessage],
        params: TextGenerationParams,
        citationTracker: IOSMemoryCitationTracker?,
        toolExposureBridge: IosToolExposureBridge?,
        refreshToolExposure: (@MainActor @Sendable () async -> Void)?,
        mailboxDrain: (@Sendable () async -> IOSMailboxDrainResult)?,
        drainSteer: (@Sendable () async -> [UIMessage])?,
        interjections: IOSLiveInterjectionSignal?,
        consumeEmittedImmediateAck: (@MainActor @Sendable () async -> String?)?,
        prepareRequestMessages: (@Sendable ([UIMessage]) async throws -> [UIMessage])?,
        sortPendingToolCalls: (@Sendable ([UIMessagePart.Tool]) -> [UIMessagePart.Tool])?,
        preemptToolBatch: (@Sendable ([UIMessagePart.Tool]) async -> String?)?,
        resolveUnexposedToolCall: (@Sendable (UIMessagePart.Tool) async -> [UIMessagePart]?)?,
        onAssistantTurnStarted: (@MainActor @Sendable () async -> Void)?,
        onAssistantTurnSuperseded: (@MainActor @Sendable () -> Void)?,
        onAssistantTurnCompleted: (@Sendable ([UIMessage]) async -> Bool)?,
        onAssistantProgressPlan: (@MainActor @Sendable ([String]) async -> Void)?,
        onToolExecutionStarted: (@MainActor @Sendable (String, String) async -> Void)?,
        onAssistantStage: (@Sendable (AgentActivityStage) -> Void)?,
        onAssistantText: (@Sendable (String) -> Void)?,
        onAssistantReasoning: (@Sendable (String) -> Void)?,
        onAssistantMessageSnapshot: (@Sendable (UIMessage) -> Void)?,
        onToolBatchProgress: (@Sendable ([UIMessage]) async -> Void)?,
        onMessagesUpdated: (@Sendable ([UIMessage]) -> Void)?
    ) async -> IOSAgentToolEngineResult {
        var working = messages
        var effectiveParams = params
        var steps = 0
        // I-5: one guard per `run()` invocation, never carried across runs.
        // The engine instance itself is long-lived/reused (SubAgent, chat
        // background handoff), so this must be a local — a guard stored on
        // `self` would leak one run's repeat-count into the next.
        var loopGuard = IOSToolLoopGuard()

        // Background handoff parity: the input may carry assistant turns whose
        // tool calls were never executed — e.g. the model already decided to
        // generate_image, but the foreground executor was interrupted (lock
        // screen) before it ran. Execute those pre-existing empty-output tools
        // ONCE here, before any streaming, and fill their results in place.
        //
        // Without this, the loop below would first re-prompt the model, which —
        // seeing an unanswered tool call — typically re-issues it, causing the
        // executor to run the SAME call a second time. For costly side effects
        // (image generation burning a Codex credit, a network search) this is a
        // real waste and a correctness hazard. Pre-execution does not consume
        // the `steps` budget: it is finishing work the prior (foreground) run
        // already started, not a fresh reasoning round.
        func scheduledTerminal(steps: Int) -> IOSAgentToolEngineResult? {
            guard !Task.isCancelled, let last = working.last,
                  let turn = ScheduledCardReceipt.terminalTurn(last) else { return nil }
            working[working.count - 1] = turn.message
            let body = last.parts.compactMap { ($0 as? UIMessagePart.Text)?.text }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !turn.reply.isEmpty, turn.reply != body {
                let reply = UIMessage.companion.assistant(prompt: turn.reply)
                working.append(reply)
                onAssistantMessageSnapshot?(reply)
            }
            onMessagesUpdated?(working)
            return IOSAgentToolEngineResult(messages: working, stepsExecuted: steps, pendingApproval: nil,
                hitStepLimit: false, providerFailureMessage: turn.reply.isEmpty && body.isEmpty ? "定时任务缺少可读的 Markdown 结论。" : nil)
        }
        let entryRevision = interjections?.revision
        let entryToolInterruptRevision = interjections?.toolInterruptRevision ?? 0
        let hasPendingTools = interjections != nil && working.contains { message in
            message.role == .assistant && message.getTools().contains { $0.output.isEmpty }
        }
        // An approval decision belongs to the suspended batch. Ordinary follow-ups are read
        // at the next model boundary, after that decision has been applied.
        let pendingInput = hasPendingTools && !configuration.resumingApproval ? await drainSteer?() ?? [] : []
        let hadPendingInput = !pendingInput.isEmpty
        let preExistingResult = await batchExecutor.executePreExistingPendingTools(
            in: working,
            loopGuard: &loopGuard,
            planIsStale: interjections.map { signal in { @Sendable in hadPendingInput || signal.toolInterruptRevision != entryToolInterruptRevision } },
            onToolExecutionStarted: onToolExecutionStarted,
            onPartialMessagesUpdated: onToolBatchProgress
        )
        working = preExistingResult.messages
        working.append(contentsOf: Self.uniqueMailboxMessages(pendingInput, excluding: working))
        onMessagesUpdated?(working)
        if let durabilityFailure = preExistingResult.durabilityFailureMessage {
            return IOSAgentToolEngineResult(
                messages: working,
                stepsExecuted: 0,
                pendingApproval: nil,
                hitStepLimit: false,
                durabilityFailureMessage: durabilityFailure
            )
        }
        if let outcomeUnknown = preExistingResult.toolOutcomeUnknown {
            return IOSAgentToolEngineResult(
                messages: working,
                stepsExecuted: 0,
                pendingApproval: nil,
                hitStepLimit: false,
                toolOutcomeUnknown: outcomeUnknown
            )
        }
        if preExistingResult.wasCancelled {
            return IOSAgentToolEngineResult(
                messages: working,
                stepsExecuted: 0,
                pendingApproval: nil,
                hitStepLimit: false,
                wasCancelled: true
            )
        }
        if preExistingResult.guardStopped {
            return await finalizeAfterToolLoopGuardStop(
                providerSetting: providerSetting,
                messages: working,
                params: effectiveParams,
                stepsExecuted: 0,
                citationTracker: citationTracker,
                prepareRequestMessages: prepareRequestMessages,
                onAssistantTurnStarted: onAssistantTurnStarted,
                onAssistantStage: onAssistantStage,
                onAssistantText: onAssistantText,
                onAssistantReasoning: onAssistantReasoning,
                onAssistantMessageSnapshot: onAssistantMessageSnapshot,
                onMessagesUpdated: onMessagesUpdated
            )
        }
        if let approval = preExistingResult.pendingApproval,
           configuration.honorApprovalPause {
            return IOSAgentToolEngineResult(
                messages: working,
                stepsExecuted: 0,
                pendingApproval: approval,
                hitStepLimit: false
            )
        }

        if !hadPendingInput, entryRevision == interjections?.revision,
           messages.last?.getTools().first?.output.isEmpty == true,
           let terminal = scheduledTerminal(steps: 0) { return terminal }

        while steps < configuration.maxSteps {
            let revision = interjections?.revision ?? 0
            let toolInterruptRevision = interjections?.toolInterruptRevision ?? 0
            if interjections != nil, let drainSteer {
                let updates = await drainSteer()
                if !updates.isEmpty {
                    working.append(contentsOf: Self.uniqueMailboxMessages(updates, excluding: working))
                    onMessagesUpdated?(working)
                }
            }
            let priorCitationIDs = interjections == nil ? nil : citationTracker?.citationIds
            let chunk: MessageChunk
            let cancelledBeforeProvider: Bool
            var transcriptRequest: PromptTranscriptRequest?
            if Task.isCancelled {
                cancelledBeforeProvider = true
            } else {
                await onAssistantTurnStarted?()
                cancelledBeforeProvider = Task.isCancelled
            }
            if cancelledBeforeProvider {
                return IOSAgentToolEngineResult(
                    messages: working,
                    stepsExecuted: steps,
                    pendingApproval: nil,
                    hitStepLimit: false,
                    wasCancelled: true
                )
            }
            #if os(iOS)
            var voicePlan: VoicePhonePlan?
            #endif
            var requestProvider = providerSetting
            request: do {
                #if os(iOS)
                // Feed the existing ledger, approval, cancellation and timeline callbacks exactly once.
                if steps == 0, !configuration.resumesWorker, !hasPendingTools,
                   let user = working.last, user.role == .user, user.parts.count == 1,
                   let text = user.parts.first as? UIMessagePart.Text,
                   let phone = executors["phone_system"] as? IOSPhoneControlToolExecutor,
                   let plan = await phone.takeVoicePlan(anchor: user.id.toHexDashString(), text: text.text),
                   executors[plan.tool] is IOSPhoneControlToolExecutor, !Task.isCancelled,
                   interjections.map({ $0.revision == revision }) != false {
                    voicePlan = plan
                    if !plan.summaryOnly {
                        chunk = plan.chunk()
                        break request
                    }
                }
                let hasGoal = effectiveParams.tools.contains { $0.name == "phone_run_goal" }
                let phone = hasGoal ? executors["phone_run_goal"] as? IOSPhoneControlToolExecutor : nil
                let route = await phone?.planningDriverRoute
                let projectedParams = IOSPhoneAutomationRequestPolicy.projectTools(effectiveParams, route: route)
                let plannedMessages = IOSPhoneAutomationRequestPolicy.requestMessages(
                    working, tools: projectedParams.tools,
                    goalPlanningActive: hasGoal && (route?.effective == .decisionFirst || IOSPhoneAutomationRequestPolicy.liveGoalPlanningActiveProvider()),
                    decisionFirst: route?.effective == .decisionFirst
                )
                #else
                let projectedParams = effectiveParams
                let plannedMessages = working
                #endif
                let upload = try await prepareRequestMessages?(plannedMessages) ?? plannedMessages
                let timed = requestMessagesWithCurrentTime(upload)
                func project(_ request: IOSAgentProviderStep.PreparedStepRequest) -> [UIMessage] {
                    let capabilities = PromptTranscriptCapabilities.companion.resolve(
                        setting: request.providerSetting, model: request.params.model
                    )
                    transcriptRequest = capabilities.systemUpdates ? PromptTranscript.shared.prepare(
                        canonicalMessages: working, preparedMessages: timed, tools: request.params.tools
                    ) : nil
                    return Self.ensuringToolCallReasoningForThinkingRequest(
                        in: transcriptRequest?.messages ?? timed, reasoningLevel: request.params.reasoningLevel
                    )
                }

                var selected: (IOSAgentProviderStep, IOSAgentProviderStep.PreparedStepRequest, [UIMessage])?
                if let automationModel, !projectedParams.tools.isEmpty,
                   AutomationModelRoute.continuesAutomation(working),
                   let automation = await automationModel(.init(messages: timed, params: projectedParams)) {
                    if automation.followsChat {
                        // Preserve the live chat transport, headers, sampling and tool projection.
                        if automation.params.model.id == projectedParams.model.id {
                            let params = projectedParams.replacingReasoningLevel(automation.params.reasoningLevel)
                            let prepared = try await providerStep.prepareStepRequest(providerSetting: providerSetting, params: params)
                            selected = (providerStep, prepared, project(prepared))
                        }
                    } else if AutomationModelRoute.accepts(timed, model: automation.params.model) {
                        let step = IOSAgentProviderStep(provider: automation.transport)
                        requestProvider = automation.provider
                        if let prepared = try await automation.prepareStep(step, tools: projectedParams.tools) {
                            let projected = project(prepared)
                            #if os(iOS)
                            if await automation.fits(.init(messages: projected, params: prepared.params)) {
                                selected = (step, prepared, projected)
                            }
                            #else
                            selected = (step, prepared, projected)
                            #endif
                        }
                    }
                }
                let step: IOSAgentProviderStep
                let preparedRequest: IOSAgentProviderStep.PreparedStepRequest
                let requestMessages: [UIMessage]
                if let selected {
                    (step, preparedRequest, requestMessages) = selected
                } else {
                    requestProvider = providerSetting
                    step = providerStep
                    let params = await phoneRequestParams(projectedParams, providerSetting: providerSetting, messages: working)
                    preparedRequest = try await step.prepareStepRequest(providerSetting: providerSetting, params: params)
                    requestMessages = project(preparedRequest)
                }
                if let ledger, let ledgerRunId {
                    let snapshot = IOSRunRequestSnapshot.make(
                        roundIndex: steps + 1,
                        providerSetting: preparedRequest.providerSetting,
                        messages: requestMessages,
                        params: preparedRequest.params
                    )
                    guard await ledger.recordRequestSnapshot(
                        runId: ledgerRunId,
                        snapshot: snapshot
                    ) else {
                        throw NSError(
                            domain: "IOSAgentToolEngine.RequestSnapshot",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "request snapshot ledger write failed"]
                        )
                    }
                }
                let stream: @Sendable () async throws -> MessageChunk = { [step, requestMessages] in
                    try await step.streamStep(
                        request: preparedRequest, messages: requestMessages, citationTracker: citationTracker,
                        onAssistantStage: onAssistantStage, onAssistantText: onAssistantText,
                        onAssistantReasoning: onAssistantReasoning, onAssistantMessageSnapshot: onAssistantMessageSnapshot
                    )
                }
                if let interjections {
                    chunk = try await interjections.stream(at: revision, operation: stream)
                } else {
                    chunk = try await stream()
                }
            } catch is IOSLiveInterjectionSignal.Superseded {
                await onAssistantTurnSuperseded?()
                if let priorCitationIDs { citationTracker?.discardAttempt(restoring: priorCitationIDs) }
                onMessagesUpdated?(working)
                // Retire any durable response cursor as well as the UI's provisional draft.
                if let onAssistantTurnCompleted, !(await onAssistantTurnCompleted(working)) {
                    return IOSAgentToolEngineResult(messages: working, stepsExecuted: steps, pendingApproval: nil,
                        hitStepLimit: false, durabilityFailureMessage: "superseded response checkpoint write failed")
                }
                continue
            } catch let failure as StreamStepFailure {
                let cancelled = failure.underlying is CancellationError
                    || (failure.underlying as? URLError)?.code == .cancelled
                    || Task.isCancelled
                if let assistant = failure.assistant {
                    let recorded = transcriptRequest.map {
                        PromptTranscript.shared.recordResponse(message: assistant, request: $0)
                    } ?? assistant
                    working.append(recorded)
                    let outputs = batchExecutor.pendingToolCalls(in: assistant).map { tool in
                        (tool: tool, parts: [UIMessagePart.Text(text: IOSToolFailurePayload.json(
                            toolName: tool.toolName,
                            reason: cancelled ? "Generation cancelled." : "Generation failed before the tool call completed.",
                            denied: cancelled,
                            status: cancelled ? "denied" : "failed"
                        ), metadata: nil)] as [UIMessagePart])
                    }
                    working = batchExecutor.applyToolOutputs(outputs, to: working)
                }
                if cancelled {
                    onMessagesUpdated?(working)
                    return IOSAgentToolEngineResult(messages: working, stepsExecuted: steps,
                                                    pendingApproval: nil, hitStepLimit: false, wasCancelled: true)
                }
                return providerFailureResult(failure.underlying, providerSetting: requestProvider, working: working, steps: steps, onMessagesUpdated: onMessagesUpdated)
            } catch is CancellationError {
                return IOSAgentToolEngineResult(messages: working, stepsExecuted: steps,
                                                pendingApproval: nil, hitStepLimit: false, wasCancelled: true)
            } catch {
                return providerFailureResult(error, providerSetting: requestProvider, working: working, steps: steps, onMessagesUpdated: onMessagesUpdated)
            }

            let rawAssistantMessage = assistantMessage(from: chunk)
            if Self.reachedOutputLimit(chunk) {
                let recorded = rawAssistantMessage.map { message in
                    transcriptRequest.map { PromptTranscript.shared.recordResponse(message: message, request: $0) } ?? message
                }
                let limitedMessages = recorded.map { working + [$0] } ?? working
                onMessagesUpdated?(limitedMessages)
                return IOSAgentToolEngineResult(
                    messages: limitedMessages,
                    stepsExecuted: steps + 1,
                    pendingApproval: nil,
                    hitStepLimit: false,
                    providerFailureMessage: "模型回复达到输出上限，请重试。",
                    hitOutputLimit: true
                )
            }
            let emittedTools = batchExecutor.pendingToolCalls(in: rawAssistantMessage)
            let alreadyCompleted = batchExecutor.completedToolKeys(in: working)
            let assistantMessage: UIMessage? = rawAssistantMessage.flatMap { message in
                let retained: UIMessage?
                if message.role != MessageRole.assistant || alreadyCompleted.isEmpty {
                    retained = message
                } else {
                    let retainedParts = message.parts.filter { part in
                        guard let tool = part as? UIMessagePart.Tool, tool.output.isEmpty else {
                            return true
                        }
                        return !alreadyCompleted.contains(IOSAgentToolBatchExecutor.toolCallKey(tool))
                    }
                    if retainedParts.isEmpty {
                        retained = nil
                    } else if retainedParts.count == message.parts.count {
                        retained = message
                    } else {
                        retained = UIMessage(
                            id: message.id,
                            role: message.role,
                            parts: retainedParts,
                            annotations: message.annotations,
                            createdAt: message.createdAt,
                            finishedAt: message.finishedAt,
                            modelId: message.modelId,
                            usage: message.usage,
                            translation: message.translation
                        )
                    }
                }
                guard let retained else { return nil }
                return transcriptRequest.map {
                    PromptTranscript.shared.recordResponse(message: retained, request: $0)
                } ?? retained
            }
            let emittedImmediateAck: String? = (steps == 0 && !configuration.resumesWorker)
                ? await consumeEmittedImmediateAck?()
                : nil
            let assistantMessageWithAck: UIMessage?
            if let ack = emittedImmediateAck?.trimmingCharacters(in: .whitespacesAndNewlines), !ack.isEmpty {
                if let assistantMessage {
                    assistantMessageWithAck = Self.mergingImmediateAck(ack, into: assistantMessage)
                } else {
                    assistantMessageWithAck = UIMessage.companion.assistant(prompt: ack)
                }
            } else {
                assistantMessageWithAck = assistantMessage
            }
            if let assistantMessageWithAck {
                // 入列前先脱敏：含明文密码/私钥的 tool 调用不能经
                // onMessagesUpdated → ChatViewModel.messages，也不能经
                // onAssistantTurnCompleted → 续跑快照落盘。执行用的原始参数
                // 只留在 assistantMessage 的内存副本里（下面 pendingTools 取它）。
                working.append(IOSSecretArgumentRedaction.redactingSecrets(in: assistantMessageWithAck))
                onMessagesUpdated?(working)
            }

            // Only fresh pending tools remain in the retained assistant turn.
            // Completed echoes are removed without discarding concurrent text
            // or a different tool call emitted by the same provider response.
            let pendingTools = batchExecutor.pendingToolCalls(in: assistantMessage)

            // Before committing the checkpoint or dispatching newly emitted tools, check whether
            // the user sent a live steering supplement (e.g. after a visible text segment was
            // already streamed). Preserve all already-committed visible content on the redacted
            // assistant turn, strip only the un-dispatched pending tools so old-target tools
            // never run or land in durable checkpoints, append deduplicated steers, checkpoint
            // durably, and re-plan with the new user input.
            if !pendingTools.isEmpty, interjections != nil, let drainSteer, steps + 1 < configuration.maxSteps {
                let rawSteers = await drainSteer()
                let preToolSteers = Self.uniqueMailboxMessages(rawSteers, excluding: working)
                if !preToolSteers.isEmpty {
                    let pendingCallIDs = Set(pendingTools.map(\.toolCallId))
                    if let current = assistantMessageWithAck,
                       let lastWorking = working.last,
                       lastWorking.id == current.id {
                        let retainedParts = lastWorking.parts.filter { part in
                            guard let tool = part as? UIMessagePart.Tool else { return true }
                            return !pendingCallIDs.contains(tool.toolCallId)
                        }
                        if retainedParts.isEmpty {
                            working.removeLast()
                        } else {
                            let preserved = UIMessage(
                                id: lastWorking.id,
                                role: lastWorking.role,
                                parts: retainedParts,
                                annotations: lastWorking.annotations,
                                createdAt: lastWorking.createdAt,
                                finishedAt: lastWorking.finishedAt,
                                modelId: lastWorking.modelId,
                                usage: lastWorking.usage,
                                translation: lastWorking.translation
                            )
                            working[working.count - 1] = preserved
                        }
                    }
                    working.append(contentsOf: preToolSteers)
                    onMessagesUpdated?(working)
                    if let onAssistantTurnCompleted, !(await onAssistantTurnCompleted(working)) {
                        return IOSAgentToolEngineResult(
                            messages: working, stepsExecuted: steps + 1, pendingApproval: nil,
                            hitStepLimit: false, durabilityFailureMessage: "response continuation checkpoint write failed"
                        )
                    }
                    steps += 1
                    continue
                }
            }

            // The response owner must durably retire its server cursor before any
            // tool or later model round can advance this same run.
            if let onAssistantTurnCompleted, !(await onAssistantTurnCompleted(working)) {
                return IOSAgentToolEngineResult(
                    messages: working, stepsExecuted: steps + 1, pendingApproval: nil,
                    hitStepLimit: false, durabilityFailureMessage: "response continuation checkpoint write failed"
                )
            }

            if pendingTools.isEmpty {
                let hasAssistantContent = assistantMessage?.parts.contains { part in
                    if let text = part as? UIMessagePart.Text {
                        return !text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                    if let tool = part as? UIMessagePart.Tool {
                        return !tool.output.isEmpty
                    }
                    return true
                } ?? false
                if !emittedTools.isEmpty, !hasAssistantContent {
                    // The provider only echoed calls that were already completed.
                    // Drop any whitespace-only remainder and ask for the final answer.
                    if assistantMessage != nil {
                        working.removeLast()
                        onMessagesUpdated?(working)
                    }
                    steps += 1
                    continue
                }
                // A child can receive a followup while the provider is
                // producing a plain-text turn. Give the mailbox one final
                // boundary before returning, while reserving a round to let
                // the provider consume any newly delivered messages.
                if let mailboxDrain, steps + 1 < configuration.maxSteps {
                    let drained = Self.uniqueMailboxMessages(
                        (await mailboxDrain()).values,
                        excluding: working
                    )
                    if !drained.isEmpty {
                        working.append(contentsOf: drained)
                        onMessagesUpdated?(working)
                        steps += 1
                        continue
                    }
                }
                // No more tool calls — the model is done.
                return IOSAgentToolEngineResult(
                    messages: working,
                    stepsExecuted: steps + 1,
                    pendingApproval: nil,
                    hitStepLimit: false
                )
            }

            // P0-2 hook: 批量准入闸门(前台预算/硬失败语义)。CGC 在流完成后、
            // 执行前裁定本轮未决调用——预算耗尽或彻底未知的名字不进入执行,
            // 整批以失败文案原地收口并终止 run。nil = 放行(引擎现状)。
            if let preemptToolBatch,
               let batchFailureText = await preemptToolBatch(pendingTools) {
                let preemptedOutputs: [(tool: UIMessagePart.Tool, parts: [UIMessagePart])] = pendingTools.map {
                    (tool: $0, parts: [UIMessagePart.Text(text: batchFailureText, metadata: nil)])
                }
                working = batchExecutor.applyToolOutputs(preemptedOutputs, to: working)
                onMessagesUpdated?(working)
                return IOSAgentToolEngineResult(
                    messages: working,
                    stepsExecuted: steps + 1,
                    pendingApproval: nil,
                    hitStepLimit: false,
                    guardStopped: true
                )
            }

            // Execute every pending tool in this turn (batch), then fill all
            // of them in place before the next round — mirrors Android's
            // AgentToolDispatcher.executeBatch.
            // P0-2 hook: `sortPendingToolCalls` may re-order the batch before
            // execution (foreground pins kind-priority today); default nil
            // keeps the model's emission order (engine status quo).
            let orderedPendingTools = sortPendingToolCalls?(pendingTools) ?? pendingTools
            let batchResult = await batchExecutor.executeBatch(
                orderedPendingTools,
                isUserInitiated: false,
                loopGuard: &loopGuard,
                resolveUnexposedToolCall: resolveUnexposedToolCall,
                planIsStale: interjections.map { signal in { @Sendable in signal.toolInterruptRevision != toolInterruptRevision } },
                onToolExecutionStarted: onToolExecutionStarted,
                baseMessages: working,
                onPartialMessagesUpdated: onToolBatchProgress
            )
            if let durabilityFailure = batchResult.durabilityFailureMessage {
                working = batchExecutor.applyToolOutputs(batchResult.outputs, to: working)
                onMessagesUpdated?(working)
                return IOSAgentToolEngineResult(
                    messages: working,
                    stepsExecuted: steps + 1,
                    pendingApproval: nil,
                    hitStepLimit: false,
                    durabilityFailureMessage: durabilityFailure
                )
            }
            if let outcomeUnknown = batchResult.toolOutcomeUnknown {
                working = batchExecutor.applyToolOutputs(batchResult.outputs, to: working)
                onMessagesUpdated?(working)
                return IOSAgentToolEngineResult(
                    messages: working,
                    stepsExecuted: steps + 1,
                    pendingApproval: nil,
                    hitStepLimit: false,
                    toolOutcomeUnknown: outcomeUnknown
                )
            }
            if batchResult.wasCancelled {
                working = batchExecutor.applyToolOutputs(batchResult.outputs, to: working)
                onMessagesUpdated?(working)
                return IOSAgentToolEngineResult(
                    messages: working,
                    stepsExecuted: steps + 1,
                    pendingApproval: nil,
                    hitStepLimit: false,
                    wasCancelled: true
                )
            }
            if let approval = batchResult.pendingApproval, configuration.honorApprovalPause {
                working = batchExecutor.applyToolOutputs(batchResult.outputs, to: working)
                onMessagesUpdated?(working)
                return IOSAgentToolEngineResult(
                    messages: working,
                    stepsExecuted: steps + 1,
                    pendingApproval: approval,
                    hitStepLimit: false
                )
            }
            working = batchExecutor.applyToolOutputs(batchResult.outputs, to: working)
            onMessagesUpdated?(working)

            // All calls in this batch have completed and their outputs have
            // been applied above. A yielded wait must now release the run
            // before either exposure refresh or mailbox/steer drain: the host
            // terminal path owns the queued user input and starts the next
            // foreground run. This also preserves every later tool result
            // from the same provider batch.
            let yielded = !batchResult.guardStopped && batchResult.outputs.contains {
                Self.isForegroundYield(tool: $0.tool, parts: $0.parts)
            }
            if yielded {
                return IOSAgentToolEngineResult(
                    messages: working,
                    stepsExecuted: steps + 1,
                    pendingApproval: nil,
                    hitStepLimit: false,
                    yielded: true
                )
            }

            // A sole scheduled render already supplied the complete Markdown answer. Only the
            // host's private tool receipt can end the turn; normal chat and mixed batches continue.
            if !batchResult.guardStopped, emittedTools.count == 1, batchResult.outputs.count == 1,
               interjections.map({ $0.revision == revision }) != false,
               let terminal = scheduledTerminal(steps: steps + 1) { return terminal }

            #if os(iOS)
            if !batchResult.guardStopped, !Task.isCancelled, !batchResult.outputs.isEmpty,
               interjections.map({ $0.revision == revision }) != false,
               batchResult.outputs.allSatisfy({ $0.tool.toolName == VoiceMessageTool.name && $0.parts.first is UIMessagePart.Audio }),
               let last = working.last, last.parts.contains(where: { $0 is UIMessagePart.Audio }) {
                onAssistantMessageSnapshot?(last)
                return IOSAgentToolEngineResult(messages: working, stepsExecuted: steps + 1,
                                                pendingApproval: nil, hitStepLimit: false)
            }
            // Deterministic short-circuit for unambiguous single-step phone control actions
            // after the first tool batch confirms the requested effect.
            if steps == 0, !configuration.resumesWorker, !batchResult.guardStopped, !Task.isCancelled,
               interjections.map({ $0.revision == revision }) != false,
               let directReply = IOSPhoneControlShortCircuitPolicy.directReplyIfEligible(
                   messages: working,
                   voicePlan: voicePlan,
                   batchOutputs: batchResult.outputs.map { ($0.tool, $0.parts) }
               ) {
                if let voicePlan, let phone = executors[voicePlan.tool] as? IOSPhoneControlToolExecutor {
                    await phone.finishVoiceNavigation()
                }
                let textPart = UIMessagePart.Text(text: directReply, metadata: nil)
                if let last = working.last, last.role == MessageRole.assistant {
                    let updatedAssistant = UIMessage(
                        id: last.id,
                        role: last.role,
                        parts: last.parts + [textPart],
                        annotations: last.annotations,
                        createdAt: last.createdAt,
                        finishedAt: last.finishedAt,
                        modelId: last.modelId,
                        usage: last.usage,
                        translation: last.translation
                    )
                    working[working.count - 1] = updatedAssistant
                    onAssistantText?(directReply)
                    onAssistantMessageSnapshot?(updatedAssistant)
                }
                onMessagesUpdated?(working)
                return IOSAgentToolEngineResult(
                    messages: working,
                    stepsExecuted: steps + 1,
                    pendingApproval: nil,
                    hitStepLimit: false
                )
            }
            #endif

            // P0-a Fix C: re-derive the request params from the run bridge's
            // CURRENT exposure after every executed batch, so a tool_search
            // hit from THIS round is declared on the NEXT round (background
            // handoff closed loop). Without a bridge the params stay frozen.
            if let bridge = toolExposureBridge {
                await refreshToolExposure?()
                effectiveParams = effectiveParams.replacingTools(bridge.visibleTools())
                // M2: same refresh point — rebuild the executor table for the
                // current round's visible tools (chat background only; the
                // rebuilder re-registers through backgroundToolExecutors with
                // the round's params/bridge captured inside the closures).
                // Without a rebuilder the table stays frozen (SubAgent/Novel).
                if let executorRebuilder {
                    // Both foreground and background factories read a
                    // MainActor-owned ChatToolRuntime. Preserve that executor
                    // boundary when the model loop resumes on a worker thread.
                    let rebuilt = await MainActor.run { [params = effectiveParams] in
                        RebuiltExecutors(value: executorRebuilder(params))
                    }
                    executors = rebuilt.value
                }
            }

            // P1-d: mailbox drain 与 replacingTools 同点——每轮批量执行后、下一轮
            // streamStep 之前。drain 闭包把本会话信封渲染为 user 消息返回，
            // 追加进 working（下一轮 upload 折入），闭包内完成持久化（后台无 UI
            // 上屏）。SubAgent/Novel 不传 → 零影响；Room drain 的事务加固保证
            // 同会话前后台双 drain 最多折入一次（loser 返回空）。
            // There must be another provider round after a drain.  At the
            // final allowed tool round, marking a mailbox envelope delivered
            // would make it disappear from pending without ever reaching the
            // model.  The coordinator's terminal continuation will retry it
            // after this run is released.
            if let mailboxDrain,
               !batchResult.guardStopped,
               steps + 1 < configuration.maxSteps {
                let drained = Self.uniqueMailboxMessages(
                    (await mailboxDrain()).values,
                    excluding: working
                )
                if !drained.isEmpty {
                    working.append(contentsOf: drained)
                    onMessagesUpdated?(working)
                }
            }

            // P0-2 hook: steer drain 与 mailbox 同点、紧随其后——顺序对齐前台
            // CGC 的轮边界消费（先 mailbox 后 steer）。drained steer 消息折入
            // 下一轮 upload；不传 = 零影响（SubAgent/Novel 现状）。
            if interjections == nil, let drainSteer,
               !batchResult.guardStopped,
               steps + 1 < configuration.maxSteps {
                let steered = await drainSteer()
                if !steered.isEmpty {
                    working.append(contentsOf: steered)
                    onMessagesUpdated?(working)
                }
            }

            // I-5: do not execute a truly stationary third call, but still give
            // the model one bounded, tool-free turn to explain what was learned
            // and what remains incomplete. Ending immediately after the red tool
            // capsule leaves the user with no answer at all.
            if batchResult.guardStopped {
                return await finalizeAfterToolLoopGuardStop(
                    providerSetting: providerSetting,
                    messages: working,
                    params: effectiveParams,
                    stepsExecuted: steps + 1,
                    citationTracker: citationTracker,
                    prepareRequestMessages: prepareRequestMessages,
                    onAssistantTurnStarted: onAssistantTurnStarted,
                    onAssistantStage: onAssistantStage,
                    onAssistantText: onAssistantText,
                    onAssistantReasoning: onAssistantReasoning,
                    onAssistantMessageSnapshot: onAssistantMessageSnapshot,
                    onMessagesUpdated: onMessagesUpdated
                )
            }

            steps += 1
        }

        // Reached the step limit with tool calls still pending.
        return IOSAgentToolEngineResult(
            messages: working,
            stepsExecuted: steps,
            pendingApproval: nil,
            hitStepLimit: true
        )
    }

    /// A loop-guard stop is a failed run, but it must still be a readable one.
    /// Give the provider exactly one extra request with an empty tool list and a
    /// request-only instruction to summarize. The instruction is not persisted
    /// into the conversation; only the final assistant answer is.
    private func finalizeAfterToolLoopGuardStop(
        providerSetting: ProviderSetting,
        messages: [UIMessage],
        params: TextGenerationParams,
        stepsExecuted: Int,
        citationTracker: IOSMemoryCitationTracker?,
        prepareRequestMessages: (@Sendable ([UIMessage]) async throws -> [UIMessage])?,
        onAssistantTurnStarted: (@MainActor @Sendable () async -> Void)?,
        onAssistantStage: (@Sendable (AgentActivityStage) -> Void)?,
        onAssistantText: (@Sendable (String) -> Void)?,
        onAssistantReasoning: (@Sendable (String) -> Void)?,
        onAssistantMessageSnapshot: (@Sendable (UIMessage) -> Void)?,
        onMessagesUpdated: (@Sendable ([UIMessage]) -> Void)?
    ) async -> IOSAgentToolEngineResult {
        guard configuration.summarizeLoopGuardStop, !Task.isCancelled else {
            return IOSAgentToolEngineResult(
                messages: messages,
                stepsExecuted: stepsExecuted,
                pendingApproval: nil,
                hitStepLimit: false,
                wasCancelled: Task.isCancelled,
                guardStopped: true
            )
        }

        var transcriptRequest: PromptTranscriptRequest?
        do {
            await onAssistantTurnStarted?()
            try Task.checkCancellation()

            #if os(iOS)
            let summaryMessages = IOSPhoneAutomationRequestPolicy.requestMessages(messages, tools: [])
            #else
            let summaryMessages = messages
            #endif
            let preparedMessages = try await prepareRequestMessages?(summaryMessages) ?? summaryMessages
            var requestMessages = [Self.toolLoopGuardFinalizationInstruction()]
                + requestMessagesWithCurrentTime(preparedMessages)
            let summaryParams = await phoneRequestParams(params, providerSetting: providerSetting, messages: messages)
            let preparedRequest = try await providerStep.prepareStepRequest(
                providerSetting: providerSetting,
                params: summaryParams.replacingTools([])
            )
            let transcriptCapabilities = PromptTranscriptCapabilities.companion.resolve(
                setting: preparedRequest.providerSetting,
                model: preparedRequest.params.model
            )
            if transcriptCapabilities.systemUpdates {
                let prepared = PromptTranscript.shared.prepare(
                    canonicalMessages: messages,
                    preparedMessages: requestMessages,
                    tools: preparedRequest.params.tools
                )
                requestMessages = prepared.messages
                transcriptRequest = prepared
            }
            requestMessages = Self.ensuringToolCallReasoningForThinkingRequest(
                in: requestMessages,
                reasoningLevel: preparedRequest.params.reasoningLevel
            )
            if let ledger, let ledgerRunId {
                let snapshot = IOSRunRequestSnapshot.make(
                    roundIndex: stepsExecuted + 1,
                    providerSetting: preparedRequest.providerSetting,
                    messages: requestMessages,
                    params: preparedRequest.params
                )
                guard await ledger.recordRequestSnapshot(runId: ledgerRunId, snapshot: snapshot) else {
                    throw NSError(
                        domain: "IOSAgentToolEngine.RequestSnapshot",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "request snapshot ledger write failed"]
                    )
                }
            }

            let chunk = try await providerStep.streamStep(
                request: preparedRequest,
                messages: requestMessages,
                citationTracker: citationTracker,
                onAssistantStage: onAssistantStage,
                onAssistantText: onAssistantText,
                onAssistantReasoning: onAssistantReasoning,
                onAssistantMessageSnapshot: onAssistantMessageSnapshot
            )
            let reachedOutputLimit = Self.reachedOutputLimit(chunk)
            var finalMessages = messages
            if let rawAssistant = toolFreeAssistantMessage(from: assistantMessage(from: chunk)) {
                let assistant = transcriptRequest.map {
                    PromptTranscript.shared.recordResponse(message: rawAssistant, request: $0)
                } ?? rawAssistant
                finalMessages.append(assistant)
            } else {
                finalMessages.append(Self.toolLoopGuardFallbackMessage())
            }
            onMessagesUpdated?(finalMessages)
            return IOSAgentToolEngineResult(
                messages: finalMessages,
                stepsExecuted: stepsExecuted + 1,
                pendingApproval: nil,
                hitStepLimit: false,
                providerFailureMessage: reachedOutputLimit ? "模型收尾回复达到输出上限，请重试。" : nil,
                hitOutputLimit: reachedOutputLimit,
                guardStopped: true
            )
        } catch let failure as StreamStepFailure {
            let cancelled = failure.underlying is CancellationError
                || (failure.underlying as? URLError)?.code == .cancelled
                || Task.isCancelled
            var finalMessages = messages
            if let assistant = failure.assistant {
                let parts = assistant.parts.filter { !($0 is UIMessagePart.Tool) }
                if !parts.isEmpty {
                    let toolFreeAssistant = UIMessage(
                        id: assistant.id, role: assistant.role, parts: parts,
                        annotations: assistant.annotations, createdAt: assistant.createdAt,
                        finishedAt: assistant.finishedAt, modelId: assistant.modelId,
                        usage: assistant.usage, translation: assistant.translation
                    )
                    let recorded = transcriptRequest.map {
                        PromptTranscript.shared.recordResponse(message: toolFreeAssistant, request: $0)
                    } ?? toolFreeAssistant
                    finalMessages.append(recorded)
                }
            }
            let failureText = providerErrorText(failure.underlying, for: providerSetting, fallback: failure.underlying.localizedDescription)
            if !cancelled {
                finalMessages.append(Self.toolLoopGuardFallbackMessage(error: failureText))
            }
            onMessagesUpdated?(finalMessages)
            return IOSAgentToolEngineResult(
                messages: finalMessages, stepsExecuted: stepsExecuted,
                pendingApproval: nil, hitStepLimit: false,
                providerFailureMessage: cancelled ? nil : failureText,
                wasCancelled: cancelled, guardStopped: true
            )
        } catch is CancellationError {
            return IOSAgentToolEngineResult(
                messages: messages,
                stepsExecuted: stepsExecuted,
                pendingApproval: nil,
                hitStepLimit: false,
                wasCancelled: true,
                guardStopped: true
            )
        } catch {
            let failureText = providerErrorText(error, for: providerSetting, fallback: error.localizedDescription)
            let fallback = Self.toolLoopGuardFallbackMessage(error: failureText)
            let finalMessages = messages + [fallback]
            onMessagesUpdated?(finalMessages)
            return IOSAgentToolEngineResult(
                messages: finalMessages,
                stepsExecuted: stepsExecuted,
                pendingApproval: nil,
                hitStepLimit: false,
                providerFailureMessage: failureText,
                guardStopped: true
            )
        }
    }

    /// A provider may ignore the empty tool list. Never persist another pending
    /// call from the one-shot finalization request; keep only its readable text.
    private func toolFreeAssistantMessage(from message: UIMessage?) -> UIMessage? {
        guard let message, message.role == MessageRole.assistant else { return nil }
        let parts = message.parts.filter { !($0 is UIMessagePart.Tool) }
        let hasText = parts.contains { part in
            guard let text = part as? UIMessagePart.Text else { return false }
            return !text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard hasText else { return nil }
        return UIMessage(
            id: message.id,
            role: message.role,
            parts: parts,
            annotations: message.annotations,
            createdAt: message.createdAt,
            finishedAt: message.finishedAt,
            modelId: message.modelId,
            usage: message.usage,
            translation: message.translation
        )
    }

    private static func toolLoopGuardFinalizationInstruction() -> UIMessage {
        UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.system,
            parts: [UIMessagePart.Text(
                text: "工具循环保护刚拒绝了一个连续重复调用。不要再调用任何工具；仅根据已有对话和工具结果直接给用户最终答复，明确说明已确认的信息、未完成的部分及原因，并给出简短的下一步。",
                metadata: nil
            )],
            annotations: [],
            createdAt: Self.nowLocalDateTime(),
            finishedAt: Self.nowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
    }

    private static func toolLoopGuardFallbackMessage(error: String? = nil) -> UIMessage {
        let suffix = error.map { "收尾回复失败：\($0)" }
            ?? "模型没有返回可显示的收尾内容。"
        return UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(
                text: "已停止连续重复的工具调用，并保留现有结果。\(suffix)",
                metadata: nil
            )],
            annotations: [],
            createdAt: Self.nowLocalDateTime(),
            finishedAt: Self.nowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
    }

    /// P2-c: run 终结统一收口——完成/失败/取消/限步/审批暂停的每个返回路径都
    /// 经 `run` 包装层走到这里。`finish()` 幂等；flush 出的剩余可见文本（未闭合
    /// 标签在 EOF 时按 codex 同款 auto-close 整段吞进 citation，不外泄）并入终态
    /// 消息快照。nil → 原样返回，SubAgent/Novel 零变化。
    private static func finishingCitation(
        _ result: IOSAgentToolEngineResult,
        tracker: IOSMemoryCitationTracker?
    ) -> IOSAgentToolEngineResult {
        guard let tracker else { return result }
        let remainder = tracker.finish()
        guard !remainder.isEmpty else { return result }
        return IOSAgentToolEngineResult(
            messages: IOSMemoryCitationTracker.appendingCitationRemainder(remainder, to: result.messages),
            stepsExecuted: result.stepsExecuted,
            pendingApproval: result.pendingApproval,
            hitStepLimit: result.hitStepLimit,
            providerFailureMessage: result.providerFailureMessage,
            durabilityFailureMessage: result.durabilityFailureMessage,
            toolOutcomeUnknown: result.toolOutcomeUnknown,
            hitOutputLimit: result.hitOutputLimit,
            wasCancelled: result.wasCancelled,
            guardStopped: result.guardStopped
        )
    }

    /// Executes only the pending tool calls already present in `messages`.
    /// Used by direct image-edit background handoff where no follow-up model
    /// turn should be requested after the tool result is filled.
    public func executePreExistingToolsOnly(messages: [UIMessage]) async -> IOSAgentToolEngineResult {
        // Standalone entry point (bypasses `run()`), so it needs its own
        // fresh, local guard — same "never carried across runs" rule as `run`.
        var loopGuard = IOSToolLoopGuard()
        let result = await batchExecutor.executePreExistingPendingTools(
            in: messages,
            loopGuard: &loopGuard,
            onToolExecutionStarted: nil
        )
        return IOSAgentToolEngineResult(
            messages: result.messages,
            stepsExecuted: 0,
            pendingApproval: result.pendingApproval,
            hitStepLimit: false,
            durabilityFailureMessage: result.durabilityFailureMessage,
            toolOutcomeUnknown: result.toolOutcomeUnknown,
            wasCancelled: result.wasCancelled,
            guardStopped: result.guardStopped
        )
    }

    // MARK: - Internals

    /// Places a shown immediate-ack text part into Step 0's assistant message
    /// right before `tool_calls` (and before main text unless duplicated), after
    /// any leading `Reasoning` parts — never inside the reasoning chain, and
    /// strictly after the current turn's user message so Prompt Cache prefixes stay untouched.
    static func mergingImmediateAck(_ ack: String, into message: UIMessage) -> UIMessage {
        let trimmedAck = ack.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAck.isEmpty, message.role == MessageRole.assistant else { return message }
        if let firstText = message.parts.compactMap({ $0 as? UIMessagePart.Text }).first,
           firstText.text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(trimmedAck) {
            return message
        }
        var parts = message.parts
        var insertIndex = 0
        while insertIndex < parts.count, parts[insertIndex] is UIMessagePart.Reasoning {
            insertIndex += 1
        }
        parts.insert(UIMessagePart.Text(text: trimmedAck, metadata: nil), at: insertIndex)
        return UIMessage(
            id: message.id,
            role: message.role,
            parts: parts,
            annotations: message.annotations,
            createdAt: message.createdAt,
            finishedAt: message.finishedAt,
            modelId: message.modelId,
            usage: message.usage,
            translation: message.translation
        )
    }

    private func assistantMessage(from chunk: MessageChunk) -> UIMessage? {
        for choice in chunk.choices {
            if let message = choice.message ?? choice.delta {
                return message
            }
        }
        return nil
    }

    private static func reachedOutputLimit(_ chunk: MessageChunk) -> Bool {
        let reasons = Set(chunk.choices.compactMap { $0.finishReason?.lowercased() })
        return !reasons.isDisjoint(with: ["length", "max_tokens", "max_output_tokens"])
    }

    /// DeepSeek / Kimi / MiMo thinking mode (`reasoningLevel != .off`) requires every
    /// assistant `tool_calls` message in the current turn to carry `reasoning_content`.
    /// When Round 0 ran with `.off` for fast first-token response and emitted a tool call,
    /// synthesize a request-only `UIMessagePart.Reasoning` before the tool group so
    /// Round 1+ (`thinking: enabled`) never fails HTTP 400 while keeping `working` clean.
    static func ensuringToolCallReasoningForThinkingRequest(
        in messages: [UIMessage],
        reasoningLevel: ReasoningLevel
    ) -> [UIMessage] {
        guard reasoningLevel != .off else { return messages }
        var changed = false
        var updated = messages
        let instant = KotlinInstant.companion.fromEpochMilliseconds(
            epochMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000)
        )
        for index in messages.indices {
            let message = messages[index]
            guard message.role == MessageRole.assistant,
                  message.parts.contains(where: { $0 is UIMessagePart.Tool }) else { continue }
            var newParts: [UIMessagePart] = []
            newParts.reserveCapacity(message.parts.count + 1)
            var segmentHasReasoning = false
            var segmentTexts: [String] = []
            var segmentStartIndex = 0
            var messageModified = false
            var inToolGroup = false
            for part in message.parts {
                if let tool = part as? UIMessagePart.Tool {
                    if !inToolGroup {
                        inToolGroup = true
                        if !segmentHasReasoning {
                            let fallbackText = segmentTexts
                                .joined(separator: " ")
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            let reasoningText = fallbackText.isEmpty
                                ? "调用工具：\(tool.toolName)"
                                : fallbackText
                            let synthetic = UIMessagePart.Reasoning(
                                reasoning: reasoningText,
                                createdAt: instant,
                                finishedAt: instant,
                                metadata: nil
                            )
                            newParts.insert(synthetic, at: segmentStartIndex)
                            messageModified = true
                        }
                    }
                    newParts.append(part)
                } else {
                    if inToolGroup {
                        inToolGroup = false
                        segmentHasReasoning = false
                        segmentTexts.removeAll(keepingCapacity: true)
                        segmentStartIndex = newParts.count
                    }
                    if let reasoning = part as? UIMessagePart.Reasoning,
                       !reasoning.reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        segmentHasReasoning = true
                    } else if let text = part as? UIMessagePart.Text,
                              !text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        segmentTexts.append(text.text)
                    }
                    newParts.append(part)
                }
            }
            if messageModified {
                changed = true
                updated[index] = UIMessage(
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
        if changed {
            NSLog(
                "[AgentToolEngine] synthesized tool_call reasoning for thinking request (level=%@, messages=%d)",
                reasoningLevel.name,
                messages.count
            )
        }
        return changed ? updated : messages
    }

    /// Mirrors `ChatViewModel.nowLocalDateTime()` for KMP message construction.
    static func nowLocalDateTime() -> Kotlinx_datetimeLocalDateTime {
        let now = Date()
        let cal = Calendar.current
        return Kotlinx_datetimeLocalDateTime(
            year: Int32(cal.component(.year, from: now)),
            month: Int32(cal.component(.month, from: now)),
            day: Int32(cal.component(.day, from: now)),
            hour: Int32(cal.component(.hour, from: now)),
            minute: Int32(cal.component(.minute, from: now)),
            second: Int32(cal.component(.second, from: now)),
            nanosecond: Int32(cal.component(.nanosecond, from: now))
        )
    }

}

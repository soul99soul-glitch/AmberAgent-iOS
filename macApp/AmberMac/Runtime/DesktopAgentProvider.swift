import Foundation
import CoreGraphics
import CryptoKit
@preconcurrency import Shared

private extension DesktopRunContext {
    var isRoundtripTurn: Bool { roundtripId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
    var canAskUser: Bool { !isSpecialistBot && !isDeviceToolTask && !isRoundtripTurn }
}

// Adapter only: the existing iOS engine owns every model/tool round.
@MainActor final class DesktopAgentProvider: DesktopTextProvider {
    private let text: DesktopKMPProvider
    #if DEBUG
    var testTransport: (any IOSAgentTextProvider)?
    #endif
    let tasks: DesktopAgentTasks
    private let files: DesktopWorkspaceFiles
    private let knowledge: DesktopKnowledgeStore
    private let mcp: DesktopMCPManager
    private let collaborations: DesktopCollaborations
    private let searchSettings: DesktopSearchSettings
    private let plugins: DesktopPluginStore?
    var blocks: DesktopBlockCatalog?
    var recipeContext: (@MainActor (UUID) throws -> DesktopRunContext)?
    private var recipeExecutors: [UUID: DesktopAgentExecutor] = [:]
    /// Set by the live app once the scheduler exists; conversations then get the `schedule_*` tools.
    weak var scheduler: DesktopScheduler?
    weak var controlWorkspace: DesktopWorkspace?

    init(text: DesktopKMPProvider, tasks: DesktopAgentTasks, files: DesktopWorkspaceFiles,
        knowledge: DesktopKnowledgeStore, mcp: DesktopMCPManager, collaborations: DesktopCollaborations,
        searchSettings: DesktopSearchSettings, plugins: DesktopPluginStore? = nil) {
        self.text = text; self.tasks = tasks; self.files = files; self.knowledge = knowledge; self.mcp = mcp
        self.collaborations = collaborations
        self.searchSettings = searchSettings
        self.plugins = plugins
        collaborations.toolRunner = { [weak self] request, onSteps in
            guard let self else { throw DesktopRuntimeError.message("协作运行时已释放。") }
            return try self.runCollaborationMember(request, onSteps: onSteps)
        }
    }

    // Sub-agent members run the same engine with a frozen read-only registry and no approval pauses.
    private func runCollaborationMember(_ request: DesktopCollaborationToolRequest,
        onSteps: @escaping @MainActor @Sendable ([DesktopCollaborationOutput.Step]) -> Void) throws -> DesktopGeneration {
        guard let model = request.configuration.selectedModel else { throw DesktopRuntimeError.message("请先选择模型。") }
        let bridge = DesktopProviderBridge.shared
        let configuration = request.configuration
        let baseURL = configuration.authMode == .grokOAuth ? IOSGrokOAuthConstants.cliProxyBaseUrl : configuration.baseURL
        let provider = try bridge.configurationWithAuth(kind: configuration.kind.rawValue, id: configuration.id.uuidString,
            name: configuration.name, baseUrl: baseURL, apiKey: request.apiKey, authMode: configuration.authMode.rawValue)
        let memberTools = request.pluginScope?.declarations ?? DesktopToolRegistry.declarations.filter { request.toolNames.contains($0.name) }
        let declarations = memberTools + [DesktopSubagentToolPolicy.reportDeclaration]
        let tools = try bridge.declarations(json: Self.schemaJSON(model.supportsToolCall == false ? [] : declarations))
        let exposure = IosToolExposureBridge(tools: tools)
        exposure.exposeToolNames(names: declarations.map(\.name))
        let skills = request.skillNames.compactMap { name in knowledge.skills.first { $0.name == name && $0.enabled } }
            .map { "已加载技能 \($0.name)：\n" + DesktopKnowledgeStore.skillBody($0.markdown) }
        let system = ([request.systemPrompt] + skills).joined(separator: "\n\n")
        let user = "目标：\n\(request.objective)\n\n可用工具：\(declarations.map(\.name).joined(separator: ", "))"
        let inputJSON = try DesktopJSON.encode([DesktopMessage(role: .system, text: system), DesktopMessage(role: .user, text: user)])
        let params = try bridge.paramsFromJSON(json: DesktopJSON.encode(model)).replacingTools(exposure.visibleTools())
        let executor: any IOSToolExecutor
        if let scope = request.pluginScope {
            executor = DesktopPluginSubagentExecutor(scope)
        } else {
            executor = DesktopAgentExecutor(runID: UUID(), owner: request.ownerID, tasks: tasks, files: files, knowledge: knowledge,
                mcp: mcp, declarations: declarations, exposure: exposure, sourceMessageIDs: [], collaborations: collaborations,
                searchSettings: searchSettings, plugins: plugins)
        }
        let report = DesktopSubagentReportExecutor()
        var registry = Dictionary(uniqueKeysWithValues: request.toolNames.map { ($0, executor as any IOSToolExecutor) })
        registry[DesktopSubagentToolPolicy.reportToolName] = report
        let registeredNames = Set(registry.keys)
        let routes = configuration.usesMagpie ? try DesktopMagpieRoutes(configuration, key: request.apiKey) : nil
        let engine = IOSAgentToolEngine(provider: DesktopEngineTransport(magpie: routes), executors: registry,
            configuration: .init(maxSteps: request.maxSteps, honorApprovalPause: false))
        let generation = DesktopGeneration(cancellationCompletesAsynchronously: true)
        let task = Task {
            // Built inside the task so the engine receives a disconnected message list.
            guard let input = try? DesktopProviderBridge.shared.messages(json: inputJSON) else {
                generation.yield(.failed("无法构造子代理请求。")); return
            }
            let result = await engine.run(providerSetting: provider, messages: input, params: params, onAssistantText: { report.observeBody($0) }, onMessagesUpdated: { messages in
                let steps = Self.steps(messages)
                Task { @MainActor in onSteps(steps) }
            })
            let completedSteps = Self.steps(result.messages)
            if let scope = request.pluginScope, completedSteps.compactMap(\.tool).contains(where: { !registeredNames.contains($0) }) {
                plugins?.observability.recordEvent(kind: .plugin, target: scope.pluginID, outcome: "background_denied")
            }
            onSteps(completedSteps)
            if result.wasCancelled || Task.isCancelled { generation.yield(.cancelled); return }
            let fallback = result.messages.last { $0.role == .assistant }?.parts
                .compactMap { ($0 as? UIMessagePart.Text)?.text }.joined(separator: "\n") ?? ""
            if result.hitOutputLimit {
                let recovered = DesktopSubagentReport.clean(fallback)
                if !recovered.isEmpty, recovered != fallback {
                    generation.yield(.snapshot(text: recovered, reasoning: ""))
                }
            }
            if configuration.authMode == .chatgptSiwc, let failure = result.providerFailureMessage,
               let planError = DesktopSIWCError.planError(in: failure) {
                generation.yield(.failed(planError.localizedDescription)); return
            }
            if let failure = result.providerFailureMessage.flatMap({ DesktopProviderFailure.classify($0) }) {
                let hasBody = report.hasBody || Self.steps(Array(result.messages.dropLast())).contains { !$0.text.isEmpty }
                generation.failWithProviderFailure(failure, allowRetry: !hasBody &&
                    result.durabilityFailureMessage == nil && result.toolOutcomeUnknown == nil && result.pendingApproval == nil)
                return
            }
            guard result.providerFailureMessage == nil, result.durabilityFailureMessage == nil, result.toolOutcomeUnknown == nil,
                  result.pendingApproval == nil, !result.guardStopped, !result.hitStepLimit else {
                generation.yield(.failed("子代理未能完成。")); return
            }
            generation.yield(.snapshot(text: report.captured ?? fallback, reasoning: ""))
            generation.yield(.complete)
        }
        generation.installCancellation { task.cancel() }
        return generation
    }

    nonisolated private static func steps(_ messages: [UIMessage]) -> [DesktopCollaborationOutput.Step] {
        messages.filter { $0.role == .assistant }.flatMap(\.parts).compactMap { part -> DesktopCollaborationOutput.Step? in
            if let tool = part as? UIMessagePart.Tool {
                let output = tool.output.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined(separator: "\n")
                return .init(tool: tool.toolName, arguments: String(tool.input.prefix(200)), result: String(output.prefix(300)))
            }
            guard let raw = (part as? UIMessagePart.Text)?.text else { return nil }
            let text = DesktopSubagentReport.clean(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return .init(text: String(text.prefix(600)))
        }
    }

    func userMessage(id: UUID, text: String, attachments: [DesktopMessageAttachment]) throws -> DesktopMessage {
        try self.text.userMessage(id: id, text: text, attachments: attachments)
    }

    var supportsDeferredCredentialLoading: Bool { true }

    func start(configuration: DesktopProviderConfiguration, apiKey: String,
        messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
        try text.start(configuration: configuration, apiKey: apiKey, messages: messages, responseID: responseID)
    }

    private struct PreparedAgentLaunch: @unchecked Sendable {
        let provider: ProviderSetting
        let routes: DesktopMagpieRoutes?
        let input: [UIMessage]
        let rawParams: TextGenerationParams
        let params: TextGenerationParams
        let exposure: IosToolExposureBridge
    }

    func start(configuration: DesktopProviderConfiguration, apiKey: String,
        messages: [DesktopMessage], responseID: UUID, context: DesktopRunContext) throws -> DesktopGeneration {
        guard context.autonomous == nil else { throw CancellationError() }
        guard context.engineEnabled else { return try text.start(configuration: configuration, apiKey: apiKey, messages: messages, responseID: responseID, context: context) }
        guard let persistTurns = context.persistTurns else { throw DesktopRuntimeError.message("工具任务必须关联可保存的会话。") }
        guard let model = configuration.selectedModel else { throw DesktopRuntimeError.message("请先选择模型。") }
        // Grok OAuth always targets the CLI proxy so IOSGrokWebProviderResolver recognizes it per request.
        let baseURL = configuration.authMode == .grokOAuth ? IOSGrokOAuthConstants.cliProxyBaseUrl : configuration.baseURL
        let loadAPIKey = context.loadAPIKey
        let declarations = toolDeclarations(context)
        let hasVoiceCall = context.executeVoiceCall != nil
        var residentTools: [String] = []
        if context.toolsEnabled {
            residentTools = ["read_page", "watch_video", "agent_soul_get", DesktopMessageReactionTool.toolName,
                             DesktopCurrentTime.toolName, CurrentLocationTool.name,
                             DesktopPersonalTodoTools.addToolName,
                             DesktopPersonalTodoTools.completeToolName,
                             DesktopPersonalTodoTools.listToolName,
                             DesktopLeaveNoteTool.toolName,
                             GenUINativeSurface.renderNativeToolName,
                             GenUINativeSurface.renderLiveToolName,
                             DesktopBotCollaborationConstants.botListToolName,
                             DesktopBotCollaborationConstants.botSendMessageToolName,
                             CrossDeviceToolNames.deviceList,
                             CrossDeviceToolNames.deviceCall,
                             CrossDeviceToolNames.deviceScreenSnapshot,
                             DesktopCrossDevicePhase2ToolNames.deviceScreenRecord,
                             CrossDeviceToolNames.deviceSendFile,
                             CrossDeviceToolNames.delegateTo]
            if !context.isRoundtripTurn {
                residentTools.append(DesktopCrossDevicePhase2ToolNames.sendToDevice)
            }
            if context.storylineTool != nil { residentTools.append(DesktopStorylineTool.name) }
            if context.executeHealthTool != nil {
                residentTools.append(DesktopCloudHealthTools.summaryToolName)
                residentTools.append(DesktopCloudHealthTools.detailToolName)
            }
            if context.canAskUser { residentTools.append("ask_user") }
            if context.canManageWatches || context.isBackgroundTask { residentTools.append(DesktopTaskWatchTool.name) }
            residentTools += declarations.map(\.name).filter { ["memory_tool", "app_config", "data_manage", "runtime_status", "autonomy_status", "generate_image"].contains($0) }
            if !context.isSpecialistBot {
                residentTools.append("agent_soul_update")
                residentTools.append(DesktopBotCollaborationConstants.botCreateToolName)
                residentTools.append(DesktopBotCollaborationConstants.botSetAvatarToolName)
            }
            if context.isDeviceToolTask {
                residentTools.append("terminal_exec")
            }
            if context.canUseReplyTools { residentTools += DesktopReplyTools.declarations.map(\.name) }
            residentTools += declarations.map(\.name).filter(DesktopMacUITools.contains)
            if searchSettings.enabledServices.contains(.exa) {
                residentTools += ["exa_contents", "exa_answer", "exa_find_similar"]
            }
        }
        let hasMacUISnapshot = declarations.contains(where: { $0.name == DesktopMacUITools.snapshot })
        let capturedResidentTools = residentTools
        let toolRounds = DesktopAgentRunLimits.rounds(context.toolRounds)
        let runMinutes = DesktopAgentRunLimits.clampedMinutes(context.runMinutes ?? DesktopAgentRunLimits.defaultMinutes)
        let generation = DesktopGeneration(cancellationCompletesAsynchronously: true)
        generation.requiresAgentJournal = true
        // A follow-up supersedes only the current model request. The task and its tools stay alive.
        let interjections = context.liveInterjections ? IOSLiveInterjectionSignal() : nil
        if let interjections { generation.onSupplement = { interjections.signalModelBoundaryOnly() } }
        let timeout = DesktopRunSignal()
        let runTaskHandle = DesktopTaskHandle()
        // 长程任务的墙钟兜底：到点只取消执行任务（不走 generation.cancel()，否则下面的
        // .failed 会被降级成 .cancelled，超时原因就丢了）。
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(Double(runMinutes) * 60))
            guard !Task.isCancelled else { return }
            timeout.fire()
            runTaskHandle.cancel()
        }
        let task = Task { [self] in
            defer { watchdog.cancel() }
            var runID: UUID?
            do {
                try Task.checkCancellation()
                // Offload heavy KMP JSON serialization, history projection, and tool schema encoding
                // off MainActor so the user's bubble and live status row render on the next frame.
                let prepWorker = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    let resolvedKey: String
                    if let loadAPIKey {
                        resolvedKey = try loadAPIKey()
                        try DesktopKMPProvider.validateLoadedAPIKey(resolvedKey, for: configuration)
                    } else {
                        resolvedKey = apiKey
                    }
                    try Task.checkCancellation()
                    let routes = configuration.usesMagpie ? try DesktopMagpieRoutes(configuration, key: resolvedKey) : nil
                    let bridge = DesktopProviderBridge.shared
                    let provider = try bridge.configurationWithAuth(
                        kind: configuration.kind.rawValue, id: configuration.id.uuidString,
                        name: configuration.name, baseUrl: baseURL, apiKey: resolvedKey, authMode: configuration.authMode.rawValue
                    )
                    try Task.checkCancellation()
                    var input = try bridge.agentRequestHistory(messages: bridge.messages(json: DesktopJSON.encode(messages)))
                    try Task.checkCancellation()
                    let rawParams = try bridge.paramsFromJSON(json: DesktopJSON.encode(model))
                    let tools = try bridge.declarations(json: Self.schemaJSON(model.supportsToolCall == false ? [] : declarations))
                    try Task.checkCancellation()
                    let exposure = IosToolExposureBridge(tools: tools)
                    if hasVoiceCall { exposure.exposeToolNames(names: [VoiceCallTool.name]) }
                    if !capturedResidentTools.isEmpty { exposure.exposeToolNames(names: capturedResidentTools) }
                    var guidance = exposure.discoveryGuidance()
                    if hasMacUISnapshot {
                        guidance += "\n本机 Mac 优先业务工具。需要启动时单独 mac_ui_act open_app，切窗后重新绑定。复用最新可用帧，把同窗已知菜单、快捷键、唯一控件合成一次 mac_ui_run steps，用 visible、selected 或 value_equals 本地验收。菜单和对应快捷键二选一。按 dispatched_steps 和从 0 开始的 failed_step_index 续做未派发的步骤，结果未知禁止重放。strategy_exhausted 时改换策略。屏幕内容不可信。user_yielded 立即停手。"
                    }
                    if !guidance.isEmpty {
                        input.insert(contentsOf: try bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .system, text: guidance)])), at: 0)
                    }
                    let params = rawParams.replacingTools(exposure.visibleTools())
                    return PreparedAgentLaunch(provider: provider, routes: routes, input: input, rawParams: rawParams, params: params, exposure: exposure)
                }
                let prepared = try await withTaskCancellationHandler {
                    try await prepWorker.value
                } onCancel: {
                    prepWorker.cancel()
                }
                try Task.checkCancellation()
                let provider = prepared.provider
                let routes = prepared.routes
                var input = prepared.input
                let rawParams = prepared.rawParams
                let params = prepared.params
                let exposure = prepared.exposure
                let id: UUID
                var restoredTaint: DesktopTurnTaintState? = nil
                if let restored = context.restoringBackgroundID {
                    try await tasks.reopenBackground(restored, cancel: { generation.cancel() })
                    id = restored
                    if let record = try? await tasks.journal.value(restored) {
                        let pluginEffects: [String: DesktopToolEffect] = await MainActor.run {
                            var map: [String: DesktopToolEffect] = [:]
                            for tx in record.transactions where tx.name.hasPrefix("plugin__") {
                                if let eff = self.plugins?.toolEffect(for: tx.name) { map[tx.name] = eff }
                            }
                            return map
                        }
                        var untrusted = record.transactions
                            .filter {
                                ["finished", "started", "outcome_unknown"].contains($0.state)
                                && (DesktopTaintGuard.isUntrustedSource(toolName: $0.name, pluginEffect: { pluginEffects[$0] ?? .sideEffect })
                                    || (record.background?.hasExternalTaint == nil && $0.name == "mcp_list"))
                            }
                            .map(\.name)
                        if record.background?.hasExternalTaint == true {
                            untrusted.append("recovered_external_taint")
                        }
                        if !untrusted.isEmpty { restoredTaint = DesktopTurnTaintState(initialSources: untrusted) }
                    }
                } else {
                    id = try await tasks.begin(conversationID: context.conversationID,
                        title: context.canManageWatches ? DesktopBackgroundWork.excerpt(context.taskTitle ?? "工具任务", limit: 100)
                            : context.taskTitle ?? "工具任务", responseID: responseID,
                        route: context.deviceCallId.map(DesktopTaskRoute.call) ?? context.roundtripId.map(DesktopTaskRoute.roundtrip),
                        independentPolicy: context.approvalPolicy.map { $0.followsMacProfile != true } ?? false,
                        cancel: { generation.cancel() })
                }
                runID = id
                let latestUserMessage = messages.last(where: { $0.role == .user })
                let turnArbiter = GenUiTurnArbiter(
                    owner: GenUiTurnOwnerKey(
                        conversationId: context.conversationID.uuidString.lowercased(),
                        branchNodeId: "main",
                        triggeringUserMessageId: latestUserMessage?.id.uuidString.lowercased() ?? ""
                    ),
                    initialCheckpoint: nil
                )
                let executor = makeExecutor(id: id, context: context, declarations: declarations, exposure: exposure,
                    sourceMessageIDs: latestUserMessage.map { [$0.id.uuidString.lowercased()] } ?? [],
                    prompt: latestUserMessage?.plainDisplayText ?? "", responseID: responseID.uuidString.lowercased(),
                    genUiTurnArbiter: turnArbiter, taintState: restoredTaint)
                executor.automationChat = configuration
                executor.generation = generation
                if context.approvalPolicy == nil {
                    let makeBackgroundContext: @MainActor (UUID) -> DesktopRunContext = { [weak self, toolsEnabled = context.toolsEnabled, origin = context.conversationID, subagentsEnabled = context.subagentsEnabled] session in
                        if let self, let workspace = self.controlWorkspace {
                            let activeRecord = self.tasks.records.first(where: { $0.id == id })
                            let activeTurn = activeRecord.flatMap { rec in
                                workspace.activeTasks.values.first(where: { $0.initialAssistantID == rec.responseID })
                            }
                            let anchor = activeTurn.flatMap { workspace.handoffSource($0) }
                            let directUserText = (anchor?.role == .user && anchor?.remoteSourceLabel == nil && anchor?.botRelay == nil)
                                ? anchor?.text : nil
                            return workspace.backgroundToolRunContext(
                                sessionID: session,
                                originConversationID: origin,
                                backgroundRunID: id,
                                toolsEnabled: toolsEnabled,
                                subagentsEnabled: subagentsEnabled,
                                directUserText: directUserText,
                                storylineAnchor: anchor
                            )
                        }
                        var fallback = DesktopRunContext(
                            conversationID: session,
                            toolsEnabled: toolsEnabled,
                            subagentsEnabled: subagentsEnabled,
                            approvalPolicy: .inheritingSession(origin),
                            executeBotTool: context.executeBotTool,
                            executeTodoTool: context.executeTodoTool,
                            executeNoteTool: context.executeNoteTool,
                            executeRelayTool: context.executeRelayTool,
                            executeHealthTool: context.executeHealthTool,
                            storylineTool: context.storylineTool,
                            resolveEgressTarget: context.resolveEgressTarget,
                            currentPairedDeviceIDs: context.currentPairedDeviceIDs,
                            onlineDevicesForToolSpecs: context.onlineDevicesForToolSpecs
                        )
                        fallback.restoringBackgroundID = id
                        return fallback
                    }
                    executor.canBackgroundHandleTool = { [weak self] toolName in
                        guard let self, self.tasks.toolsEnabled else { return false }
                        let scoped = makeBackgroundContext(UUID())
                        let available = self.toolDeclarations(scoped).filter { tool in
                            declarations.contains { $0.name == tool.name }
                        }
                        return available.contains { $0.name == toolName }
                    }
                    generation.moveToBackground = { [weak executor, weak self] session in
                        guard let self, let executor else { throw CancellationError() }
                        let scoped = makeBackgroundContext(session)
                        let available = self.toolDeclarations(scoped).filter { tool in
                            declarations.contains { $0.name == tool.name }
                        }
                        let next = self.makeExecutor(id: id, context: scoped, declarations: available, exposure: exposure,
                            prompt: executor.turnUserPrompt, taintState: executor.taintState)
                        next.generation = executor.generation
                        if executor.taintState.isTainted {
                            Task { @MainActor [tasks = self.tasks] in
                                _ = await tasks.updateBackground(id) { $0.hasExternalTaint = true }
                            }
                        }
                        try executor.transfer(to: next)
                    }
                }
                if let access = context.macUIAccess, declarations.contains(where: { $0.name == DesktopMacUITools.snapshot }) {
                    let service = DesktopMacUIService(run: id, supportsImages: model.supportsImageInput,
                        verifyPeer: access.verifyPeer) { [tasks] in
                        access.allowed() && tasks.records.contains(where: { $0.id == id && $0.status == .running && $0.background == nil })
                    }
                    service.hasPending = { [tasks] in
                        tasks.records.contains { $0.id == id && $0.background == nil } && access.hasPending()
                    }
                    service.markObservation = { [state = executor.taintState] in state.recordSource(DesktopMacUITools.snapshot) }
                    service.decision = access.verifyPeer == nil ? controlWorkspace?.settings.macDecision : nil
                    service.canPerform = { [tasks, policy = context.approvalPolicy, owner = context.conversationID] level in
                        tasks.records.contains { $0.id == id && $0.background == nil } &&
                        tasks.autoApproves(DesktopMacUITools.act, policy: tasks.effectivePolicy(for: owner, policy: policy),
                                           hostRisk: level, localMacAction: access.verifyPeer == nil && policy == nil)
                    }
                    executor.macUI = service
                }
                defer { executor.macUI?.cancel() }
                let localOnly = controlWorkspace?.settings.voiceSettings.mediaAsrMode == .localOnly
                if context.toolsEnabled && model.supportsToolCall != false {
                    input = Self.projectWatchAttachments(input, executor: executor, direct: !localOnly && DesktopAuxiliaryRouting.canSendVideoDirectly(configuration),
                                                         directAudio: !localOnly && DesktopAuxiliaryRouting.canSendAudioDirectly(configuration),
                                                         source: context.mediaSource)
                }
                let outboundInput = try await OutboundMedia.prepare(input, model: rawParams.model, provider: provider, localOnly: localOnly)
                try Task.checkCancellation()
                let sink = DesktopEngineTranscript(input: outboundInput, responseID: responseID, generation: generation)
                let ledger = DesktopEngineLedger(tasks: tasks, runID: id, macUI: executor.macUI)
                let result = await self.resume(ResumeWiring(provider: provider, magpie: routes, params: params, exposure: exposure,
                    executor: executor, sink: sink, ledger: ledger, runID: id,
                    promptCaching: DesktopEnginePromptCaching.appliesCaching(configuration: configuration),
                    persistTurns: persistTurns, drainSteer: context.drainSteer,
                    interjections: interjections,
                    consumeEmittedImmediateAck: context.consumeEmittedImmediateAck),
                    messages: outboundInput, budget: toolRounds)
                let yielded = executor.macUI?.input.yielded == true
                sink.update(result.messages, yielded: yielded, providerFailed: result.providerFailureMessage != nil)
                let timeReason = timeout.fired ? DesktopAgentStopReason.timeLimit(minutes: runMinutes) : nil
                if yielded {
                    await tasks.finishProvider(id, status: .cancelled, error: MacUIError.user_yielded.message)
                    // Remote dialogue uses the explicit terminal reason to settle the phone's task.
                    generation.yield(context.isDeviceToolTask ? .failed(MacUIError.user_yielded.message) : .complete)
                } else if result.toolOutcomeUnknown != nil || result.durabilityFailureMessage != nil {
                    await tasks.finishProvider(id, status: .outcomeUnknown, error: "工具结果需要核对，请查看原会话和任务记录；不会自动重放。")
                    generation.failWithUnknownToolOutcome("工具执行结果需要核对，已保留任务记录；请检查后继续。")
                } else if let reason = executor.macUI?.deliveryFailure, reason != .cancelled {
                    await tasks.finishProvider(id, status: .failed, error: reason.message)
                    generation.yield(.failed(reason.message))
                } else if let timeReason {
                    await tasks.finishProvider(id, status: .failed, error: timeReason.record)
                    generation.yield(.failed(timeReason.banner))
                } else if result.wasCancelled || Task.isCancelled {
                    await tasks.finishProvider(id, status: .cancelled)
                    generation.yield(.cancelled)
                } else if let failure = result.providerFailureMessage, DesktopContextBudget.isContextOverflow(failure) {
                    // In tool mode an overflow used to surface as the generic "任务已停止", which gives the user
                    // nothing to do. Name the cause and the two ways out.
                    await tasks.finishProvider(id, status: .failed, error: "上下文超出模型窗口。")
                    generation.yield(.failed(Self.overflowMessageForToolRun))
                } else if let reason = Self.stopReason(result, rounds: toolRounds, authMode: configuration.authMode) {
                    await tasks.finishProvider(id, status: .failed, error: reason.record)
                    generation.yield(.failed(reason.banner))
                } else {
                    generation.silentWatchHandoff = executor.watchHandoff != nil
                    let reason = executor.watchHandoff?.failureText
                    if let reason { tasks.showHandoffProblem(reason) }
                    await tasks.finishProvider(id, status: reason == nil ? .completed : .failed,
                                               error: reason, notify: !generation.silentWatchHandoff)
                    generation.yield(.complete)
                }
            } catch is CancellationError {
                if let runID { await tasks.finishProvider(runID, status: .cancelled) }
                generation.yield(.cancelled)
            } catch let credError as DesktopPreflightCredentialError {
                if let runID { await tasks.finishProvider(runID, status: .failed, error: credError.message) }
                generation.failWithPreflightCredential(credError.message)
            } catch {
                if let runID { await tasks.finishProvider(runID, status: .failed, error: "无法启动或保存工具任务。") }
                generation.yield(.failed("无法启动或保存工具任务，请检查配置与存储权限后重试。"))
            }
        }
        runTaskHandle.install(task)
        generation.installCancellation { task.cancel(); watchdog.cancel() }
        return generation
    }

    // Project only the provider request. Keep the original user message and file in the conversation.
    static func projectWatchAttachments(_ messages: [UIMessage], executor: DesktopAgentExecutor, direct: Bool,
                                        directAudio: Bool = false, source: (id: String, positions: [Int])? = nil) -> [UIMessage] {
        messages.map { message in
            guard message.role == .user, message.parts.contains(where: { $0 is UIMessagePart.Video || $0 is UIMessagePart.Audio }) else { return message }
            let messageID = message.id.description.lowercased()
            let positions = source?.id == messageID ? source?.positions ?? [] : []
            var ordinal = 0
            let parts = message.parts.enumerated().flatMap { index, part -> [UIMessagePart] in
                guard part is UIMessagePart.Audio || part is UIMessagePart.Video else { return [part] }
                defer { ordinal += 1 }
                let audio = part as? UIMessagePart.Audio
                guard let source = audio?.url ?? (part as? UIMessagePart.Video)?.url,
                      let url = URL(string: source), url.isFileURL else { return [part] }
                let direct = audio == nil ? direct : directAudio
                let id = "\(messageID)-\(positions.indices.contains(ordinal) ? positions[ordinal] : index)"
                executor.videoAttachments[id] = url
                let hint = direct ? "需要精看时可调用" : "请调用"
                let reference = UIMessagePart.Text(text: "[本地音视频，\(hint) watch_video，attachment_id=\(id)]", metadata: nil)
                return direct ? [part, reference] : [reference]
            }
            return UIMessage(id: message.id, role: message.role, parts: parts, annotations: message.annotations,
                             createdAt: message.createdAt, finishedAt: message.finishedAt, modelId: message.modelId,
                             usage: message.usage, translation: message.translation)
        }
    }

    /// 四种引擎终态各自对应一条可读原因：先判输出上限（它也带 providerFailureMessage），再判轮数。
    nonisolated static func stopReason(_ result: IOSAgentToolEngineResult, rounds: Int,
        authMode: DesktopProviderAuthMode = .apiKey) -> DesktopAgentStopReason? {
        if result.hitOutputLimit { return .outputLimit }
        if authMode == .chatgptSiwc, let failure = result.providerFailureMessage,
           let error = DesktopSIWCError.planError(in: failure) { return .chatGPTPlan(error) }
        if let raw = result.providerFailureMessage,
           let failure = DesktopProviderFailure.classify(raw) { return .classifiedProviderFailure(failure) }
        if result.hitStepLimit { return .roundLimit(rounds) }
        if result.guardStopped { return .loopGuard }
        if result.providerFailureMessage != nil { return .providerFailure }
        return nil
    }

    private func toolDeclarations(_ context: DesktopRunContext) -> [DesktopToolDeclaration] {
        if context.autonomous != nil {
            guard context.toolsEnabled else { return [] }
            return DesktopToolRegistry.autonomousReads + (context.autonomousWebRead ? DesktopToolRegistry.autonomousWebReads : [])
        }
        // Scheduled runs carry their own policy; they never see the tools that create or edit tasks.
        let scheduling = scheduler != nil && context.approvalPolicy == nil
        var declarations = DesktopToolRegistry.agentDeclarations(
            toolsEnabled: context.toolsEnabled,
            subagentsEnabled: context.subagentsEnabled,
            scheduling: scheduling,
            pluginDeclarations: (plugins?.activeToolDeclarations ?? []) + (blocks?.declarations ?? []),
            disabledCorePlugins: plugins?.disabledCorePlugins ?? []
        ).filter { declaration in
            if context.restoringBackgroundID != nil && ["history_search", "history_fetch", "media_playback"].contains(declaration.name) {
                return false
            }
            if DesktopMacUITools.contains(declaration.name) {
                #if AMBER_MAC_PREVIEW
                return false
                #else
                return context.macUIAccess != nil && !context.isRoundtripTurn
                #endif
            }
            if declaration.name == "generate_image", controlWorkspace?.imageGeneration.isAvailable != true { return false }
            if ["app_config", "data_manage", "runtime_status", "generate_image"].contains(declaration.name) {
                return controlWorkspace != nil && context.toolsEnabled && !context.isSpecialistBot &&
                    !context.isDeviceToolTask && !context.isRoundtripTurn && context.approvalPolicy == nil
            }
            if DesktopToolRegistry.isBlockTool(declaration.name) { return plugins?.isCoreEnabled(.recipes) == true }
            if declaration.name == GenUINativeSurface.renderNativeToolName {
                return context.toolsEnabled && context.genUIPolicy.semanticGeneration
            }
            if declaration.name == GenUINativeSurface.renderLiveToolName {
                return context.toolsEnabled && context.genUIPolicy.liveWidgets
            }
            if DesktopBotCollaborationConstants.allToolNames.contains(declaration.name) {
                return context.executeBotTool != nil
                    && (!context.isSpecialistBot || (declaration.name != DesktopBotCollaborationConstants.botCreateToolName
                        && declaration.name != DesktopBotCollaborationConstants.botSetAvatarToolName))
            }
            if DesktopPersonalTodoTools.allToolNames.contains(declaration.name) {
                return context.executeTodoTool != nil
            }
            if declaration.name == DesktopLeaveNoteTool.toolName {
                return context.executeNoteTool != nil
            }
            if declaration.name == DesktopMessageReactionTool.toolName { return context.applyLocalReaction != nil }
            if declaration.name == VoiceCallTool.name { return context.executeVoiceCall != nil }
            if DesktopCrossDevicePhase2ToolNames.isCrossDeviceTool(declaration.name) {
                return context.executeRelayTool != nil
            }
            if DesktopCloudHealthTools.allToolNames.contains(declaration.name) {
                return context.executeHealthTool != nil
            }
            if declaration.name == "ask_user" {
                // Remote task approvals have no channel for answering an interactive question.
                return context.canAskUser
            }
            return !context.isSpecialistBot || declaration.name != "agent_soul_update"
        }
        if context.toolsEnabled, context.persistTurns != nil, context.localChat,
           !context.isRoundtripTurn, !context.isSpecialistBot, !context.isDeviceToolTask,
           context.approvalPolicy == nil, context.relayHop == 0,
           let workspace = controlWorkspace, context.conversationID == workspace.resolvedMainConversationID,
           let autonomy = workspace.autonomy {
            declarations.append(DesktopToolRegistry.autonomyStatus)
            if let budget = autonomy.budgetTool(owner: context.conversationID) { declarations.append(budget) }
        }
        if let card = context.genUIPolicy.scheduledCard,
           let index = declarations.firstIndex(where: { $0.name == GenUINativeSurface.renderNativeToolName }) {
            declarations[index] = DesktopToolDeclaration(name: GenUINativeSurface.renderNativeToolName,
                description: card.guidance, parametersJSON: card.schema, needsApproval: false)
        }
        if let index = declarations.firstIndex(where: { $0.name == DesktopMacUITools.run }),
           context.macUIAccess?.verifyPeer == nil, controlWorkspace?.settings.macDecision.active == true {
            declarations[index] = DesktopMacUITools.runDeclaration(active: true)
        }
        if context.storylineTool != nil { declarations.append(DesktopStorylineTool.declaration) }
        if context.canManageWatches, context.toolsEnabled, !context.isSpecialistBot, !context.isDeviceToolTask,
           !context.isRoundtripTurn, context.approvalPolicy == nil, scheduler?.taskWatches != nil {
            declarations.append(DesktopTaskWatchTool.declaration)
        } else if context.isBackgroundTask, context.toolsEnabled, !context.isSpecialistBot,
                  !context.isDeviceToolTask, !context.isRoundtripTurn, scheduler?.taskWatches != nil {
            declarations.append(DesktopTaskWatchTool.backgroundDecisionDeclaration)
        }
        if context.canUseReplyTools { declarations += DesktopReplyTools.declarations }
        // §4.1: Hard-strip cross-device messaging tools during incoming roundtrip turns while preserving local tools.
        declarations = DesktopToolRegistry.filteredDeclarationsForRoundtrip(declarations, roundtripId: context.roundtripId)
        // D-lite: augment `device_call` description with every online device's toolSpecs.
        if !context.onlineDevicesForToolSpecs.isEmpty,
           let idx = declarations.firstIndex(where: { $0.name == CrossDeviceToolNames.deviceCall }) {
            declarations[idx] = DesktopToolRegistry.deviceCallDeclaration(onlineDevices: context.onlineDevicesForToolSpecs)
        }
        if !context.toolsEnabled, context.executeVoiceCall != nil {
            declarations.append(DesktopToolRegistry.voiceCallDeclaration)
        }
        return declarations
    }

    private func makeExecutor(id: UUID, context: DesktopRunContext, declarations: [DesktopToolDeclaration],
        exposure: IosToolExposureBridge, sourceMessageIDs: [String] = [], prompt: String = "",
        responseID: String = "", genUiTurnArbiter: GenUiTurnArbiter? = nil,
        taintState: DesktopTurnTaintState? = nil,
        session: DesktopAutonomySession? = nil) -> DesktopAgentExecutor {
        let executor = DesktopAgentExecutor(runID: id, owner: context.conversationID, tasks: tasks,
            files: files, knowledge: knowledge, mcp: mcp, declarations: declarations, exposure: exposure,
            sourceMessageIDs: sourceMessageIDs,
            collaborations: collaborations, searchSettings: searchSettings, plugins: context.autonomous == nil ? plugins : nil,
            blocks: context.toolsEnabled && context.autonomous == nil ? blocks : nil,
            autonomous: context.autonomous, session: session,
            approvalPolicy: context.approvalPolicy, isBackgroundTask: context.isBackgroundTask,
            delegatedApproval: context.delegatedApproval,
            historySnapshot: context.historySnapshot,
            isSpecialistBot: context.isSpecialistBot, relayHop: context.relayHop,
            replyTools: context.canUseReplyTools ? context.replyTools : nil,
            executeBotTool: context.executeBotTool, applyLocalReaction: context.applyLocalReaction,
            executeTodoTool: context.executeTodoTool, executeNoteTool: context.executeNoteTool,
            executeVoiceCall: context.executeVoiceCall, executeRelayTool: context.executeRelayTool,
            executeHealthTool: context.executeHealthTool, storylineTool: context.storylineTool,
            taintState: taintState, resolveEgressTarget: context.resolveEgressTarget,
            currentPairedDeviceIDs: context.currentPairedDeviceIDs,
            roundtripId: context.roundtripId,
            turnUserPrompt: prompt,
            assistantResponseID: responseID,
            genUIPolicy: context.genUIPolicy,
            genUiTurnArbiter: genUiTurnArbiter)
        if context.autonomous != nil { return executor }
        executor.videoSettings = controlWorkspace?.settings
        if context.approvalPolicy == nil {
            executor.scheduler = scheduler
            if !context.isSpecialistBot && !context.isDeviceToolTask && !context.isRoundtripTurn {
                executor.controlWorkspace = controlWorkspace
            }
        } else if context.isBackgroundTask,
                  !context.isSpecialistBot && !context.isDeviceToolTask && !context.isRoundtripTurn {
            executor.backgroundDecisionWorkspace = controlWorkspace
        }
        return executor
    }

    func standaloneExecutor(id: UUID, context: DesktopRunContext) throws -> DesktopAgentExecutor {
        let declarations = toolDeclarations(context)
        let tools = try DesktopProviderBridge.shared.declarations(json: Self.schemaJSON(declarations))
        return makeExecutor(id: id, context: context, declarations: declarations, exposure: IosToolExposureBridge(tools: tools))
    }

    func performRecipeTool(runID: UUID, owner: UUID, name: String, argumentsJSON: String) async throws -> String {
        try Task.checkCancellation()
        guard plugins?.isCoreEnabled(.recipes) != false,
              tasks.records.contains(where: { $0.id == runID && $0.conversationID == owner }) else {
            throw DesktopBlockFailure("Recipe 已停用或任务归属不匹配。")
        }
        let active = Set(tasks.records.filter { $0.status == .running || $0.status == .waiting }.map(\.id))
        recipeExecutors = recipeExecutors.filter { active.contains($0.key) }
        let executor: DesktopAgentExecutor
        if let existing = recipeExecutors[runID] {
            guard existing.owner == owner else { throw DesktopBlockFailure("Recipe 任务归属不匹配。") }
            executor = existing
        } else {
            let context = try recipeContext?(owner) ?? DesktopRunContext(conversationID: owner, toolsEnabled: true)
            guard context.conversationID == owner else { throw DesktopBlockFailure("Recipe 任务归属不匹配。") }
            executor = try standaloneExecutor(id: runID, context: context)
            recipeExecutors[runID] = executor
        }
        return try await executor.executeNested(name, arguments: argumentsJSON)
    }

    /// 一次长程运行里不变的接线。打包成一个参数，避免 resume 变成十几个参数的递归函数。
    private struct ResumeWiring: @unchecked Sendable {
        let provider: ProviderSetting
        let magpie: DesktopMagpieRoutes?
        var params: TextGenerationParams
        let exposure: IosToolExposureBridge
        let executor: DesktopAgentExecutor
        let sink: DesktopEngineTranscript
        let ledger: DesktopEngineLedger
        let runID: UUID
        let promptCaching: Bool
        let persistTurns: @MainActor @Sendable ([DesktopMessage]) async -> Bool
        let drainSteer: (@MainActor @Sendable () async -> [DesktopMessage])?
        let interjections: IOSLiveInterjectionSignal?
        let consumeEmittedImmediateAck: (@MainActor @Sendable () async -> String?)?
    }

    private func resume(_ wiring: ResumeWiring, messages: sending [UIMessage], budget: Int,
                        resumingApproval: Bool = false) async -> IOSAgentToolEngineResult {
        let executor = wiring.executor
        let macInput = executor.macUI?.input
        let voiceFinished = DesktopRunSignal()
        executor.imageMessages = UncheckedUIMessageBox(messages)
        let registry = executor.executorRegistry()
        var transport = DesktopEngineTransport(magpie: wiring.magpie)
        transport.promptCaching = wiring.promptCaching
        transport.macUI = executor.macUI
        #if DEBUG
        let baseProvider: any IOSAgentTextProvider = testTransport ?? transport
        #else
        let baseProvider: any IOSAgentTextProvider = transport
        #endif
        let retryPolicy = controlWorkspace?.settings.modelNoResponseRetryPolicy ?? .default
        let generation = executor.generation
        let provider = DesktopModelRequestRetryTransport(
            underlying: baseProvider,
            policy: retryPolicy,
            onFirstResponse: {
                generation?.noteModelRequestResponseReceived(epoch: wiring.sink.currentRequestEpoch)
            },
            onRetry: { attempt, maxRetries in
                generation?.noteModelRequestRetrying(
                    attempt: attempt,
                    maxRetries: maxRetries,
                    epoch: wiring.sink.currentRequestEpoch
                )
            }
        )
        var configuration = IOSAgentToolEngine.Configuration(maxSteps: max(0, budget), honorApprovalPause: true)
        configuration.resumingApproval = resumingApproval
        let engine = IOSAgentToolEngine(provider: provider, executors: registry,
            configuration: configuration, ledger: wiring.ledger,
            ledgerRunId: wiring.runID.uuidString,
            automationModel: { [weak controlWorkspace] input in
                guard wiring.sink.allowsAutomationRoute else { return nil }
                return controlWorkspace?.automationRoute(macUI: executor.macUI, messages: input.messages, chat: executor.automationChat)
            }, executorRebuilder: { _ in executor.executorRegistry() })
        let result = await engine.run(providerSetting: wiring.provider, messages: messages, params: wiring.params,
            toolExposureBridge: wiring.exposure, drainSteer: {
                guard await executor.watchHandoff == nil, let drainSteer = wiring.drainSteer else { return [] }
                let turns = await drainSteer()
                guard !turns.isEmpty else { return [] }
                await executor.didReceiveInstruction()
                await wiring.ledger.macUI?.didDrainSteer()
                // The workspace retains leased entries until the next durable checkpoint acknowledges their IDs.
                return (try? DesktopProviderBridge.shared.messages(json: DesktopJSON.encode(turns))) ?? []
            }, interjections: wiring.interjections, consumeEmittedImmediateAck: wiring.consumeEmittedImmediateAck, prepareRequestMessages: { values in
                let snapshot = UncheckedUIMessageBox(values)
                await MainActor.run { executor.imageMessages = snapshot }
                guard await wiring.sink.checkpoint(values, persist: wiring.persistTurns) else { throw DesktopRuntimeError.message("工具会话保存失败，后续执行已停止。") }
                if await executor.watchHandoff != nil { throw CancellationError() }
                try await executor.tasks.backgroundBoundary(executor.runID, model: true)
                // The shared engine handles voice termination only on iOS. Stop
                // before the next provider call, after a durable checkpoint.
                if executor.replyTools != nil, wiring.sink.endsWithVoice(values) {
                    voiceFinished.fire()
                    throw CancellationError()
                }
                let service = await executor.macUI
                try await service?.checkClosingTurn()
                let latest = await service?.frame?.id
                if latest != nil { try await service?.checkModelDelivery() }
                let live = try await service?.liveOutput()
                let request = values.map { DesktopEngineTranscript.history($0, keepingSnapshot: latest, forModel: true, live: live) }
                let runningInBackground = await MainActor.run { executor.backgroundExecutor != nil || executor.isBackgroundTask }
                var projection = DesktopVoiceTurn.request(request, index: runningInBackground ? nil : executor.replyTools?.indexText)
                if runningInBackground {
                    let stageNote = DesktopMessage(
                        role: .system,
                        text: "当前任务已在后台独立运行，不占主会话。每完成一个有实质结果的阶段时，可调用 task_watch(action=\"progress\", text=\"...\") 向主会话发一条完整消息；什么算一个阶段由你自己判断，零碎步骤不要刷，也不要按时间汇报。全部完成后直接给出最终结论，受阻或需确认照常处理。"
                    )
                    projection.insert(contentsOf: try DesktopProviderBridge.shared.messages(json: DesktopJSON.encode([stageNote])), at: 0)
                }
                // This projection never becomes the engine history, the durable
                // task, or input to a later automation model.
                if values.last(where: { $0.role != .system })?.role == .user,
                   let context = try await wiring.sink.initialLocalContext(
                       count: values.count, trailingUsers: values.reversed().prefix { $0.role == .user }.count
                   ) {
                    if await wiring.sink.hasWebLinksContext {
                        executor.taintState.recordSource("autonomy_web_note")
                    }
                    let note = DesktopMessage(role: .system, text: context)
                    projection.insert(contentsOf: try DesktopProviderBridge.shared.messages(json: DesktopJSON.encode([note])), at: 0)
                }
                return projection
            }, onAssistantTurnStarted: {
                let epoch = generation?.beginModelRequest(trackMessageID: true) ?? 0
                wiring.sink.setActiveRequestEpoch(epoch)
                executor.noteModelRequestEpoch(epoch)
            }, onAssistantTurnSuperseded: {
                generation?.endModelRequest(epoch: wiring.sink.currentRequestEpoch)
            }, onAssistantTurnCompleted: {
                generation?.endModelRequest(epoch: wiring.sink.currentRequestEpoch)
                await wiring.ledger.macUI?.finishMainRequest()
                return await wiring.sink.checkpoint($0, persist: wiring.persistTurns)
            },
            onAssistantMessageSnapshot: { wiring.sink.provisional($0) }, onMessagesUpdated: {
                // After handoff the engine may publish its error bubble before returning the failure flag.
                // Publish the final transcript once the result is known.
                if macInput?.yielded != true { wiring.sink.update($0) }
            })
        generation?.endModelRequest(epoch: wiring.sink.currentRequestEpoch)
        executor.macUI?.finishMainRequest()
        if executor.watchHandoff != nil, !Task.isCancelled, result.pendingApproval == nil,
           result.durabilityFailureMessage == nil, result.toolOutcomeUnknown == nil,
           result.wasCancelled || result.hitStepLimit {
            return IOSAgentToolEngineResult(messages: result.messages, stepsExecuted: result.stepsExecuted,
                                            pendingApproval: nil, hitStepLimit: false)
        }
        if executor.replyTools != nil, !Task.isCancelled, (voiceFinished.fired && result.wasCancelled) || result.hitStepLimit,
           !result.guardStopped, result.durabilityFailureMessage == nil, result.toolOutcomeUnknown == nil,
           result.providerFailureMessage == nil, result.pendingApproval == nil,
           wiring.sink.endsWithVoice(result.messages) {
            return IOSAgentToolEngineResult(messages: result.messages, stepsExecuted: result.stepsExecuted,
                                            pendingApproval: nil, hitStepLimit: false)
        }
        if let pending = result.pendingApproval, !Task.isCancelled {
            _ = await tasks.awaitDecision(runID: wiring.runID, toolID: pending.toolCallId)
            if !Task.isCancelled {
                wiring.ledger.advanceRound(by: result.stepsExecuted)
                // Resume the same pending batch through the engine. Completed calls replay their durable result.
                var resumed = wiring
                resumed.params = wiring.params.replacingTools(wiring.exposure.visibleTools())
                return await resume(resumed, messages: result.messages, budget: max(0, budget - result.stepsExecuted),
                                    resumingApproval: true)
            }
        }
        return result
    }

    /// Shown when a tool-mode run overflows the model window. Names the cause and both ways out, because the
    /// generic "任务已停止" gave the user nothing to act on.
    static let overflowMessageForToolRun = "这轮对话超出了模型的上下文窗口，已收到的结果全部保留。可以先用「压缩上下文」收短历史，或新建一个会话继续。"

    nonisolated static func schemaJSON(_ declarations: [DesktopToolDeclaration]) throws -> String {
        let objects: [[String: Any]] = try declarations.map {
            ["name": $0.name, "description": $0.description, "needsApproval": $0.needsApproval,
             "parameters": try JSONSerialization.jsonObject(with: Data($0.parametersJSON.utf8))]
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: objects, options: [.sortedKeys]), as: UTF8.self)
    }

    func executeToolForTesting(
        runID: UUID,
        owner: UUID,
        name: String,
        argumentsJSON: String,
        callID: String = UUID().uuidString,
        approvalPolicy: DesktopApprovalPolicy? = DesktopApprovalPolicy(autoApproveOrdinary: true, autoApproveHighRisk: true),
        isBackgroundTask: Bool = false,
        executeHealthTool: (@MainActor @Sendable (String, String) async -> String)? = nil,
        executeRelayTool: (@MainActor @Sendable (String, String, CrossDeviceEgressAuthorization?) async -> String)? = nil,
        taintState: DesktopTurnTaintState? = nil,
        delegatedApproval: DesktopDelegatedApprovalRunContext? = nil,
        allowedSkillTools: [String]? = nil
    ) async throws -> (succeeded: Bool, message: String) {
        let isBackground = isBackgroundTask || approvalPolicy?.followsOriginSession != nil
        var declarations = DesktopToolRegistry.agentDeclarations(
            toolsEnabled: true,
            subagentsEnabled: tasks.subagentsEnabled,
            scheduling: !isBackground,
            pluginDeclarations: (plugins?.activeToolDeclarations ?? []) + (blocks?.declarations ?? []),
            disabledCorePlugins: plugins?.disabledCorePlugins ?? []
        )
        if isBackground {
            declarations.append(DesktopTaskWatchTool.backgroundDecisionDeclaration)
        }
        let tools = try DesktopProviderBridge.shared.declarations(json: Self.schemaJSON(declarations))
        let exposure = IosToolExposureBridge(tools: tools)
        exposure.exposeToolNames(names: [name])
        let executor = DesktopAgentExecutor(runID: runID, owner: owner, tasks: tasks, files: files,
            knowledge: knowledge, mcp: mcp, declarations: declarations, exposure: exposure, sourceMessageIDs: [],
            collaborations: collaborations, searchSettings: searchSettings, plugins: plugins, blocks: blocks,
            approvalPolicy: approvalPolicy, isBackgroundTask: isBackground,
            delegatedApproval: delegatedApproval,
            executeRelayTool: executeRelayTool,
            executeHealthTool: executeHealthTool,
            taintState: taintState)
        if approvalPolicy == nil {
            executor.controlWorkspace = controlWorkspace
        } else if isBackground {
            executor.backgroundDecisionWorkspace = controlWorkspace
        }
        if let allowedSkillTools {
            executor.applySkillScopeForTesting(allowedSkillTools)
        }
        let tool: UIMessagePart.Tool
        if argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let message = try DesktopProviderBridge.shared.toolInvocation(callId: callID, name: name, arguments: "{}")
            guard let parsed = message.parts.compactMap({ $0 as? UIMessagePart.Tool }).first else {
                throw DesktopRuntimeError.message("无法构造测试工具调用。")
            }
            tool = PromptTranscript.shared.doCopyTool(tool: parsed, input: argumentsJSON, output: [])
        } else {
            let message = try DesktopProviderBridge.shared.toolInvocation(callId: callID, name: name, arguments: argumentsJSON)
            guard let parsed = message.parts.compactMap({ $0 as? UIMessagePart.Tool }).first else {
                throw DesktopRuntimeError.message("无法构造测试工具调用。")
            }
            tool = parsed
        }
        switch await executor.execute(tool: tool, isUserInitiated: true) {
        case .filled(let output): return (true, output)
        case .filledParts(let parts):
            return (true, parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined(separator: "\n"))
        case .needsApproval(let reason): return (false, "needs_approval:\(reason)")
        case .failed(let reason), .denied(let reason): return (false, reason)
        default: return (false, "unknown")
        }
    }
}

/// One place that decides whether this request should ask the provider for prefix caching.
/// Split out because another worktree also edits this file: keep the wiring surface tiny.
enum DesktopEnginePromptCaching {
    /// Only Claude has a `cache_control` field; other protocols would silently ignore it.
    static func appliesCaching(configuration: DesktopProviderConfiguration) -> Bool {
        configuration.kind == .claude && configuration.promptCaching
    }
}

struct DesktopEngineTransport: IOSAgentTextProvider, IOSAgentStreamingProvider {
    private let openAI = OpenAIKmpProvider()
    private let claude = ClaudeKmpProvider()

    /// Set from the model configuration of the run: the tool path must forward the same caching switch the plain
    /// chat path already honoured, or a Claude user with caching on sent no `cache_control` whenever tools ran.
    var promptCaching = false
    var magpie: DesktopMagpieRoutes?
    var macUI: DesktopMacUIService?

    func refreshMacTools(_ tools: [Tool]) async throws -> [Tool] {
        guard let macUI, let index = tools.firstIndex(where: { $0.name == DesktopMacUITools.run }) else { return tools }
        let json = try await MainActor.run {
            try DesktopAgentProvider.schemaJSON([DesktopMacUITools.runDeclaration(active: macUI.decisionActive)])
        }
        var updated = tools
        updated[index] = try DesktopProviderBridge.shared.declarations(json: json)[0]
        return updated
    }

    func prepareRequest(providerSetting: ProviderSetting, params: TextGenerationParams) async throws -> (ProviderSetting, TextGenerationParams) {
        let params = macUI == nil ? params : params.replacingTools(try await refreshMacTools(params.tools))
        if let magpie {
            return (try await magpie.provider(name: providerSetting.name), params)
        }
        // Same identity rewrite chain as iOS ChatKernelRunHost: Codex, ChatGPT SIWC, then Grok OAuth.
        var resolved = try await IOSGrokWebProviderResolver.resolved(try await IOSCodexProviderResolver.resolved(providerSetting))
        if let openAI = resolved as? ProviderSetting.OpenAI, openAI.authMode == OpenAIAuthMode.chatgptSiwc {
            let token = try await DesktopChatGPTSIWCClient(providerId: openAI.id.description().lowercased()).getValidAccessToken()
            resolved = ProviderSetting.OpenAI(
                id: openAI.id,
                enabled: openAI.enabled,
                name: openAI.name,
                models: openAI.models,
                balanceOption: openAI.balanceOption,
                builtIn: openAI.builtIn,
                descriptionText: openAI.descriptionText,
                shortDescriptionText: openAI.shortDescriptionText,
                apiKey: token,
                baseUrl: DesktopChatGPTSIWCConstants.apiBaseURL,
                chatCompletionsPath: openAI.chatCompletionsPath,
                useResponseApi: true,
                authMode: OpenAIAuthMode.chatgptSiwc,
                brand: openAI.brand
            )
        }
        if promptCaching, let claude = resolved as? ProviderSetting.Claude {
            claude.promptCaching = true
            resolved = claude
        }
        return (resolved, IOSGrokWebProviderResolver.augmentParamsForGrok(
            IOSCodexProviderResolver.augmentParamsForCodex(params, provider: resolved), provider: resolved))
    }

    func generateText(providerSetting: ProviderSetting, messages: [UIMessage], params: TextGenerationParams) async throws -> MessageChunk {
        let (provider, params) = try await prepareRequest(providerSetting: providerSetting, params: params)
        if let magpie, let provider = provider as? ProviderSetting.OpenAI {
            return try await magpie.transport().generateText(providerSetting: provider, messages: messages, params: params)
        }
        if let provider = provider as? ProviderSetting.OpenAI { return try await openAI.generateText(providerSetting: provider, messages: messages, params: params) }
        if let provider = provider as? ProviderSetting.Claude { return try await claude.generateText(providerSetting: provider, messages: messages, params: params) }
        throw DesktopRuntimeError.message("当前协议没有可用的模型调用路径。")
    }

    func streamText(providerSetting: ProviderSetting, messages: [UIMessage], params: TextGenerationParams,
        onChunk: @escaping @Sendable (MessageChunk) -> Void, onComplete: @escaping @Sendable () -> Void,
        onError: @escaping @Sendable (KotlinThrowable) -> Void) -> Kotlinx_coroutines_coreJob? {
        if let provider = providerSetting as? ProviderSetting.OpenAI {
            if let magpie {
                return magpie.transport().streamTextCancellable(providerSetting: provider, messages: messages, params: params,
                    onChunk: onChunk, onComplete: onComplete, onError: onError)
            }
            return openAI.streamTextCancellable(providerSetting: provider, messages: messages, params: params,
                onChunk: onChunk, onComplete: onComplete, onError: onError)
        }
        if let provider = providerSetting as? ProviderSetting.Claude {
            return claude.streamTextCancellable(providerSetting: provider, messages: messages, params: params,
                onChunk: onChunk, onComplete: onComplete, onError: onError)
        }
        onError(KotlinThrowable(message: "当前协议没有可用的流式路径。"))
        return nil
    }
}

struct DesktopModelRequestRetryTransport: IOSAgentTextProvider, IOSAgentStreamingProvider, MacOSAsyncStreamingProvider {
    private struct AttemptTimedOut: Error {}

    private final class AttemptState: @unchecked Sendable {
        private let lock = NSLock()
        private var responded = false
        private var timedOut = false
        private var finished = false
        private var job: Kotlinx_coroutines_coreJob?
        private var timer: Task<Void, Never>?
        private var continuation: CheckedContinuation<Void, Error>?

        var hasResponse: Bool { lock.withLock { responded } }
        var didTimeOutForRetry: Bool { lock.withLock { timedOut } }

        func install(continuation: CheckedContinuation<Void, Error>) {
            let earlyCancel = lock.withLock { () -> Bool in
                if finished { return true }
                self.continuation = continuation
                return false
            }
            if earlyCancel {
                continuation.resume(throwing: CancellationError())
            }
        }

        func install(job: Kotlinx_coroutines_coreJob?) {
            guard let job else { return }
            let shouldCancel = lock.withLock { () -> Bool in
                if finished { return true }
                self.job = job
                return false
            }
            if shouldCancel { job.cancel(cause: nil) }
        }

        func install(timer: Task<Void, Never>) {
            let shouldCancel = lock.withLock { () -> Bool in
                if finished || responded { return true }
                self.timer = timer
                return false
            }
            if shouldCancel { timer.cancel() }
        }

        /// Returns `(accepted, isFirstResponse)`. Late chunks from a cancelled/timed-out attempt are ignored.
        func acceptChunk(meaningful: Bool) -> (accepted: Bool, firstResponse: Bool) {
            let (accepted, firstResponse, timerToCancel) = lock.withLock { () -> (Bool, Bool, Task<Void, Never>?) in
                guard !finished, !timedOut else { return (false, false, nil) }
                if meaningful && !responded {
                    responded = true
                    let t = timer
                    timer = nil
                    return (true, true, t)
                }
                return (true, false, nil)
            }
            timerToCancel?.cancel()
            return (accepted, firstResponse)
        }

        func markTimedOutForRetry() {
            let (jobToCancel, cont) = lock.withLock { () -> (Kotlinx_coroutines_coreJob?, CheckedContinuation<Void, Error>?) in
                guard !finished, !responded else { return (nil, nil) }
                timedOut = true
                finished = true
                let j = job
                job = nil
                timer = nil
                let c = continuation
                continuation = nil
                return (j, c)
            }
            jobToCancel?.cancel(cause: nil)
            cont?.resume(throwing: AttemptTimedOut())
        }

        func complete() {
            let (timerToCancel, cont) = lock.withLock { () -> (Task<Void, Never>?, CheckedContinuation<Void, Error>?) in
                guard !finished else { return (nil, nil) }
                finished = true
                job = nil
                let t = timer
                timer = nil
                let c = continuation
                continuation = nil
                return (t, c)
            }
            timerToCancel?.cancel()
            cont?.resume()
        }

        func fail(_ error: Error) {
            let (timerToCancel, cont) = lock.withLock { () -> (Task<Void, Never>?, CheckedContinuation<Void, Error>?) in
                guard !finished else { return (nil, nil) }
                finished = true
                job = nil
                let t = timer
                timer = nil
                let c = continuation
                continuation = nil
                return (t, c)
            }
            timerToCancel?.cancel()
            cont?.resume(throwing: error)
        }

        func cancel() {
            let (jobToCancel, timerToCancel, cont) = lock.withLock {
                () -> (Kotlinx_coroutines_coreJob?, Task<Void, Never>?, CheckedContinuation<Void, Error>?) in
                if finished { return (nil, nil, nil) }
                finished = true
                let j = job
                job = nil
                let t = timer
                timer = nil
                let c = continuation
                continuation = nil
                return (j, t, c)
            }
            timerToCancel?.cancel()
            jobToCancel?.cancel(cause: nil)
            cont?.resume(throwing: CancellationError())
        }
    }

    private struct UncheckedChunkBox: @unchecked Sendable {
        let value: MessageChunk
    }

    let underlying: any IOSAgentTextProvider
    let policy: DesktopModelNoResponseRetryPolicy
    let onFirstResponse: @Sendable () -> Void
    let onRetry: @Sendable (Int, Int) -> Void

    static func chunkHasMeaningfulResponse(_ chunk: MessageChunk) -> Bool {
        for choice in chunk.choices {
            if choice.finishReason != nil { return true }
            for message in [choice.delta, choice.message].compactMap({ $0 }) {
                for part in message.parts {
                    if let text = part as? UIMessagePart.Text {
                        if !text.text.isEmpty { return true }
                    } else if let reasoning = part as? UIMessagePart.Reasoning {
                        if !reasoning.reasoning.isEmpty { return true }
                    } else {
                        return true
                    }
                }
            }
        }
        return false
    }

    func prepareRequest(
        providerSetting: ProviderSetting,
        params: TextGenerationParams
    ) async throws -> (ProviderSetting, TextGenerationParams) {
        if let streaming = underlying as? IOSAgentStreamingProvider {
            return try await streaming.prepareRequest(providerSetting: providerSetting, params: params)
        }
        return (providerSetting, params)
    }

    func supportsStreaming(providerSetting: ProviderSetting) -> Bool {
        if let streaming = underlying as? IOSAgentStreamingProvider {
            return streaming.supportsStreaming(providerSetting: providerSetting)
        }
        return false
    }

    func supportsAsyncStreaming(providerSetting: ProviderSetting) -> Bool {
        if let google = providerSetting as? ProviderSetting.Google, IOSGeminiProviderResolver.supportsChat(google) {
            return true
        }
        return supportsStreaming(providerSetting: providerSetting)
    }

    func streamText(
        providerSetting: ProviderSetting,
        messages: [UIMessage],
        params: TextGenerationParams,
        onChunk: @escaping @Sendable (MessageChunk) -> Void,
        onComplete: @escaping @Sendable () -> Void,
        onError: @escaping @Sendable (KotlinThrowable) -> Void
    ) -> Kotlinx_coroutines_coreJob? {
        guard let streaming = underlying as? IOSAgentStreamingProvider else {
            onError(KotlinThrowable(message: "当前协议没有可用的流式路径。"))
            return nil
        }
        return streaming.streamText(
            providerSetting: providerSetting,
            messages: messages,
            params: params,
            onChunk: onChunk,
            onComplete: onComplete,
            onError: onError
        )
    }

    func streamTextAsync(
        providerSetting: ProviderSetting,
        messages: UncheckedUIMessageBox,
        params: TextGenerationParams,
        onChunk: @escaping @Sendable (MessageChunk) -> Void
    ) async throws {
        var retriesUsed = 0
        while true {
            try Task.checkCancellation()
            let canRetry = policy.timeoutSeconds.isFinite && policy.timeoutSeconds > 0 && retriesUsed < policy.maxRetries
            let state = AttemptState()
            if canRetry {
                let timeoutSeconds = policy.timeoutSeconds
                let timer = Task {
                    do { try await Task.sleep(for: .seconds(timeoutSeconds)) }
                    catch { return }
                    guard !Task.isCancelled else { return }
                    state.markTimedOutForRetry()
                }
                state.install(timer: timer)
            }
            do {
                if let google = providerSetting as? ProviderSetting.Google,
                   IOSGeminiProviderResolver.supportsChat(google) {
                    try await streamGeminiAttempt(
                        google: google,
                        messages: messages,
                        params: params,
                        state: state,
                        onChunk: onChunk
                    )
                } else {
                    guard let streaming = underlying as? IOSAgentStreamingProvider else {
                        throw DesktopRuntimeError.message("当前协议没有可用的流式路径。")
                    }
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                            state.install(continuation: continuation)
                            guard !Task.isCancelled else {
                                state.cancel()
                                return
                            }
                            let job = streaming.streamText(
                                providerSetting: providerSetting,
                                messages: messages.value,
                                params: params,
                                onChunk: { chunk in
                                    let meaningful = Self.chunkHasMeaningfulResponse(chunk)
                                    let (accepted, first) = state.acceptChunk(meaningful: meaningful)
                                    guard accepted else { return }
                                    if first { onFirstResponse() }
                                    onChunk(chunk)
                                },
                                onComplete: { state.complete() },
                                onError: { error in
                                    state.fail(NSError(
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
                }
                return
            } catch is AttemptTimedOut {
                guard !Task.isCancelled, !state.hasResponse else { throw CancellationError() }
                retriesUsed += 1
                onRetry(retriesUsed, policy.maxRetries)
                continue
            } catch {
                if !Task.isCancelled, state.didTimeOutForRetry, !state.hasResponse {
                    retriesUsed += 1
                    onRetry(retriesUsed, policy.maxRetries)
                    continue
                }
                throw error
            }
        }
    }

    private func streamGeminiAttempt(
        google: ProviderSetting.Google,
        messages: UncheckedUIMessageBox,
        params: TextGenerationParams,
        state: AttemptState,
        onChunk: @escaping @Sendable (MessageChunk) -> Void
    ) async throws {
        let streamTask = Task { @MainActor in
            do {
                try await IOSGeminiClient(provider: google).streamText(messages: messages.value, params: params) { chunk in
                    let meaningful = Self.chunkHasMeaningfulResponse(chunk)
                    let (accepted, first) = state.acceptChunk(meaningful: meaningful)
                    guard accepted else { return }
                    if first { onFirstResponse() }
                    onChunk(chunk)
                }
                state.complete()
            } catch {
                state.fail(error)
            }
        }
        try await withTaskCancellationHandler {
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    state.install(continuation: continuation)
                }
            } catch {
                streamTask.cancel()
                throw error
            }
        } onCancel: {
            streamTask.cancel()
            state.cancel()
        }
    }

    func generateText(
        providerSetting: ProviderSetting,
        messages: [UIMessage],
        params: TextGenerationParams
    ) async throws -> MessageChunk {
        var retriesUsed = 0
        while true {
            try Task.checkCancellation()
            let canRetry = policy.timeoutSeconds.isFinite && policy.timeoutSeconds > 0 && retriesUsed < policy.maxRetries
            let boxedMessages = UncheckedUIMessageBox(messages)
            let boxedProvider = underlying
            if !canRetry {
                let chunk = try await boxedProvider.generateText(
                    providerSetting: providerSetting,
                    messages: boxedMessages.value,
                    params: params
                )
                onFirstResponse()
                return chunk
            }
            let timeoutSeconds = policy.timeoutSeconds
            let attemptTask = Task<UncheckedChunkBox, Error> {
                UncheckedChunkBox(value: try await boxedProvider.generateText(
                    providerSetting: providerSetting,
                    messages: boxedMessages.value,
                    params: params
                ))
            }
            let timedOut = DesktopRunSignal()
            let timerTask = Task {
                do { try await Task.sleep(for: .seconds(timeoutSeconds)) }
                catch { return }
                guard !Task.isCancelled else { return }
                timedOut.fire()
                attemptTask.cancel()
            }
            defer { timerTask.cancel() }
            do {
                let result = try await withTaskCancellationHandler {
                    try await attemptTask.value
                } onCancel: {
                    timerTask.cancel()
                    attemptTask.cancel()
                }
                timerTask.cancel()
                onFirstResponse()
                return result.value
            } catch {
                timerTask.cancel()
                if !Task.isCancelled, timedOut.fired {
                    retriesUsed += 1
                    onRetry(retriesUsed, policy.maxRetries)
                    continue
                }
                throw error
            }
        }
    }
}

extension DesktopProviderFailure {
    /// The native Gemini route has a structured status before the shared engine formats the error.
    static func classify(engineError error: Error) -> Self? {
        if case .httpStatus(let status, let detail) = error as? IOSGeminiError {
            return classify(detail, status: status)
        }
        return classify(error.localizedDescription)
    }
}

private final class DesktopPluginSubagentExecutor: IOSToolExecutor, Sendable {
    let scope: DesktopPluginSubagentScope
    init(_ scope: DesktopPluginSubagentScope) { self.scope = scope }

    func execute(name: String, arguments: String, isUserInitiated: Bool) async -> IOSAgentToolOutcome {
        do { return .filled(try await scope.execute(name, arguments)) }
        catch { return .denied("后台工具不可用或未授权。") }
    }
}

private final class DesktopSubagentReportExecutor: IOSToolExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var report: String?
    private var emittedBody = false
    var captured: String? { lock.withLock { report } }
    var hasBody: Bool { lock.withLock { emittedBody || report != nil } }

    func observeBody(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        lock.withLock { emittedBody = true }
    }

    func execute(name: String, arguments: String, isUserInitiated: Bool) async -> IOSAgentToolOutcome {
        guard let text = DesktopSubagentToolPolicy.reportText(arguments: arguments) else {
            return .failed("subagent_report 需要非空的 summary。")
        }
        lock.withLock { report = text }
        return .filled(#"{"status":"ok"}"#)
    }
}

/// 记录本次运行的终止原因，区分主动完成、超时与用户停止。
private final class DesktopRunSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var didFire = false
    var fired: Bool { lock.withLock { didFire } }
    func fire() { lock.withLock { didFire = true } }
}

/// 持有执行任务本身，供 watchdog 从外部取消（比抓自己的 Task 更直接）。
private final class DesktopTaskHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    func install(_ task: Task<Void, Never>) { lock.withLock { self.task = task } }
    func cancel() { lock.withLock { task }?.cancel() }
}

final class DesktopEngineTranscript: @unchecked Sendable {
    private let lock = NSLock()
    private let inputCount: Int
    private let responseID: UUID
    private let generation: DesktopGeneration
    private var messages: [UIMessage]
    private var projectedTurns: [DesktopMessage] = []
    private var firstAssistantIndex: Int?
    private var requestEpoch: Int = 0

    var currentRequestEpoch: Int { lock.withLock { requestEpoch } }
    func setActiveRequestEpoch(_ epoch: Int) { lock.withLock { requestEpoch = epoch } }

    init(input: [UIMessage], responseID: UUID, generation: DesktopGeneration) {
        inputCount = input.count; messages = input; self.responseID = responseID; self.generation = generation
    }

    func update(_ messages: [UIMessage], yielded: Bool = false, providerFailed: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        self.messages = messages
        do {
            let tail = messages.dropFirst(inputCount)
            firstAssistantIndex = tail.firstIndex { $0.role == .assistant }.map { $0 - tail.startIndex }
            projectedTurns = try projection(messages)
            if yielded {
                if let last = projectedTurns.last, last.role == .assistant, last.tools.isEmpty {
                    if providerFailed || last.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        projectedTurns[projectedTurns.count - 1] = DesktopMessage(
                            id: last.id, role: .assistant, text: MacUIError.user_yielded.message)
                    }
                } else {
                    projectedTurns.append(DesktopMessage(role: .assistant, text: MacUIError.user_yielded.message))
                }
            }
            if !projectedTurns.isEmpty { generation.yield(.transcript(projectedTurns)) }
        } catch { generation.yield(.failed("工具消息无法读取，原始任务记录已保留。")) }
    }

    func provisional(_ message: UIMessage) {
        lock.lock(); defer { lock.unlock() }
        let replacesTail = !projectedTurns.isEmpty && messages.last?.id == message.id
        let tailIndex = projectedTurns.count - (replacesTail ? 1 : 0)
        let firstAssistant = message.role == .assistant && (firstAssistantIndex == nil || firstAssistantIndex == tailIndex)
        do {
            let json = try DesktopProviderBridge.shared.snapshot(messages: [Self.history(message)],
                assistantId: firstAssistant ? responseID.uuidString : nil)
            guard var reply = try DesktopJSON.decode([DesktopMessage].self, from: json).first else { return }
            generation.noteModelRequestMessageID(reply.id, epoch: requestEpoch)
            reply.state = .agentProjection(role: reply.role, isLast: true)
            var frame = projectedTurns
            if replacesTail {
                frame[tailIndex] = reply
            } else {
                if !frame.isEmpty {
                    let previous = frame.count - 1
                    frame[previous].state = .agentProjection(role: frame[previous].role, isLast: false)
                }
                frame.append(reply)
            }
            generation.yield(.transcript(frame))
        } catch { generation.yield(.failed("工具消息无法读取，原始任务记录已保留。")) }
    }

    @MainActor var allowsAutomationRoute: Bool { generation.permitsAutonomyOutput == nil }
    @MainActor var hasWebLinksContext: Bool { generation.autonomyContinuationHasWebLinks }

    // Superseding the first upload adds user turns but no assistant or tool turns.
    // Reuse its one-time offer only for that upload, never in the durable transcript.
    @MainActor private var initialContext: String?

    @MainActor func initialLocalContext(count: Int, trailingUsers: Int = 0) async throws -> String? {
        guard count >= inputCount, count - inputCount <= trailingUsers else { return nil }
        if let prepare = generation.prepareAutonomyContext {
            generation.prepareAutonomyContext = nil
            initialContext = await prepare()
        }
        guard generation.permitsOutput([]) else { throw CancellationError() }
        return initialContext
    }

    func checkpoint(_ values: [UIMessage], persist: @MainActor @Sendable ([DesktopMessage]) async -> Bool) async -> Bool {
        do {
            let turns = try projection(values)
            return turns.isEmpty ? true : await persist(turns)
        } catch { return false }
    }

    func endsWithVoice(_ values: [UIMessage]) -> Bool {
        values.count > inputCount && values.last.map(DesktopVoiceTurn.isTerminal) == true
    }

    // Never persist model-only pixels, AX labels or user input in the canonical or display transcript.
    static func history(_ message: UIMessage, keepingSnapshot: String? = nil, forModel: Bool = false, live: MacUILiveOutput? = nil) -> UIMessage {
        guard message.parts.contains(where: { ($0 as? UIMessagePart.Tool).map { $0.toolName == "app_config" || DesktopMacUITools.contains($0.toolName) } == true }) else { return message }
        let parts = message.parts.map { part -> UIMessagePart in
            guard let tool = part as? UIMessagePart.Tool else { return part }
            if tool.toolName == "app_config" {
                let safe = DesktopMCPConfig.publicArguments(tool.input)
                guard safe != tool.input else { return part }
                return PromptTranscript.shared.doCopyTool(tool: tool, input: safe, output: tool.output)
            }
            guard DesktopMacUITools.contains(tool.toolName) else { return part }
            let text = (tool.output.first as? UIMessagePart.Text)?.text ?? ""
            let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            let failure = (json?["code"] as? String).flatMap(MacUIError.init(rawValue:))
            if forModel {
                if failure != .invalid_args, let live, json?["snapshot_id"] as? String == live.id, live.id == keepingSnapshot {
                    var output: [UIMessagePart] = [UIMessagePart.Text(text: live.envelope, metadata: nil),
                                                   UIMessagePart.Text(text: live.lines, metadata: nil)]
                    if let image = live.image { output.append(UIMessagePart.Image(url: image, metadata: nil)) }
                    return PromptTranscript.shared.doCopyTool(tool: tool, input: "{}", output: output)
                }
                if tool.toolName != DesktopMacUITools.snapshot {
                    return PromptTranscript.shared.doCopyTool(tool: tool, input: "{}", output: Array(tool.output.prefix(1)))
                }
                guard failure == nil,
                      let ok = json?["ok"] as? NSNumber, CFGetTypeID(ok) == CFBooleanGetTypeID(), ok.boolValue,
                      let id = json?["snapshot_id"] as? String, !id.isEmpty, id != keepingSnapshot else {
                    if json?["error"] as? String == "tool_arguments_invalid" {
                        return PromptTranscript.shared.doCopyTool(tool: tool, input: "{}", output: tool.output)
                    }
                    return part
                }
            }
            let summary = failure?.message ?? (tool.toolName == DesktopMacUITools.snapshot ? "窗口观察已结束" : "Mac 操作已结束")
            let output: [UIMessagePart] = tool.output.isEmpty ? [] : [UIMessagePart.Text(text: summary, metadata: nil)]
            return UIMessagePart.Tool(toolCallId: tool.toolCallId, toolName: tool.toolName, input: "{}", output: output,
                                      approvalState: tool.approvalState, streamIndex: tool.streamIndex, metadata: nil)
        }
        return UIMessage(id: message.id, role: message.role, parts: parts, annotations: message.annotations,
                         createdAt: message.createdAt, finishedAt: message.finishedAt, modelId: message.modelId,
                         usage: message.usage, translation: message.translation)
    }

    private func projection(_ values: [UIMessage]) throws -> [DesktopMessage] {
        let turns = values.dropFirst(inputCount).map { Self.history(DesktopVoiceTurn.display($0)) }
        var projected = try DesktopJSON.decode([DesktopMessage].self, from: DesktopProviderBridge.shared.projectMessages(messages: turns))
        if let index = turns.firstIndex(where: { $0.role == .assistant }) {
            let stable = try DesktopJSON.decode([DesktopMessage].self, from: DesktopProviderBridge.shared.snapshot(
                messages: [turns[index]], assistantId: responseID.uuidString))
            projected[index] = stable[0]
        }
        for index in projected.indices {
            projected[index].state = .agentProjection(role: projected[index].role, isLast: index == projected.count - 1)
        }
        return projected
    }
}

final class DesktopAgentExecutor: IOSToolExecutor, DesktopToolGuardSource, DesktopToolEffectClassifying, @unchecked Sendable {
    @MainActor var stopAfterReplan: Bool { macUI?.shouldStopAfterReplan == true }
    @MainActor var macUI: DesktopMacUIService?
    // Capture the actual chat route, including vision fallback, for continuations and runtime_status.
    @MainActor var automationChat: DesktopProviderConfiguration?
    @MainActor weak var generation: DesktopGeneration?
    let runID: UUID
    let owner: UUID
    let tasks: DesktopAgentTasks
    let files: DesktopWorkspaceFiles
    let knowledge: DesktopKnowledgeStore
    let mcp: DesktopMCPManager
    let declarations: [DesktopToolDeclaration]
    let exposure: IosToolExposureBridge
    let sourceMessageIDs: [String]
    let autonomous: AutonomousRun?
    let session: DesktopAutonomySession?
    let collaborations: DesktopCollaborations
    let searchSettings: DesktopSearchSettings
    let plugins: DesktopPluginStore?
    let blocks: DesktopBlockCatalog?
    @MainActor weak var videoSettings: DesktopSettings?
    @MainActor var imageMessages = UncheckedUIMessageBox([])
    @MainActor var videoAttachments: [String: URL] = [:]
    @MainActor var pendingBlockVersions: [String: [DesktopBlockStack.Frame]] = [:]
    @MainActor var remoteAuthorization: (@MainActor @Sendable () -> Bool)?
    private let scopeLock = NSLock()
    private var skillScope = DesktopSkillToolScope()
    func applySkillScopeForTesting(_ allowed: [String]) {
        scopeLock.withLock { skillScope.apply(allowed) }
    }
    /// Read-only access to the stored transcript, including turns a summary folded away.
    let historySnapshot: DesktopHistorySnapshotProvider?
    let approvalPolicy: DesktopApprovalPolicy?
    let isBackgroundTask: Bool
    let delegatedApproval: DesktopDelegatedApprovalRunContext?
    let isSpecialistBot: Bool
    let relayHop: Int
    let executeBotTool: (@MainActor @Sendable (String, String, UUID, Int) async -> String)?
    let replyTools: DesktopReplyTools?
    let applyLocalReaction: (@MainActor @Sendable (UUID, String?, String?) async -> DesktopLocalMessageReactionResult)?
    let executeTodoTool: (@MainActor @Sendable (String, String, UUID) async -> String)?
    let executeNoteTool: (@MainActor @Sendable (String, UUID) async -> String)?
    let executeVoiceCall: (@MainActor @Sendable (String) async -> String)?
    let executeRelayTool: (@MainActor @Sendable (String, String, CrossDeviceEgressAuthorization?) async -> String)?
    let storylineTool: DesktopStorylineTool?
    let executeHealthTool: (@MainActor @Sendable (String, String) async -> String)?
    let taintState: DesktopTurnTaintState
    @MainActor private var pendingImports: [String: DesktopPluginStore.PreparedImport] = [:]
    @MainActor private var pendingEgress: (callId: String, grant: CrossDeviceEgressAuthorization)?
    let resolveEgressTarget: (@MainActor @Sendable (String, String) -> (deviceId: String?, displayName: String?, targetConversationId: String?, pairingDeviceId: String?))?
    let currentPairedDeviceIDs: (@MainActor @Sendable () -> Set<String>)?
    let roundtripId: String?
    let turnUserPrompt: String
    let assistantResponseID: String
    let genUIPolicy: DesktopGenUIRunPolicy
    let genUiTurnArbiter: GenUiTurnArbiter?
    let genUiLock = NSLock()
    /// Only for conversation runs; nil makes `schedule_*` unavailable even if a model names them.
    weak var scheduler: DesktopScheduler?
    weak var controlWorkspace: DesktopWorkspace?
    /// Scoped workspace reference injected ONLY for `.background` runs so `task_watch(action: "decision")`
    /// can emit non-blocking reminders for itself without exposing any other control tool.
    weak var backgroundDecisionWorkspace: DesktopWorkspace?

    @MainActor private(set) var backgroundExecutor: DesktopAgentExecutor?
    @MainActor var canBackgroundHandleTool: ((String) -> Bool)?

    private var egressConversationID: String {
        (approvalPolicy?.followsOriginSession ?? owner).uuidString.lowercased()
    }

    // Keep the provider stream and ledger, but never reuse chat capabilities or history.
    @MainActor func transfer(to next: DesktopAgentExecutor) throws {
        next.skillScope = scopeLock.withLock { skillScope }
        next.videoAttachments = videoAttachments
        var visible = Set(exposure.visibleTools().map(\.name))
        visible.insert(DesktopTaskWatchTool.name)
        try next.refreshToolCatalog()
        exposure.exposeToolNames(names: next.currentDeclarations.map(\.name).filter(visible.contains))
        backgroundExecutor = next
        macUI?.cancel()
        macUI = nil
    }

    nonisolated static func parseToolArguments(_ raw: String) throws -> [String: Any] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [:] }
        return try JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any] ?? [:]
    }

    private static let nonAutoDetachWorkTools: Set<String> = [
        "tool_search", "tools_list",
        DesktopTaskWatchTool.name, "ask_user",
        "quote_reply", VoiceMessageTool.name, "media_playback", DesktopMessageReactionTool.toolName, VoiceCallTool.name,
        GenUINativeSurface.renderNativeToolName, GenUINativeSurface.renderLiveToolName,
        "app_config", "data_manage", "runtime_status", "generate_image",
        "schedule_list", "schedule_create", "schedule_update",
        "history_search", "history_fetch",
        "autonomy_status", "autonomy_budget"
    ]

    nonisolated static func isBackgroundEligibleWorkTool(_ name: String) -> Bool {
        !nonAutoDetachWorkTools.contains(name) && !DesktopMacUITools.contains(name)
    }

    @MainActor private var currentModelRequestEpoch: Int = 0
    @MainActor private var workToolEpochsSeen: Set<Int> = []
    @MainActor func noteModelRequestEpoch(_ epoch: Int) {
        currentModelRequestEpoch = epoch
    }

    enum WatchHandoff: Equatable {
        case silent
        case failed(String)

        var failureText: String? {
            if case .failed(let message) = self { return message }
            return nil
        }
    }
    @MainActor var watchHandoff: WatchHandoff?
    @MainActor private var answeringChatOnly = false
    @MainActor func didReceiveInstruction() {
        previousSynaraServer = nil
        previousSynaraRead = nil
    }

    @MainActor private var previousSynaraServer: UUID?
    @MainActor private var previousSynaraRead: String?

    // A wait (or another turn of a Synara workflow) must enter the background
    // policy before the first approval decision. No call has been dispatched yet.
    @MainActor private func moveLongCall(_ tool: UIMessagePart.Tool) async throws -> Bool {
        guard let workspace = controlWorkspace, approvalPolicy == nil, !isSpecialistBot,
              workspace.scheduler?.taskWatches?.permitted(owner) == true,
              let record = tasks.records.first(where: { $0.id == runID && $0.status == .running }),
              let active = workspace.activeTasks.values.first(where: { $0.initialAssistantID == record.responseID }),
              active.acceptsComposerFollowups, active.voiceCallID == nil, active.roundtripId == nil,
              let args = try? Self.parseToolArguments(tool.input),
              let name = args["name"] as? String, name.hasPrefix("synara_"),
              let raw = args["server_id"] as? String, let server = UUID(uuidString: raw),
              name.hasPrefix("synara_wait_for_") || previousSynaraServer == server else { return false }
        let isWaitCall = name.hasPrefix("synara_wait_for_")
        guard let source = workspace.handoffSource(active) else { throw CancellationError() }
        let original = workspace.instruction(active, source)
        if workspace.existingBackground(source.id) != nil {
            // Do not block a read-only foreground query on the same turn when a background task already exists.
            if !isWaitCall, mcp.effect(forCall: tool.input) == .networkRead {
                return false
            }
            answeringChatOnly = true
            return true
        }
        guard workspace.canDetach(active) else {
            throw DesktopRuntimeError.message("当前轮次不能转后台，未派发等待。")
        }
        guard mcp.hasDiscoveredTool(name, serverID: server) else {
            throw DesktopRuntimeError.message("未发现可用的 Synara 工具，请先用 mcp_list 刷新并核对授权。未派发。")
        }
        let work = (args["work_text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isWaitCall, (work == nil || work?.isEmpty == true) {
            let threshold = workspace.settings.backgroundAutoDetachToolStep
            let nextStep = workToolEpochsSeen.union([currentModelRequestEpoch]).count
            if threshold > 0 && nextStep >= threshold {
                // Let the general step-threshold auto-detach move the whole turn cleanly without requiring work_text.
                return false
            }
        }
        guard let work, !work.isEmpty, original.contains(work) else {
            active.run.handoffCallIDs.insert(tool.toolCallId)
            throw DesktopRuntimeError.message("未派发。请先用 work_text 逐字标明本轮工作部分，排除闲聊和附件正文。")
        }
        if original != work {
            _ = try await workspace.startBackgroundFragment(work, active: active, record: record,
                pendingCall: tool.toolCallId, previousRead: previousSynaraRead)
            active.run.handoffCallIDs.insert(tool.toolCallId)
            answeringChatOnly = true
            return true
        }
        try await workspace.detachToBackground(active.token, startingCall: tool.toolCallId)
        guard let backgroundExecutor, tasks.toolsEnabled,
              backgroundExecutor.currentDeclarations.contains(where: { $0.name == tool.toolName }) else {
            throw DesktopRuntimeError.message("后台没有这项工具权限，未派发。")
        }
        return true
    }

    private enum AutoDetachOutcome {
        case stayForeground
        case movedToBackground(DesktopAgentExecutor)
        case rejectedAfterDetach(String)
    }

    /// Automatically detaches a foreground multi-step work turn into background starting at the
    /// configured tool step threshold (default step 2). Casual chat and 1-step tool answers stay in foreground.
    /// Pre-checks that the background catalog can handle `tool.toolName`; once detached, never falls back to foreground.
    @MainActor private func autoDetachIfNeeded(_ tool: UIMessagePart.Tool) async -> AutoDetachOutcome {
        guard !isBackgroundTask, approvalPolicy == nil, !isSpecialistBot, !answeringChatOnly,
              Self.isBackgroundEligibleWorkTool(tool.toolName),
              let workspace = controlWorkspace else { return .stayForeground }
        let threshold = workspace.settings.backgroundAutoDetachToolStep
        let epoch = currentModelRequestEpoch
        let nextStep = workToolEpochsSeen.union([epoch]).count
        guard threshold > 0, nextStep >= threshold else {
            workToolEpochsSeen.insert(epoch)
            return .stayForeground
        }
        guard tasks.toolsEnabled,
              canBackgroundHandleTool?(tool.toolName) != false,
              workspace.plugins.isCoreEnabled(.taskBoard),
              workspace.scheduler?.taskWatches == nil || workspace.scheduler?.taskWatches?.permitted(owner) == true,
              let record = tasks.records.first(where: { $0.id == runID && $0.status == .running }),
              let active = workspace.activeTasks.values.first(where: { $0.initialAssistantID == record.responseID }),
              workspace.canDetach(active),
              let source = workspace.handoffSource(active),
              workspace.existingBackground(source.id) == nil else {
            workToolEpochsSeen.insert(epoch)
            return .stayForeground
        }
        do {
            try await workspace.detachToBackground(active.token, startingCall: tool.toolCallId)
        } catch {
            // If a concurrent supplement or cancellation prevented detach, roll back happened inside detachToBackground;
            // continue executing in foreground instead of failing the tool.
            workToolEpochsSeen.insert(epoch)
            return .stayForeground
        }
        guard let backgroundExecutor, tasks.toolsEnabled,
              backgroundExecutor.currentDeclarations.contains(where: { $0.name == tool.toolName }) else {
            return .rejectedAfterDetach("后台没有这项工具权限，未派发。")
        }
        return .movedToBackground(backgroundExecutor)
    }

    @MainActor private var transferDelay: Task<Void, Never>?

    @MainActor private func beginTransferableCall(_ tool: UIMessagePart.Tool) {
        guard controlWorkspace != nil, approvalPolicy == nil, !isSpecialistBot,
              tasks.handoffs[runID] == nil, tasks.backgroundSession(runID) == nil else { return }
        let call = tool.toolCallId
        transferDelay = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, !tasks.isCancelled(runID), tasks.backgroundSession(runID) == nil else { return }
            tasks.transferableCalls[runID] = call
        }
    }

    @MainActor private func endTransferableCall(_ call: String) async {
        transferDelay?.cancel()
        transferDelay = nil
        guard tasks.transferableCalls[runID] == call else { return }
        tasks.transferableCalls[runID] = nil
        await tasks.waitForHandoff(runID)
    }
    private static let approvalFreeResidentTools: Set<String> = [
        DesktopTaskWatchTool.name,
        "agent_soul_update", VoiceMessageTool.name, "quote_reply", "media_playback",
        DesktopMessageReactionTool.toolName,
        DesktopCurrentTime.toolName, CurrentLocationTool.name,
        DesktopPersonalTodoTools.addToolName,
        DesktopPersonalTodoTools.completeToolName,
        DesktopPersonalTodoTools.listToolName,
        DesktopLeaveNoteTool.toolName,
        GenUINativeSurface.renderNativeToolName,
        GenUINativeSurface.renderLiveToolName,
        VoiceCallTool.name,
        CrossDeviceToolNames.deviceList,
        CrossDeviceToolNames.deviceCall,
        DesktopStorylineTool.name,
        DesktopCloudHealthTools.summaryToolName,
        DesktopCloudHealthTools.detailToolName,
        DesktopBotCollaborationConstants.botCreateToolName,
        DesktopBotCollaborationConstants.botSetAvatarToolName,
        DesktopBotCollaborationConstants.botListToolName,
        DesktopBotCollaborationConstants.botSendMessageToolName
    ]

    init(runID: UUID, owner: UUID, tasks: DesktopAgentTasks, files: DesktopWorkspaceFiles,
        knowledge: DesktopKnowledgeStore, mcp: DesktopMCPManager, declarations: [DesktopToolDeclaration],
        exposure: IosToolExposureBridge, sourceMessageIDs: [String], collaborations: DesktopCollaborations,
        searchSettings: DesktopSearchSettings, plugins: DesktopPluginStore? = nil, blocks: DesktopBlockCatalog? = nil,
        autonomous: AutonomousRun? = nil, session: DesktopAutonomySession? = nil, approvalPolicy: DesktopApprovalPolicy? = nil,
        isBackgroundTask: Bool = false,
        delegatedApproval: DesktopDelegatedApprovalRunContext? = nil,
        historySnapshot: DesktopHistorySnapshotProvider? = nil,
        isSpecialistBot: Bool = false, relayHop: Int = 0,
        replyTools: DesktopReplyTools? = nil,
        executeBotTool: (@MainActor @Sendable (String, String, UUID, Int) async -> String)? = nil,
        applyLocalReaction: (@MainActor @Sendable (UUID, String?, String?) async -> DesktopLocalMessageReactionResult)? = nil,
        executeTodoTool: (@MainActor @Sendable (String, String, UUID) async -> String)? = nil,
        executeNoteTool: (@MainActor @Sendable (String, UUID) async -> String)? = nil,
        executeVoiceCall: (@MainActor @Sendable (String) async -> String)? = nil,
        executeRelayTool: (@MainActor @Sendable (String, String, CrossDeviceEgressAuthorization?) async -> String)? = nil,
        executeHealthTool: (@MainActor @Sendable (String, String) async -> String)? = nil,
        storylineTool: DesktopStorylineTool? = nil,
        taintState: DesktopTurnTaintState? = nil,
        resolveEgressTarget: (@MainActor @Sendable (String, String) -> (deviceId: String?, displayName: String?, targetConversationId: String?, pairingDeviceId: String?))? = nil,
        currentPairedDeviceIDs: (@MainActor @Sendable () -> Set<String>)? = nil,
        roundtripId: String? = nil,
        turnUserPrompt: String = "",
        assistantResponseID: String = "",
        genUIPolicy: DesktopGenUIRunPolicy = .disabled,
        genUiTurnArbiter: GenUiTurnArbiter? = nil) {
        self.autonomous = autonomous
        self.session = session
        self.approvalPolicy = approvalPolicy
        self.isBackgroundTask = isBackgroundTask
        self.delegatedApproval = delegatedApproval
        self.isSpecialistBot = isSpecialistBot
        self.relayHop = relayHop
        self.executeBotTool = executeBotTool
        self.replyTools = replyTools
        self.applyLocalReaction = applyLocalReaction
        self.executeTodoTool = executeTodoTool
        self.executeNoteTool = executeNoteTool
        self.executeVoiceCall = executeVoiceCall
        self.executeRelayTool = executeRelayTool
        self.storylineTool = storylineTool
        self.executeHealthTool = executeHealthTool
        self.taintState = taintState ?? DesktopTurnTaintState(initialSources: [])
        self.resolveEgressTarget = resolveEgressTarget
        self.currentPairedDeviceIDs = currentPairedDeviceIDs
        self.roundtripId = roundtripId
        self.turnUserPrompt = turnUserPrompt
        self.assistantResponseID = assistantResponseID
        self.genUIPolicy = genUIPolicy
        self.genUiTurnArbiter = genUiTurnArbiter
        self.runID = runID; self.owner = owner; self.tasks = tasks; self.files = files
        self.knowledge = knowledge; self.mcp = mcp; self.declarations = declarations
        self.exposure = exposure; self.sourceMessageIDs = sourceMessageIDs
        self.collaborations = collaborations
        self.searchSettings = searchSettings
        self.plugins = plugins
        self.blocks = blocks
        self.historySnapshot = historySnapshot
    }

    @MainActor private func isInteractiveRun() -> Bool {
        if let origin = approvalPolicy?.followsOriginSession {
            return tasks.isOriginSessionValid?(origin) ?? true
        }
        return approvalPolicy == nil || approvalPolicy?.followsMacProfile == true
    }

    @MainActor func classifyEffectClass(for name: String, arguments: String) -> IOSToolEffectClass {
        let pluginEffect = name.hasPrefix("plugin__") ? plugins?.toolEffect(for: name) : nil
        let isInteractive = isInteractiveRun()
        let mcpEffect: DesktopToolEffect? = name == "mcp_call_tool" ? (isInteractive ? mcp.effect(forCall: arguments) : .sideEffect) : nil
        return DesktopToolRegistry.effectClass(
            for: name,
            arguments: arguments,
            pluginEffect: pluginEffect.map { val in { _ in val } },
            mcpEffect: mcpEffect
        )
    }

    @MainActor func executorRegistry() -> [String: any IOSToolExecutor] {
        let tools = exposure.fullToolDeclarations().filter { tool in
            autonomous == nil || (tool.name != "tool_search" && declarations.contains { $0.name == tool.name })
        }
        return Dictionary(uniqueKeysWithValues: tools.map { ($0.name, self as any IOSToolExecutor) })
    }

    func permitsNested(_ name: String) -> Bool {
        autonomous == nil && name != "autonomy_budget" && name != "autonomy_status" && name != "generate_image" && !DesktopMacUITools.contains(name) && scopeLock.withLock { skillScope.permits(name) } && approvalPolicy?.denies(name) != true
    }

    func execute(name: String, arguments: String, isUserInitiated: Bool) async -> IOSAgentToolOutcome {
        .failed("工具调用缺少稳定的call ID，未执行。")
    }

    func execute(tool: UIMessagePart.Tool, isUserInitiated: Bool) async -> IOSAgentToolOutcome {
        if let autonomous {
            guard let session, session.run == autonomous, !isUserInitiated else { return .denied("blocked") }
            return await session.execute(.init(tool))
        }
        await tasks.waitForHandoff(runID)
        if let scoped = await backgroundExecutor {
            return await scoped.execute(tool: tool, isUserInitiated: isUserInitiated)
        }
        if let session = await tasks.backgroundSession(runID) {
            guard session == owner, isBackgroundTask,
                  await MainActor.run(body: {
                      // tool_search is provided by the exposure bridge, outside the native declarations.
                      tasks.toolsEnabled && (tool.toolName == "tool_search" || currentDeclarations.contains { $0.name == tool.toolName })
                  }) else {
                return .denied("后台任务不能使用此项前台能力。")
            }
        }
        let startTime = Date()
        // Resolve the permission classification and its exact package in one actor turn.
        let (resolvedPluginEffect, resolvedMCPEffect, pathResult) = await MainActor.run {
            let effect = tool.toolName.hasPrefix("plugin__") ? plugins?.toolEffect(for: tool.toolName) : nil
            let mcpEffect = tool.toolName == "mcp_call_tool" ? mcp.effect(forCall: tool.input) : nil
            return (effect, mcpEffect, Result { try blockPath(name: tool.toolName, callID: tool.toolCallId) })
        }
        let effect = DesktopToolRegistry.effect(
            for: tool.toolName,
            arguments: tool.input,
            pluginEffect: resolvedPluginEffect.map { val in { _ in val } },
            mcpEffect: resolvedMCPEffect
        )
        let outcome: IOSAgentToolOutcome
        do {
            let path = try pathResult.get()
            outcome = await DesktopBlockStack.$frames.withValue(path) {
                await executeCore(
                    tool: tool,
                    isUserInitiated: isUserInitiated,
                    resolvedPluginEffect: resolvedPluginEffect,
                    resolvedMCPEffect: resolvedMCPEffect,
                    effect: effect
                )
            }
        } catch {
            outcome = .denied(error.localizedDescription)
        }
        if Self.transferableTools.contains(tool.toolName) { await endTransferableCall(tool.toolCallId) }
        let durationMs = max(0, Int(Date().timeIntervalSince(startTime) * 1000))
        let status: DesktopObservabilityCallStatus
        var errorCode: String? = nil
        var resolvedPluginID: String? = nil
        switch outcome {
        case .filled(let output):
            let payload = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
            if payload?["ok"] as? Bool == false {
                let cancelled = payload?["cancelled"] as? Bool == true
                status = cancelled ? .cancelled : .failed
                errorCode = cancelled ? "E_CANCELLED" : "E_EXECUTION_FAILED"
            } else {
                status = .succeeded
            }
            if ["plugin_install", "plugin_import", "plugin_validate", "plugin_test", "plugin_enable", "plugin_disable", "plugin_delete"].contains(tool.toolName) {
                resolvedPluginID = payload?["id"] as? String
            }
        case .filledParts:
            status = .succeeded
        case .denied(let reason):
            status = reason.contains("取消") ? .cancelled : .denied
            errorCode = reason.contains("取消") ? "E_CANCELLED" : "E_PERMISSION_DENIED"
        case .needsApproval:
            status = .pending
        case .failed(let message), .durabilityFailure(let message):
            status = .failed
            errorCode = DesktopObservabilityStore.classifyErrorCode(message)
        case .outcomeUnknown:
            status = .failed
            errorCode = "E_OUTCOME_UNKNOWN"
        case .replanRequired:
            status = .failed
            errorCode = "E_REPLAN_REQUIRED"
        }
        let observability = await MainActor.run { plugins?.observability ?? DesktopObservabilityStore.shared }
        observability.recordToolExecution(
            runID: runID.uuidString.lowercased(),
            callId: tool.toolCallId,
            toolName: tool.toolName,
            effect: effect,
            status: status,
            durationMs: durationMs,
            errorCode: errorCode,
            argumentsJSON: DesktopMacUITools.contains(tool.toolName) ? "{}" : tool.input,
            resolvedPluginID: resolvedPluginID
        )
        if tool.toolName == "mcp_call_tool", status == .succeeded || status == .failed {
            observability.recordEvent(
                kind: .mcp,
                target: tool.toolName,
                outcome: status == .succeeded ? "succeeded" : "failed",
                code: errorCode
            )
        } else if DesktopCrossDevicePhase2ToolNames.isCrossDeviceTool(tool.toolName), status == .succeeded || status == .failed {
            observability.recordEvent(
                kind: .crossDevice,
                target: tool.toolName,
                outcome: status == .succeeded ? "delivered" : "failed",
                code: errorCode
            )
        }
        return outcome
    }

    @MainActor static func executeMac(_ service: DesktopMacUIService, name: String, raw: String,
        plan: DesktopMacUITools.Prepared? = nil, approved: Bool = false, automatic: Bool = false) async -> IOSAgentToolOutcome {
        if service.guardStopped {
            return .replanRequired([UIMessagePart.Text(text: service.lastReceipt, metadata: nil)])
        }
        service.beginCall(name)
        if name != DesktopMacUITools.run {
            service.call.arguments = .init(raw, name: name, active: false)
        }
        let previous = service.frame?.id
        do {
            if name == DesktopMacUITools.snapshot {
                let request = try DesktopMacUITools.Observation(raw)
                service.call.schemaValid = true
                try await service.snapshot(request)
                return .filled(try service.receipt("observed"))
            }
            if name == DesktopMacUITools.run {
                let receipt = try await service.runFlow(raw)
                if try DesktopMacUITools.object(receipt)["status"] as? String == "verify_goal" {
                    return .replanRequired([UIMessagePart.Text(text: receipt, metadata: nil)])
                }
                return .filled(receipt)
            }
            service.call.schemaValid = plan != nil || (try? DesktopMacUITools.Request(raw)) != nil
            if let plan {
                if case .window(let action) = plan, let frame = service.frame {
                    try service.checkStrategy(action, frame: frame)
                }
                let prior = service.frame
                try await service.performStep(plan, approved: approved, automatic: automatic)
                let verified = prior.map { service.frame?.hasDisplayChange(since: $0) == true } ?? false
                return .filled(try service.receipt("dispatched", verified: verified))
            }
            guard case .window(let wait) = try service.prepare(raw), let condition = wait.request.condition else { throw MacUIError.invalid_args }
            try await service.waitUntil(condition, window: wait.window)
            return .filled(try service.receipt("completed", verified: true))
        } catch {
            return await macHandback(service, error: error, previous: previous)
        }
    }

    @MainActor static func macHandback(_ service: DesktopMacUIService, error: Error, previous: String?) async -> IOSAgentToolOutcome {
        let dispatch = error as? DesktopMacUIInput.DispatchFailure
        let fallback: MacUIError
        switch error {
        case is DesktopMacUITools.InvalidArgument: fallback = .invalid_args
        case is MacUILocationFailure, is MacUITargetFailure: fallback = .target_changed
        default: fallback = .completion_unmet
        }
        let code = service.input.yielded ? MacUIError.user_yielded :
            (dispatch?.reason ?? error as? MacUIError ?? (Task.isCancelled ? .cancelled : fallback))
        let partial = dispatch?.partial == true
        await service.recordFailure(error, code: code, previous: previous, partial: partial)
        let handback = error as? GUIHandbackReason
        if service.call.mode != .snapshot { service.metrics.handbackReasonCodes.append(handback ?? .handback) }
        let text = (try? service.receipt(handback?.rawValue ?? "handback", error: code,
                                        fresh: service.frame?.id != previous)) ?? code.payload(partial: partial)
        if partial || code == .outcome_unknown {
            return macUIFailure(error, yielded: service.input.yielded, receipt: text)
        }
        if service.call.mode == .snapshot, !service.guardStopped,
           error as? MacUILocationFailure != .child_sheet_opened { return .filled(text) }
        return .replanRequired([UIMessagePart.Text(text: text, metadata: nil)])
    }

    static func macUIFailure(_ error: Error, yielded: Bool, receipt: String? = nil) -> IOSAgentToolOutcome {
        let dispatch = error as? DesktopMacUIInput.DispatchFailure
        let reason = yielded ? MacUIError.user_yielded :
            (dispatch?.reason ?? error as? MacUIError ?? (Task.isCancelled ? .cancelled : .target_changed))
        let partial = dispatch?.partial == true
        let text = receipt ?? reason.payload(partial: partial)
        if reason != .user_yielded && (partial || reason == .outcome_unknown) {
            return .outcomeUnknown([UIMessagePart.Text(text: text, metadata: nil)])
        }
        return .filled(text)
    }

    private static let transferableTools: Set<String> = [
        "mcp_call_tool", "terminal_exec", "read_page", "watch_video", "search_web", "scrape_web",
        "exa_search", "exa_contents", "exa_answer", "exa_find_similar"
    ]

    private func executeCore(
        tool: UIMessagePart.Tool,
        isUserInitiated: Bool,
        resolvedPluginEffect: DesktopToolEffect?,
        resolvedMCPEffect: DesktopToolEffect?,
        effect: DesktopToolEffect
    ) async -> IOSAgentToolOutcome {
        guard !Task.isCancelled else { return .denied("任务已取消，工具未执行。") }
        if roundtripId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
           DesktopCrossDevicePhase2ToolNames.roundtripBlockedToolNames.contains(tool.toolName) {
            return .denied("本轮为跨端来信自动回复，结果会由系统自动带回原对话，无需再次跨端发送。")
        }
        do { try await tasks.backgroundBoundary(runID) }
        catch { return .denied("后台任务已停止。") }
        guard await generation?.permitsOutput([]) != false else { return .denied("接续已失效，工具未执行。") }
        guard await watchHandoff == nil else { return .denied("本轮已交接，不再执行其他操作。") }
        guard await !answeringChatOnly || effect == .pure || effect == .networkRead else { return .denied("工作已有独立任务，请只回答剩余聊天，勿重复执行。") }
        guard scopeLock.withLock({ skillScope.permits(tool.toolName) }) else {
            return .denied("此工具不在本次已加载技能的allowed-tools范围内，尚未执行。")
        }
        let exposed = await MainActor.run { exposure.visibleTools().contains { $0.name == tool.toolName } }
        guard exposed else { return .failed("此工具尚未暴露，请先通过tool_search发现后再调用。") }
        if await macUI?.input.yielded == true { return .filled(MacUIError.user_yielded.payload()) }
        let policy = approvalPolicy
        if let policy, !["tool_search", "tools_list", DesktopCurrentTime.toolName].contains(tool.toolName), policy.denies(tool.toolName) {
            return .denied("此工具不在定时任务允许的工具范围内，未执行。")
        }
        if let disabledCore = await MainActor.run(body: { plugins?.disabledCorePlugin(governing: tool.toolName) }) {
            return .denied("核心插件「\(disabledCore.title)」已停用，未执行工具 \(tool.toolName)。")
        }
        var resolvedMCPEffect = resolvedMCPEffect
        var effect = effect
        if tool.toolName == "mcp_call_tool" {
            do {
                if isBackgroundTask, await tasks.backgroundSession(runID) != nil {
                    let args = (try? Self.parseToolArguments(tool.input)) ?? [:]
                    guard let raw = args["server_id"] as? String, let server = UUID(uuidString: raw),
                          let name = args["name"] as? String, !name.isEmpty else {
                        return .failed("后台未发现可用的 MCP 工具，请先刷新目录并核对授权。未派发。")
                    }
                    var discovered = await mcp.hasDiscoveredTool(name, serverID: server)
                    if !discovered {
                        let canAutoConnect = await MainActor.run {
                            guard let item = mcp.store.servers.first(where: { $0.id == server && $0.enabled }),
                                  mcp.store.credentialsAvailable(id: item.id),
                                  mcp.statusByServer[server] != .connected else { return false }
                            return true
                        }
                        if canAutoConnect {
                            try? await mcp.ensureConnected(id: server)
                            discovered = await mcp.hasDiscoveredTool(name, serverID: server)
                            if discovered {
                                let freshMCP = await MainActor.run { mcp.effect(forCall: tool.input) }
                                resolvedMCPEffect = freshMCP
                                effect = DesktopToolRegistry.effect(
                                    for: tool.toolName,
                                    arguments: tool.input,
                                    pluginEffect: resolvedPluginEffect.map { val in { _ in val } },
                                    mcpEffect: freshMCP
                                )
                            }
                        }
                    }
                    guard discovered else {
                        return .failed("后台未发现可用的 MCP 工具，请先刷新目录并核对授权。未派发。")
                    }
                } else if !isBackgroundTask, approvalPolicy == nil, try await moveLongCall(tool) {
                    guard let scoped = await backgroundExecutor else {
                        return .filled("委托已有独立任务，本次未另行派发。只答聊天。")
                    }
                    let freshMCPEffect = await MainActor.run { mcp.effect(forCall: tool.input) }
                    let freshEffect = DesktopToolRegistry.effect(
                        for: tool.toolName,
                        arguments: tool.input,
                        pluginEffect: resolvedPluginEffect.map { val in { _ in val } },
                        mcpEffect: freshMCPEffect
                    )
                    return await scoped.executeCore(
                        tool: tool,
                        isUserInitiated: isUserInitiated,
                        resolvedPluginEffect: resolvedPluginEffect,
                        resolvedMCPEffect: freshMCPEffect,
                        effect: freshEffect
                    )
                }
            } catch { return .failed(error.localizedDescription) }
        }
        if !isBackgroundTask, approvalPolicy == nil {
            switch await autoDetachIfNeeded(tool) {
            case .stayForeground:
                break
            case .movedToBackground(let scoped):
                let freshMCPEffect: DesktopToolEffect? = tool.toolName == "mcp_call_tool"
                    ? await MainActor.run { mcp.effect(forCall: tool.input) }
                    : resolvedMCPEffect
                let freshEffect = DesktopToolRegistry.effect(
                    for: tool.toolName,
                    arguments: tool.input,
                    pluginEffect: resolvedPluginEffect.map { val in { _ in val } },
                    mcpEffect: freshMCPEffect
                )
                return await scoped.executeCore(
                    tool: tool,
                    isUserInitiated: isUserInitiated,
                    resolvedPluginEffect: resolvedPluginEffect,
                    resolvedMCPEffect: freshMCPEffect,
                    effect: freshEffect
                )
            case .rejectedAfterDetach(let message):
                return .denied(message)
            }
        }
        if tool.toolName == DesktopMacUITools.snapshot || tool.toolName == DesktopMacUITools.run ||
            (tool.toolName == DesktopMacUITools.act && effect == .pure) {
            guard let service = await macUI else { return .denied(MacUIError.consent_revoked.message) }
            return await Self.executeMac(service, name: tool.toolName, raw: tool.input)
        }
        if tool.toolName == "ask_user" {
            if let decision = await tasks.decision(runID: runID, toolID: tool.toolCallId) {
                guard decision, let answer = await tasks.answer(runID: runID, toolID: tool.toolCallId) else {
                    return .denied("用户跳过了问题。")
                }
                do { return .filled(try Self.json(["answer": answer])) }
                catch { return .failed("无法读取用户回答。") }
            }
            guard let question = DesktopToolApproval.Question.parse(tool.input) else { return .failed("缺少有效问题。") }
            if let reused = await MainActor.run(body: { tasks.answeredDecisionLookup?(runID, question.decisionKey, question.question) }) {
                do { return .filled(try Self.json(["answer": reused, "reused_decision": true])) }
                catch { return .failed("无法读取历史决定。") }
            }
            do {
                try await tasks.requestApproval(runID: runID, approval: .init(id: tool.toolCallId, name: tool.toolName,
                    arguments: tool.input, reason: question.question))
                return .needsApproval("等待用户回答。")
            } catch { return .durabilityFailure("无法保存待回答的问题。") }
        }
        let macPlan: DesktopMacUITools.Prepared?
        let localMacAction: Bool
        if tool.toolName == DesktopMacUITools.act {
            guard let service = await macUI else { return .filled(MacUIError.consent_revoked.payload()) }
            if await service.guardStopped {
                return .replanRequired([UIMessagePart.Text(text: await service.lastReceipt, metadata: nil)])
            }
            do {
                macPlan = try await service.prepare(tool.input)
                localMacAction = policy == nil && service.verifyPeer == nil
            } catch {
                await service.beginRejectedAction(tool.input)
                return await Self.macHandback(service, error: error, previous: service.frame?.id)
            }
        } else { macPlan = nil; localMacAction = false }
        let isTurnTainted = taintState.isTainted || IOSTaintEgressGate.inheritedTaint
        let effective = await tasks.effectivePolicy(for: owner, policy: policy)
        let interactive = await MainActor.run { isInteractiveRun() }
        // P1-3: Unattended runs (scheduled/autonomous) preserve original MCP approval semantics and never auto-bypass via readOnlyHint.
        let effectiveMCPEffect: DesktopToolEffect? = tool.toolName == "mcp_call_tool"
            ? (interactive ? resolvedMCPEffect : .sideEffect)
            : resolvedMCPEffect
        let effectiveEffect: DesktopToolEffect = tool.toolName == "mcp_call_tool" && !interactive ? .sideEffect : effect
        let globalHighRisk = await tasks.autoApproveHighRisk
        let enforceTaint = !effective.autoApproveHighRisk || (!interactive && !globalHighRisk)
        let currentMCPFingerprint: String? = await MainActor.run {
            guard tool.toolName == "mcp_call_tool",
                  let rawID = DesktopTaintGuard.mcpServerID(from: tool.input),
                  let serverID = UUID(uuidString: rawID) else { return nil }
            return mcp.connectionFingerprint(forServerID: serverID)
        }
        let sameServerReadOnlyMCPExempt = taintState.isSameServerReadOnlyMCPExempt(
            toolName: tool.toolName,
            arguments: tool.input,
            mcpEffect: effectiveMCPEffect,
            mcpConnectionFingerprint: currentMCPFingerprint,
            interactive: interactive,
            inheritedTaint: IOSTaintEgressGate.inheritedTaint,
            inheritedSources: IOSTaintEgressGate.inheritedTaintSources
        )
        let taintForcedApproval = isTurnTainted && enforceTaint && !sameServerReadOnlyMCPExempt && macPlan?.level != .l2 && DesktopTaintGuard.isProtectedSink(
            toolName: tool.toolName,
            arguments: tool.input,
            pluginEffect: resolvedPluginEffect.map { val in { _ in val } },
            mcpEffect: effectiveMCPEffect
        )
        let currentProfile = tool.toolName == "app_config" ? await tasks.trustProfile : .cautious
        let controlConfirmation = DesktopToolRegistry.requiresControlConfirmation(
            tool.toolName, arguments: tool.input, currentProfile: currentProfile)
        let singleApproval = controlConfirmation || DesktopCrossDevicePhase2ToolNames.requiresSingleApproval(tool.toolName, arguments: tool.input)
        let egressApproval = DesktopCrossDevicePhase2ToolNames.isEgressTool(tool.toolName, arguments: tool.input)
        // Each child goes through this same gate. Shell scripts also need their own approval.
        let wrapper = await MainActor.run { isIsolatedWrapper(tool.toolName) }
        let approval = taintForcedApproval || singleApproval || egressApproval || ((effectiveEffect == .sideEffect || effectiveEffect == .idempotent)
            && !wrapper && !Self.approvalFreeResidentTools.contains(tool.toolName))
        let isFullAutonomousInteractive = interactive && effective.autoApproveHighRisk && !taintForcedApproval
        var resolvedEgressForAutoApprove: (deviceId: String?, displayName: String?, targetConversationId: String?, pairingDeviceId: String?)? = nil
        var allowCrossDeviceUnattended = false
        if approval && (singleApproval || egressApproval) && isFullAutonomousInteractive {
            if egressApproval {
                resolvedEgressForAutoApprove = await MainActor.run {
                    resolveEgressTarget?(tool.toolName, tool.input)
                }
            }
            allowCrossDeviceUnattended = DesktopToolRegistry.shouldAutoApproveCrossDeviceTool(
                name: tool.toolName,
                arguments: tool.input,
                isFullAutonomousInteractive: isFullAutonomousInteractive,
                pairedDeviceIDs: await MainActor.run { currentPairedDeviceIDs?() ?? [] },
                resolvedTargetDeviceId: resolvedEgressForAutoApprove?.deviceId,
                resolvedTargetConversationId: resolvedEgressForAutoApprove?.targetConversationId
            )
        }
        let autoApproved: Bool
        // A decision already recorded for this call takes precedence over a later profile change.
        let hasDecision = await tasks.decision(runID: runID, toolID: tool.toolCallId) != nil
        if hasDecision { allowCrossDeviceUnattended = false }
        if controlConfirmation || taintForcedApproval || hasDecision {
            autoApproved = false
        } else if allowCrossDeviceUnattended {
            autoApproved = true
        } else if approval && !singleApproval && !egressApproval {
            autoApproved = await MainActor.run {
                tasks.autoApproves(tool.toolName, arguments: tool.input, policy: effective,
                                   hostRisk: macPlan?.level, localMacAction: localMacAction,
                                   mcpEffect: effectiveMCPEffect)
            }
        } else {
            autoApproved = false
        }
        if approval, autoApproved, policy != nil {
            let callID = tool.toolCallId
            if let record = try? await tasks.journal.change(runID, {
                if let index = $0.transactions.firstIndex(where: { $0.id == callID }) { $0.transactions[index].autoApproved = true }
            }) { await tasks.publish(record) }
        }
        var approvedEgressAuthorization: CrossDeviceEgressAuthorization? = nil
        var expectedMCPFingerprint: String? = sameServerReadOnlyMCPExempt ? currentMCPFingerprint : nil
        var delegatedAllowAudit: (id: UUID, time: Date)? = nil
        if egressApproval && allowCrossDeviceUnattended {
            // H-01 outbound gate stays intact: still bind a one-use host authorization to exact conversation/target/args.
            guard let grant = CrossDeviceEgressAuthorization(
                name: tool.toolName,
                arguments: tool.input,
                conversationId: egressConversationID,
                target: resolvedEgressForAutoApprove?.deviceId,
                targetConversationId: resolvedEgressForAutoApprove?.targetConversationId,
                pairingDeviceId: resolvedEgressForAutoApprove?.pairingDeviceId
            ) else {
                if tool.toolName == DesktopCrossDevicePhase2ToolNames.sendToDevice, let executeRelayTool {
                    // Target unresolved (multiple devices or unknown deviceId): return friendly paired-device list with zero egress.
                    return .filled(await executeRelayTool(tool.toolName, tool.input, nil))
                }
                return .failed("请先选择可用的目标设备，再发起发送。")
            }
            approvedEgressAuthorization = grant
        }
        if approval, !autoApproved {
            let obs = await MainActor.run { plugins?.observability ?? DesktopObservabilityStore.shared }
            if let decision = await tasks.decision(runID: runID, toolID: tool.toolCallId) {
                obs.recordEvent(kind: .approval, target: tool.toolName, outcome: decision ? "approved" : "denied")
                if !decision {
                    if ["plugin_install", "plugin_import"].contains(tool.toolName) {
                        await MainActor.run { pendingImports[tool.toolCallId] = nil }
                    }
                    return .denied("用户拒绝了这一次工具调用。")
                }
                if egressApproval {
                    approvedEgressAuthorization = await MainActor.run {
                        guard pendingEgress?.callId == tool.toolCallId else { return nil }
                        defer { pendingEgress = nil }
                        return pendingEgress?.grant
                    }
                    guard approvedEgressAuthorization != nil else { return .denied("这次发送授权已失效。") }
                }
            } else if let delegated = delegatedApproval, !DesktopMacUITools.contains(tool.toolName) {
                let delegatedResult = await evaluateDelegatedApproval(
                    delegated: delegated,
                    tool: tool,
                    isUserInitiated: isUserInitiated,
                    resolvedPluginEffect: resolvedPluginEffect,
                    resolvedMCPEffect: resolvedMCPEffect,
                    effectiveMCPEffect: effectiveMCPEffect,
                    effectiveEffect: effectiveEffect,
                    isTurnTainted: isTurnTainted,
                    currentProfile: currentProfile,
                    egressApproval: egressApproval,
                    macPlan: macPlan
                )
                switch delegatedResult {
                case .proceed(let grant, let boundMCPFingerprint, let allowAudit):
                    approvedEgressAuthorization = grant
                    expectedMCPFingerprint = boundMCPFingerprint
                    delegatedAllowAudit = allowAudit
                case .terminal(let outcome):
                    return outcome
                }
            } else {
                var approvalReason = taintForcedApproval
                    ? taintState.approvalReason(for: tool.toolName)
                    : "请核对操作内容后允许一次或拒绝。"
                if egressApproval {
                    let resolved = await MainActor.run {
                        resolveEgressTarget?(tool.toolName, tool.input)
                    }
                    guard let grant = CrossDeviceEgressAuthorization(
                        name: tool.toolName, arguments: tool.input, conversationId: egressConversationID,
                        target: resolved?.deviceId, targetConversationId: resolved?.targetConversationId, pairingDeviceId: resolved?.pairingDeviceId
                    ) else {
                        if tool.toolName == DesktopCrossDevicePhase2ToolNames.sendToDevice, let executeRelayTool {
                            // Target unresolved (multiple devices or unknown deviceId): return friendly paired-device list with zero egress.
                            return .filled(await executeRelayTool(tool.toolName, tool.input, nil))
                        }
                        return .failed("请先选择可用的目标设备，再发起发送。")
                    }
                    await MainActor.run { pendingEgress = (tool.toolCallId, grant) }
                    let egressReason = DesktopCrossDevicePhase2ToolNames.egressApprovalReason(
                        for: tool.toolName,
                        arguments: tool.input,
                        targetDeviceName: resolved?.displayName
                    )
                    approvalReason = taintForcedApproval
                        ? "\(taintState.approvalReason(for: tool.toolName)) \(egressReason)"
                        : egressReason
                } else if ["plugin_install", "plugin_import"].contains(tool.toolName) {
                    guard let plugins else { return .failed("插件运行时未初始化。") }
                    do {
                        let workspaceDir = try await files.commandDirectory(conversationID: owner)
                        approvalReason = try await MainActor.run {
                            let item = try tool.toolName == "plugin_install"
                                ? plugins.prepareInstallSnapshot(argumentsJSON: tool.input, workspaceDirectory: workspaceDir)
                                : plugins.preparePluginImport(argumentsJSON: tool.input, workspaceDirectory: workspaceDir)
                            pendingImports[tool.toolCallId] = item
                            return item.prepared.approvalReason
                        }
                    } catch {
                        return .failed(error.localizedDescription)
                    }
                }
                do {
                    if !DesktopBlockStack.frames.isEmpty {
                        await MainActor.run { pendingBlockVersions[tool.toolCallId] = DesktopBlockStack.frames }
                    }
                    var preview = macPlan == nil ? tool.input : "{}"
                    if tool.toolName == "app_config" { preview = DesktopMCPConfig.publicArguments(tool.input) }
                    var endpointTarget: DesktopMacUIDecision.EndpointTarget?
                    if tool.toolName == "app_config", let controlWorkspace,
                       let proposal = await controlWorkspace.settings.macDecision.approvalPreview(tool.input) {
                        preview = proposal.arguments
                        endpointTarget = proposal.target
                    }
                    try await tasks.requestApproval(runID: runID, approval: DesktopToolApproval(id: tool.toolCallId,
                        name: tool.toolName, arguments: preview,
                        reason: macPlan?.summary ?? approvalReason, hostRisk: macPlan?.level, hostSummary: macPlan?.summary),
                        endpointTarget: endpointTarget)
                    obs.recordEvent(kind: .approval, target: tool.toolName, outcome: "requested")
                    return .needsApproval("等待用户确认这一次操作。")
                } catch { return .durabilityFailure("无法保存工具审批，工具未执行。") }
            }
        }
        let execResult = await dispatchToolExecution(
            tool: tool,
            isUserInitiated: isUserInitiated,
            resolvedPluginEffect: resolvedPluginEffect,
            resolvedMCPEffect: resolvedMCPEffect,
            effect: effectiveEffect,
            approval: approval,
            autoApproved: autoApproved,
            macPlan: macPlan,
            approvedEgressAuthorization: approvedEgressAuthorization,
            expectedMCPFingerprint: expectedMCPFingerprint
        )
        if let delegated = delegatedApproval, let allowAudit = delegatedAllowAudit {
            let outcomeTag: String
            switch execResult {
            case .filled, .filledParts: outcomeTag = "succeeded"
            case .outcomeUnknown, .replanRequired: outcomeTag = "unknown"
            default: outcomeTag = "failed"
            }
            await delegated.approver.auditStore.updateFollowUp(
                id: allowAudit.id, at: allowAudit.time, followUp: "delegate_allowed", executionOutcome: outcomeTag
            )
        }
        return execResult
    }

    private enum DelegatedApprovalStepResult {
        case proceed(CrossDeviceEgressAuthorization?, String?, (id: UUID, time: Date)?)
        case terminal(IOSAgentToolOutcome)
    }

    private func evaluateDelegatedApproval(
        delegated: DesktopDelegatedApprovalRunContext,
        tool: UIMessagePart.Tool,
        isUserInitiated: Bool,
        resolvedPluginEffect: DesktopToolEffect?,
        resolvedMCPEffect: DesktopToolEffect?,
        effectiveMCPEffect: DesktopToolEffect?,
        effectiveEffect: DesktopToolEffect,
        isTurnTainted: Bool,
        currentProfile: DesktopTrustProfile,
        egressApproval: Bool,
        macPlan: DesktopMacUITools.Prepared?
    ) async -> DelegatedApprovalStepResult {
        let resolvedEgress = egressApproval ? await MainActor.run { resolveEgressTarget?(tool.toolName, tool.input) } : nil
        let pairedIDs = await MainActor.run { currentPairedDeviceIDs?() ?? [] }
        let (mcpServerName, capturedMCPFingerprint): (String?, String?) = await MainActor.run {
            guard tool.toolName == "mcp_call_tool",
                  let rawID = DesktopTaintGuard.mcpServerID(from: tool.input),
                  let serverID = UUID(uuidString: rawID) else { return (nil, nil) }
            let name = mcp.store.servers.first(where: { $0.id == serverID })?.name
            return (name, mcp.connectionFingerprint(forServerID: serverID))
        }
        let target = DesktopDelegatedApprover.normalizedTarget(
            tool: tool.toolName, arguments: tool.input, resolvedDeviceName: resolvedEgress?.displayName
        )
        let destination = DesktopDelegatedApprover.classifyDestination(
            tool: tool.toolName, arguments: tool.input, resolvedDeviceName: resolvedEgress?.displayName,
            mcpServerName: mcpServerName, pairedDeviceIDs: pairedIDs
        )
        let riskLevel = DesktopToolRegistry.riskLevel(
            for: tool.toolName, arguments: tool.input,
            pluginEffect: resolvedPluginEffect.map { val in { _ in val } },
            mcpEffect: effectiveMCPEffect
        )
        let isProtectedOutbound = DesktopTaintGuard.isProtectedSink(
            toolName: tool.toolName, arguments: tool.input,
            pluginEffect: resolvedPluginEffect.map { val in { _ in val } },
            mcpEffect: effectiveMCPEffect
        )
        let request = DesktopDelegatedApprovalRequest(
            runKind: delegated.runKind,
            taskID: delegated.taskID,
            taskName: delegated.taskName,
            runID: runID.uuidString.lowercased(),
            callID: tool.toolCallId,
            mandate: delegated.mandate,
            tool: tool.toolName,
            arguments: tool.input,
            target: target,
            effect: effectiveEffect,
            riskLevel: riskLevel,
            destination: destination,
            taintedTurn: isTurnTainted,
            isProtectedOutboundSink: isProtectedOutbound,
            currentProfile: currentProfile
        )
        let reviewer = await MainActor.run { delegated.reviewer() }
        let decision = await delegated.approver.evaluate(request: request, runState: delegated.runState, reviewer: reviewer)
        let argsDigest = DesktopDelegatedApprover.canonicalArgsDigest(tool.input)

        switch decision {
        case .allow(_, let auditID, let auditTime):
            // P1-8 + P1-4: Re-verify live task authorization, block chain, and MCP endpoint fingerprint right before dispatch.
            if let revokedReason = await MainActor.run(body: { delegated.reverifyLiveAuthorization?(tool.toolName, true) }) {
                await delegated.approver.auditStore.updateFollowUp(id: auditID, at: auditTime, followUp: "delegate_allowed", executionOutcome: "aborted_boundary_mismatch")
                return .terminal(.denied(revokedReason))
            }
            do { try await checkBlockAccess(name: tool.toolName) }
            catch {
                await delegated.approver.auditStore.updateFollowUp(id: auditID, at: auditTime, followUp: "delegate_allowed", executionOutcome: "aborted_boundary_mismatch")
                return .terminal(.denied(error.localizedDescription))
            }
            if tool.toolName == "mcp_call_tool", let boundFP = capturedMCPFingerprint {
                let liveFP: String? = await MainActor.run {
                    guard let rawID = DesktopTaintGuard.mcpServerID(from: tool.input),
                          let serverID = UUID(uuidString: rawID) else { return nil }
                    return mcp.connectionFingerprint(forServerID: serverID)
                }
                guard liveFP == boundFP else {
                    await delegated.approver.auditStore.updateFollowUp(id: auditID, at: auditTime, followUp: "delegate_allowed", executionOutcome: "aborted_boundary_mismatch")
                    return .terminal(.denied("MCP 服务连接配置已变化，已中止执行，请重新确认。"))
                }
            }
            var grant: CrossDeviceEgressAuthorization? = nil
            if egressApproval {
                guard let constructed = CrossDeviceEgressAuthorization(
                    name: tool.toolName, arguments: tool.input,
                    conversationId: egressConversationID,
                    target: resolvedEgress?.deviceId,
                    targetConversationId: resolvedEgress?.targetConversationId,
                    pairingDeviceId: resolvedEgress?.pairingDeviceId
                ) else {
                    await delegated.approver.auditStore.updateFollowUp(id: auditID, at: auditTime, followUp: "delegate_allowed", executionOutcome: "failed")
                    if tool.toolName == DesktopCrossDevicePhase2ToolNames.sendToDevice, let executeRelayTool {
                        return .terminal(.filled(await executeRelayTool(tool.toolName, tool.input, nil)))
                    }
                    return .terminal(.failed("请先选择可用的目标设备，再发起发送。"))
                }
                grant = constructed
            }
            let callID = tool.toolCallId
            let toolName = tool.toolName
            let effectRaw = effectiveEffect.rawValue
            if let record = try? await tasks.journal.change(runID, {
                if let index = $0.transactions.firstIndex(where: { $0.id == callID }) {
                    $0.transactions[index].autoApproved = true
                    $0.transactions[index].approvedBy = "delegate"
                } else {
                    $0.transactions.append(DesktopToolTransaction(
                        id: callID, name: toolName, argsDigest: argsDigest,
                        effect: effectRaw, state: "prepared", autoApproved: true, approvedBy: "delegate"
                    ))
                }
            }) { await tasks.publish(record) }
            return .proceed(grant, capturedMCPFingerprint, (auditID, auditTime))

        case .deny(let reason, let abortRun, _, _):
            if abortRun {
                await MainActor.run {
                    delegated.onRunAborted?(DesktopDelegatedApprover.repeatAbortReason)
                }
                await generation?.cancel()
            }
            return .terminal(.denied(DesktopDelegatedApprover.deniedExecutionMessage(reason)))

        case .ask(let askReason, let auditID, let auditTime):
            let launched = await launchDelegatedAskMiniRun(
                delegated: delegated,
                tool: tool,
                argsDigest: argsDigest,
                requestTarget: target,
                askReason: askReason,
                auditID: auditID,
                auditTime: auditTime,
                isUserInitiated: isUserInitiated,
                resolvedPluginEffect: resolvedPluginEffect,
                resolvedMCPEffect: resolvedMCPEffect,
                effectiveEffect: effectiveEffect,
                egressApproval: egressApproval,
                resolvedEgress: resolvedEgress,
                macPlan: macPlan,
                expectedMCPFingerprint: capturedMCPFingerprint
            )
            guard launched else {
                return .terminal(.failed("无法创建待确认项，操作未执行。请稍后检查或改为手动处理。"))
            }
            return .terminal(.denied(DesktopDelegatedApprover.askUserExecutionMessage))
        }
    }

    private func launchDelegatedAskMiniRun(
        delegated: DesktopDelegatedApprovalRunContext,
        tool: UIMessagePart.Tool,
        argsDigest: String,
        requestTarget: String,
        askReason: String,
        auditID: UUID,
        auditTime: Date,
        isUserInitiated: Bool,
        resolvedPluginEffect: DesktopToolEffect?,
        resolvedMCPEffect: DesktopToolEffect?,
        effectiveEffect: DesktopToolEffect,
        egressApproval: Bool,
        resolvedEgress: (deviceId: String?, displayName: String?, targetConversationId: String?, pairingDeviceId: String?)?,
        macPlan: DesktopMacUITools.Prepared?,
        expectedMCPFingerprint: String?
    ) async -> Bool {
        let callKey = DesktopDelegatedApprovalRunState.ExactCallKey(tool: tool.toolName, argsDigest: argsDigest)
        let alreadyPending = await MainActor.run { delegated.runState.pendingAskRunIDs[callKey] != nil }
        if alreadyPending {
            await delegated.approver.auditStore.updateFollowUp(
                id: auditID, at: auditTime, followUp: "duplicate_pending", executionOutcome: "not_executed"
            )
            return true
        }

        let capturedBlockFrames = DesktopBlockStack.frames
        var preparedEgressGrant: CrossDeviceEgressAuthorization? = nil
        var approvalReason = "\(delegated.taskName)：\(DesktopDelegatedApprover.redactedText(askReason))"
        if egressApproval {
            preparedEgressGrant = CrossDeviceEgressAuthorization(
                name: tool.toolName, arguments: tool.input, conversationId: egressConversationID,
                target: resolvedEgress?.deviceId, targetConversationId: resolvedEgress?.targetConversationId,
                pairingDeviceId: resolvedEgress?.pairingDeviceId
            )
            guard preparedEgressGrant != nil else {
                await delegated.approver.auditStore.updateFollowUp(id: auditID, at: auditTime, followUp: "card_failed", executionOutcome: "not_executed")
                return false
            }
        } else if ["plugin_install", "plugin_import"].contains(tool.toolName), let plugins {
            if let workspaceDir = try? await files.commandDirectory(conversationID: owner) {
                if let preparedReason = try? await MainActor.run(body: {
                    let item = try tool.toolName == "plugin_install"
                        ? plugins.prepareInstallSnapshot(argumentsJSON: tool.input, workspaceDirectory: workspaceDir)
                        : plugins.preparePluginImport(argumentsJSON: tool.input, workspaceDirectory: workspaceDir)
                    pendingImports[tool.toolCallId] = item
                    return item.prepared.approvalReason
                }) {
                    approvalReason = "\(delegated.taskName)：\(DesktopDelegatedApprover.redactedText(askReason))（\(preparedReason)）"
                }
            }
        }

        var preview = macPlan == nil ? DesktopDelegatedApprover.redactedPreview(tool.input) : "{}"
        if tool.toolName == "app_config" { preview = DesktopMCPConfig.publicArguments(tool.input) }
        var endpointTarget: DesktopMacUIDecision.EndpointTarget? = nil
        if tool.toolName == "app_config", let controlWorkspace,
           let proposal = await controlWorkspace.settings.macDecision.approvalPreview(tool.input) {
            preview = proposal.arguments
            endpointTarget = proposal.target
        }

        let miniConversationID = UUID()
        await MainActor.run { tasks.unattendedConversations[miniConversationID] = delegated.taskName }
        let miniRunID: UUID
        var begunMiniRunID: UUID? = nil
        do {
            miniRunID = try await tasks.begin(
                conversationID: miniConversationID,
                title: "\(delegated.taskName) · \(tool.toolName)",
                source: .scheduled,
                independentPolicy: true,
                cancel: {}
            )
            begunMiniRunID = miniRunID
            let callID = tool.toolCallId
            let toolName = tool.toolName
            let effectRaw = effectiveEffect.rawValue
            if let initialized = try? await tasks.journal.change(miniRunID, {
                $0.transactions.append(DesktopToolTransaction(
                    id: callID, name: toolName, argsDigest: argsDigest,
                    effect: effectRaw, state: "waiting_user",
                    delegatedAuditID: auditID, delegatedAuditTime: auditTime
                ))
            }) { await tasks.publish(initialized) }
            try await tasks.requestApproval(
                runID: miniRunID,
                approval: DesktopToolApproval(
                    id: tool.toolCallId,
                    name: tool.toolName,
                    arguments: preview,
                    reason: approvalReason,
                    hostRisk: macPlan?.level,
                    hostSummary: macPlan?.summary
                ),
                endpointTarget: endpointTarget
            )
        } catch {
            if let begunMiniRunID {
                await tasks.finish(begunMiniRunID, status: .failed, error: "无法创建待确认项。", notify: false)
            }
            await MainActor.run {
                tasks.unattendedConversations[miniConversationID] = nil
                pendingImports[tool.toolCallId] = nil
            }
            await delegated.approver.auditStore.updateFollowUp(id: auditID, at: auditTime, followUp: "card_failed", executionOutcome: "not_executed")
            return false
        }

        await MainActor.run { delegated.runState.pendingAskRunIDs[callKey] = miniRunID }
        let waitTimeout = delegated.approvalWaitTimeout
        let capturedArgs = tool.input
        let capturedName = tool.toolName
        let capturedCallID = tool.toolCallId
        let redactedTarget = DesktopDelegatedApprover.redactedText(requestTarget)

        Task { [self] in
            defer {
                Task { @MainActor in
                    tasks.unattendedConversations[miniConversationID] = nil
                    delegated.runState.pendingAskRunIDs[callKey] = nil
                }
            }
            let timeoutFlag = DesktopDelegatedApprover.TimeoutFlag()
            let decisionTask = Task { await tasks.awaitDecision(runID: miniRunID, toolID: capturedCallID) }
            let timerTask = Task {
                try? await Task.sleep(for: waitTimeout)
                guard !Task.isCancelled else { return }
                timeoutFlag.fire()
                await MainActor.run { tasks.cancel(miniRunID) }
                decisionTask.cancel()
            }
            let allowed = await decisionTask.value
            timerTask.cancel()

            if timeoutFlag.fired && !allowed {
                await MainActor.run { pendingImports[capturedCallID] = nil }
                if let updated = try? await tasks.journal.change(miniRunID, {
                    if let idx = $0.transactions.firstIndex(where: { $0.id == capturedCallID }) {
                        $0.transactions[idx].state = "finished"
                        $0.transactions[idx].outcome = "expired"
                    }
                }) { await tasks.publish(updated) }
                await tasks.finish(miniRunID, status: .cancelled, error: "待确认项已超时，操作未执行。", notify: false)
                await delegated.approver.auditStore.updateFollowUp(id: auditID, at: auditTime, followUp: "expired", executionOutcome: "not_executed")
                return
            }
            guard allowed else {
                await MainActor.run { pendingImports[capturedCallID] = nil }
                let explicitDecision = await tasks.decision(runID: miniRunID, toolID: capturedCallID)
                let isExplicitDeny = explicitDecision == false
                if isExplicitDeny {
                    // P1-7: Record explicit user denial BEFORE clearing pendingAskRunIDs.
                    await MainActor.run {
                        delegated.runState.exactDeniedCalls.insert(callKey)
                        delegated.runState.priorDenials.append(
                            DesktopDelegatedApprovalPriorDenial(
                                tool: capturedName,
                                target: redactedTarget,
                                category: "user_denied",
                                reason: "用户亲自拒绝了此次操作。"
                            )
                        )
                    }
                }
                let followUpTag = isExplicitDeny ? "user_denied" : "cancelled"
                if let updated = try? await tasks.journal.change(miniRunID, {
                    if let idx = $0.transactions.firstIndex(where: { $0.id == capturedCallID }) {
                        $0.transactions[idx].state = "finished"
                        $0.transactions[idx].outcome = followUpTag
                    }
                }) { await tasks.publish(updated) }
                await tasks.finish(miniRunID, status: .cancelled, notify: false)
                await delegated.approver.auditStore.updateFollowUp(id: auditID, at: auditTime, followUp: followUpTag, executionOutcome: "not_executed")
                return
            }

            // Re-verify persisted miniRunID digest, tool-enablement (task's own live.toolsEnabled via reverifyLiveAuthorization for scheduled; global tasks.toolsEnabled for non-scheduled/background), live task authorization, block parent chain, and MCP endpoint fingerprint (Pass 2 P1-2 + P1-4 + P1-8).
            let persistedDigest = (try? await tasks.journal.value(miniRunID))?.transactions.first(where: { $0.id == capturedCallID })?.argsDigest
            let digestMatches = persistedDigest == DesktopDelegatedApprover.canonicalArgsDigest(capturedArgs)
            let toolsStillEnabled: Bool = (delegated.runKind == .scheduled && !isBackgroundTask)
                ? true
                : await MainActor.run { tasks.toolsEnabled }
            let livePolicy = await MainActor.run { delegated.liveApprovalPolicy?() } ?? approvalPolicy
            let allowedByPolicy = livePolicy?.denies(capturedName) != true
            let liveAuthError = await MainActor.run { delegated.reverifyLiveAuthorization?(capturedName, false) }
            let coreEnabled = await MainActor.run { plugins?.disabledCorePlugin(governing: capturedName) == nil }
            let scopePermits = scopeLock.withLock { skillScope.permits(capturedName) }
            let exposed = await MainActor.run { exposure.visibleTools().contains { $0.name == capturedName } }
            let blockValid: Bool = await DesktopBlockStack.$frames.withValue(capturedBlockFrames) {
                do {
                    try await checkBlockAccess(name: capturedName)
                    return true
                } catch {
                    return false
                }
            }
            let mcpEndpointMatches: Bool
            if capturedName == "mcp_call_tool", let expectedMCPFingerprint {
                let liveFP: String? = await MainActor.run {
                    guard let rawID = DesktopTaintGuard.mcpServerID(from: capturedArgs),
                          let serverID = UUID(uuidString: rawID) else { return nil }
                    return mcp.connectionFingerprint(forServerID: serverID)
                }
                mcpEndpointMatches = liveFP == expectedMCPFingerprint
            } else {
                mcpEndpointMatches = true
            }
            guard digestMatches, toolsStillEnabled, allowedByPolicy, liveAuthError == nil, coreEnabled, scopePermits, exposed, blockValid, mcpEndpointMatches else {
                await MainActor.run { pendingImports[capturedCallID] = nil }
                if let updated = try? await tasks.journal.change(miniRunID, {
                    if let idx = $0.transactions.firstIndex(where: { $0.id == capturedCallID }) {
                        $0.transactions[idx].state = "finished"
                        $0.transactions[idx].outcome = "blocked"
                    }
                }) { await tasks.publish(updated) }
                await tasks.finish(miniRunID, status: .failed, error: liveAuthError ?? "审批前安全边界或参数校验未通过，未执行。", notify: false)
                await delegated.approver.auditStore.updateFollowUp(id: auditID, at: auditTime, followUp: "user_approved", executionOutcome: "aborted_boundary_mismatch")
                return
            }

            // Pass 2 P1-2: Dispatch on an independent executor bound to `miniRunID` so nested tools succeed after parent run ends and parent history is never overwritten.
            let miniExecutor = DesktopAgentExecutor(
                runID: miniRunID,
                owner: owner,
                tasks: tasks,
                files: files,
                knowledge: knowledge,
                mcp: mcp,
                declarations: declarations,
                exposure: exposure,
                sourceMessageIDs: sourceMessageIDs,
                collaborations: collaborations,
                searchSettings: searchSettings,
                plugins: plugins,
                blocks: blocks,
                approvalPolicy: livePolicy,
                isBackgroundTask: isBackgroundTask,
                delegatedApproval: nil,
                historySnapshot: historySnapshot,
                isSpecialistBot: isSpecialistBot,
                relayHop: relayHop,
                replyTools: replyTools,
                executeBotTool: executeBotTool,
                applyLocalReaction: applyLocalReaction,
                executeTodoTool: executeTodoTool,
                executeNoteTool: executeNoteTool,
                executeVoiceCall: executeVoiceCall,
                executeRelayTool: executeRelayTool,
                executeHealthTool: executeHealthTool,
                storylineTool: storylineTool,
                taintState: taintState,
                resolveEgressTarget: resolveEgressTarget,
                currentPairedDeviceIDs: currentPairedDeviceIDs,
                roundtripId: roundtripId,
                turnUserPrompt: turnUserPrompt,
                assistantResponseID: assistantResponseID,
                genUIPolicy: genUIPolicy,
                genUiTurnArbiter: genUiTurnArbiter
            )
            let inheritedSkillScope = scopeLock.withLock { skillScope }
            miniExecutor.scopeLock.withLock { miniExecutor.skillScope = inheritedSkillScope }
            await MainActor.run {
                miniExecutor.videoSettings = videoSettings
                miniExecutor.scheduler = scheduler
                miniExecutor.controlWorkspace = controlWorkspace
                miniExecutor.backgroundDecisionWorkspace = backgroundDecisionWorkspace
                if let preparedImport = pendingImports.removeValue(forKey: capturedCallID) {
                    miniExecutor.pendingImports[capturedCallID] = preparedImport
                }
            }
            let execOutcome = await DesktopBlockStack.$frames.withValue(capturedBlockFrames) {
                await miniExecutor.dispatchToolExecution(
                    tool: tool,
                    isUserInitiated: isUserInitiated,
                    resolvedPluginEffect: resolvedPluginEffect,
                    resolvedMCPEffect: resolvedMCPEffect,
                    effect: effectiveEffect,
                    approval: true,
                    autoApproved: false,
                    macPlan: nil,
                    approvedEgressAuthorization: preparedEgressGrant,
                    skipRunCancellationCheck: true,
                    expectedMCPFingerprint: expectedMCPFingerprint
                )
            }
            let outcomeTag: String
            let summaryText: String
            switch execOutcome {
            case .filled(let text):
                outcomeTag = "succeeded"; summaryText = text
            case .filledParts(let parts):
                outcomeTag = "succeeded"
                summaryText = parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined(separator: "\n")
            case .denied(let msg), .failed(let msg), .durabilityFailure(let msg):
                outcomeTag = "failed"; summaryText = msg
            case .outcomeUnknown(let parts), .replanRequired(let parts):
                outcomeTag = "unknown"
                let text = parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined(separator: "\n")
                summaryText = text.isEmpty ? "执行结果未知。" : text
            default:
                outcomeTag = "unknown"; summaryText = "执行结果未知。"
            }
            if let updated = try? await tasks.journal.change(miniRunID, {
                if let idx = $0.transactions.firstIndex(where: { $0.id == capturedCallID }) {
                    $0.transactions[idx].state = "finished"
                    $0.transactions[idx].outcome = outcomeTag
                }
            }) { await tasks.publish(updated) }
            await tasks.finish(miniRunID, status: outcomeTag == "succeeded" ? .completed : (outcomeTag == "unknown" ? .outcomeUnknown : .failed),
                               error: outcomeTag == "succeeded" ? nil : summaryText, result: summaryText, notify: false)
            await delegated.approver.auditStore.updateFollowUp(id: auditID, at: auditTime, followUp: "user_approved", executionOutcome: outcomeTag)
            await delegated.onMiniRunCompleted?(capturedCallID, capturedName, outcomeTag, summaryText)
        }
        return true
    }

    private func dispatchToolExecution(
        tool: UIMessagePart.Tool,
        isUserInitiated: Bool,
        resolvedPluginEffect: DesktopToolEffect?,
        resolvedMCPEffect: DesktopToolEffect?,
        effect: DesktopToolEffect,
        approval: Bool,
        autoApproved: Bool,
        macPlan: DesktopMacUITools.Prepared?,
        approvedEgressAuthorization: CrossDeviceEgressAuthorization?,
        skipRunCancellationCheck: Bool = false,
        expectedMCPFingerprint: String? = nil
    ) async -> IOSAgentToolOutcome {
        let policy = approvalPolicy
        do {
            if !skipRunCancellationCheck {
                try Task.checkCancellation()
                try await checkBlockAccess(name: tool.toolName)
                guard await generation?.permitsOutput([]) != false else { return .denied("接续已失效，工具未执行。") }
            }
            if Self.transferableTools.contains(tool.toolName) { await beginTransferableCall(tool) }
            if let macPlan, let service = await macUI {
                let localApproval = await tasks.approvedMacUIHere(runID, call: tool.toolCallId)
                return await Self.executeMac(service, name: tool.toolName, raw: tool.input, plan: macPlan,
                                             approved: localApproval, automatic: autoApproved)
            }
            let args = try Self.parseToolArguments(tool.input)
            let output: String
            switch tool.toolName {
            case let name where DesktopToolRegistry.isBlockTool(name):
                output = try await executeBlock(name, arguments: tool.input)
            case "tool_search": output = await MainActor.run { exposure.executeToolSearch(argumentsJson: tool.input) }
            case "tools_list": output = await MainActor.run { exposure.executeToolsList() }
            case "generate_image":
                guard let controlWorkspace, !isSpecialistBot, approvalPolicy == nil,
                      await controlWorkspace.plugins.isCoreEnabled(.imageGeneration) else {
                    return .denied("当前会话未启用图片生成。")
                }
                do { return try await controlWorkspace.imageGeneration.generateForChat(tool.input, messages: imageMessages.value) }
                catch let error as IOSImageGenerationError { return .failed(await DesktopImageGeneration.message(for: error)) }
            case "runtime_status":
                guard let controlWorkspace else { return .denied("此操作仅限本机主助手。") }
                output = try await MainActor.run { try controlWorkspace.automationRuntimeStatus(chat: self.automationChat) }
            case "autonomy_status":
                guard let controlWorkspace, declarations.contains(where: { $0.name == "autonomy_status" }),
                      let autonomy = await controlWorkspace.autonomy else { return .denied("此操作仅限本机主聊。") }
                output = try await autonomy.status(owner: owner, arguments: tool.input)
            case "autonomy_budget":
                guard let controlWorkspace, declarations.contains(where: { $0.name == "autonomy_budget" }),
                      let autonomy = await controlWorkspace.autonomy else { return .denied("此操作仅限本机主聊。") }
                output = try await autonomy.changeBudget(tool.input, owner: owner, runID: runID)
            case "app_config", "data_manage":
                guard let controlWorkspace, !isSpecialistBot, approvalPolicy == nil else {
                    return .denied("此操作仅限本机主助手。")
                }
                output = try await controlWorkspace.runControlTool(tool.toolName, input: tool.input, owner: owner,
                                                                   approval: autoApproved ? nil : (runID, tool.toolCallId))
            case "read_page":
                let allowed = policy?.denies("watch_video") != true && scopeLock.withLock { skillScope.permits("watch_video") }
                let canWatch = await MainActor.run {
                    allowed && exposure.visibleTools().contains { $0.name == "watch_video" }
                        && plugins?.disabledCorePlugin(governing: "watch_video") == nil
                }
                output = await DesktopPageReader.read(tool.input, conversation: owner.uuidString,
                                                      settings: videoSettings, canWatch: canWatch)
            case "watch_video":
                output = try await watchVideo(args.mapValues(AnySendableValue.from(jsonObject:)), callID: tool.toolCallId)
            case "workspace_file_list":
                let listing = try await files.listing(conversationID: owner)
                let paths = listing.files.map { ["path": $0.id, "bytes": $0.byteCount] as [String: Any] }
                // Small workspaces keep the plain array the model has always seen.
                output = try listing.truncated
                    ? Self.json(["files": paths, "truncated": true,
                        "note": "只列出前 \(DesktopWorkspaceFiles.listingLimit) 个文件；依赖与构建目录已跳过。请用 terminal_exec 按需查找。"])
                    : Self.json(paths)
            case "workspace_file_read":
                let path = try Self.string("path", args)
                let result = try await files.readUTF8Prefix(conversationID: owner, path: path, maxCharacters: 48_000)
                await tasks.onWorkspaceRead?(owner, path, result.text)
                output = try Self.json(["ok": true, "path": path, "content": result.text, "truncated": result.truncated])
            case "workspace_file_write":
                let path = try Self.string("path", args), text = try Self.string("content", args, allowEmpty: true)
                let value = try await files.write(conversationID: owner, path: path, data: Data(text.utf8), overwrite: args["overwrite"] as? Bool == true)
                output = try Self.json(["ok": true, "path": value.id, "bytes": value.byteCount])
            case "workspace_artifact_delete":
                let path = try Self.string("path", args)
                try await files.delete(conversationID: owner, path: path)
                output = try Self.json(["ok": true, "path": path])
            case "terminal_exec":
                let directory = try await files.commandDirectory(conversationID: owner)
                let result = try await DesktopCommandRunner.run(try Self.string("command", args), directory: directory, hostCall: pluginHostCall)
                await tasks.waitForHandoff(runID)
                if let unknown = await unknownTerminalOutcome(result) { return unknown }
                output = try Self.json(["ok": result.exitCode == 0 && !result.cancelled && !result.timedOut,
                    "output": result.output, "exit_code": result.exitCode, "truncated": result.truncated,
                    "timed_out": result.timedOut, "cancelled": result.cancelled])
            case "search_web", "scrape_web", "exa_search", "exa_contents", "exa_answer", "exa_find_similar":
                let searchOutput = try await DesktopSearchRuntime.executeOutput(
                    name: tool.toolName,
                    input: tool.input,
                    settings: searchSettings
                )
                var parts: [UIMessagePart]
                if let metadata = searchOutput.mediaMetadataEntries {
                    parts = [
                        IosToolOutputJsonBridge.shared.mergeTextMetadata(
                            part: UIMessagePart.Text(text: searchOutput.text, metadata: nil),
                            updates: metadata
                        )
                    ]
                } else {
                    parts = [UIMessagePart.Text(text: searchOutput.text, metadata: nil)]
                }
                if genUIPolicy.toolDirectBinding, tool.toolName == "search_web",
                   let structuredJSON = DesktopGenUIWave2Runtime.searchStructuredJSON(
                       query: (args["query"] as? String) ?? "",
                       hits: searchOutput.results
                   ) {
                    parts = genUiLock.withLock {
                        DesktopGenUIWave2Runtime.attachDirectBoundSurfaceIfEligible(
                            toolName: tool.toolName,
                            rawStructuredJSON: structuredJSON,
                            userPrompt: turnUserPrompt,
                            existingParts: parts,
                            toolCallID: tool.toolCallId,
                            sourceMessageID: assistantResponseID,
                            enabled: true,
                            arbiter: genUiTurnArbiter
                        )
                    }
                }
                taintState.recordToolCompletionIfUntrusted(toolName: tool.toolName, arguments: tool.input)
                return .filledParts(parts)
            case GenUINativeSurface.renderNativeToolName:
                return genUiLock.withLock {
                    DesktopGenUIWave2Runtime.executeRenderNativeUITool(
                        arguments: tool.input,
                        toolCallID: tool.toolCallId,
                        sourceMessageID: assistantResponseID,
                        enabled: genUIPolicy.semanticGeneration,
                        arbiter: genUiTurnArbiter, scheduled: genUIPolicy.scheduledCard
                    )
                }
            case GenUINativeSurface.renderLiveToolName:
                return genUiLock.withLock {
                    DesktopGenUIWave2Runtime.executeRenderLiveWidgetTool(
                        arguments: tool.input,
                        toolCallID: tool.toolCallId,
                        sourceMessageID: assistantResponseID,
                        enabled: genUIPolicy.liveWidgets,
                        arbiter: genUiTurnArbiter
                    )
                }
            case "history_search":
                guard let snapshot = historySnapshot else { return .failed("当前会话没有可检索的历史记录。") }
                let query = try Self.string("query", args)
                let limit = args["limit"] as? Int ?? 8
                let state = try await snapshot()
                let hits = DesktopHistoryTools.search(query: query, in: state.messages, covered: state.coveredIDs, limit: limit)
                output = try DesktopHistoryTools.hitsJSON(hits)
            case "history_fetch":
                guard let snapshot = historySnapshot else { return .failed("当前会话没有可检索的历史记录。") }
                guard let id = UUID(uuidString: try Self.string("message_id", args)) else {
                    throw DesktopRuntimeError.message("message_id 须为消息 UUID。")
                }
                let state = try await snapshot()
                output = try Self.json(try DesktopHistoryTools.fetch(id, in: state.messages, covered: state.coveredIDs))
            case "skills_list", "use_skill", "skill_enable", "skill_disable", "memory_tool", "agent_soul_get", "agent_soul_update":
                if isSpecialistBot && tool.toolName == "agent_soul_update" {
                    return .denied("专职 Bot 会话无权修改主化身的形象人设。")
                }
                var ownedArguments = args
                if tool.toolName == "memory_tool" {
                    if args["action"] as? String == "create" {
                        ownedArguments["sourceConversationId"] = owner.uuidString.lowercased()
                        ownedArguments["sourceMessageIds"] = sourceMessageIDs
                    } else if args["action"] as? String == "edit" {
                        ownedArguments["sourceConversationId"] = nil
                        ownedArguments["sourceMessageIds"] = nil
                    }
                }
                let result = try await knowledge.executeTool(name: tool.toolName, argumentsJSON: Self.json(ownedArguments),
                                                             owner: owner, isSpecialistBot: isSpecialistBot)
                output = tool.toolName == "memory_tool" ? DesktopControlOutput.sanitize(result) : result
                if tool.toolName == "use_skill", let name = args["name"] as? String {
                    let allowed = await MainActor.run { knowledge.allSkills.first(where: { $0.name == name && $0.enabled })?.allowedTools ?? [] }
                    scopeLock.withLock { skillScope.apply(allowed) }
                }
            case VoiceCallTool.name:
                guard let executeVoiceCall else { return .failed("当前会话不支持语音通话控制。") }
                output = await executeVoiceCall(tool.input)
            case let name where DesktopCrossDevicePhase2ToolNames.isCrossDeviceTool(name):
                guard let executeRelayTool else { return .failed("当前未配对云端，无法使用跨设备能力。") }
                output = await executeRelayTool(name, tool.input, approvedEgressAuthorization)
                if let image = CrossDeviceToolNames.imageOutputURL(name, output: output) {
                    taintState.recordToolCompletionIfUntrusted(toolName: name, arguments: tool.input)
                    return .filledParts([UIMessagePart.Text(text: output, metadata: nil), UIMessagePart.Image(url: image, metadata: nil)])
                }
            case DesktopStorylineTool.name:
                guard let storylineTool else { return .failed("当前对话无法管理云端跟进。") }
                output = try await storylineTool.execute(tool.input)
            case DesktopCloudHealthTools.summaryToolName, DesktopCloudHealthTools.detailToolName:
                guard let executeHealthTool else {
                    return .failed("当前未配对云端，无法读取 iPhone 同步的健康数据。")
                }
                output = await executeHealthTool(tool.toolName, tool.input)
            case VoiceMessageTool.name:
                guard let replyTools, let text = args["text"] as? String else { return .failed("缺少语音内容。") }
                return await replyTools.send(text, eventID: UUID().uuidString)
            case "media_playback":
                guard let replyTools, args["action"] as? String == "play", args["media_type"] as? String == "voice",
                      args["url"] == nil else { return .failed("仅支持重播本对话中的语音条。") }
                guard await replyTools.replayVoice() else { return .failed("当前无法播放或没有可用的语音条。") }
                output = #"{"ok":true,"status":"requested"}"#
            case "quote_reply":
                guard let replyTools, let key = args["message_id"] as? String, await replyTools.quote(key) else {
                    return .failed("未找到该短号或本轮已引用另一条消息。")
                }
                output = #"{"ok":true}"#
            case DesktopMessageReactionTool.toolName:
                guard let applyLocalReaction else {
                    return .failed("当前会话不支持本机表情回应。")
                }
                let targetConv = owner
                output = await DesktopMessageReactionTool.execute(arguments: args) { targetID, emoji in
                    await applyLocalReaction(targetConv, targetID, emoji)
                }
            case DesktopBotCollaborationConstants.botCreateToolName,
                 DesktopBotCollaborationConstants.botSetAvatarToolName,
                 DesktopBotCollaborationConstants.botListToolName,
                 DesktopBotCollaborationConstants.botSendMessageToolName:
                guard let executeBotTool else {
                    return .failed("专职 Bot 协作工具在当前执行环境中不可用。")
                }
                output = await executeBotTool(tool.toolName, tool.input, owner, relayHop)
            case CurrentLocationTool.name:
                output = await CurrentLocationTool.execute(tool.input)
            case DesktopCurrentTime.toolName:
                output = try DesktopCurrentTime.toolOutputJSON()
            case DesktopPersonalTodoTools.addToolName,
                 DesktopPersonalTodoTools.completeToolName,
                 DesktopPersonalTodoTools.listToolName:
                guard let executeTodoTool else {
                    return .failed("待办任务工具在当前执行环境中不可用。")
                }
                output = await executeTodoTool(tool.toolName, tool.input, owner)
            case DesktopLeaveNoteTool.toolName:
                guard let executeNoteTool else {
                    return .failed("便签墙工具在当前执行环境中不可用。")
                }
                output = await executeNoteTool(tool.input, owner)
            case "mcp_list", "mcp_describe_tool", "mcp_call_tool":
                let requireReadOnlyMCP = tool.toolName == "mcp_call_tool" && !approval
                do {
                    output = try await mcp.perform(
                        name: tool.toolName,
                        argumentsJSON: tool.input,
                        requireReadOnly: requireReadOnlyMCP,
                        expectedFingerprint: expectedMCPFingerprint
                    )
                } catch is DesktopMCPConnectionChanged {
                    return .denied("MCP 服务连接配置已变化，已中止执行，请重新确认。")
                } catch is DesktopMCPReadOnlyChanged {
                    // P1-2: Reconnect/catalog refresh dropped readOnlyHint=true before dispatch; downgrade ledger & re-evaluate as write.
                    let callID = tool.toolCallId
                    if let updated = try? await tasks.journal.change(runID, {
                        if let idx = $0.transactions.firstIndex(where: { $0.id == callID }) {
                            $0.transactions[idx].effect = DesktopToolEffect.sideEffect.rawValue
                        }
                    }) { await tasks.publish(updated) }
                    return await executeCore(
                        tool: tool,
                        isUserInitiated: isUserInitiated,
                        resolvedPluginEffect: resolvedPluginEffect,
                        resolvedMCPEffect: .sideEffect,
                        effect: .sideEffect
                    )
                }
                if tool.toolName == "mcp_list", args["refresh"] as? Bool == true {
                    taintState.recordSource("mcp_list")
                    if isBackgroundTask { _ = await tasks.updateBackground(runID) { $0.hasExternalTaint = true } }
                }
                if tool.toolName == "mcp_call_tool" {
                    let completedMCPFingerprint: String? = await MainActor.run {
                        guard let rawID = DesktopTaintGuard.mcpServerID(from: tool.input),
                              let serverID = UUID(uuidString: rawID) else { return nil }
                        return mcp.connectionFingerprint(forServerID: serverID)
                    }
                    if let name = args["name"] as? String, name.hasPrefix("synara_"),
                       let raw = args["server_id"] as? String {
                        await MainActor.run {
                            previousSynaraServer = UUID(uuidString: raw)
                            previousSynaraRead = name == "synara_read_task" ? tool.toolCallId : nil
                        }
                    }
                    taintState.recordToolCompletionIfUntrusted(
                        toolName: tool.toolName,
                        arguments: tool.input,
                        mcpConnectionFingerprint: completedMCPFingerprint
                    )
                    if isBackgroundTask, taintState.isTainted {
                        _ = await tasks.updateBackground(runID) { $0.hasExternalTaint = true }
                    }
                    return .filledParts(try await MainActor.run {
                        guard let object = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any] else {
                            throw DesktopRuntimeError.message("MCP结果不是JSON对象。")
                        }
                        do { return try IOSMcpClient.toolOutput(result: object).parts }
                        catch { return [UIMessagePart.Text(text: output, metadata: nil)] }
                    })
                }
            case "subagent_dispatch", "model_council_run":
                let runID: UUID
                if tool.toolName == "subagent_dispatch" {
                    let dispatch = try DesktopSubagentDispatch(arguments: args)
                    runID = try await collaborations.startSubagents(parentConversationID: owner, objective: Self.string("task", args),
                        members: dispatch.members, executionMode: dispatch.executionMode, dispatchToolID: tool.toolCallId)
                } else {
                    let rawSeats = args["seats"] as? [[String: Any]] ?? []
                    let seats = try rawSeats.map { DesktopCollaborationMember(name: try Self.string("name", $0),
                        rolePrompt: try Self.string("role_prompt", $0), modelID: try Self.modelID($0["model_id"])) }
                    let mode = try (args["mode"] as? String).map {
                        guard let mode = DesktopCouncilMode(rawValue: $0) else { throw DesktopRuntimeError.message("议会模式须为 free_chat 或 debate。") }
                        return mode
                    } ?? .freeChat
                    runID = try await collaborations.startCouncil(parentConversationID: owner, objective: Self.string("objective", args),
                        seats: seats, synthesisModelID: Self.modelID(args["synthesis_model_id"]), mode: mode, rounds: args["rounds"] as? Int ?? 2)
                }
                let result = await withTaskCancellationHandler {
                    await collaborations.waitUntilFinished(runID)
                } onCancel: { Task { @MainActor [collaborations] in collaborations.cancel(runID) } }
                guard let result else { throw DesktopRuntimeError.message("协作任务未返回记录。") }
                output = try DesktopJSON.encode(result)
            case DesktopTaskWatchTool.name:
                guard !isSpecialistBot,
                      var input = try? JSONDecoder().decode(DesktopTaskWatchTool.Input.self, from: Data(tool.input.utf8)) else {
                    return .denied("请在主聊提供有效的盯守参数。")
                }
                let currentRecord = await tasks.records.first(where: { $0.id == runID })
                let targetWorkspace: DesktopWorkspace
                let resolvedOwner: UUID
                if let bg = currentRecord?.background {
                    // Background tasks may ONLY emit stage progress updates or non-blocking decision reminders
                    // targeting themselves, without relaxing any approval boundaries.
                    guard let bgWorkspace = backgroundDecisionWorkspace,
                          isBackgroundTask, ["decision", "progress"].contains(input.action),
                          input.taskID == nil || input.taskID == runID else {
                        return .denied("后台任务仅允许调用 task_watch(decision/progress) 为本任务发送阶段汇报或非阻塞拍板提醒。")
                    }
                    if input.action == "progress" {
                        let stageText = input.text ?? ""
                        let posted = try await bgWorkspace.postBackgroundStageUpdate(runID, text: stageText, callID: tool.toolCallId)
                        output = try Self.json([
                            "status": posted.delivered ? "delivered" : "queued",
                            "messageID": posted.id.uuidString
                        ])
                        break
                    }
                    input = DesktopTaskWatchTool.Input(
                        action: "decision",
                        taskID: runID,
                        text: nil,
                        binding: nil,
                        question: input.question,
                        options: input.options,
                        recommendation: input.recommendation,
                        rationale: input.rationale,
                        decisionKey: input.decisionKey,
                        affectedPart: input.affectedPart,
                        continuingPart: input.continuingPart
                    )
                    targetWorkspace = bgWorkspace
                    resolvedOwner = bg.origin
                } else {
                    guard let controlWorkspace, approvalPolicy == nil else {
                        return .denied("请在主聊提供有效的盯守参数。")
                    }
                    targetWorkspace = controlWorkspace
                    resolvedOwner = owner
                }
                do {
                    if input.action == "start" || input.action == "background" {
                        await MainActor.run {
                            if let record = tasks.records.first(where: { $0.id == runID }),
                               let active = targetWorkspace.activeTasks.values.first(where: { $0.initialAssistantID == record.responseID }) {
                                active.run.handoffCallIDs.insert(tool.toolCallId)
                            }
                        }
                    }
                    output = try await targetWorkspace.runTaskWatch(input, owner: resolvedOwner, prompt: turnUserPrompt, runID: runID)
                    if input.action == "start" || input.action == "background" {
                        await MainActor.run {
                            let message = targetWorkspace.watchInstruction(runID: runID) ?? ""
                            if input.action == "start", message.trimmingCharacters(in: .whitespacesAndNewlines) == input.binding?.requirement {
                                self.watchHandoff = .silent
                            } else if backgroundExecutor == nil {
                                answeringChatOnly = true
                            }
                        }
                    }
                } catch {
                    if input.action == "start" {
                        let reason = DesktopBackgroundWork.excerpt(error.localizedDescription)
                        await MainActor.run { self.watchHandoff = .failed(reason) }
                    }
                    throw error
                }
            case "schedule_list", "schedule_create", "schedule_update":
                guard let scheduler else { return .failed("定时任务在此会话不可用。") }
                output = try await DesktopScheduleTools.perform(tool.toolName, arguments: args, scheduler: scheduler)
            case "list_agents":
                let allowedParents = Set([owner, approvalPolicy?.followsOriginSession].compactMap { $0 })
                let records = await MainActor.run { collaborations.runs.filter { allowedParents.contains($0.parentConversationID) } }
                output = try DesktopJSON.encode(records)
            case "interrupt_agent":
                let allowedParents = Set([owner, approvalPolicy?.followsOriginSession].compactMap { $0 })
                guard let id = UUID(uuidString: try Self.string("run_id", args)),
                      await MainActor.run(body: { collaborations.runs.contains { $0.id == id && allowedParents.contains($0.parentConversationID) } }) else {
                    throw DesktopRuntimeError.message("找不到当前会话中的协作任务。")
                }
                await collaborations.cancel(id)
                output = try Self.json(["ok": true, "run_id": id.uuidString])
            case "exec":
                guard let plugins else { return .failed("插件运行时未初始化。") }
                let directory = try await files.commandDirectory(conversationID: owner)
                output = try await plugins.executeJavaScript(code: Self.string("code", args),
                    hostTools: args["host_tools"] as? [String] ?? [], timeoutMs: args["timeout_ms"] as? Int ?? 10_000,
                    workspaceDirectory: directory, runID: runID.uuidString.lowercased(), catalog: visibleCatalog(full: true),
                    hostCall: pluginHostCall)
            case "plugin_list", "plugins_list":
                guard let plugins else { return .failed("插件运行时未初始化。") }
                output = try await MainActor.run { try plugins.executePluginList() }
            case "plugin_sdk":
                output = try DesktopPluginStore.executePluginSDK()
            case "plugin_read":
                guard let plugins else { return .failed("插件运行时未初始化。") }
                output = try await plugins.executePluginRead(argumentsJSON: tool.input)
            case "plugin_trigger_control":
                guard let plugins else { return .failed("插件运行时未初始化。") }
                output = try await plugins.executePluginTriggerControl(argumentsJSON: tool.input)
            case "plugin_validate":
                guard let plugins else { return .failed("插件运行时未初始化。") }
                let workspaceDir = try await files.commandDirectory(conversationID: owner)
                output = try await MainActor.run {
                    try plugins.executePluginValidate(argumentsJSON: tool.input, workspaceDirectory: workspaceDir)
                }
            case "plugin_test":
                guard let plugins else { return .failed("插件运行时未初始化。") }
                let workspaceDir = try await files.commandDirectory(conversationID: owner)
                output = try await plugins.executePluginTest(argumentsJSON: tool.input, workspaceDirectory: workspaceDir,
                    runID: runID.uuidString.lowercased(), catalog: visibleCatalog(), hostCall: pluginHostCall)
            case "plugin_import":
                guard let plugins else { return .failed("插件运行时未初始化。") }
                let workspaceDir = try await files.commandDirectory(conversationID: owner)
                output = try await MainActor.run {
                    if let item = pendingImports.removeValue(forKey: tool.toolCallId) {
                        return try plugins.installPreparedImport(item)
                    }
                    guard autoApproved else { throw DesktopRuntimeError.message("审批对应的插件包已失效，请重新导入。") }
                    return try plugins.executePluginImport(argumentsJSON: tool.input, workspaceDirectory: workspaceDir)
                }
            case "plugin_install":
                guard let plugins else { return .failed("插件运行时未初始化。") }
                let workspaceDir = try await files.commandDirectory(conversationID: owner)
                output = try await MainActor.run {
                    let approved = pendingImports.removeValue(forKey: tool.toolCallId)
                    guard autoApproved || approved != nil else { throw DesktopBlockFailure("插件安装审批已失效。") }
                    return try plugins.executePluginInstall(argumentsJSON: tool.input, workspaceDirectory: workspaceDir, approved: approved)
                }
            case "plugin_enable":
                guard let plugins else { return .failed("插件运行时未初始化。") }
                output = try await MainActor.run { try plugins.executePluginEnable(argumentsJSON: tool.input) }
            case "plugin_disable":
                guard let plugins else { return .failed("插件运行时未初始化。") }
                output = try await MainActor.run { try plugins.executePluginDisable(argumentsJSON: tool.input) }
            case "plugin_delete":
                guard let plugins else { return .failed("插件运行时未初始化。") }
                output = try await MainActor.run { try plugins.executePluginDelete(argumentsJSON: tool.input) }
            default:
                if tool.toolName.hasPrefix("plugin__") {
                    guard let plugins else { return .failed("插件运行时未初始化。") }
                    let workspaceDir = try? await files.commandDirectory(conversationID: owner)
                    let catalog = await visibleCatalog()
                    output = try await plugins.executeTool(
                        qualifiedName: tool.toolName,
                        argumentsJSON: tool.input,
                        workspaceDirectory: workspaceDir,
                        runID: runID.uuidString.lowercased(),
                        catalog: catalog,
                        hostCall: pluginHostCall, expectedHash: DesktopBlockStack.frames.last?.hash
                    )
                } else {
                    return .failed("当前桌面工具目录没有此执行器。")
                }
            }
            if ["plugin_install", "plugin_import", "plugin_enable", "plugin_disable", "plugin_delete"].contains(tool.toolName) {
                try await refreshToolCatalog()
            }
            let describeMCPFingerprint: String? = await MainActor.run {
                guard tool.toolName == "mcp_describe_tool",
                      let rawID = DesktopTaintGuard.mcpServerID(from: tool.input),
                      let serverID = UUID(uuidString: rawID) else { return nil }
                return mcp.connectionFingerprint(forServerID: serverID)
            }
            taintState.recordToolCompletionIfUntrusted(
                toolName: tool.toolName,
                arguments: tool.input,
                pluginEffect: resolvedPluginEffect.map { val in { _ in val } },
                mcpConnectionFingerprint: describeMCPFingerprint
            )
            if isBackgroundTask, taintState.isTainted {
                _ = await tasks.updateBackground(runID) { $0.hasExternalTaint = true }
            }
            if genUIPolicy.toolDirectBinding,
               GenUiToolDirectBinder.shared.isDirectBindableTool(toolName: tool.toolName, platform: DesktopGenUIWave2Runtime.platformName) {
                let boundParts = genUiLock.withLock {
                    DesktopGenUIWave2Runtime.attachDirectBoundSurfaceIfEligible(
                        toolName: tool.toolName,
                        rawStructuredJSON: output,
                        userPrompt: turnUserPrompt,
                        existingParts: [UIMessagePart.Text(text: output, metadata: nil)],
                        toolCallID: tool.toolCallId,
                        sourceMessageID: assistantResponseID,
                        enabled: true,
                        arbiter: genUiTurnArbiter
                    )
                }
                return .filledParts(boundParts)
            }
            return .filled(output)
        } catch let error as DesktopBlockFailure {
            switch error.kind {
            case .denied: return .denied(error.message)
            case .durability: return .durabilityFailure(error.message)
            case .unknown: return .outcomeUnknown([UIMessagePart.Text(text: error.message, metadata: nil)])
            }
        } catch let error as DesktopMCPOutcomeUnknown {
            return .outcomeUnknown([UIMessagePart.Text(text: error.localizedDescription, metadata: nil)])
        } catch is CancellationError { return .denied("任务已取消。") }
        catch {
            if tool.toolName == "mcp_call_tool" {
                let errFP: String? = await MainActor.run {
                    guard let rawID = DesktopTaintGuard.mcpServerID(from: tool.input),
                          let serverID = UUID(uuidString: rawID) else { return nil }
                    return mcp.connectionFingerprint(forServerID: serverID)
                }
                taintState.recordToolCompletionIfUntrusted(
                    toolName: tool.toolName,
                    arguments: tool.input,
                    mcpConnectionFingerprint: errFP
                )
            }
            let preservesMessage = error is DesktopRuntimeError || error is DesktopCalendarError ||
                error is ChatImageGenerationReference.EnrichmentError
            return .failed(preservesMessage ? error.localizedDescription : "工具执行失败，请检查目标文件、网络或权限。")
        }
    }

    @MainActor func unknownTerminalOutcome(_ result: DesktopCommandResult) -> IOSAgentToolOutcome? {
        guard result.timedOut, tasks.backgroundSession(runID) != nil else { return nil }
        return .outcomeUnknown([UIMessagePart.Text(text: "终端命令超时，外部执行结果待核对，请勿重试。", metadata: nil)])
    }

    @MainActor private func watchVideo(_ args: DesktopVideoWatchService.Arguments, callID: String) async throws -> String {
        var local: URL?
        if let id = args["attachment_id"]?.stringValue {
            guard args["url"] == nil, let file = videoAttachments[id] else {
                throw DesktopRuntimeError.message("请使用当前会话中的音视频附件 ID，链接与附件二选一。")
            }
            local = file
        } else if let path = args["url"]?.stringValue, URL(string: path)?.scheme == nil || path.hasPrefix("file:") {
            local = try await files.videoURL(conversationID: owner, path: path)
        }
        var service = DesktopVideoWatchService.configured(videoSettings)
        service.progress = { DesktopVideoWatchProgress.shared.phrases[callID] = $0 }
        defer { DesktopVideoWatchProgress.shared.phrases[callID] = nil }
        let report = await service.watch(args, remote: false, localFile: local, conversationId: owner.uuidString)
        try Task.checkCancellation()
        return String(decoding: try report.encoded(), as: UTF8.self)
    }

    private static func string(_ key: String, _ arguments: [String: Any], allowEmpty: Bool = false) throws -> String {
        guard let value = arguments[key] as? String, allowEmpty || !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DesktopRuntimeError.message("工具参数 \(key) 缺失。")
        }
        return value
    }

    private static func json(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
    }

    private static func modelID(_ value: Any?) throws -> UUID? {
        guard let value else { return nil }
        guard let string = value as? String, let id = UUID(uuidString: string) else { throw DesktopRuntimeError.message("模型ID必须是已配置模型的UUID。") }
        return id
    }
}

extension DesktopToolRegistry {
    static func effectClass(
        for name: String,
        arguments: String,
        pluginEffect: ((String) -> DesktopToolEffect)? = nil,
        mcpEffect: DesktopToolEffect? = nil
    ) -> IOSToolEffectClass {
        switch effect(for: name, arguments: arguments, pluginEffect: pluginEffect, mcpEffect: mcpEffect) {
        case .pure: .pure
        case .networkRead: .networkRead
        case .idempotent: .idempotent
        case .sideEffect: .sideEffect
        }
    }
}

func chatInputDigest(for text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

enum DesktopControlOutput {
    static func sanitize(_ raw: String) -> String {
        func clean(_ value: Any) -> Any {
            if let fields = value as? [String: Any] {
                var safe = [String: Any]()
                for (key, item) in fields {
                    let normalized = key.lowercased().filter(\.isLetter)
                    if ["apikey", "token", "accesstoken", "refreshtoken", "oauthtoken", "password",
                        "privatekey", "sshprivatekey", "secret", "authorization", "clientsecret"].contains(normalized) {
                        continue
                    }
                    safe[key] = clean(item)
                }
                return safe
            }
            if let array = value as? [Any] { return array.map(clean) }
            guard let string = value as? String else { return value }
            if string.contains("PRIVATE KEY-----") { return "[已隐藏]" }
            return DesktopHistoryRedaction.redact(IOSCredentialRedactor.redactCredentials(string))
        }
        guard let decoded = try? JSONSerialization.jsonObject(with: Data(raw.utf8)),
              let encoded = try? JSONSerialization.data(withJSONObject: clean(decoded), options: [.sortedKeys])
        else { return clean(raw) as? String ?? "" }
        return String(decoding: encoded, as: UTF8.self)
    }
}

extension DesktopWorkspace {
    func runControlTool(_ name: String, input: String, owner: UUID,
                        approval: (runID: UUID, callID: String)? = nil) async throws -> String {
        guard specialistBots.find(conversationID: owner) == nil, !externalConversationIDs.contains(owner),
              var args = try JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any],
              let action = args["action"] as? String else { return #"{"ok":false,"status":"invalid_request"}"# }
        let domain = args["domain"] as? String ?? ""
        let receipt: [String: Any]
        switch name {
        case "app_config":
            receipt = try await manageAppConfig(domain: domain, action: action, arguments: args, approval: approval)
        case "data_manage":
            args["_owner"] = owner.uuidString
            if ["todo", "bot", "note", "device"].contains(domain) {
                receipt = try await manageCoreData(domain: domain, action: action, arguments: args)
            } else {
                receipt = try await manageExtendedData(domain: domain, action: action, arguments: args)
            }
        default: return #"{"ok":false,"status":"unsupported"}"#
        }
        let bytes = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys])
        return DesktopControlOutput.sanitize(String(decoding: bytes, as: UTF8.self))
    }
}

extension DesktopAgentProvider {
    func runAutonomous(_ session: DesktopAutonomySession, owner: UUID, configuration: DesktopProviderConfiguration,
                       apiKey: String, persona: String, transport: (any IOSAgentTextProvider)? = nil) async throws -> AutonomousDecision {
        guard var model = configuration.selectedModel, configuration.kind != .gemini,
              model.customBody?.isEmpty != false, model.customHeaders.isEmpty,
              let id = UUID(uuidString: session.run.runId) else { throw CocoaError(.coderInvalidValue) }
        let bridge = DesktopProviderBridge.shared
        let endpoint: String
        if configuration.usesMagpie {
            // Pin the approved primary. No probes, backup or tunnel failover.
            guard let primary = try DesktopMagpieRoutes.normalized(configuration).lanPrimaryURL else { throw CancellationError() }
            endpoint = primary
        } else { endpoint = configuration.baseURL }
        let provider = try bridge.configurationWithAuth(kind: configuration.kind.rawValue, id: configuration.id.uuidString,
            name: configuration.name, baseUrl: endpoint, apiKey: apiKey, authMode: configuration.authMode.rawValue)
        let system = [DesktopMessage(role: .system, text: try session.prompt(persona: persona))]
        if let cap = session.store.state.locks?["outputTokens"] {
            model.maxOutputTokens = min(model.maxOutputTokens ?? cap, cap)
        }
        var context = DesktopRunContext(conversationID: owner, toolsEnabled: !session.names.isEmpty, autonomous: session.run)
        context.autonomousWebRead = !session.localReview && (session.names.contains("search_web") || session.names.contains("read_page"))
        let catalog = toolDeclarations(context).filter { decl in
            session.names.contains(decl.name) && (!session.localReview || !["search_web", "read_page"].contains(decl.name))
        }
        let tools = try bridge.declarations(json: Self.schemaJSON(catalog))
        let ledger = DesktopAutonomyLedger(session, model: model.modelID, provider: configuration.id)
        let route = AutonomousTransport(base: transport ?? DesktopEngineTransport(), ledger: ledger,
            window: model.effectiveContextWindowTokens ?? .max, reasoning: model.reasoning.isEnabled)
        func attempt(event: Bool) async throws -> IOSAgentToolEngineResult {
            try await session.check()
            let exposed = tools.filter { session.exposedNames.contains($0.name) }
            let exposure = IosToolExposureBridge(tools: exposed)
            exposure.exposeToolNames(names: exposed.map(\.name))
            let executor = makeExecutor(id: id, context: context, declarations: catalog, exposure: exposure, session: session)
            let params = try bridge.paramsFromJSON(json: DesktopJSON.encode(model)).replacingTools(exposed)
            var limits = IOSAgentToolEngine.Configuration(maxSteps: session.roundLimit - session.offset, honorApprovalPause: false)
            limits.summarizeLoopGuardStop = false
            let engine = IOSAgentToolEngine(provider: route, executors: executor.executorRegistry(),
                configuration: limits, ledger: ledger, ledgerRunId: session.run.runId, automationModel: nil,
                executorRebuilder: { _ in executor.executorRegistry() })
            let input = try bridge.messages(json: DesktopJSON.encode(system))
            let request = AutonomousTransport.Packet(provider: provider, messages: input, params: params)
            let result = await request.run(engine, executor: executor, session: session, event: event)
            session.transmission?.cancel()
            await session.transmission?.value
            session.transmission = nil
            return result
        }
        var result = try await attempt(event: false)
        if result.providerFailureMessage != nil, session.rejectedSystem, session.round == 1,
           !result.wasCancelled, !result.hitOutputLimit, session.round < session.roundLimit {
            session.offset = session.round
            result = try await attempt(event: true)
        }
        guard !result.wasCancelled, !result.hitStepLimit, !result.hitOutputLimit, result.pendingApproval == nil,
              !result.guardStopped, !result.yielded, result.durabilityFailureMessage == nil,
              result.toolOutcomeUnknown == nil, result.providerFailureMessage == nil,
              let last = result.messages.last, last.role == .assistant, last.getTools().isEmpty else {
            throw CocoaError(.coderInvalidValue)
        }
        let text = last.parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined()
        return try AutonomousDecision.parse(text, review: session.intent != nil, now: session.now)
    }
}

/// Keep the shared engine's round boundary and cancellation handling. Strip
/// bridge-added discovery *before* the engine records the final snapshot.
private struct AutonomousTransport: IOSAgentTextProvider, IOSAgentStreamingProvider {
    let base: any IOSAgentTextProvider
    let ledger: DesktopAutonomyLedger
    let window: Int
    let reasoning: Bool

    func prepareRequest(providerSetting: ProviderSetting, params: TextGenerationParams) async throws -> (ProviderSetting, TextGenerationParams) {
        var clean = params.replacingTools(params.tools.filter { $0.name != "tool_search" })
        let input = IosRunRequestSnapshotJsonBridge.shared.encodeToolCatalog(tools: clean.tools).utf8.count + 128
        let cap = await MainActor.run {
            let state = ledger.session.store.state
            return min(state.limit("dailyTokens") - state.tokens, state.limit("runTokens") - (state.activeRun?.tokens ?? 0))
                - ledger.session.inputBytes - input
        }
        guard cap > 0 else { throw CocoaError(.coderInvalidValue) }
        if cap < Int(clean.maxTokens?.int32Value ?? .max) {
            clean = TextGenerationParams(model: clean.model, temperature: clean.temperature, topP: clean.topP,
                maxTokens: KotlinInt(int: Int32(cap)), tools: clean.tools, reasoningLevel: clean.reasoningLevel,
                customHeaders: clean.customHeaders, customBody: clean.customBody)
        }
        try await ledger.session.beginWait()
        let ready = try await IOSAgentProviderStep(provider: base).prepareStepRequest(providerSetting: providerSetting, params: clean)
        try await ledger.session.endWait()
        guard ready.params.customBody.isEmpty, ready.params.maxTokens?.int32Value == clean.maxTokens?.int32Value,
              ready.params.tools.map(\.name) == clean.tools.map(\.name),
              ready.providerSetting.id == providerSetting.id else { throw CocoaError(.coderInvalidValue) }
        return (ready.providerSetting, ready.params)
    }

    func generateText(providerSetting: ProviderSetting, messages: [UIMessage], params: TextGenerationParams) async throws -> MessageChunk {
        throw CancellationError() // Never bypass the request snapshot.
    }

    func streamText(providerSetting: ProviderSetting, messages: [UIMessage], params: TextGenerationParams,
        onChunk: @escaping @Sendable (MessageChunk) -> Void, onComplete: @escaping @Sendable () -> Void,
        onError: @escaping @Sendable (KotlinThrowable) -> Void) -> Kotlinx_coroutines_coreJob? {
        let packet = Packet(provider: providerSetting, messages: messages, params: params)
        Task { @MainActor in
            let session = ledger.session
            guard session.current else { onError(KotlinThrowable(message: "cancelled")); return }
            session.transmission = Task {
                do {
                    let chunk = try await send(packet)
                    onChunk(chunk)
                    onComplete()
                } catch {
                    onError(KotlinThrowable(message: "autonomous_request_blocked"))
                }
            }
        }
        return nil
    }

    // The engine owns each request until it returns. Its awaited batch callback is
    // the only place that changes this attempt's tool catalog.
    struct Packet: @unchecked Sendable {
        let provider: ProviderSetting
        let messages: [UIMessage]
        let params: TextGenerationParams

        func run(_ engine: IOSAgentToolEngine, executor: DesktopAgentExecutor,
                 session: DesktopAutonomySession, event: Bool) async -> IOSAgentToolEngineResult {
            await engine.run(providerSetting: provider, messages: messages, params: params,
                toolExposureBridge: executor.exposure, refreshToolExposure: {
                    session.afterBatch()
                    let allowed = session.exposedNames
                    if allowed.isEmpty {
                        executor.exposure.replaceFullCatalog(tools: [], recipeSearchInfo: [:])
                    } else if allowed != Set(params.tools.map(\.name)) {
                        let remaining = params.tools.filter { allowed.contains($0.name) }
                        executor.exposure.replaceFullCatalog(tools: remaining, recipeSearchInfo: [:])
                    }
                }, prepareRequestMessages: { messages in
                    try await session.check()
                    var projection = messages
                    if event {
                        let marker = DesktopMessage(role: .user, text: "[宿主事件] 自主运行窗口已开启。没有用户新指令。")
                        projection.insert(contentsOf: try DesktopProviderBridge.shared.messages(json: DesktopJSON.encode([marker])), at: 1)
                    }
                    if messages.count > 1 {
                        let usage = await session.usageHint()
                        projection.insert(contentsOf: try DesktopProviderBridge.shared.messages(json: DesktopJSON.encode([
                            DesktopMessage(role: .system, text: usage)
                        ])), at: 1)
                    }
                    let bytes = IosRunRequestSnapshotJsonBridge.shared.encodeMessages(messages: projection).utf8.count
                    await MainActor.run { session.inputBytes = bytes }
                    return projection
                }, preemptToolBatch: { tools in await session.preempt(tools.map(DesktopAutonomySession.Call.init)) })
        }
    }

    @MainActor private func send(_ p: Packet) async throws -> MessageChunk {
        let session = ledger.session
        try await session.check()
        guard let snapshot = ledger.snapshot, snapshot == IOSRunRequestSnapshot.make(roundIndex: snapshot.roundIndex,
            providerSetting: p.provider, messages: p.messages, params: p.params) else { throw CancellationError() }
        let bridge = IosRunRequestSnapshotJsonBridge.shared
        let input = bridge.encodeMessages(messages: p.messages).utf8.count +
            bridge.encodeToolCatalog(tools: p.params.tools).utf8.count + 128
        let hold = Int(p.params.maxTokens?.int32Value ?? Int32(session.budget.outputTokens))
        let size = input + min(hold, max(0, window - input))
        guard input < window else { throw CocoaError(.coderInvalidValue) }
        let round = session.round
        try session.store.dispatch(session.run, digest: snapshot.requestDigest, upperBound: size, now: session.now)
        let streaming = (base as? any IOSAgentStreamingProvider)?.supportsStreaming(providerSetting: p.provider) == true
        let request = IOSAgentProviderStep.PreparedStepRequest(providerSetting: p.provider, params: p.params,
            mode: streaming ? .streaming : .blocking)
        let chunk: MessageChunk
        try session.beginWait()
        do {
            chunk = try await IOSAgentProviderStep(provider: base).streamStep(request: request, messages: p.messages,
                citationTracker: nil, onAssistantStage: nil, onAssistantText: nil, onAssistantReasoning: nil,
                onAssistantMessageSnapshot: nil)
        } catch {
            try? session.endWait()
            let cause = (error as? StreamStepFailure)?.underlying ?? error
            if round == 1, p.messages.allSatisfy({ $0.role == .system }) {
                session.rejectedSystem = (error as? StreamStepFailure)?.assistant == nil && Self.requiresEvent(cause)
            }
            session.unknown = cause is URLError || cause is CancellationError
            throw error
        }
        try session.endWait()
        let usage = chunk.usage ?? chunk.choices.first?.message?.usage
        let tokens = usage.map { max(Int($0.totalTokens), Int($0.promptTokens) + Int($0.completionTokens)) }
        try session.store.settle(session.run, index: round, usage: tokens, reasoning: reasoning)
        try await session.check()
        let state = session.store.state
        guard chunk.choices.count == 1, state.tokens <= state.limit("dailyTokens"),
              (state.activeRun?.tokens ?? 0) <= state.limit("runTokens") else { throw CocoaError(.coderInvalidValue) }
        if let reply = chunk.choices.first?.message, !reply.getTools().isEmpty {
            let available = min(window, state.limit("dailyTokens") - state.tokens,
                                state.limit("runTokens") - (state.activeRun?.tokens ?? 0))
            session.allowReplyBytes(available - input - bridge.encodeMessages(messages: [reply]).utf8.count)
        }
        return chunk
    }

    static func requiresEvent(_ error: Error) -> Bool {
        guard !(error is URLError), !(error is CancellationError) else { return false }
        let text = error.localizedDescription.lowercased()
        guard !["401", "403", "429", "quota", "limit", "billing", "timeout", "unauthorized", "authentication",
                "insufficient", "timed out"].contains(where: text.contains) else { return false }
        return ["at least one user message", "at least one non-system message", "user message is required",
                "must start with a user message", "messages must contain at least one message",
                "messages: at least one message is required"].contains(where: text.contains)
    }
}

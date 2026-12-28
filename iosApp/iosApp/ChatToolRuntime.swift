import Foundation
@preconcurrency import Shared

@MainActor
final class ChatToolRuntime {
    /// SSH profile 工具与 provider/theme 服务共用同一个 store（同一实例也是设置页
    /// 的真源，工具写入设置页立即可见）。
    let settingsStore: SettingsStore
    let sharedSettings: IOSSharedSettingsStore
    let localToolExecutor: IOSLocalToolExecutor?
    let searchTransport: any IOSSearchHTTPTransport
    let mcpManager: IOSMcpManager
    private let skillFileStore: IOSSkillFileStore
    let workspaceStore: IOSWorkspaceStore
    /// §15 Phase 0: approval-denial ledger events (§11.1 evidence source).
    /// Optional — nil keeps every existing construction site (tests included)
    /// on the pre-contract behavior; the chat coordinator wires its real
    /// ledger here so user denials become durable, attributable facts.
    let ledger: IOSAgentRunLedgering?
    let observabilityStore: IOSAgentObservabilityStore
    let wakeScheduler: IOSWakeScheduler
    /// Wave B2: recipe store 的基目录（nil = documents，与 registry 同源）。
    /// 也用于 checkpoint 落盘（`recipes/.checkpoints/`）。
    private let recipeStoreBaseDirectory: URL?
    /// Registry over the same store root. Tests with an isolated root must not
    /// accidentally publish lifecycle changes into the app-global registry.
    let recipeRegistry: IOSDynamicToolRegistry
    var changedMcpServers: Set<String> = []
    var editComposer: IOSEditableTool.Composer?
    let mcpConfigStore: IOSMcpConfigStore
    /// P1-c: 线程编排工具执行体（spawn_agent/list_agents/interrupt_agent）。
    /// 可选：未注入时三工具返回结构化「不可用」错误而不是静默缺失。
    let orchestrationToolService: IOSThreadOrchestrationToolService?
    /// 跨会话读取工具（session_search/session_read）的会话存储源。可选：
    /// 未注入时两工具返回结构化「不可用」错误（照 orchestrationToolService 先例；
    /// 测试注入隔离 store）。
    let conversationStoreProvider: (() -> IOSConversationStore?)?
    var quoteReply: IOSQuoteReply?
    // Foreground and the adopted background job share this runtime. Tool batches run serially per run.
    lazy var videoGateway = MacGatewayStore.shared
    var videoCalls: [String: IOSWatchVideo.Call] = [:]
    var agentSoulStore: AgentSoulStore? = nil
    /// P2-a: harness 拥有的记忆污染置位回调（conversationId, toolName）。由接线方
    /// 注入持久化（storage 写 + baseline 守卫）；nil = 不置位（零行为变化）。置位
    /// 判定（工具名 + 成功输出）在本 runtime 收口处完成，不经过模型。
    let memoryPollutionMarker: ((KotlinUuid, String) -> Void)?
    /// 当前进程内的终端 session 授权按能力隔离，不落盘；global run scope
    /// 只用于桥接本轮已冻结的 execution-policy snapshot。
    final class TerminalSessionGrants {
        fileprivate var capabilities: Set<String> = []
    }
    private let terminalSessionGrants: TerminalSessionGrants
    private var ishAutoApprovedRunCapabilities: Set<String> = []
    private var ishAutoApprovedRunIds: Set<String> = []
    private var genUiTurnArbiters: [String: GenUiTurnArbiter] = [:]
    private var genUiTurnArbiterOrder: [String] = []

    func genUiTurnArbiter(
        for runId: String,
        conversationId: KotlinUuid?,
        messages: [UIMessage]
    ) -> GenUiTurnArbiter {
        let key = runId.isEmpty ? (conversationId?.toHexDashString() ?? "ephemeral") : runId
        if let existing = genUiTurnArbiters[key] {
            return existing
        }
        let triggeringUserID = messages.last(where: { $0.role == MessageRole.user })?.id.toHexDashString() ?? ""
        let owner = GenUiTurnOwnerKey(
            conversationId: conversationId?.toHexDashString() ?? "",
            branchNodeId: "main",
            triggeringUserMessageId: triggeringUserID
        )
        let arbiter = GenUiTurnArbiter(owner: owner, initialCheckpoint: nil)
        let setting = sharedSettings.snapshot.agentRuntime.generativeUi
        if GenerativeUiPlanner.shared.widgetRequirement(setting: setting, messages: messages).required {
            _ = arbiter.reserve(kind: .requiredDelivery, sourceId: triggeringUserID, candidateSurfaceId: triggeringUserID)
        } else if let userIndex = messages.lastIndex(where: { $0.role == .user }) {
            for message in messages.dropFirst(userIndex + 1) where message.role == .assistant {
                for part in message.parts {
                    guard let tool = part as? UIMessagePart.Tool,
                          let raw = IOSGenUIWave2Runtime.toolSurfaceJSON(in: tool),
                          let surface = GenUINativeSurface.decodeValidated(from: raw) else { continue }
                    let kind: GenUiSurfaceSourceKind
                    if tool.toolName == GenUINativeSurface.renderLiveToolName {
                        kind = .liveWidget
                    } else if tool.toolName == GenUINativeSurface.renderNativeToolName {
                        kind = .nativeUi
                    } else {
                        kind = .toolDirectBinding
                    }
                    _ = arbiter.markShown(
                        kind: kind, sourceId: tool.toolCallId,
                        shownSurfaceId: surface.surfaceId, shownRevision: Int32(surface.revision)
                    )
                }
            }
        }
        genUiTurnArbiters[key] = arbiter
        genUiTurnArbiterOrder.append(key)
        if genUiTurnArbiterOrder.count > 16 {
            let evicted = genUiTurnArbiterOrder.removeFirst()
            genUiTurnArbiters.removeValue(forKey: evicted)
        }
        return arbiter
    }

    func consumeGenUiTurnArbiter(for runId: String, conversationId: KotlinUuid?) -> GenUiTurnArbiter? {
        let key = runId.isEmpty ? (conversationId?.toHexDashString() ?? "ephemeral") : runId
        genUiTurnArbiterOrder.removeAll { $0 == key }
        return genUiTurnArbiters.removeValue(forKey: key)
    }
    lazy var subAgentRunner = SubAgentRunner()
    /// Legacy `subagent_dispatch` shares the same pool selection and
    /// reservation semantics as thread orchestration. Its provider/model count
    /// view is process-local because the runner predates BackgroundScheduling.
    let subAgentModelPool = IOSSubAgentModelPool()
    var activeLegacySubAgentRuns = 0
    lazy var councilRunner = CouncilRunner()
    /// Agent 自配置 provider/model（SharedSettings 真源；密钥永不进 tool result）。
    lazy var providerConfigToolService = IOSProviderConfigToolService(
        sharedSettings: sharedSettings
    )
    lazy var themePackToolService = IOSThemePackToolService()
    /// P3-a: JavaScriptCore 沙箱引擎（exec 纯求值）。每次求值独立 context +
    /// 独立串行队列；超时 abandon 语义见 IOSJsSandboxEngine。
    lazy var jsSandboxEngine = IOSJsSandboxEngine()
    /// P3-c: 会话级 cell 注册表（exec cell + store/load KV 的唯一 owner，
    /// 跨 run 共享）。默认生产单例；测试注入隔离实例。
    let jsCellRegistry: IOSJsCellRegistry
    private let soulPreviousStore: IOSSoulPreviousStore
    private let mcpImportClientFactory: ((IOSMcpServerConfig) -> any IOSMcpClienting)?
    let autoApprovalGate: IOSJevAutoApprovalGate
    lazy var skillMcpToolService = IOSSkillMcpToolService(
        skillStore: skillFileStore,
        sharedSettings: sharedSettings,
        workspaceStore: workspaceStore,
        mcpConfigStore: mcpConfigStore,
        mcpManager: mcpManager,
        ephemeralClientFactory: mcpImportClientFactory
    )
    lazy var soulService = IOSSoulService(
        workspaceStore: workspaceStore,
        sharedSettings: sharedSettings,
        previousStore: soulPreviousStore
    )
    /// Wave B2: `recipe_import` 服务（preview → 批准 → CAS apply → registry
    /// refresh）。recipe store 基目录与 registry 同源（nil = documents）。
    let recipeToolService: IOSRecipeToolService
    let pluginToolService: IOSPluginToolService
    let phoneControl: IOSPhoneControlController
    /// Wave B2: checkpoint 落盘（`<base>/recipes/.checkpoints/`）。

    lazy var dynamicToolLifecycle = ChatDynamicToolLifecycle(runtime: self)
    lazy var pluginExecution = ChatPluginExecution(runtime: self)
    lazy var recipeExecution = ChatRecipeExecution(runtime: self, baseDirectory: recipeStoreBaseDirectory)
    lazy var sessionReadTool = ChatSessionReadTool(conversationStoreProvider: conversationStoreProvider)
    lazy var runtimeStatusTool = ChatRuntimeStatusTool(runtime: self)
    lazy var javaScriptTool = ChatJavaScriptTool(
        jsCellRegistry: jsCellRegistry,
        jsSandboxEngine: jsSandboxEngine,
        sharedSettings: sharedSettings,
        isEnabled: { [weak self] in self?.effectiveExecJavaScriptEnabled ?? false }
    )

    var effectiveGlobalAutoApproveEnabled: Bool {
        IOSExecutionPolicyContext.snapshot?.globalAutoApproveEnabled
            ?? IOSLocalToolExecutor.isGlobalAutoApproveEnabled
    }

    var effectiveHighRiskAutoApproveEnabled: Bool {
        IOSExecutionPolicyContext.snapshot?.highRiskAutoApproveEnabled
            ?? IOSLocalToolExecutor.isHighRiskAutoApproveEnabled
    }

    func isAppleToolDisabled(_ toolName: String) -> Bool {
        guard let capabilityId = IOSCapabilityRegistry.capability(forToolName: toolName)?.id else { return false }
        return !isCapabilityPolicyEnabled(capabilityId)
    }

    func nearbyNeedsApproval(_ name: String, input: String) -> Bool {
        let tier = IOSNearbyTools.tier(name, input)
        if tier == .l2HighRiskExternal { return !effectiveHighRiskAutoApproveEnabled }
        return !shouldAutoApprove(tier: tier, policy: IOSCapabilityRegistry.capability(forToolName: name).map(permissionPolicy))
    }

    func shouldAutoApproveAppleTool(_ toolName: String) -> Bool {
        shouldAutoApprove(
            tier: IOSToolApprovalPolicyResolver.tier(forToolName: toolName),
            policy: IOSCapabilityRegistry.capability(forToolName: toolName).map(permissionPolicy)
        )
    }

    func shouldAutoApproveMcpTool() -> Bool {
        guard isMcpNetworkAllowed(),
              let capability = IOSCapabilityRegistry.capability(forToolName: "mcp_call") else { return false }
        return shouldAutoApprove(tier: .l2HighRiskExternal, policy: permissionPolicy(for: capability))
    }

    private func shouldAutoApprove(tier: IOSToolRiskTier, policy: IOSAgentPermissionPolicy?) -> Bool {
        IOSToolApprovalPolicyResolver.shouldAutoApprove(
            tier: tier,
            capabilityPolicy: policy,
            globalAutoApprove: effectiveGlobalAutoApproveEnabled,
            highRiskAutoApprove: effectiveHighRiskAutoApproveEnabled
        )
    }

    var enforcesTaintProtection: Bool {
        !effectiveHighRiskAutoApproveEnabled || sharedSettings.jevSettings.effectiveMode(for: .autoApprovalGate) != .off
    }

    func autoApproveIshForSession(
        runId: String,
        conversationId: KotlinUuid?,
        capabilityId: String
    ) {
        if let conversationId {
            terminalSessionGrants.capabilities.insert(
                ishApprovalKey(scopeId: conversationId.toHexDashString(), capabilityId: capabilityId)
            )
        } else {
            ishAutoApprovedRunCapabilities.insert(
                ishApprovalKey(scopeId: runId, capabilityId: capabilityId)
            )
        }
    }

    func autoApproveIshForRun(_ runId: String) {
        ishAutoApprovedRunIds.insert(runId)
    }

    func isIshAutoApproved(
        toolName: String,
        input: String,
        runId: String,
        conversationId: KotlinUuid?
    ) -> Bool {
        if !IOSAgentTerminalToolCatalog.supportedToolNames.contains(toolName)
            || toolName == IOSAmberShellToolCatalog.executeToolName {
            return false
        }
        if ishAutoApprovedRunIds.contains(runId) { return true }
        guard let capabilityId = localToolExecutor?.terminalApprovalCapabilityId(
            toolName: toolName,
            input: input
        ) ?? IOSCapabilityRegistry.capability(forToolName: toolName)?.id else {
            return false
        }
        if ishAutoApprovedRunCapabilities.contains(
            ishApprovalKey(scopeId: runId, capabilityId: capabilityId)
        ) {
            return true
        }
        guard let conversationId else { return false }
        return terminalSessionGrants.capabilities.contains(
            ishApprovalKey(scopeId: conversationId.toHexDashString(), capabilityId: capabilityId)
        )
    }

    private func ishApprovalKey(scopeId: String, capabilityId: String) -> String {
        "\(scopeId)|\(capabilityId)"
    }

    func isIshToolAutoApproved(
        toolName: String,
        input: String,
        runId: String,
        conversationId: KotlinUuid?
    ) -> Bool {
        let capabilityId = localToolExecutor?.terminalApprovalCapabilityId(toolName: toolName, input: input)
            ?? IOSCapabilityRegistry.capability(forToolName: toolName)?.id
        let policy = IOSCapabilityRegistry.capabilities.first { $0.id == capabilityId }.map(permissionPolicy)
        if policy == .disabled {
            return false
        }
        if isIshAutoApproved(
            toolName: toolName,
            input: input,
            runId: runId,
            conversationId: conversationId
        )
            || effectiveHighRiskAutoApproveEnabled {
            return true
        }
        return policy == .autoApproveHighRisk
    }

    var effectiveExecJavaScriptEnabled: Bool {
        IOSExecutionPolicyContext.snapshot?.execJavaScriptEnabled
            ?? settingsStore.execJavaScriptEnabled
    }

    var effectiveWebSearchEnabled: Bool {
        IOSExecutionPolicyContext.snapshot?.webSearchEnabled
            ?? sharedSettings.snapshot.enableWebSearch
    }

    func withExecutionPolicy<T>(
        _ executionPolicy: IOSExecutionPolicySnapshot?,
        operation: @MainActor () async -> T
    ) async -> T {
        await IOSExecutionPolicyContext.$snapshot.withValue(executionPolicy) {
            await operation()
        }
    }

    init(
        settingsStore: SettingsStore,
        sharedSettings: IOSSharedSettingsStore,
        localToolExecutor: IOSLocalToolExecutor?,
        searchTransport: any IOSSearchHTTPTransport,
        mcpManager: IOSMcpManager,
        skillFileStore: IOSSkillFileStore = IOSSkillFileStore(),
        workspaceStore: IOSWorkspaceStore = .shared,
        mcpConfigStore: IOSMcpConfigStore = .shared,
        orchestrationToolService: IOSThreadOrchestrationToolService? = nil,
        memoryPollutionMarker: ((KotlinUuid, String) -> Void)? = nil,
        jsCellRegistry: IOSJsCellRegistry? = nil,
        conversationStoreProvider: (() -> IOSConversationStore?)? = nil,
        ledger: IOSAgentRunLedgering? = nil,
        recipeStoreBaseDirectory: URL? = nil,
        recipeRegistry: IOSDynamicToolRegistry? = nil,
        soulPreviousStore: IOSSoulPreviousStore? = nil,
        mcpImportClientFactory: ((IOSMcpServerConfig) -> any IOSMcpClienting)? = nil,
        autoApprovalGate: IOSJevAutoApprovalGate? = nil,
        wakeScheduler: IOSWakeScheduler? = nil,
        agentSoulStore: AgentSoulStore? = nil,
        phoneControl: IOSPhoneControlController? = nil,
        editComposer: IOSEditableTool.Composer? = nil,
        terminalSessionGrants: TerminalSessionGrants = TerminalSessionGrants(),
        observabilityStore: IOSAgentObservabilityStore = .shared
    ) {
        self.editComposer = editComposer
        self.terminalSessionGrants = terminalSessionGrants
        self.observabilityStore = observabilityStore
        self.settingsStore = settingsStore
        self.sharedSettings = sharedSettings
        self.localToolExecutor = localToolExecutor
        self.searchTransport = searchTransport
        self.mcpManager = mcpManager
        self.skillFileStore = skillFileStore
        self.workspaceStore = workspaceStore
        self.mcpConfigStore = mcpConfigStore
        self.orchestrationToolService = orchestrationToolService
        self.memoryPollutionMarker = memoryPollutionMarker
        self.jsCellRegistry = jsCellRegistry ?? .shared
        self.conversationStoreProvider = conversationStoreProvider
        self.agentSoulStore = agentSoulStore
        self.ledger = ledger
        self.wakeScheduler = wakeScheduler ?? .shared
        self.phoneControl = phoneControl ?? .shared
        self.recipeStoreBaseDirectory = recipeStoreBaseDirectory
        let resolvedRecipeRegistry = recipeRegistry
            ?? recipeStoreBaseDirectory.map(IOSDynamicToolRegistry.init(baseDirectory:))
            ?? .shared
        self.recipeRegistry = resolvedRecipeRegistry
        let resolvedRecipeBaseDirectory = recipeStoreBaseDirectory
            ?? (try? FileManager.default.url(
                for: .documentDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            ))
            ?? FileManager.default.temporaryDirectory
        self.recipeToolService = IOSRecipeToolService(
            workspaceStore: workspaceStore,
            recipeStore: IOSRecipeFileStore(
                baseDirectory: resolvedRecipeBaseDirectory,
                fileManager: .default
            ),
            catalog: { resolvedRecipeRegistry.currentSnapshot?.entry(for: $0) ?? IOSRecipePrimitiveCatalog.catalogEntry(for: $0) },
            refreshRegistry: {
                await resolvedRecipeRegistry.refresh()
            }
        )
        self.pluginToolService = IOSPluginToolService(
            workspaceStore: workspaceStore,
            pluginStore: IOSPluginFileStore(
                baseDirectory: resolvedRecipeBaseDirectory,
                fileManager: .default
            ),
            refreshRegistry: {
                await resolvedRecipeRegistry.refresh()
            },
            historyStore: conversationStoreProvider,
            onPluginEvent: { [observabilityStore] pluginId, outcome, code in
                observabilityStore.recordEvent(
                    kind: .plugin,
                    target: pluginId,
                    outcome: outcome,
                    code: code
                )
            }
        )
        self.soulPreviousStore = soulPreviousStore ?? IOSSoulPreviousStore()
        self.mcpImportClientFactory = mcpImportClientFactory
        self.autoApprovalGate = autoApprovalGate ?? .shared
    }

    /// 把只读 preview 对应的 CAS 上下文交给 Coordinator 的 pending MCP 槽。
    /// 取走即删除，避免批准恢复时重复消费同一个候选。
    func takePreparedSkillImportForApproval(toolCallId: String) -> IOSPreparedSkillImport? {
        dynamicToolLifecycle.takePreparedSkillImport(toolCallId: toolCallId)
    }

    func discardPreparedSkillImportForApproval(toolCallId: String) {
        dynamicToolLifecycle.discardPreparedImports(toolCallId: toolCallId)
    }

    func discardPreparedThemeImport() {
        themePackToolService.discardPreparedImport()
    }

    func takePreparedSoulImportForApproval(toolCallId: String) -> IOSPreparedSoulImport? {
        dynamicToolLifecycle.takePreparedSoulImport(toolCallId: toolCallId)
    }

    func takePreparedMcpImportForApproval(toolCallId: String) -> IOSPreparedMcpImport? {
        dynamicToolLifecycle.takePreparedMcpImport(toolCallId: toolCallId)
    }

    /// Wave B2: `recipe_import` 的批准上下文（与 skill_import 同模式）。
    func takePreparedRecipeImportForApproval(toolCallId: String) -> IOSPreparedRecipeImport? {
        recipeExecution.takePreparedImport(toolCallId: toolCallId)
    }

    func discardPreparedRecipeImportForApproval(toolCallId: String) {
        recipeExecution.discardPreparedImport(toolCallId: toolCallId)
        pluginExecution.discardPreparedImport(toolCallId: toolCallId)
    }

    func takePreparedPluginImportForApproval(toolCallId: String) -> IOSPreparedPluginImport? {
        pluginExecution.takePreparedImport(toolCallId: toolCallId)
    }

    func takePreparedPluginInvocationForApproval(toolCallId: String) -> IOSPreparedPluginInvocation? {
        pluginExecution.takePreparedInvocation(toolCallId: toolCallId)
    }

    func discardPreparedPluginInvocationForApproval(toolCallId: String) {
        pluginExecution.discardPreparedInvocation(toolCallId: toolCallId)
    }

    func takePreparedRecipeExecution(toolCallId: String) -> IOSRecipeExecutionState? {
        recipeExecution.takePreparedExecution(toolCallId: toolCallId)
    }

    func discardPreparedRecipeExecution(toolCallId: String) {
        recipeExecution.discardPreparedExecution(toolCallId: toolCallId)
    }

    func finishPluginInvocationApproval(
        pending: ChatPendingToolApproval,
        allow: Bool,
        prepared: IOSPreparedPluginInvocation?,
        toolExposureBridge: IosToolExposureBridge?
    ) async -> [UIMessage] {
        await pluginExecution.finishPluginInvocationApproval(
            pending: pending, allow: allow, prepared: prepared, toolExposureBridge: toolExposureBridge
        )
    }

    func finishPluginImportApproval(
        pending: ChatPendingToolApproval,
        allow: Bool,
        prepared: IOSPreparedPluginImport?
    ) async -> [UIMessage] {
        await pluginExecution.finishPluginImportApproval(pending: pending, allow: allow, prepared: prepared)
    }

    func finishRecipeStepApproval(
        pending: ChatPendingToolApproval,
        allow: Bool,
        executionContext: IOSRecipeExecutionState?,
        toolExposureBridge: IosToolExposureBridge?
    ) async -> RecipeApprovalFinishResult {
        await recipeExecution.finishRecipeStepApproval(
            pending: pending, allow: allow, executionContext: executionContext,
            toolExposureBridge: toolExposureBridge
        )
    }

    func finishRecipeImportApproval(
        pending: ChatPendingToolApproval,
        allow: Bool,
        prepared: IOSPreparedRecipeImport?
    ) async -> [UIMessage] {
        await recipeExecution.finishRecipeImportApproval(pending: pending, allow: allow, prepared: prepared)
    }

    func isPluginOutcomeUnknown(in messages: [UIMessage], toolCallId: String) -> Bool {
        pluginExecution.isPluginOutcomeUnknown(in: messages, toolCallId: toolCallId)
    }

    func nextPendingToolCall(
        in messages: [UIMessage],
        availableToolNames: Set<String>
    ) -> ChatPendingToolCall? {
        // tool_search runs first: it changes which tools the NEXT round declares,
        // so its result should reach the model before any other pending call.
        if let toolCall = pendingToolSearchToolCall(in: messages, availableToolNames: availableToolNames) {
            return ChatPendingToolCall(kind: .toolSearch, toolCall: toolCall)
        }
        if let toolCall = pendingSearchToolCall(in: messages, availableToolNames: availableToolNames) {
            return ChatPendingToolCall(kind: .search, toolCall: toolCall)
        }
        if let toolCall = pendingWorkspaceToolCall(in: messages, availableToolNames: availableToolNames) {
            return ChatPendingToolCall(kind: .workspace, toolCall: toolCall)
        }
        if let toolCall = pendingIshToolCall(in: messages, availableToolNames: availableToolNames) {
            return ChatPendingToolCall(kind: .ish, toolCall: toolCall)
        }
        if let toolCall = pendingWebMountToolCall(in: messages, availableToolNames: availableToolNames) {
            return ChatPendingToolCall(kind: .webMount, toolCall: toolCall)
        }
        if let toolCall = pendingMemoryToolCall(in: messages, availableToolNames: availableToolNames) {
            return ChatPendingToolCall(kind: .memory, toolCall: toolCall)
        }
        if let toolCall = pendingImageToolCall(in: messages, availableToolNames: availableToolNames) {
            return ChatPendingToolCall(kind: .image, toolCall: toolCall)
        }
        if let toolCall = pendingAskUserToolCall(in: messages, availableToolNames: availableToolNames) {
            return ChatPendingToolCall(kind: .askUser, toolCall: toolCall)
        }
        if let toolCall = pendingSessionReadToolCall(in: messages, availableToolNames: availableToolNames) {
            return ChatPendingToolCall(kind: .sessionRead, toolCall: toolCall)
        }
        if let toolCall = pendingRuntimeStatusToolCall(in: messages, availableToolNames: availableToolNames) {
            return ChatPendingToolCall(kind: .runtimeStatus, toolCall: toolCall)
        }
        if let toolCall = pendingAdvancedToolCall(in: messages, availableToolNames: availableToolNames) {
            return ChatPendingToolCall(kind: .advanced, toolCall: toolCall)
        }
        return nil
    }

    func hasUnresolvedToolCall(in messages: [UIMessage]) -> Bool {
        unresolvedToolCall(in: messages) != nil
    }

    func execute(
        _ pendingToolCall: ChatPendingToolCall,
        context: ChatPendingToolApproval,
        toolExposureBridge: IosToolExposureBridge? = nil,
        nestedToolRunner: IosExecNestedToolRunner? = nil,
        recipeCatalogSnapshot: IOSDynamicToolCatalogSnapshot? = nil
    ) async -> ChatToolRuntimeResult {
        let executionPolicy = context.executionPolicy ?? IOSExecutionPolicyContext.snapshot
        return await IOSExecutionPolicyContext.$snapshot.withValue(executionPolicy) {
            await executeWithCurrentExecutionPolicy(
                pendingToolCall,
                context: context,
                toolExposureBridge: toolExposureBridge,
                nestedToolRunner: nestedToolRunner,
                recipeCatalogSnapshot: recipeCatalogSnapshot
            )
        }
    }

    private func executeWithCurrentExecutionPolicy(
        _ pendingToolCall: ChatPendingToolCall,
        context: ChatPendingToolApproval,
        toolExposureBridge: IosToolExposureBridge?,
        nestedToolRunner: IosExecNestedToolRunner?,
        recipeCatalogSnapshot: IOSDynamicToolCatalogSnapshot?
    ) async -> ChatToolRuntimeResult {
        // I-2 fail-closed: gate every kind on the same check before it reaches its
        // own dispatch* function, all of which read `context.toolCall.input`
        // directly. A gateway that double-writes a call, truncates one mid
        // argument, or a model that emits bare non-JSON text must not run with
        // silently wrong (not absent) arguments — see `parseInputStrict()`. This
        // does not execute the tool; it resolves it in place with a structured
        // error and lets the existing resume path hand that back to the model.
        let startedAt = Date()
        if let invalid = context.toolCall.parseInputStrict() as? ToolInputParse.Invalid {
            let outputText = ChatToolOutputFormatter.toolArgumentsInvalidJSON(
                toolName: context.toolCall.toolName,
                message: IOSSecretArgumentRedaction.needsRedaction(context.toolCall.toolName) ? "敏感工具参数不是有效的 JSON。" : invalid.message,
                rawPrefix: IOSSecretArgumentRedaction.needsRedaction(context.toolCall.toolName) ? "[redacted]" : invalid.rawPrefix
            )
            recordToolExecutionMetadata(
                runId: context.runId,
                toolCall: context.toolCall,
                outputText: outputText,
                statusOverride: .failed,
                errorCodeOverride: "invalid_args",
                durationMs: max(0, Int((Date().timeIntervalSince(startedAt) * 1_000).rounded()))
            )
            let resolvedMessages = messagesByFinishingToolCall(
                context.toolCall,
                outputText: outputText,
                in: context.baseMessages
            )
            return .completed(resolvedMessages)
        }
        let runtimeResult: ChatToolRuntimeResult
        if await shouldTightenAutoApproval(pendingToolCall, context: context, toolExposureBridge: toolExposureBridge),
           let tightened = (IOSExecutionPolicyContext.snapshot ?? localToolExecutor?.executionPolicySnapshot(
               execJavaScriptEnabled: effectiveExecJavaScriptEnabled,
               webSearchEnabled: effectiveWebSearchEnabled
           ))?.withoutAutoApprove() {
            runtimeResult = await IOSExecutionPolicyContext.$snapshot.withValue(tightened) {
                await dispatchPendingToolCall(
                    pendingToolCall,
                    context: context,
                    toolExposureBridge: toolExposureBridge,
                    nestedToolRunner: nestedToolRunner,
                    recipeCatalogSnapshot: recipeCatalogSnapshot
                )
            }
        } else {
            runtimeResult = await dispatchPendingToolCall(
                pendingToolCall,
                context: context,
                toolExposureBridge: toolExposureBridge,
                nestedToolRunner: nestedToolRunner,
                recipeCatalogSnapshot: recipeCatalogSnapshot
            )
        }
        let durationMs = max(0, Int((Date().timeIntervalSince(startedAt) * 1_000).rounded()))
        let pluginReadOnlyOverride: Bool? = recipeCatalogSnapshot?.recipeTools
            .first(where: { $0.toolId == context.toolCall.toolName })
            .map {
                $0.effectClassRawValue == IOSToolEffectClass.pure.rawValue
                    || $0.effectClassRawValue == IOSToolEffectClass.networkRead.rawValue
            }
        switch runtimeResult {
        case .completed(let messages):
            let outputText = Self.extractedToolOutputText(for: context.toolCall.toolCallId, in: messages)
            recordToolExecutionMetadata(
                runId: context.runId,
                toolCall: context.toolCall,
                outputText: outputText,
                durationMs: durationMs,
                isReadOnlyOverride: pluginReadOnlyOverride
            )
        case .outcomeUnknown(let messages):
            let outputText = Self.extractedToolOutputText(for: context.toolCall.toolCallId, in: messages)
            recordToolExecutionMetadata(
                runId: context.runId,
                toolCall: context.toolCall,
                outputText: outputText,
                statusOverride: .failed,
                errorCodeOverride: "outcome_unknown",
                durationMs: durationMs,
                isReadOnlyOverride: pluginReadOnlyOverride
            )
            observabilityStore.recordEvent(
                kind: .lifecycle,
                target: context.toolCall.toolName,
                outcome: "outcome_unknown",
                code: "outcome_unknown"
            )
        case .durabilityFailure:
            recordToolExecutionMetadata(
                runId: context.runId,
                toolCall: context.toolCall,
                outputText: nil,
                statusOverride: .failed,
                errorCodeOverride: "durability_failure",
                durationMs: durationMs,
                isReadOnlyOverride: pluginReadOnlyOverride
            )
        case .waitingForApproval:
            observabilityStore.recordEvent(
                kind: .lifecycle,
                target: context.toolCall.toolName,
                outcome: "paused",
                code: "approval_required"
            )
        }
        return runtimeResult
    }

    /// Jev 自动批准复核（前台入口）：只看可能弹出审批卡的工具类别。
    func shouldTightenAutoApproval(
        _ pendingToolCall: ChatPendingToolCall,
        context: ChatPendingToolApproval,
        toolExposureBridge: IosToolExposureBridge?
    ) async -> Bool {
        switch pendingToolCall.kind {
        case .ish, .workspace, .webMount, .advanced, .search, .memory: break
        default: return false
        }
        return await shouldTightenAutoApproval(
            toolCall: context.toolCall,
            recentUserTexts: context.recentUserTexts
                ?? context.baseMessages.filter { $0.role == MessageRole.user }.suffix(3).map { $0.toText() },
            runId: context.runId,
            conversationId: context.conversationId,
            toolExposureBridge: toolExposureBridge
        )
    }

    /// 自动批准生效时，非低风险调用经 Jev 判定高风险则改为人工审批（前台与后台共用）。
    func hasAutoApprovalPolicy(for toolCall: UIMessagePart.Tool) -> Bool {
        // SSH profile 写：高风险自动批准是最终裁定，不交给 Jev 复核。
        // （普通自动批准不放行这一层已在审批分支里拦下。）
        let isCredentialWrite = IOSSecretArgumentRedaction.carriesCredential(toolCall.toolName)
        if isCredentialWrite { return effectiveHighRiskAutoApproveEnabled }
        let toolName = toolCall.toolName
        if IOSNearbyTools.names.contains(toolName) {
            return !nearbyNeedsApproval(toolName, input: toolCall.input)
        }
        if IOSMiniAppTools.names.contains(toolName) {
            return IOSMiniAppTools.writes.contains(toolName) && !needsMiniAppApproval(toolName)
        }
        if isMcpNetworkTool(toolName) || toolName == "mcp_import_from_skill" {
            return shouldAutoApproveMcpTool()
        }
        if IOSAppleAgentToolCatalog.approvalRequiredToolNames.contains(toolName) {
            return shouldAutoApproveAppleTool(toolName)
        }
        if IOSPluginToolCatalog.highRiskToolNames.contains(toolName) {
            return effectiveHighRiskAutoApproveEnabled
        }
        // Terminal job tools can resolve to a different capability from their
        // static declaration. Use the same resolver as the local executor.
        let capabilityId = localToolExecutor?.terminalApprovalCapabilityId(
            toolName: toolCall.toolName, input: toolCall.input
        ) ?? IOSCapabilityRegistry.capability(forToolName: toolCall.toolName)?.id
        let capability = capabilityId.flatMap { id in
            IOSCapabilityRegistry.capabilities.first { $0.id == id }
        }
        let policy = capability.map(permissionPolicy)
        if toolName == "memory_tool" {
            return IOSMemoryToolExecutor.requiresWriteApproval(input: toolCall.input)
                && shouldAutoApprove(tier: .l2HighRiskExternal, policy: policy)
        }
        guard policy != .disabled else { return false }
        return effectiveGlobalAutoApproveEnabled || effectiveHighRiskAutoApproveEnabled
            || policy == .autoApprove || policy == .autoApproveHighRisk
    }

    /// Jev 智能风控拦截（`autoApprovalGate`）：默认关闭，完全托管下零打扰。
    /// 仅当用户在「连接与权限」或快速判断模型设置中手动开启后才介入复核，
    /// 命中高风险时转为人工审批并在审批卡上清晰说明原因。
    func shouldTightenAutoApproval(
        toolCall: UIMessagePart.Tool,
        recentUserTexts: [String],
        runId: String,
        conversationId: KotlinUuid?,
        toolExposureBridge: IosToolExposureBridge?
    ) async -> Bool {
        // SSH profile 写：高风险自动批准 = 直接放行（不送 Jev）；未开启 = 直接弹卡
        // （也不送 Jev，避免白白花一次外部复核）。只看开关，不看该能力自身的 policy。
        if IOSSecretArgumentRedaction.carriesCredential(toolCall.toolName) { return false }
        // 卡片授权只适用于匹配的终端能力或运行。禁用策略和主机信任仍由执行器检查。
        let name = toolCall.toolName
        if isIshAutoApproved(toolName: name, input: toolCall.input, runId: runId, conversationId: conversationId) {
            return false
        }
        if IOSTaintEgressGate.requiresHumanApproval, enforcesTaintProtection, hasAutoApprovalPolicy(for: toolCall) {
            autoApprovalGate.recordEscalation(
                [IOSTaintEgressGate.reasonLabel],
                requestId: ChatToolCallParsing.requestId(for: toolCall)
            )
            return true
        }
        guard sharedSettings.jevSettings.effectiveMode(for: .autoApprovalGate) != .off,
              hasAutoApprovalPolicy(for: toolCall) else { return false }
        // 只读检索、编排/交互类工具（无审批分支，收紧快照还会传给子运行）、
        // 已获会话/运行级授权的终端调用不复核。
        guard !IOSToolApprovalPolicyResolver.l3HumanInteractionToolNames.contains(name),
              !IOSAppleAgentToolCatalog.pickerToolNames.contains(name),
              name != "memory_tool" || AmberHubStore.shared.allowsGlobalMemory(conversationId: conversationId?.toHexDashString()),
              !IOSJevContextSelectionService.isRereadableTool(name),
              !Self.execNestedToolExclusions.contains(name)
        else { return false }
        // 送审的参数必须脱敏：API key / 密码 / 私钥不得发给外部判定模型。
        let redactedInput: String
        if IOSNearbyTools.names.contains(name) {
            redactedInput = IOSSecretArgumentRedaction.redactedArgumentsJSON(toolCall.input)
        } else if IOSProviderConfigToolCatalog.toolNames.contains(name) {
            redactedInput = IOSProviderConfigToolCatalog.redactedArgumentsJSON(toolCall.input)
        } else if IOSMiniAppTools.names.contains(name) {
            let fields = ChatToolCallParsing.jsonObject(toolCall.input) ?? [:]
            redactedInput = IOSWorkspaceStore.json(fields.filter { $0.key != "output" && $0.key != "value" })
        } else {
            redactedInput = toolCall.input
        }
        let facts = IOSJevApprovalTriageService.StaticFacts.registeredTool(
            metadataJSON: toolExposureBridge?.approvalTriageFactsJsonForInvocation(
                toolName: name,
                argumentsJson: redactedInput
            )
        )
        guard !IOSJevAutoApprovalGate.isStaticallyLowRisk(facts) else { return false }
        return await autoApprovalGate.shouldEscalate(
            requestId: ChatToolCallParsing.requestId(for: toolCall),
            toolName: name,
            argumentsJSON: redactedInput,
            recentUserTexts: recentUserTexts,
            runKey: runId
        )
    }

    private func dispatchPendingToolCall(
        _ pendingToolCall: ChatPendingToolCall,
        context: ChatPendingToolApproval,
        toolExposureBridge: IosToolExposureBridge?,
        nestedToolRunner: IosExecNestedToolRunner?,
        recipeCatalogSnapshot: IOSDynamicToolCatalogSnapshot?
    ) async -> ChatToolRuntimeResult {
        do {
            let scope = try IOSBlockCall.scope(name: context.toolCall.toolName, bridge: toolExposureBridge,
                                               runner: nestedToolRunner, snapshot: recipeCatalogSnapshot)
            return await IOSBlockCall.$current.withValue(scope) {
                await dispatchScopedToolCall(pendingToolCall, context: context, toolExposureBridge: toolExposureBridge,
                                             nestedToolRunner: nestedToolRunner, recipeCatalogSnapshot: scope.snapshot)
            }
        } catch {
            return .completed(messagesByFinishingToolCall(context.toolCall,
                outputText: IOSBlockCall.failure(error.localizedDescription), in: context.baseMessages))
        }
    }

    private func dispatchScopedToolCall(
        _ pendingToolCall: ChatPendingToolCall,
        context: ChatPendingToolApproval,
        toolExposureBridge: IosToolExposureBridge?,
        nestedToolRunner: IosExecNestedToolRunner?,
        recipeCatalogSnapshot: IOSDynamicToolCatalogSnapshot?
    ) async -> ChatToolRuntimeResult {
        switch pendingToolCall.kind {
        case .toolSearch:
            return await executeToolSearchToolCall(context, toolExposureBridge: toolExposureBridge)
        case .search:
            return await executeSearchToolCall(context)
        case .workspace:
            return await executeWorkspaceToolCall(context)
        case .ish:
            return await executeIshToolCall(context)
        case .webMount:
            return await executeWebMountToolCall(context)
        case .memory:
            return executeMemoryToolCall(context)
        case .image:
            return await executeImageToolCall(context)
        case .askUser:
            return executeAskUserToolCall(context)
        case .sessionRead:
            return await executeSessionReadToolCall(context)
        case .runtimeStatus:
            return executeRuntimeStatusToolCall(context, toolExposureBridge: toolExposureBridge)
        case .advanced:
            return await executeAdvancedToolCall(
                context,
                nestedTools: Self.execNestedToolsBridge(
                    toolExposureBridge: toolExposureBridge,
                    nestedToolRunner: nestedToolRunner
                ),
                toolExposureBridge: toolExposureBridge,
                recipeCatalogSnapshot: recipeCatalogSnapshot
            )
        }
    }
    func unresolvedToolCall(in messages: [UIMessage]) -> UIMessagePart.Tool? {
        for message in messages.reversed() where message.role == MessageRole.assistant {
            if let toolCall = message.parts.compactMap({ $0 as? UIMessagePart.Tool })
                .first(where: { $0.output.isEmpty }) {
                return toolCall
            }
        }
        return nil
    }

    private func pendingToolSearchToolCall(
        in messages: [UIMessage],
        availableToolNames: Set<String>
    ) -> UIMessagePart.Tool? {
        // M5: tools_list 与 tool_search 同属本地目录调用（发现引导同一路径）。
        let localDiscoveryNames: Set<String> = ["tool_search", "tools_list"]
        for message in messages.reversed() where message.role == MessageRole.assistant {
            if let toolCall = message.parts.compactMap({ $0 as? UIMessagePart.Tool })
                .first(where: {
                    localDiscoveryNames.contains($0.toolName)
                        && availableToolNames.contains($0.toolName)
                        && $0.output.isEmpty
                }) {
                return toolCall
            }
        }
        return nil
    }

    private func pendingSearchToolCall(
        in messages: [UIMessage],
        availableToolNames: Set<String>
    ) -> UIMessagePart.Tool? {
        for message in messages.reversed() where message.role == MessageRole.assistant {
            if let toolCall = message.parts.compactMap({ $0 as? UIMessagePart.Tool })
                .first(where: {
                    IOSSearchExecutor.supportedToolNames.contains($0.toolName)
                        && availableToolNames.contains($0.toolName)
                        && $0.output.isEmpty
                }) {
                return toolCall
            }
        }
        return nil
    }

    private func pendingWorkspaceToolCall(
        in messages: [UIMessage],
        availableToolNames: Set<String>
    ) -> UIMessagePart.Tool? {
        guard localToolExecutor != nil else { return nil }
        for message in messages.reversed() where message.role == MessageRole.assistant {
            if let toolCall = message.parts.compactMap({ $0 as? UIMessagePart.Tool })
                .first(where: {
                    IOSWorkspaceToolCatalog.supportedToolNames.contains($0.toolName)
                        && availableToolNames.contains($0.toolName)
                        && $0.output.isEmpty
                }) {
                return toolCall
            }
        }
        return nil
    }

    private func pendingIshToolCall(
        in messages: [UIMessage],
        availableToolNames: Set<String>
    ) -> UIMessagePart.Tool? {
        guard localToolExecutor != nil else { return nil }
        for message in messages.reversed() where message.role == MessageRole.assistant {
            if let toolCall = message.parts.compactMap({ $0 as? UIMessagePart.Tool })
                .first(where: {
                    IOSAgentTerminalToolCatalog.supportedToolNames.contains($0.toolName)
                        && availableToolNames.contains($0.toolName)
                        && $0.output.isEmpty
                }) {
                return toolCall
            }
        }
        return nil
    }

    private func pendingWebMountToolCall(
        in messages: [UIMessage],
        availableToolNames: Set<String>
    ) -> UIMessagePart.Tool? {
        guard isWebMountRuntimeEnabled else { return nil }
        let webMountNames = IOSWebMountToolCatalog.supportedToolNames
            .union(IOSWebMountToolCatalog.unsupportedToolNames)
        for message in messages.reversed() where message.role == MessageRole.assistant {
            if let toolCall = message.parts.compactMap({ $0 as? UIMessagePart.Tool })
                .first(where: {
                    webMountNames.contains($0.toolName)
                        && availableToolNames.contains($0.toolName)
                        && $0.output.isEmpty
                }) {
                return toolCall
            }
        }
        return nil
    }

    private func pendingMemoryToolCall(
        in messages: [UIMessage],
        availableToolNames: Set<String>
    ) -> UIMessagePart.Tool? {
        for message in messages.reversed() where message.role == MessageRole.assistant {
            if let toolCall = message.parts.compactMap({ $0 as? UIMessagePart.Tool })
                .first(where: {
                    $0.toolName == "memory_tool"
                        && availableToolNames.contains($0.toolName)
                        && $0.output.isEmpty
                }) {
                return toolCall
            }
        }
        return nil
    }

    private func pendingImageToolCall(
        in messages: [UIMessage],
        availableToolNames: Set<String>
    ) -> UIMessagePart.Tool? {
        for message in messages.reversed() where message.role == MessageRole.assistant {
            if let toolCall = message.parts.compactMap({ $0 as? UIMessagePart.Tool })
                .first(where: {
                    $0.toolName == "generate_image"
                        && availableToolNames.contains($0.toolName)
                        && $0.output.isEmpty
                }) {
                return toolCall
            }
        }
        return nil
    }

    /// Resolve the designated image-generation model (Settings.imageGenerationModelId) to
    /// its modelId + provider apiKey/baseURL. Returns nil when no usable image model is set,
    /// which gates the generate_image tool off (image generation disabled).
    func resolvedImageGenerationConfig() -> (modelId: String, apiKey: String, baseURL: String)? {
        let snap = sharedSettings.snapshot
        guard let model = snap.findModelById(uuid: snap.imageGenerationModelId),
              let provider = ChatProviderConfiguration.provider(for: model, providers: snap.providers) else {
            return nil
        }
        let apiKey = ChatProviderConfiguration.apiKey(of: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        let baseURL = ChatProviderConfiguration.baseURL(of: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty, !baseURL.isEmpty else { return nil }
        return (model.modelId, apiKey, baseURL)
    }

    /// Keep the chosen image model separate from the account's chat router.
    func codexImageConfig() -> ChatCodexImageConfig {
        let snap = sharedSettings.snapshot
        guard let model = snap.findModelById(uuid: snap.imageGenerationModelId),
              let provider = ChatProviderConfiguration.provider(for: model, providers: snap.providers) as? ProviderSetting.OpenAI,
              provider.authMode == OpenAIAuthMode.codexOauth else {
            return .notSelected
        }
        let providerId = provider.id.description()
        guard IOSCodexAuthStore.load(providerId: providerId) != nil else { return .notSignedIn }
        let chatModel = snap.getCurrentChatModel()
        let preferred = chatModel.flatMap { chat in
            ChatProviderConfiguration.provider(for: chat, providers: snap.providers)?.id == provider.id
                ? chat.modelId : nil
        }
        return .signedIn(providerId: providerId, modelId: model.modelId, preferredRoutingModelID: preferred)
    }

    private func pendingAskUserToolCall(
        in messages: [UIMessage],
        availableToolNames: Set<String>
    ) -> UIMessagePart.Tool? {
        for message in messages.reversed() where message.role == MessageRole.assistant {
            if let toolCall = message.parts.compactMap({ $0 as? UIMessagePart.Tool })
                .first(where: {
                    $0.toolName == "ask_user"
                        && availableToolNames.contains($0.toolName)
                        && $0.output.isEmpty
                }) {
                return toolCall
            }
        }
        return nil
    }

    private func executeAskUserToolCall(_ pending: ChatPendingToolApproval) -> ChatToolRuntimeResult {
        if let request = ChatToolApprovalRequestBuilder.askUser(for: pending.toolCall) {
            return .waitingForApproval(.askUser(request))
        }
        return .completed(messagesByFinishingToolCall(
            pending.toolCall,
            outputText: #"{"error":"ask_user requires a non-empty question."}"#,
            in: pending.baseMessages
        ))
    }

    /// 跨会话读取工具（session_search/session_read）的待执行检测。只识别
    /// 可见且 output 为空的调用（照 pendingAskUserToolCall 模式）。
    private func pendingAdvancedToolCall(
        in messages: [UIMessage],
        availableToolNames: Set<String>
    ) -> UIMessagePart.Tool? {
        var advancedNames = IOSRecipePrimitiveCatalog.advancedNames
        // P3-a: exec 仅开关开时存在执行路径；关时零痕迹——模型调用 exec 走
        // 未知名硬失败语义（与声明侧 gate 同源：settingsStore.execJavaScriptEnabled）。
        // P3-c: wait 与 exec 同开关（cell 生命周期续取，无独立设置项）。
        if effectiveExecJavaScriptEnabled {
            advancedNames.insert("exec")
            advancedNames.insert("wait")
        }
        for message in messages.reversed() where message.role == MessageRole.assistant {
            if let toolCall = message.parts.compactMap({ $0 as? UIMessagePart.Tool })
                .first(where: {
                    (advancedNames.contains($0.toolName)
                        || ToolKt.isExpandedMcpToolName(name: $0.toolName)
                        // Wave B2: `recipe__*` 通用路由——与 mcp__* 同模式，
                        // 命中后下一轮才可执行（声明与执行同 snapshot，§16.1）。
                        || IOSDynamicToolRegistry.isDynamicWorkflowToolName($0.toolName))
                        && availableToolNames.contains($0.toolName)
                        && $0.output.isEmpty
                }) {
                return toolCall
            }
        }
        return nil
    }

    /// P0-a: `tool_search`/`tools_list` are pure local discovery calls — no
    /// approval; `tools_list` has no network either. `tool_search` runs through
    /// the KMP bridge (parses query/category/limit, searches the full
    /// declaration catalog, feeds `expanded_tools` back into the run exposure
    /// state so hits become callable on the NEXT round); `tools_list` returns
    /// the full catalog {name, description} list from the same bridge (M5).
    /// Jev Phase 1: tool_search 可选走语义发现服务（off 零网络；shadow 只观测；
    /// active 应用排序，失败回退原搜索）。tools_list 永远直连 bridge。
    private func executeToolSearchToolCall(
        _ pending: ChatPendingToolApproval,
        toolExposureBridge: IosToolExposureBridge?
    ) async -> ChatToolRuntimeResult {
        let resultText: String
        if pending.toolCall.toolName == "tools_list" {
            guard let bridge = toolExposureBridge else {
                return .completed(messagesByFinishingToolCall(
                    pending.toolCall,
                    outputText: ChatToolOutputFormatter.toolFailureJSON(
                        toolName: pending.toolCall.toolName,
                        reason: "tools_list 当前不可用。"
                    ),
                    in: pending.baseMessages
                ))
            }
            resultText = bridge.executeToolsList()
        } else {
            resultText = await IOSJevToolDiscoveryService.execute(
                argumentsJson: pending.toolCall.input,
                selectedTaskText: pending.baseMessages.reversed().first(where: { $0.role == MessageRole.user })?.toText() ?? "",
                bridge: toolExposureBridge,
                identity: IOSJevToolDiscoveryService.RunIdentity(
                    runId: pending.runId,
                    turnBudgetKey: IOSJevToolDiscoveryService.turnBudgetKey(runId: pending.runId),
                    trackNextForegroundStep: true
                )
            )
        }
        return .completed(messagesByFinishingToolCall(
            pending.toolCall,
            outputText: resultText,
            in: pending.baseMessages
        ))
    }

    func toolCall(name: String, input: String) -> UIMessagePart.Tool {
        UIMessagePart.Tool(
            toolCallId: "subagent-\(name)-\(chatInputDigest(for: input))",
            toolName: name,
            input: input,
            output: [],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
    }

    /// All user approval-card finish paths funnel their audit record here
    /// (memory/search/webMount/ish/MCP/council). `isUserDecision` is false
    /// only for policy-level denials (e.g. a disabled capability rejecting a
    /// model call), which are not user signals and must not surface as
    /// `approvalDenied` evidence.
    func recordToolApproval(
        capabilityId: String,
        toolCall: UIMessagePart.Tool,
        action: IOSToolApprovalAction,
        reason: String,
        runId: String,
        executionPolicy: IOSExecutionPolicySnapshot? = nil,
        isUserDecision: Bool = true,
        conversationId: KotlinUuid? = nil
    ) {
        let policy = executionPolicy ?? IOSExecutionPolicyContext.snapshot
        if let localToolExecutor {
            let request = localToolExecutor.executionRequest(
                toolName: toolCall.toolName,
                operation: toolCall.input,
                isUserInitiated: true,
                runId: runId,
                conversationId: conversationId?.toHexDashString() ?? "",
                executionPolicy: policy
            )
            localToolExecutor.recordApproval(
                capabilityId: capabilityId,
                toolName: toolCall.toolName,
                action: action,
                reason: reason,
                runId: runId,
                scopeDigest: request.scopeDigest,
                payloadDigest: request.payloadDigest,
                policyDigest: policy?.digest
            )
        }
        observabilityStore.recordEvent(
            kind: .approval,
            target: toolCall.toolName,
            outcome: action == .allowed ? "approved" : "denied",
            code: isUserDecision ? nil : "policy"
        )
        if action == .denied, isUserDecision {
            recordApprovalDeniedInLedger(
                runId: runId,
                toolCall: toolCall,
                reason: reason,
                capabilityId: capabilityId
            )
        }
    }

    func recordToolExecutionMetadata(
        runId: String,
        toolCall: UIMessagePart.Tool,
        outputText: String?,
        statusOverride: IOSObservabilityExecutionStatus? = nil,
        errorCodeOverride: String? = nil,
        durationMs: Int,
        isReadOnlyOverride: Bool? = nil
    ) {
        observabilityStore.recordExecution(
            runId: runId, callId: toolCall.toolCallId, toolName: toolCall.toolName,
            argumentsJSON: toolCall.input, outputText: outputText,
            status: statusOverride, durationMs: durationMs, errorCode: errorCodeOverride,
            isReadOnlyOverride: isReadOnlyOverride
        )
    }

    static func extractedToolOutputText(for toolCallId: String, in messages: [UIMessage]) -> String? {
        for message in messages.reversed() where message.role == MessageRole.assistant {
            for case let tool as UIMessagePart.Tool in message.parts where tool.toolCallId == toolCallId {
                let text = tool.output.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined()
                return text.isEmpty ? nil : text
            }
        }
        return nil
    }

    /// §15 Phase 0 (§11.1): a user denial of an approval card is a required
    /// evolution evidence source. Writes the ledger's `approval_denied` event
    /// (best-effort, same tier as Finished — the decision is already final in
    /// the approval UI; a failed write only loses attribution). Fire-and-forget
    /// so sync finish paths (memory) do not gain an await.
    private func recordApprovalDeniedInLedger(
        runId: String,
        toolCall: UIMessagePart.Tool,
        reason: String,
        capabilityId: String?
    ) {
        guard let ledger else { return }
        Task { [ledger] in
            await ledger.recordApprovalDenied(
                runId: runId,
                toolCallId: toolCall.toolCallId,
                toolName: toolCall.toolName,
                reason: reason,
                capabilityId: capabilityId
            )
        }
    }

    func messagesByFinishingToolCall(
        _ targetToolCall: UIMessagePart.Tool,
        outputParts: [UIMessagePart],
        in messages: [UIMessage],
        contextWindowTokens: Int? = nil,
        usedContextTokens: Int = 0
    ) -> [UIMessage] {
        var didFinishToolCall = false
        let resolvedWindow: Int?
        if let contextWindowTokens {
            resolvedWindow = contextWindowTokens
        } else if let currentModel = sharedSettings.snapshot.getCurrentChatModel() {
            resolvedWindow = ChatContextSnapshot.resolvedContextWindowTokens(
                modelWindow: currentModel.contextWindowTokens.map { Int(truncating: $0) },
                modelId: currentModel.modelId
            )
        } else {
            resolvedWindow = nil
        }

        return messages.map { message in
            guard message.role == MessageRole.assistant else { return message }
            var didChangeMessage = false
            let parts = message.parts.map { part -> UIMessagePart in
                guard !didFinishToolCall,
                      let toolPart = part as? UIMessagePart.Tool,
                      chatToolCallKey(toolPart) == chatToolCallKey(targetToolCall) else {
                    return part
                }

                didFinishToolCall = true
                didChangeMessage = true
                // Provider apply 入参可能含 api_key；SSH profile 工具可能含密码/私钥。
                // 落盘与后续轮次重传必须脱敏。
                let persistedInput: String
                if IOSProviderConfigToolCatalog.toolNames.contains(toolPart.toolName) {
                    persistedInput = IOSProviderConfigToolCatalog.redactedArgumentsJSON(toolPart.input)
                } else if IOSSSHProfileToolCatalog.contains(toolPart.toolName) {
                    persistedInput = IOSSSHProfileToolCatalog.redactedArgumentsJSON(toolPart.input)
                } else if IOSSSHKeyToolCatalog.contains(toolPart.toolName) {
                    persistedInput = IOSSSHKeyToolCatalog.redactedArgumentsJSON(toolPart.input)
                } else {
                    persistedInput = toolPart.input
                }
                // 工具输出动态收口（64K–240K）：按工具类别与模型窗口缩放；超限时将
                // 完整输出落盘至当前工作区临时产物文件并返回预览 + 读取路径指针。
                let outputBudget = IOSToolOutputLimits.maxOutputChars(
                    forToolName: toolPart.toolName,
                    contextWindowTokens: resolvedWindow,
                    usedContextTokens: usedContextTokens
                )
                return PromptTranscript.shared.doCopyTool(
                    tool: toolPart,
                    input: persistedInput,
                    output: ChatToolOutputFormatter.cappedToolOutputParts(
                        outputParts,
                        maxChars: outputBudget,
                        spill: { [workspaceStore] raw in
                            workspaceStore.saveToolOutputSpill(
                                toolName: toolPart.toolName,
                                toolCallId: toolPart.toolCallId,
                                content: raw
                            )
                        }
                    )
                )
            }

            guard didChangeMessage else { return message }
            return UIMessage(
                id: message.id,
                role: message.role,
                parts: parts,
                annotations: message.annotations,
                createdAt: message.createdAt,
                finishedAt: message.finishedAt ?? chatNowLocalDateTime(),
                modelId: message.modelId,
                usage: message.usage,
                translation: message.translation
            )
        }
    }

    func isMcpNetworkTool(_ toolName: String) -> Bool {
        toolName == "mcp_call"
            || toolName == "mcp_test"
            || ToolKt.isExpandedMcpToolName(name: toolName)
    }

    func isAdvancedToolEnabled(_ toolName: String) -> Bool {
        switch toolName {
        case let name where IOSEditableTool.names.contains(name): isCapabilityPolicyEnabled(IOSEditableTool.capability(name))
        case "mcp_list", "mcp_describe_tool", "mcp_import_from_skill":
            true
        case "phone_add_app", IOSPhoneControlToolCatalog.preflightToolName:
            true
        case let name where IOSWakeToolCatalog.toolNames.contains(name):
            true
        case let name where IOSShortcutAuthoringToolCatalog.toolNames.contains(name):
            true
        case let name where IOSShortcutRunnerToolCatalog.toolNames.contains(name):
            true
        case let name where IOSAppleAgentToolCatalog.toolNames.contains(name) || IOSNearbyTools.names.contains(name):
            IOSCapabilityRegistry.capability(forToolName: name).map { isCapabilityPolicyEnabled($0.id) } ?? false
        case "mcp_call", "mcp_test":
            isMcpNetworkAllowed()
        case let name where ToolKt.isExpandedMcpToolName(name: name):
            isMcpNetworkAllowed()
        case IOSSoulToolCatalog.toolName:
            true
        case let name where AgentSoulToolCatalog.toolNames.contains(name):
            true
        case let name where IOSMiniAppTools.names.contains(name):
            sharedSettings.agentRuntime.miniApp.enabled
        case let name where BotCollaborationToolCatalog.toolNames.contains(name):
            true
        case IOSMessageReactionToolCatalog.toolName, IOSQuoteReply.name:
            true
        case CurrentLocationTool.name:
            true
        case let name where IOSCurrentTimeToolCatalog.supportedToolNames.contains(name):
            true
        case let name where PersonalTodoToolCatalog.toolNames.contains(name):
            true
        case LeaveNoteToolCatalog.toolName:
            true
        case let name where IOSRelayToolCatalog.toolNames.contains(name):
            true
        case "skills_list", "use_skill", "skill_validate", "skill_import", "skill_enable", "skill_disable":
            true
        case let name where IOSRecipeToolCatalog.toolNames.contains(name):
            true
        case let name where IOSPluginToolCatalog.toolNames.contains(name):
            true
        case let name where IOSDynamicToolRegistry.isDynamicWorkflowToolName(name):
            true
        case "subagent_dispatch":
            isCapabilityPolicyEnabled("ios.agent.subagent_dispatch")
        case "model_council_run":
            isCapabilityPolicyEnabled("ios.agent.model_council_run")
        case "spawn_agent", "list_agents", "interrupt_agent", "send_message", "followup_task", "wait_agent":
            // P1-c/P1-d: 编排工具非常驻、不加新设置项——与 mcp 一样恒可用
            // （暴露与否由 tool_search 的 deferred 池决定）。
            true
        case let name where IOSProviderConfigToolCatalog.toolNames.contains(name):
            // Provider 配置：无独立 capability 开关；写路径靠审批 + 前台限制。
            true
        case let name where IOSThemePackToolCatalog.toolNames.contains(name):
            true
        case let name where IOSSSHProfileToolCatalog.toolNames.contains(name):
            // SSH profile 工具：无独立 capability 开关；写路径靠高风险审批 +
            // 前台限制（后台只放 ssh_profile_list）。
            true
        case let name where IOSSSHKeyToolCatalog.toolNames.contains(name):
            // SSH key 工具：无独立 capability 开关；写路径靠高风险审批 +
            // 前台限制（后台只放 ssh_key_list）。
            true
        case "exec":
            // P3-a: 与声明侧同源 gate。开关关时（理论上调用到不了这里，因为
            // pendingAdvancedToolCall 不收 exec）诚实拒绝而非静默执行。
            effectiveExecJavaScriptEnabled
        case "wait":
            // P3-c: 与 exec 同开关（cell 续取工具没有独立设置项）。
            effectiveExecJavaScriptEnabled
        default:
            false
        }
    }

    func isCapabilityPolicyEnabled(_ capabilityId: String) -> Bool {
        if let snapshot = IOSExecutionPolicyContext.snapshot,
           let capability = IOSCapabilityRegistry.capabilities.first(where: { $0.id == capabilityId }) {
            return snapshot.policy(for: capability) != .disabled
        }
        guard let localToolExecutor else { return true }
        return localToolExecutor.permissionPolicy(capabilityId: capabilityId) != .disabled
    }

    private func permissionPolicy(for capability: IOSPlatformCapability) -> IOSAgentPermissionPolicy {
        IOSExecutionPolicyContext.snapshot?.policy(for: capability)
            ?? localToolExecutor?.permissionPolicy(capabilityId: capability.id)
            ?? IOSPermissionStore.defaultPolicy(for: capability)
    }

    var requiresCouncilApproval: Bool {
        let capabilityId = "ios.agent.model_council_run"
        let policy: IOSAgentPermissionPolicy?
        if let snapshot = IOSExecutionPolicyContext.snapshot,
           let capability = IOSCapabilityRegistry.capabilities.first(where: { $0.id == capabilityId }) {
            policy = snapshot.policy(for: capability)
        } else {
            policy = localToolExecutor?.permissionPolicy(capabilityId: capabilityId)
        }
        return Self.councilRequiresApproval(
            policy: policy,
            globalAutoApprove: effectiveGlobalAutoApproveEnabled,
            highRiskAutoApprove: effectiveHighRiskAutoApproveEnabled
        )
    }

    /// 议会是"询问"类能力：任一全局自动批准开关开启时直接执行，与 Skill/MCP 配置写入同口径。
    static func councilRequiresApproval(
        policy: IOSAgentPermissionPolicy?,
        globalAutoApprove: Bool,
        highRiskAutoApprove: Bool
    ) -> Bool {
        guard let policy, !globalAutoApprove, !highRiskAutoApprove else {
            return false
        }
        return policy == .askEveryTime || policy == .allowOncePerRun
    }

}

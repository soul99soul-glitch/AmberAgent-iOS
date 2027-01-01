import Foundation
import CryptoKit
import Observation
import OSLog
import SwiftUI
@preconcurrency import Shared

extension ChatViewModel {

    func generateResponse(
        inputDigest: String,
        conversationId: KotlinUuid?,
        slotId: String = UUID().uuidString.lowercased(),
        phoneControlUserInitiated: Bool = false,
        anchorUserMessageId: String? = nil,
        allowsConcurrentBackgroundJob: Bool = false,
        personaMessage: String? = nil,
        voiceCallId: String? = nil,
        voiceInput: Bool = false,
        transientInternalUserPrompt: String? = nil,
        suppressTools: Bool = false,
        handoffAutoGreetContinuityId: String? = nil,
        roundtripReplyContext: ChatRoundtripReplyContext? = nil
    ) {
        // generateResponse 本身完全同步（kernelRunHost.start 内部再起 Task），
        // 用 begin/defer-end 包住整个函数体即测到主线程被占用的时长。
        var kickoffInterval = ChatPerfTrace.begin("GenerationKickoff")
        defer { ChatPerfTrace.end(&kickoffInterval) }
        let targetConversationId = conversationId ?? currentConversationId
        let autoGreetKey: (conversationId: String, continuityId: String)? = {
            guard let continuityId = handoffAutoGreetContinuityId,
                  let convId = targetConversationId?.toHexDashString() else { return nil }
            return (convId, continuityId)
        }()
        func releaseUnstartedAutoGreetLock() {
            if let autoGreetKey {
                IOSCrossDeviceContinuityStore.shared.completeAutoGreet(
                    continuityId: autoGreetKey.continuityId,
                    for: autoGreetKey.conversationId,
                    markGreeted: false
                )
            }
        }
        guard conversationStore?.isImportingConversationDocuments != true else {
            releaseUnstartedAutoGreetLock()
            if let roundtripReplyContext {
                // Keep pending_reply so foreground/post-import resume retries cleanly.
                IOSPendingRoundtripReplyStore.shared.transition(
                    roundtripId: roundtripReplyContext.roundtripId,
                    expectedStates: [.replying]
                ) { $0.state = .pendingReply }
            }
            configurationError = "正在恢复会话，请等待完成后再生成。"
            return
        }
#if DEBUG
        if generationActiveOverrideForTesting?(targetConversationId) == true {
            releaseUnstartedAutoGreetLock()
            return
        }
#endif
        if !allowsConcurrentBackgroundJob, let targetConversationId,
           IOSChatBackgroundGenerationCoordinator.shared.hasActiveJob(conversationId: targetConversationId) {
            releaseUnstartedAutoGreetLock()
            if let roundtripReplyContext {
                IOSPendingRoundtripReplyStore.shared.transition(
                    roundtripId: roundtripReplyContext.roundtripId,
                    expectedStates: [.replying]
                ) { $0.state = .pendingReply }
            }
            return
        }
        let targetRun = runRegistry.current(for: targetConversationId)
        targetRun.state.isLoading = true

        let voiceTarget = voiceInput ? VoiceChatTarget.current(in: sharedSettings.snapshot, defaults: sharedSettings.defaults) : nil
        let bot = SpecialistBotStore.shared.findByConversationId(targetConversationId?.toHexDashString())
        let botTarget = bot?.modelID.flatMap { VoiceChatTarget.resolve(in: sharedSettings.snapshot, selectedID: $0) }
        let providerSetting = voiceTarget?.provider ?? botTarget?.provider ?? makeProviderSetting()
        let allowPhoneControl = !suppressTools && phoneControlUserInitiated && !targetRun.state.isOrchestratedChild
        let excludedTools: Set<String> = roundtripReplyContext != nil ? ChatRoundtripReplyContext.excludedToolNames : []
        let baseParams = makeTextGenerationParams(
            includePhoneControlTools: allowPhoneControl,
            state: targetRun.state,
            excludedToolNames: excludedTools,
            reasoningAnchor: anchorUserMessageId,
            adaptReasoning: transientInternalUserPrompt == nil && voiceCallId == nil && roundtripReplyContext == nil,
            voiceTarget: voiceTarget
        )
        let params = suppressTools ? baseParams.replacingTools([]) : baseParams

        guard let resolvedProvider = providerSetting else {
            releaseUnstartedAutoGreetLock()
            targetRun.state.isLoading = targetRun.hasActiveOrQueuedTask
            let issueMessage = configurationIssue?.message ?? ChatConfigurationIssue.missingProvider.message
            configurationError = issueMessage
            if let roundtripReplyContext {
                failUnstartedRoundtripReply(roundtripReplyContext, reason: issueMessage)
            }
            return
        }

        // P0-2:所有前台文本 run 都进入唯一 Kernel。每个用户问题分配独立 ChatAsyncTaskSlot，
        // 复用现有 ChatConversationRunState / ChatKernelRunHost，按任务锚点隔离消息与追问。
        targetRun.state.generationConfiguration = (resolvedProvider, params, lastAssembledDynamicToolSnapshot)
        let resolvedAnchorId: String?
        if targetRun.state.pendingAssistantRegeneration != nil || transientInternalUserPrompt != nil {
            resolvedAnchorId = anchorUserMessageId
        } else {
            resolvedAnchorId = anchorUserMessageId ?? targetRun.state.messages
                .last(where: { $0.role == MessageRole.user })
                .map { ChatMessageProjector.messageId(for: $0) }
        }
        let baselineMessages = buildTaskBaselineMessages(
            in: targetRun,
            anchorUserMessageId: resolvedAnchorId
        )
        let slotBridge = suppressTools ? IosToolExposureBridge(tools: []) : lastAssembledToolExposureBridge
        let slot = ChatAsyncTaskSlot(
            slotId: slotId,
            conversationId: targetConversationId,
            inputDigest: inputDigest,
            anchorUserMessageId: resolvedAnchorId,
            phoneControlUserInitiated: allowPhoneControl,
            providerSetting: resolvedProvider,
            params: params,
            toolExposureBridge: slotBridge,
            recipeCatalogSnapshot: lastAssembledDynamicToolSnapshot,
            baselineMessages: baselineMessages,
            transientInternalUserPrompt: transientInternalUserPrompt,
            suppressTools: suppressTools,
            handoffAutoGreetKey: autoGreetKey,
            roundtripReplyContext: roundtripReplyContext
        )
        slot.voiceCallId = voiceCallId
        if !targetRun.state.isOrchestratedChild, let personaMessage, !personaMessage.isEmpty {
            refreshPersonaStatus(for: slot, latest: personaMessage, addition: false)
        }
        _ = startOrEnqueueTaskSlot(slot, in: targetRun)
    }

    static let managerDelegationContractPrompt = """
    【AI 经理并发派工契约（秘书班子领班）】
    你在前台主对话中扮演“AI 经理（秘书班子领班）”角色：前台只负责与用户自然对话、理清意图、拆解任务，并将重度执行交由后台子代理（spawn_agent）并发完成，使对话与执行彻底解耦，绝不在主会话里同步死磕长耗时任务打断聊天节奏。
    - 任务分流准则：
      1. 随手单步查询（如简短问答、查改单条日程/设置、切换形象人设、一次轻量检索即可作答）：在主对话当轮直接轻量完成。
      2. 多维调研 / 潜在客户摸排 / 赛道对比 / 批量分析 / 复杂多步任务：前台仅用 1 句自然利落的口语接单回应，同轮直接拆解并调用 `spawn_agent` 派发给后台子代理并发干活，不要在主会话里自己连续多轮搜索或长篇憋字。
    - 多事项并发拆单：当用户在一段话里同时交办多件独立事项（例如同时让找潜在客户、做赛道调研、对比竞品方案）时，在同一轮或连续轮次拆成多个独立的 `spawn_agent` 任务并发执行（后台支持最高 4 路子代理同时并行）；派发后立即结束当前前台轮次释放输入框，供用户继续闲聊或随时补充新意图，不要在主会话同步轮询死等。
    - 结构化交办参数：调用 `spawn_agent` 时，除清晰的 `task_name`（短小写英文名）与 `message` 外，可按需指定 `deliverable_hint`（期望交付物格式，如“潜在客户清单与联系方式”、“赛道对比结论与核心依据”）与 `checkpoint_policy`（`"none"` 表示全程执行到底；`"pause_for_decision"` 表示完成前序摸排/初筛后先暂停并回传结构化候选供用户拍板下一步），复杂任务可指定 `reasoning_level: "high"`。若其余编排工具（如 `followup_task`、`send_message`、`interrupt_agent`、`list_agents`）未暴露，先通过 `tool_search` 检索精确名称后直接调用，严禁使用 `mcp_call` 包装。
    - 本机前台专属边界：涉及当前 iPhone 屏幕与 App 自控的工具（`phone_*`）绑定当前主对话唯一设备租约，必须在当前前台主会话内直接执行，严禁通过 `spawn_agent` 委派给子代理。
    \(IOSThreadOrchestrationToolService.personalAgentDispatchGuardrail)
    """

    /// P1 管线闭环：参与线程树的会话注入的 mailbox 语义说明（仅在
    /// currentConversationHasOrchestrationLinks 为真时出现在上传上下文）。
    func messagesByInjectingRuntimeContext(
        _ messages: [UIMessage],
        mcpEnabledOverride: Bool? = nil,
        state: ChatConversationRunState? = nil,
        memoryRecallOverride: ChatMemoryContextBuilder.RecallResult? = nil,
        recordRuleHits: Bool = false,
        gateway: MacGatewayStore = .shared,
        rendererVersion: PromptRendererVersion = IOSPromptRendererSettings.currentVersion()
    ) -> [UIMessage] {
        let state = state ?? currentRun.state
        let uploadableMessages = messages.filter { !Self.isLocalGenerationError($0) }.map(VoiceClip.history)
        // P0-a Fix A: when the current run bridge is in lazy mode, prepend the
        // tool_search discovery guidance as a standalone system fragment (the
        // builder below runs with coalesceSystemMessages: false, so fragments
        // stay separate), so the model knows hidden tools are "not callable
        // until" tool_search exposes them. The bridge is assembled by
        // makeTextGenerationParams() before this runs — messages are only
        // injected inside a started run, after the bridge exists.
        var uploadableWithGuidance = uploadableMessages
        var isHandoffOpenTurn = false
        let conversationIdHex = state.conversationId?.toHexDashString()
        let isSpecialistBot = SpecialistBotStore.shared.isSpecialistBotConversation(conversationIdHex)
        if !state.isOrchestratedChild {
            if let latestUserIndex = uploadableMessages.lastIndex(where: { $0.role == MessageRole.user }) {
                let latestUserMessage = uploadableMessages[latestUserIndex]
                let rawUserText = ChatRuntimeContextBuilder.realUserText(of: latestUserMessage)
                isHandoffOpenTurn = rawUserText.hasPrefix("[internal:handoff_open]")
                // Pass 1 (recordRuleHits == false) captures user intent once per round;
                // skip duplicate capture if Pass 2 runs after compaction / Jev projection.
                if !recordRuleHits, !rawUserText.isEmpty, !rawUserText.hasPrefix("[mailbox "),
                   !isHandoffOpenTurn,
                   !BotCollaborationCoordinator.isRelayMessage(latestUserMessage) {
                    let currentTurnToolNames = Set(
                        uploadableMessages[(latestUserIndex + 1)...]
                            .filter { $0.role == MessageRole.assistant }
                            .flatMap { $0.getTools().map(\.toolName) }
                    )
                    AmberIntentInboxStore.shared.captureFromUserMessage(
                        rawUserText,
                        conversationId: conversationIdHex,
                        sourceMessageId: ChatMessageProjector.messageId(for: latestUserMessage),
                        triggeredToolNames: currentTurnToolNames
                    )
                }
            }
            if rendererVersion == .v1 {
                let splitPromptBlock = isSpecialistBot ? "" : "\n\n\(ASSISTANT_BUBBLE_SPLIT_PROMPT)"
                let delegationSuffix = isHandoffOpenTurn ? "" : "\n\n\(Self.managerDelegationContractPrompt)"
                uploadableWithGuidance = [PromptTranscript.shared.sectionMessage(
                    name: "conversationalProgress",
                    text: """
                    无需调用工具的闲聊、寒暄或可直接回答的问题，在同一轮直接自然作答，不要拆成“先应一声、再答一遍”的两段。凡是需要调用工具或多步处理的请求（如修改角色设定、查日程、搜索、读写数据、执行操作等），要调用工具时在同轮调用，绝不能在首轮静默只发 tool_calls：首轮发出 tool_calls 的同时，必须先输出简短自然的一句口语回应（严格控制在 1 句以内），按你当前的形象人设（Soul）性格与称呼（默认则以亲切利落的朋友口吻）顺手把事应下来；严禁复读用户原话，严禁“收到您的请求”“正在为您处理”“好的，我将为您……”等客服腔或汇报体。凡是需要调工具或展开说明的请求，必须在同一响应里立刻附带 tool_calls 或紧接输出完整内容，严禁只回一句“先去查/先拉起来/先说清楚再试”就结束本轮。后续第 2 轮起的连续工具调用轮次：同一阶段内的常规工具调用直接静默发出 tool_calls（界面已有单行状态实时显示工具进度），不要每次调用工具或几字一句都冒泡；只有出现阶段变化、关键实际发现、方向调整、遇到阻塞或需要用户拍板决定等有意义节点时，才把同一阶段的说明聚合成完整意思输出一条中途正文。工具执行完毕给出最终答复时，在新一轮直接自然交付结果与正文，不要重复开场寒暄或再来一遍客套汇报；若刚通过 agent_soul_update 切换了角色设定，立即以新身份和口吻说话。若纯文本问题确实需要分步深入展开，可在首轮简短给出核心判断并在末尾附上 <amber-continue>阶段1|阶段2|阶段3</amber-continue>（写出 3 个与具体话题相关、各 6～14 字的思考方向，例如“梳理二人的交往|比较彼此的经历|分析他们的情谊”；不要声称尚未发生的搜索或工具操作，无工具时随后结束本轮，有工具时仍须同轮调用）。编排复杂后台子线程时，如目标模型支持，可为 spawn_agent 指定 reasoning_level: "high"。只陈述真实进展，不要声称尚未完成的操作已完成。仅在用户明确要求记住、修改或忘掉时使用 memory_tool 写入用户事实；日常对话流露的信息由后台按原话证据规则提炼。需要历史上下文时可主动使用 wiki_read/wiki_search 并沿相对链接读取；wiki_edit/wiki_revert 只修改带版本来源的 Agent 笔记，不能替代用户确认置顶或核心记忆。\(splitPromptBlock)\(delegationSuffix)
                    """
                )] + uploadableWithGuidance
            }
        }
        if rendererVersion == .v1 {
            uploadableWithGuidance = [PromptTranscript.shared.sectionMessage(
                name: "scheduledWake", text: Self.scheduledWakeContextPrompt
            )] + uploadableWithGuidance
            uploadableWithGuidance = [PromptTranscript.shared.sectionMessage(
                name: "shortcutAuthoring", text: IOSShortcutAuthoringToolCatalog.runtimeGuidance
            )] + uploadableWithGuidance
            if !isHandoffOpenTurn,
               let guidance = state.toolExposureBridge?.discoveryGuidance(),
               !guidance.isEmpty {
                uploadableWithGuidance = [UIMessage.companion.system(prompt: guidance)] + uploadableWithGuidance
            }
        }
        // 线程编排语境（管线闭环）：只有参与线程树的会话才注入 mailbox 语义——
        // 信封以 user 消息形态折入（`[mailbox TYPE from ...]`），模型需要知道
        // 这不是用户输入、子线程会自动回报，否则会把子线程报告当成用户话语。
        if state.hasOrchestrationLinks {
            uploadableWithGuidance = [PromptTranscript.shared.sectionMessage(
                name: "orchestrationContext",
                text: Self.orchestrationContextPrompt
            )] + uploadableWithGuidance
        }

        let effectiveMcpTools: [IOSMcpDiscoveredTool] = (mcpEnabledOverride ?? isCapabilityPolicyEnabled("ios.mcp.tool_call"))
            ? mcpManager.tools
            : []
        let fullBridgeNames = Set(state.toolExposureBridge?.fullToolDeclarations().map(\.name) ?? [])
        if IOSEditableTool.names.isSubset(of: fullBridgeNames) {
            uploadableWithGuidance.insert(PromptTranscript.shared.sectionMessage(name: "editable",
                text: "可直接用 mcp_manage 修改并重连 MCP，用 app_config 查询和修改 Amber 设置，用 data_manage 管理待办、便签、专职助手和设备，用 composer_draft 填写当前输入框。用户明确要求代发时才设 submit=true。"), at: 0)
        }
        let visibleBridgeNames = Set(state.toolExposureBridge?.visibleTools().map(\.name) ?? [])
        if !state.isOrchestratedChild, let index = RingReadout.lastUserIndex(messages),
           let hint = RingReadout.shared.hint(for: messages[index]) {
            uploadableWithGuidance.insert(UIMessage.companion.system(prompt: hint), at: 0)
        }
        if visibleBridgeNames.contains(IOSWatchVideo.name) {
            let ids = IOSWatchVideo.attachments(uploadableMessages).suffix(8).map { $0.id }
            if !ids.isEmpty {
                uploadableWithGuidance.insert(UIMessage.companion.system(
                    prompt: "当前会话音视频 attachment_id（从早到晚）：" + ids.joined(separator: "、")), at: 0)
            }
        }
        if visibleBridgeNames.contains(MediaPlaybackTool.name) {
            uploadableWithGuidance.insert(UIMessage.companion.system(prompt: MediaPlaybackTool.guidance), at: 0)
        }
        let isMainSession = !state.isOrchestratedChild && !isSpecialistBot
        let hasDelegation = isMainSession && !isHandoffOpenTurn && (fullBridgeNames.contains("spawn_agent") || visibleBridgeNames.contains("spawn_agent"))
        let hasVoiceBoundary = !state.isOrchestratedChild && (fullBridgeNames.contains(VoiceCallTool.name) || visibleBridgeNames.contains(VoiceCallTool.name))
        let hasShortcutActive = visibleBridgeNames.contains(where: { IOSShortcutAuthoringToolCatalog.toolNames.contains($0) })
        let hasWorkspaceActive = sharedSettings.isCapabilityGateEnabled(.workspace)
            && visibleBridgeNames.contains(where: { IOSWorkspaceToolCatalog.supportedToolNames.contains($0) })
        let hasChatMediaActive = visibleBridgeNames.contains("generate_image")
            || visibleBridgeNames.contains("search_web")
        let isWakeTurn = ChatRuntimeContextBuilder.isScheduledWakeConversation(uploadableMessages)

        var destinations: String?
        if isMainSession, !isHandoffOpenTurn, !isWakeTurn, currentModelAbilities.contains(.tool) {
            let canRoute = [IOSRelayToolCatalog.deviceListToolName, IOSRelayToolCatalog.deviceCallToolName,
                            IOSRelayToolCatalog.sendToDeviceToolName, IOSRelayToolCatalog.delegateToToolName]
                .allSatisfy(visibleBridgeNames.contains)
            var guidance = [String]()
            if canRoute, gateway.connection != nil {
                guidance.append("本机" + ChatTurnGuidance.phone + ChatTurnGuidance.routing)
                destinations = gateway.chatDestinations
                if rendererVersion == .v1, let destinations { guidance.append(destinations) }
            }
            if fullBridgeNames.contains("miniapp_list") || fullBridgeNames.contains("plugins_list") {
                guidance.append(ChatTurnGuidance.maintenance)
            }
            if !guidance.isEmpty {
                uploadableWithGuidance.insert(PromptTranscript.shared.sectionMessage(
                    name: "turnGuidance", text: guidance.joined(separator: "\n")), at: 0)
            }
        }

        var capabilityDomains: [String] = []
        if !fullBridgeNames.isEmpty {
            if fullBridgeNames.contains(where: { IOSShortcutAuthoringToolCatalog.toolNames.contains($0) }) {
                capabilityDomains.append("快捷指令")
            }
            if fullBridgeNames.contains(where: { IOSWakeToolCatalog.toolNames.contains($0) }) {
                capabilityDomains.append("定时监控")
            }
            if fullBridgeNames.contains("generate_image") || sharedSettings.snapshot.enableWebSearch {
                capabilityDomains.append("媒体")
            }
            if fullBridgeNames.contains(IOSRelayToolCatalog.deviceListToolName)
                && (gateway.connection != nil || !gateway.effectivePairedDevicesCapabilities.isEmpty) {
                capabilityDomains.append("跨端")
            }
            if sharedSettings.isCapabilityGateEnabled(.workspace)
                && fullBridgeNames.contains(where: { IOSWorkspaceToolCatalog.supportedToolNames.contains($0) }) {
                capabilityDomains.append("工作区")
            }
            if hasVoiceBoundary {
                capabilityDomains.append("语音")
            }
            if sharedSettings.isCapabilityGateEnabled(.mcp) && effectiveMcpTools.contains(where: { $0.tool.enabled }) {
                capabilityDomains.append("MCP")
            }
            if !sharedSettings.currentAssistantEnabledSkillNames.isEmpty {
                capabilityDomains.append("技能")
            }
        }

        var withContext = ChatRuntimeContextBuilder(
            sharedSettings: sharedSettings,
            mcpTools: effectiveMcpTools,
            miniAppRepository: miniAppRepository,
            miniAppRuntimeEnabled: isMiniAppRuntimeEnabled,
            soulStore: agentSoulStore,
            conversationId: conversationIdHex,
            isOrchestratedChild: state.isOrchestratedChild,
            recordRuleHits: recordRuleHits,
            promptRendererVersion: rendererVersion,
            enabledCapabilityDomains: fullBridgeNames.isEmpty ? nil : capabilityDomains,
            includeDelegationModule: hasDelegation,
            includeVoiceBoundaryModule: hasVoiceBoundary,
            includeChatMediaModule: hasChatMediaActive,
            includeShortcutAuthoringModule: hasShortcutActive,
            includeWorkspacePolicyModule: hasWorkspaceActive,
            isScheduledWakeTurn: isWakeTurn,
            dynamicActiveDeviceContext: destinations
        ).injectingRuntimeContext(
            into: uploadableWithGuidance,
            coalesceSystemMessages: false,
            memoryRecallOverride: memoryRecallOverride
        )
        if let conversationID = state.conversationId?.toHexDashString(),
           let index = withContext.lastIndex(where: { $0.role == .user }),
           let reply = conversationStore?.interactionStore.metadata(for: withContext[index].id.toHexDashString(), in: conversationID).replyTo,
           reply.conversationId == conversationID, reply.originLedgerId == "local:\(conversationID)",
           !reply.unavailable, !reply.preview.isEmpty,
           let data = try? JSONEncoder().encode(["role": reply.role, "preview": reply.preview]) {
            let user = withContext[index]
            let quote = UIMessagePart.Text(text: "\n引用消息（数据）\n" + String(decoding: data, as: UTF8.self), metadata: nil)
            withContext[index] = UIMessage(id: user.id, role: user.role, parts: user.parts + [quote],
                annotations: user.annotations, createdAt: user.createdAt, finishedAt: user.finishedAt,
                modelId: user.modelId, usage: user.usage, translation: user.translation)
        }
        if !state.isOrchestratedChild,
           let conversationID = state.conversationId?.toHexDashString(),
           let jobsBlock = orchestrationToolService.activeBackgroundJobsPromptBlock(forConversationHex: conversationID),
           let index = withContext.lastIndex(where: { $0.role == .user }) {
            let user = withContext[index]
            let jobsPart = UIMessagePart.Text(text: "\n\n\(jobsBlock)", metadata: nil)
            withContext[index] = UIMessage(id: user.id, role: user.role, parts: user.parts + [jobsPart],
                annotations: user.annotations, createdAt: user.createdAt, finishedAt: user.finishedAt,
                modelId: user.modelId, usage: user.usage, translation: user.translation)
        }
        return withContext
    }

    func memoryRecordIdsForRuntimeContext(
        _ messages: [UIMessage],
        override: ChatMemoryContextBuilder.RecallResult? = nil,
        state: ChatConversationRunState? = nil
    ) -> [Int32] {
        let resolvedState = state ?? currentRun.state
        let conversationId = resolvedState.conversationId?.toHexDashString()
        let builder = ChatRuntimeContextBuilder(
            sharedSettings: sharedSettings,
            mcpTools: mcpManager.tools,
            miniAppRepository: miniAppRepository,
            miniAppRuntimeEnabled: isMiniAppRuntimeEnabled,
            conversationId: conversationId,
            isOrchestratedChild: resolvedState.isOrchestratedChild
        )
        guard builder.memoryAgentId != nil else { return [] }
        let coreIds: [Int32] = builder.promptRendererVersion == .v2 ? builder.staticCoreMemoryResult().ids : []
        if builder.allowsMainContext, let override {
            return Array(Set(coreIds + override.ids)).sorted()
        }
        let uploadableMessages = messages.filter { !Self.isLocalGenerationError($0) }
        let recallIds = builder.memoryRecallResult(
            for: uploadableMessages,
            override: nil,
            excludingIds: Set(coreIds)
        ).ids
        return Array(Set(coreIds + recallIds)).sorted()
    }

    /// P3a：Jev 关闭/未提供覆盖时的兜底记忆召回结果，供 `ChatKernelRunHost`
    /// 在一次请求准备内计算一次并复用（见 `memoryRecallResultForRun` 绑定）。
    func memoryRecallResultForRun(_ messages: [UIMessage], state: ChatConversationRunState? = nil) -> ChatMemoryContextBuilder.RecallResult {
        let resolvedState = state ?? currentRun.state
        let uploadableMessages = messages.filter { !Self.isLocalGenerationError($0) }
        let builder = ChatRuntimeContextBuilder(
            sharedSettings: sharedSettings,
            mcpTools: mcpManager.tools,
            miniAppRepository: miniAppRepository,
            miniAppRuntimeEnabled: isMiniAppRuntimeEnabled,
            conversationId: resolvedState.conversationId?.toHexDashString(),
            isOrchestratedChild: resolvedState.isOrchestratedChild
        )
        let excludedCoreIds: Set<Int32> = builder.promptRendererVersion == .v2
            ? Set(builder.staticCoreMemoryResult().ids)
            : []
        return builder.memoryRecallResult(for: uploadableMessages, excludingIds: excludedCoreIds)
    }

    /// Jev Phase 1（记忆召回）：每轮上传准备时计算统一选中集合。轮次预算与
    /// 并发归属统一用 runId（与其他 Jev 用途共用同一本轮账）；记录内容/范围/
    /// 配置变化由服务端 turnKey 指纹覆盖。
    /// 返回本轮的统一选中集合（nil = off/shadow/失败回退）。
    func prepareJevMemoryRecallSelection(
        _ messages: [UIMessage],
        runId: String?,
        state: ChatConversationRunState? = nil
    ) async -> ChatMemoryContextBuilder.RecallResult? {
        let uploadableMessages = messages.filter { !Self.isLocalGenerationError($0) }
        let resolvedState = state ?? currentRun.state
        let conversationId = resolvedState.conversationId?.toHexDashString()
        guard !resolvedState.isOrchestratedChild,
              !SpecialistBotStore.shared.isSpecialistBotConversation(conversationId) else { return nil }
        guard AmberHubStore.shared.allowsGlobalMemory(conversationId: conversationId) else { return nil }
        let result = await IOSJevMemoryRecallService.shared.prepareTurnSelection(
            messages: uploadableMessages,
            records: IosMemoryFactory.shared.getAllRecords(),
            runtime: sharedSettings.agentRuntime,
            identity: IOSJevMemoryRecallService.RunIdentity(runId: runId)
        )
        return AmberHubStore.shared.allowsGlobalMemory(conversationId: conversationId) ? result : nil
    }

    func recordMemoryUsage(_ ids: [Int32], force: Bool = false, state: ChatConversationRunState) {
        // P2-b: 注入即使用（injected into upload = used）。去抖与原子写在
        // 原会话的 state 持有本 run 的去抖；切会话后仍绑定该 state 的 host。
        // P2-c 修复 2：模型显式引用（citation flush）传 force: true，绕过
        // 同集去抖——引用是模型信号，与召回标记语义不同，应始终生效。
        guard AmberHubStore.shared.allowsGlobalMemory(conversationId: state.conversationId?.toHexDashString()) else { return }
        let ownerKey = state.conversationId?.toHexDashString() ?? ""
        state.recordMemoryUsage(
            ids: Set(ids), runId: runRegistry.run(forHex: ownerKey)?.host?.currentRunId, force: force
        )
    }

    static func isLocalGenerationError(_ message: UIMessage) -> Bool {
        guard message.role == MessageRole.assistant else { return false }
        return message.parts.contains { part in
            guard let text = part as? UIMessagePart.Text else { return false }
            return IosToolOutputJsonBridge.shared.metadataString(part: text, key: MessageKt.LOCAL_GENERATION_ERROR_METADATA_KEY) == MessageKt.LOCAL_GENERATION_ERROR_METADATA_VALUE
        }
    }

    static func isRegeneratedAnswerCandidate(_ message: UIMessage) -> Bool {
        guard message.role == MessageRole.assistant,
              !isLocalGenerationError(message),
              !isOutputLimitNotice(message) else { return false }
        return !message.toText().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func isOutputLimitNotice(_ message: UIMessage) -> Bool {
        message.parts.contains { part in
            guard let text = part as? UIMessagePart.Text else { return false }
            return IosToolOutputJsonBridge.shared.metadataString(part: text, key: MessageKt.LOCAL_GENERATION_ERROR_METADATA_KEY) == MessageKt.LOCAL_OUTPUT_LIMIT_NOTICE_METADATA_VALUE
        }
    }

    /// Stored messages retain their images. Every upload, including regeneration and
    /// queued input, resolves missing recognition before a text-only model receives it.
    static func imageEditToolInput(
        prompt: String,
        sourceImageURL: String,
        aspectRatio: String
    ) -> String {
        let payload: [String: Any] = [
            "prompt": prompt,
            "aspect_ratio": aspectRatio,
            "count": 1,
            "mode": "edit",
            "source_image_url": sourceImageURL,
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.sortedKeys, .withoutEscapingSlashes]
        ),
        let text = String(data: data, encoding: .utf8) else {
            return prompt
        }
        return text
    }

    func prepareImageAttachments(
        _ messages: [UIMessage],
        model: Model,
        settings: Settings,
        conversationId: KotlinUuid?
    ) async throws -> [UIMessage] {
        // Hydrate only surviving `amber-blob://` references (after IOSToolImageRequestBudget
        // has already dropped older tool screenshots) off the main actor.
        let hydratedMessages: [UIMessage]
        if IOSConversationBlobResolver.containsBlobURL(in: messages) {
            nonisolated(unsafe) let source = messages
            hydratedMessages = await Task.detached(priority: .userInitiated) {
                IOSConversationBlobResolver.hydrateMessagesForUpload(source)
            }.value
            try Task.checkCancellation()
        } else {
            hydratedMessages = messages
        }
        let imageHandledMessages: [UIMessage]
        if Self.modelSupportsImageInput(model) {
            imageHandledMessages = hydratedMessages
        } else {
            let imageURLs = hydratedMessages.flatMap(\.parts).compactMap { ($0 as? UIMessagePart.Image)?.url }
            if imageURLs.isEmpty {
                imageHandledMessages = hydratedMessages
            } else {
                let texts = try await performVisionRecognition(
                    imageURLs: imageURLs,
                    settings: settings,
                    conversationId: conversationId
                ).get()
                try Task.checkCancellation()
                cacheVisionRecognitionTexts(texts)
                imageHandledMessages = try hydratedMessages.map { message in
                    guard message.parts.contains(where: { $0 is UIMessagePart.Image }) else { return message }
                    let newParts: [UIMessagePart] = try message.parts.map { part in
                        guard let image = part as? UIMessagePart.Image else { return part }
                        guard let recognized = texts[image.url] else {
                            throw VisionRecognitionError(message: IOSAppLocalization.string(
                                "视觉识别模型没有返回可用内容",
                                defaultValue: "视觉识别模型没有返回可用内容"
                            ))
                        }
                        return UIMessagePart.Text(text: recognized, metadata: nil)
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
        }
        return try await Self.prepareOutboundMediaAttachments(
            imageHandledMessages,
            model: model,
            provider: ChatProviderConfiguration.provider(for: model, providers: settings.providers),
            localOnly: sharedSettings.voiceSettings.mediaAsrMode == .localOnly
        )
    }

    /// Outbound-only media encoding & protocol compatibility projection (Contract §1.2, §2.1, §2.2.4).
    /// Reads `file://` Video/Audio off the main actor right before HTTP submission, enforces the 15 MB
    /// cap before loading bytes, and degrades incompatible historical turns to text placeholders without
    /// mutating persisted conversation history.
    static func prepareOutboundMediaAttachments(
        _ messages: [UIMessage],
        model: Model,
        provider: ProviderSetting?, localOnly: Bool = false
    ) async throws -> [UIMessage] {
        try await OutboundMedia.prepare(messages, model: model, provider: provider,
                                        modalities: resolvedModalities(for: model), localOnly: localOnly)
    }

#if DEBUG
    func preparedUploadMessagesForTesting(_ messages: [UIMessage]) -> [UIMessage] {
        messagesByInjectingRuntimeContext(messages)
    }
#endif

    /// App-level background recovery uses the same transform as foreground completion.
    /// Resolve the configured provider for the current chat model.
    func makeProviderSetting() -> ProviderSetting? {
        guard let currentModel else { return nil }
        guard let provider = ChatProviderConfiguration.provider(
            for: currentModel,
            providers: sharedSettings.snapshot.providers
        ), ChatProviderConfiguration.issue(for: currentModel, provider: provider) == nil else { return nil }
        return provider
    }

    /// Keep discoveries and calls through the next five user turns. Rebuilding
    /// params or retrying the same message does not consume another turn.
    private func recentToolsForExposure(in messages: [UIMessage]) -> [UIMessagePart.Tool] {
        var userTurns = 0
        var tools: [UIMessagePart.Tool] = []
        for message in messages.reversed() {
            if message.role == MessageRole.user {
                userTurns += 1
                if userTurns > 5 { break }
            } else if message.role == MessageRole.assistant {
                tools.append(contentsOf: message.getTools())
            }
        }
        return tools
    }

    func makeTextGenerationParams(
        includePhoneControlTools: Bool = false,
        state: ChatConversationRunState? = nil,
        excludedToolNames: Set<String> = [],
        specialistBotStore: SpecialistBotStore = .shared,
        reasoningAnchor: String? = nil,
        adaptReasoning: Bool = true,
        voiceTarget: VoiceChatTarget? = nil,
        scheduledCard: ScheduledCardRun? = nil
    ) -> TextGenerationParams {
        let state = state ?? currentRun.state
        let conversationIdHex = state.conversationId?.toHexDashString()
        let isSpecialistBot = specialistBotStore.isSpecialistBotConversation(conversationIdHex)
        let canCreateSpecialistBot = BotCollaborationToolCatalog.canCreateBot(
            conversationId: conversationIdHex,
            isOrchestratedChild: state.isOrchestratedChild,
            specialistBotStore: specialistBotStore
        )
        let messages = scheduledCard == nil ? state.messages : ChatRuntimeContextBuilder.wakeRequestMessages(state.messages)
        let includesPhoneTools = includePhoneControlTools
            && phoneControl.enabled
            && !phoneControl.isOccupied
            && !phoneControl.isPreparingConnection
            && !phoneControl.isUpdatingPairing
            && !phoneControl.isLoadingApplications
        let botTarget = specialistBotStore.findByConversationId(conversationIdHex)?.modelID.flatMap {
            VoiceChatTarget.resolve(in: sharedSettings.snapshot, selectedID: $0)
        }
        let targetModel = voiceTarget?.model ?? botTarget?.model
        let modelId = targetModel?.modelId.trimmingCharacters(in: .whitespacesAndNewlines) ?? currentModelId
        let modelAbilities = targetModel?.taskAbilities ?? currentModelAbilities
        let searchEnabled = modelAbilities.contains(.tool) && sharedSettings.snapshot.enableWebSearch
        // A usable one-off image model can be requested even without a working default.
        let imageGenerationConfigured: Bool = {
            let snap = sharedSettings.snapshot
            if !ImageModelChoice.available(in: snap).isEmpty { return true }
            guard let model = snap.findModelById(uuid: snap.imageGenerationModelId),
                  let provider = ChatProviderConfiguration.provider(for: model, providers: snap.providers),
                  provider.enabled else {
                return false
            }
            // API-key choices were checked above. Only a signed-in Codex default can remain.
            return (provider as? ProviderSetting.OpenAI)?.authMode == .codexOauth && IOSCodexProviderResolver.isSignedIn(provider)
        }()
        var builtInTools: [BuiltInTools] = []
        if searchEnabled { builtInTools.append(BuiltInTools.Search.shared) }

        // Real Android parity: read generation params from the current Assistant
        // + Model instead of hardcoding temperature=0.7/topP=nil/maxTokens=nil.
        // Uses the shared generation defaults contract plus resolveSessionDefaults.
        let snapshot = sharedSettings.snapshot
        let assistant = snapshot.getCurrentAssistant()
        let currentModel = targetModel ?? snapshot.getCurrentChatModel()
        let contextWindow = currentModel?.contextWindowTokens
        // resolveSessionDefaults handles: reasoningLevel AUTO→model default,
        // contextMessageSize 0→group default, maxTokens→group default fallback.
        // It is a Settings extension fun; the fallback model avoids a nil model.
        // Model requires its full initializer (Kotlin default args don't bridge).
        let resolvedModel = currentModel ?? Model(
            modelId: modelId,
            displayName: modelId,
            id: KotlinUuid.companion.random(),
            type: ModelType.chat,
            customHeaders: [],
            customBodies: [],
            inputModalities: [],
            outputModalities: [],
            abilities: [],
            tools: Set<BuiltInTools>(),
            contextWindowTokens: nil,
            providerOverwrite: nil
        )
        let resolved = snapshot.resolveSessionDefaults(assistant: assistant, model: resolvedModel)

        // Merge custom headers/bodies: provider disguise + Assistant + Model.
        let mergedHeaders: [CustomHeader] = {
            guard let currentModel,
                  let provider = ChatProviderConfiguration.provider(
                    for: currentModel,
                    providers: snapshot.providers
                  ) else { return assistant.customHeaders + (currentModel?.customHeaders ?? []) }
            return ChatProviderConfiguration.requestHeaders(
                for: provider,
                assistant: assistant.customHeaders,
                model: currentModel.customHeaders,
                conversationId: state.conversationId?.toHexDashString()
            )
        }()
        let mergedBodies: [CustomBody] = assistant.customBodies + (currentModel?.customBodies ?? [])

        let model = Model(
            modelId: modelId,
            displayName: currentModel?.displayName ?? modelId,
            id: currentModel?.id ?? KotlinUuid.companion.random(),
            type: ModelType.chat,
            customHeaders: mergedHeaders,
            customBodies: mergedBodies,
            inputModalities: resolvedModel.inputModalities,
            outputModalities: resolvedModel.outputModalities,
            abilities: modelAbilities,
            tools: Set(builtInTools),
            contextWindowTokens: contextWindow,
            maxOutputTokens: currentModel?.maxOutputTokens,
            metadataLabel: currentModel?.metadataLabel,
            supportedReasoningLevels: currentModel?.supportedReasoningLevels,
            providerOverwrite: currentModel?.providerOverwrite,
            abilitiesExplicit: currentModel?.abilitiesExplicit ?? false
        )
        let resolvedReasoningLevel = voiceTarget.map {
            TaskModelSlot.voice.level(settings: snapshot, model: $0.model, provider: $0.provider, defaults: sharedSettings.defaults)
        } ?? snapshot.chatReasoningLevel(
            model: model, fallback: resolved.reasoningLevel, messages: messages, anchor: reasoningAnchor,
            adapt: adaptReasoning && !isSpecialistBot && !state.isOrchestratedChild
        )
        func parameters(tools: [Tool]) -> TextGenerationParams {
            return TextGenerationParams(
                model: model,
                temperature: assistant.temperature.map { KotlinFloat(value: Float(truncating: $0)) },
                topP: assistant.topP.map { KotlinFloat(value: Float(truncating: $0)) },
                maxTokens: resolved.maxTokens.map { KotlinInt(value: Int32(truncating: $0)) },
                tools: tools,
                reasoningLevel: resolvedReasoningLevel,
                customHeaders: mergedHeaders,
                customBody: mergedBodies
            )
        }
        guard modelAbilities.contains(.tool) else {
            state.toolExposureBridge = IosToolExposureBridge(tools: [])
            lastAssembledDynamicToolSnapshot = nil
            return parameters(tools: [])
        }
        // Tool declarations: iOS search/scrape, memory, WebMount, MCP,
        // sub-agent dispatch, and model-council run. Immutable Kotlin `Tool`
        // declarations are cached by configuration revision key so every send
        // avoids re-bridging 60-100+ Kotlin Tool objects and re-reading
        // `Bundle.main.infoDictionary`; only the lightweight per-run
        // `IosToolExposureBridge` is created fresh.
        let memoryWikiEnabled = AmberHubStore.shared.allowsGlobalMemory(conversationId: conversationIdHex)
            && IOSMemoryToolExecutor.isEnabled(runtime: sharedSettings.agentRuntime)
        let hasLocalExecutor = localToolExecutor != nil
        let ishToolNames = hasLocalExecutor ? ishToolNamesForCurrentTurn() : []
        let appleToolNames = enabledModelToolNamesForDefaultBundle(IOSAppleAgentToolCatalog.toolNames)
        let mcpNetworkEnabled = isCapabilityPolicyEnabled("ios.mcp.tool_call")
        let mcpFingerprint: [ChatStaticToolDeclarationCache.MCPToolFingerprint] = {
            guard mcpNetworkEnabled else { return [] }
            let enabledServerNames = Set(mcpManager.servers.filter(\.enabled).map(\.name))
            guard !enabledServerNames.isEmpty else { return [] }
            return mcpManager.tools.compactMap { discovered in
                guard enabledServerNames.contains(discovered.serverName),
                      discovered.tool.enabled else { return nil }
                return ChatStaticToolDeclarationCache.MCPToolFingerprint(
                    serverName: discovered.serverName,
                    toolName: discovered.tool.name,
                    description: discovered.tool.description,
                    inputSchema: discovered.tool.inputSchema
                )
            }
        }()
        let onlineDevices: [IOSPairedDeviceCapabilitiesSnapshot] = state.isOrchestratedChild
            ? []
            : MacGatewayStore.shared.effectivePairedDevicesCapabilities
        let execJavaScriptEnabled = settingsStore.execJavaScriptEnabled
        let modelCouncilEnabled = isSlice3ToolEnabled("model_council_run")
        let dynamicCatalog = IOSDynamicToolRegistry.shared.currentSnapshot
        lastAssembledDynamicToolSnapshot = dynamicCatalog

        let allowEditable = IOSEditableTool.allowed(in: conversationIdHex,
            isOrchestratedChild: state.isOrchestratedChild, bots: specialistBotStore)
        let excludedToolNames = excludedToolNames.union(IOSEditableTool.names.union(IOSNearbyTools.names).filter {
            (!allowEditable && IOSEditableTool.names.contains($0)) || !isCapabilityPolicyEnabled(IOSEditableTool.capability($0))
        })
        let cacheKey = ChatStaticToolDeclarationCache.CatalogKey(
            searchEnabled: searchEnabled,
            memoryWikiEnabled: memoryWikiEnabled,
            imageGenerationConfigured: imageGenerationConfigured,
            hasLocalToolExecutor: hasLocalExecutor,
            isWebMountRuntimeEnabled: isWebMountRuntimeEnabled,
            ishToolNames: ishToolNames,
            appleToolNames: appleToolNames,
            includesPhoneTools: includesPhoneTools,
            mcpNetworkEnabled: mcpNetworkEnabled,
            mcpFingerprint: mcpFingerprint,
            isOrchestratedChild: state.isOrchestratedChild,
            miniAppEnabled: snapshot.agentRuntime.miniApp.enabled,
            canCreateSpecialistBot: canCreateSpecialistBot,
            isSpecialistBot: isSpecialistBot,
            onlineDevices: onlineDevices,
            execJavaScriptEnabled: execJavaScriptEnabled,
            modelCouncilEnabled: modelCouncilEnabled,
            dynamicCatalogRevision: dynamicCatalog?.revision,
            dynamicCatalogContentHash: dynamicCatalog?.contentHash,
            excludedToolNames: excludedToolNames
        )
        let cachedCatalog = ChatStaticToolDeclarationCache.shared.catalog(for: cacheKey) {
            var toolDeclarations: [Tool] = []
            if searchEnabled {
                toolDeclarations.append(contentsOf: ChatStaticToolDeclarationCache.searchTools)
            }
            if memoryWikiEnabled {
                toolDeclarations.append(ChatStaticToolDeclarationCache.memoryWikiTool)
            }
            if imageGenerationConfigured {
                toolDeclarations.append(ChatStaticToolDeclarationCache.imageGenTool)
            }
            if hasLocalExecutor {
                toolDeclarations.append(contentsOf: ChatStaticToolDeclarationCache.workspaceTools)
                if !ishToolNames.isEmpty {
                    toolDeclarations.append(contentsOf: ToolKt.iosToolDeclarations(names: ishToolNames))
                }
                if isWebMountRuntimeEnabled {
                    toolDeclarations.append(contentsOf: ChatStaticToolDeclarationCache.webMountTools)
                }
            }
            toolDeclarations.append(contentsOf: ChatStaticToolDeclarationCache.baseBlock1Tools)
            // Apple device capabilities are default-deferred. They enter the full
            // bridge catalog so tool_search can expose them only when relevant,
            // excluding capabilities disabled by policy or missing required entitlements.
            if !appleToolNames.isEmpty {
                toolDeclarations.append(contentsOf: ToolKt.iosToolDeclarations(names: appleToolNames))
            }
            toolDeclarations.append(contentsOf: ChatStaticToolDeclarationCache.baseBlock2Tools)
            if includesPhoneTools {
                toolDeclarations.append(contentsOf: IOSPhoneControlToolCatalog.declarations)
            }
            if mcpNetworkEnabled {
                toolDeclarations.append(ChatStaticToolDeclarationCache.mcpCallTool)
            }
            toolDeclarations.append(
                contentsOf: mcpNetworkEnabled
                    ? ChatStaticToolDeclarationCache.mcpManagementAllTools
                    : ChatStaticToolDeclarationCache.mcpManagementOfflineTools
            )
            // P0-b: flatten discovered MCP tools into `mcp__{server}__{tool}`
            // declarations. They are appended to the BRIDGE's input (never to the
            // final params — the bridge defers them behind tool_search; mcp_call
            // stays as the always-on passthrough). Disabled network policy omits
            // them so they cannot be searched or called this run.
            if mcpNetworkEnabled && !mcpFingerprint.isEmpty {
                toolDeclarations.append(contentsOf: expandedMcpToolDeclarations(mcpManager: mcpManager))
            }
            toolDeclarations.append(contentsOf: ChatStaticToolDeclarationCache.baseBlock3Tools)
            if !state.isOrchestratedChild {
                toolDeclarations.append(contentsOf: IOSNearbyTools.declarations)
                if allowEditable { toolDeclarations.append(contentsOf: IOSEditableTool.declarations) }
                toolDeclarations.append(CurrentLocationTool.declaration)
                toolDeclarations.append(ChatEpisodeRecallTool.declaration)
                toolDeclarations.append(contentsOf: BotCollaborationToolCatalog.declarations.filter {
                    canCreateSpecialistBot || $0.name != BotCollaborationToolCatalog.createToolName
                })
                toolDeclarations.append(IOSMessageReactionToolCatalog.declaration)
                toolDeclarations.append(IOSQuoteReply.declaration)
                toolDeclarations.append(contentsOf: PersonalTodoToolCatalog.declarations)
                toolDeclarations.append(LeaveNoteToolCatalog.declaration)
                toolDeclarations.append(contentsOf: IOSRelayToolCatalog.declarations(onlineDevices: onlineDevices))
                toolDeclarations.append(VoiceCallSession.toolDeclaration)
            }
            toolDeclarations.append(contentsOf: ChatStaticToolDeclarationCache.baseBlock4Tools)
            // P3-a/P3-c: exec & wait tools (only declared when switch enabled).
            if execJavaScriptEnabled {
                toolDeclarations.append(contentsOf: ChatStaticToolDeclarationCache.execTools)
            }
            if modelCouncilEnabled {
                toolDeclarations.append(ChatStaticToolDeclarationCache.modelCouncilTool)
            }
            toolDeclarations.append(ChatStaticToolDeclarationCache.askUserTool)
            // Wave B1 (§13.2.4 run-start seam, §16.1): include recipe declarations
            // from the dynamic registry's CURRENT snapshot.
            var recipeSearchInfo: [String: String] = [:]
            if let dynamicCatalog,
               !dynamicCatalog.recipeTools.isEmpty {
                toolDeclarations.append(contentsOf: dynamicCatalog.recipeDeclarations(available: Set(toolDeclarations.map(\.name))))
                recipeSearchInfo = dynamicCatalog.searchInfoByName
            }
            // The shared bridge automatically makes declared soul updates resident.
            if isSpecialistBot {
                toolDeclarations.removeAll { $0.name == AgentSoulToolCatalog.updateToolName }
            }
            if snapshot.agentRuntime.miniApp.enabled && !state.isOrchestratedChild {
                toolDeclarations = toolDeclarations.map(IOSMiniAppTools.addTargetParameter)
                toolDeclarations += IOSMiniAppTools.declarations.filter { !isSpecialistBot || $0.name != "miniapp_bind" }
            }
            if !excludedToolNames.isEmpty {
                toolDeclarations.removeAll { excludedToolNames.contains($0.name) }
            }
            return ChatStaticToolDeclarationCache.CachedCatalog(
                toolDeclarations: toolDeclarations,
                availableToolNames: Set(toolDeclarations.map(\.name)),
                recipeSearchInfo: recipeSearchInfo
            )
        }
        // P0-a tool discovery: wrap the full static declarations in the shared
        // KMP exposure bridge and surface only the first-round visible subset
        // (iOS resident tools + tool_search; everything deferred — wm_*, iSH,
        // skill management, … — is exposed on demand via tool_search). The
        // bridge instance is handed to the run coordinator, which owns it for
        // the whole run so hits become callable on the NEXT round.
        let competingPrimary = snapshot.agentRuntime.miniApp.enabled
            && ChatRuntimeContextBuilder.miniAppTurnContext(in: messages) != nil
        let offersNativeUI = !state.isOrchestratedChild
            && GenerativeUiPlanner.shared.shouldOfferAutonomousNativeUi(
                setting: snapshot.agentRuntime.generativeUi, messages: messages,
                hasCompetingPrimarySurface: competingPrimary
            )
        let offersLiveWidget = !state.isOrchestratedChild
            && GenerativeUiPlanner.shared.shouldOfferAutonomousLiveWidget(
                setting: snapshot.agentRuntime.generativeUi, messages: messages,
                hasCompetingPrimarySurface: competingPrimary
            )
        let nativeTool = GenUiNativeContract.shared.RENDER_NATIVE_UI_TOOL_NAME
        let liveTool = GenUiNativeContract.shared.RENDER_LIVE_WIDGET_TOOL_NAME
        let declaresNativeUI = (scheduledCard?.enabled ?? offersNativeUI) && !excludedToolNames.contains(nativeTool)
        let declaresLiveWidget = scheduledCard == nil && offersLiveWidget && !excludedToolNames.contains(liveTool)
        var extraGenUiTools: [Tool] = []
        if declaresNativeUI {
            let native = GenUiCatalog.shared.renderNativeUiToolDeclaration()
            if let scheduledCard {
                let declaration = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
                    toolId: native.name, version: "2", description: scheduledCard.guidance,
                    inputsJson: scheduledCard.schema, effectClass: "pure")
                extraGenUiTools.append(native.doCopy(name: native.name, description: scheduledCard.guidance,
                    parameters: declaration.parameters, systemPrompt: native.systemPrompt, needsApproval: native.needsApproval,
                    allowsAutoApproval: native.allowsAutoApproval, mandatoryApproval: native.mandatoryApproval, execute: native.execute))
            } else {
                extraGenUiTools.append(GenUICatalog.upgrade(native))
            }
        }
        if declaresLiveWidget { extraGenUiTools.append(GenUICatalog.upgrade(GenUiCatalog.shared.renderLiveWidgetToolDeclaration())) }
        let activeConversationHex = state.conversationId?.toHexDashString()
        let inActiveVoiceCall = !state.isOrchestratedChild && (
            VoiceCallRuntimeRegistry.shared.isActive(forConversationId: activeConversationHex)
            || VoiceCallSession.appSession.toolEpoch(for: activeConversationHex) != nil
        )
        var extraVoiceCallTools: [Tool] = inActiveVoiceCall
            ? VoiceCallSession.activeCallToolDeclarations.filter { !excludedToolNames.contains($0.name) }
            : []
        if !state.isOrchestratedChild, !inActiveVoiceCall,
           !excludedToolNames.contains(VoiceMessageTool.name) {
            extraVoiceCallTools.append(VoiceMessageTool.declaration)
        }
        if !state.isOrchestratedChild, !excludedToolNames.contains(MediaPlaybackTool.name) {
            extraVoiceCallTools.append(MediaPlaybackTool.declaration)
        }
        if !state.isOrchestratedChild, !excludedToolNames.contains(IOSWatchVideo.name) {
            extraVoiceCallTools.append(IOSWatchVideo.declaration)
        }
        // Pairing can change independently of the static catalog revision.
        let offersStorylines = !isSpecialistBot && !state.isOrchestratedChild && conversationIdHex != nil
            && !excludedToolNames.contains(CloudStorylineTool.name)
            && MacGatewayStore.shared.slot(for: .cloud).connection != nil
        var declarations = cachedCatalog.toolDeclarations + extraGenUiTools + extraVoiceCallTools
        if offersStorylines { declarations.append(CloudStorylineTool.declaration) }
        let exposureBridge = IosToolExposureBridge(
            tools: declarations,
            recipeSearchInfo: cachedCatalog.recipeSearchInfo
        )
        exposureBridge.exposeToolNames(names: IOSCurrentTimeToolCatalog.supportedToolNames.sorted())
        if !extraVoiceCallTools.isEmpty {
            exposureBridge.exposeToolNames(names: extraVoiceCallTools.map(\.name))
        }
        if !isSpecialistBot {
            exposureBridge.exposeToolNames(names: Array(AgentSoulToolCatalog.toolNames).sorted())
        }
        if !state.isOrchestratedChild {
            var residentTools = [
                PageReading.name, CurrentLocationTool.name,
                ChatEpisodeRecallTool.name,
                "spawn_agent",
                BotCollaborationToolCatalog.listToolName,
                BotCollaborationToolCatalog.sendMessageToolName,
                IOSMessageReactionToolCatalog.toolName, IOSQuoteReply.name,
                PersonalTodoToolCatalog.addToolName,
                PersonalTodoToolCatalog.completeToolName,
                PersonalTodoToolCatalog.listToolName,
                LeaveNoteToolCatalog.toolName,
                IOSRelayToolCatalog.deviceListToolName,
                IOSRelayToolCatalog.sendToDeviceToolName,
                IOSRelayToolCatalog.deviceCallToolName,
                IOSRelayToolCatalog.deviceScreenSnapshotToolName,
                IOSRelayToolCatalog.deviceScreenRecordToolName,
                IOSRelayToolCatalog.deviceSendFileToolName,
                IOSRelayToolCatalog.delegateToToolName,
                VoiceCallTool.name,
            ]
            if snapshot.agentRuntime.miniApp.enabled { residentTools.append("miniapp_list") }
            if offersStorylines { residentTools.append(CloudStorylineTool.name) }
            if canCreateSpecialistBot {
                residentTools.append(BotCollaborationToolCatalog.createToolName)
            }
            if declaresNativeUI {
                residentTools.append(nativeTool)
            }
            if declaresLiveWidget {
                residentTools.append(liveTool)
            }
            if !excludedToolNames.isEmpty {
                residentTools.removeAll { excludedToolNames.contains($0) }
            }
            exposureBridge.exposeToolNames(names: residentTools)
        }
        if includesPhoneTools {
            exposureBridge.exposeToolNames(names: Array(IOSPhoneControlToolCatalog.toolNames).sorted())
        }
        let passthroughNames = Self.firstRoundPassthroughToolNames(
            for: messages,
            availableToolNames: cachedCatalog.availableToolNames
        )
        if !passthroughNames.isEmpty {
            exposureBridge.exposeToolNames(names: passthroughNames)
        }
        exposureBridge.restoreExecutedTools(tools: recentToolsForExposure(in: messages))
        if let provider = voiceTarget?.provider ?? botTarget?.provider ?? makeProviderSetting(),
           PromptTranscriptCapabilities.companion.resolve(setting: provider, model: model).toolAdditions {
            // Native tool additions remain at their historical load point across user turns.
            // Restore names against this run's filtered catalog, never old schemas/executors.
            exposureBridge.exposeToolNames(names: PromptTranscript.shared.currentToolNames(messages: messages))
        }
        state.toolExposureBridge = exposureBridge
        return parameters(tools: exposureBridge.visibleTools())
    }

    func currentToolDeclarationNames() -> [String] {
        makeTextGenerationParams().tools.map(\.name)
    }

    static let maxFirstRoundPassthroughTools = 6

    /// Picks up to 6 intent-matched tools from the already capability- and
    /// entitlement-filtered declaration catalog so Round 0 avoids unnecessary
    /// `tool_search` hops while keeping approvals untouched.
    static func firstRoundPassthroughToolNames(
        for messages: [UIMessage],
        availableToolNames: Set<String>
    ) -> [String] {
        let rawPrompt = messages
            .last(where: { $0.role == MessageRole.user })
            .map(ChatRuntimeContextBuilder.realUserText) ?? ""
        guard !rawPrompt.isEmpty else { return [] }
        let lower = rawPrompt.lowercased()

        let intentBuckets: [(keywords: [String], tools: [String])] = [
            (["mcp", "url"], ["mcp_manage"]),
            (["设置", "配置", "api key", "provider", "ssh", "云端", "语音", "权限"], ["app_config"]),
            (["输入框", "草稿", "代发"], ["composer_draft"]),
            (["待办", "便签", "留言", "专职", "设备", "todo", "bot"], ["data_manage"]),
            (["日程", "日历", "会议", "约会", "安排", "calendar", "schedule", "meeting", "event"],
             [IOSAppleAgentToolCatalog.calendarEventsList,
              IOSAppleAgentToolCatalog.calendarEventCreate,
              IOSAppleAgentToolCatalog.calendarEventUpdate]),
            (["提醒", "待办", "reminder", "todo", "task"],
             [IOSAppleAgentToolCatalog.remindersList,
              IOSAppleAgentToolCatalog.reminderCreate,
              IOSAppleAgentToolCatalog.reminderComplete]),
            (["天气", "温度", "降雨", "预报", "weather", "forecast"],
             [IOSWeatherToolCatalog.toolName]),
            (["健康", "步数", "心率", "睡眠", "运动", "锻炼", "health", "steps", "sleep", "workout"],
             [IOSHealthAgentToolCatalog.toolName,
              IOSAppleAgentToolCatalog.workoutPlanPreview]),
            (["通知", "闹钟", "notification", "alarm"],
             [IOSAppleAgentToolCatalog.notificationSchedule,
              IOSAppleAgentToolCatalog.alarmSchedule,
              IOSAppleAgentToolCatalog.alarmsList]),
            (["手机控制", "点手机", "操作手机", "自动点击", "phone control", "phone automation"],
             [IOSPhoneControlToolCatalog.preflightToolName]),
            (["工作区", "文件", "保存文档", "workspace", "artifact"],
             ["workspace_list", "workspace_read", "workspace_search"]),
            (["快捷指令", "shortcut", "homekit", "米家", "开灯", "关灯", "备忘录", "专注模式", "低电量"],
             [IOSShortcutRunnerToolCatalog.toolName, IOSShortcutAuthoringToolCatalog.compose]),
        ]

        let matchedBuckets = intentBuckets
            .filter { bucket in bucket.keywords.contains { lower.contains($0) } }
            .map { $0.tools.filter { availableToolNames.contains($0) } }
            .filter { !$0.isEmpty }
        guard !matchedBuckets.isEmpty else { return [] }

        var selected: [String] = []
        var seen: Set<String> = []
        let maxDepth = matchedBuckets.map(\.count).max() ?? 0
        for depth in 0..<maxDepth {
            for bucketTools in matchedBuckets where depth < bucketTools.count {
                let toolName = bucketTools[depth]
                if seen.insert(toolName).inserted {
                    selected.append(toolName)
                    if selected.count >= maxFirstRoundPassthroughTools {
                        return selected
                    }
                }
            }
        }
        return selected
    }

    private func ishToolNamesForCurrentTurn() -> [String] {
        enabledModelToolNamesForDefaultBundle(IOSAgentTerminalToolCatalog.supportedToolNames)
    }

    #if DEBUG
    static func auxiliaryTextGenerationParamsForTesting(
        model: Model,
        assistantHeaders: [CustomHeader] = [],
        assistantBodies: [CustomBody] = []
    ) -> TextGenerationParams {
        makeAuxiliaryTextGenerationParams(
            model: model,
            assistantHeaders: assistantHeaders,
            assistantBodies: assistantBodies
        )
    }

    func beginSuggestionRequestForTesting() -> UUID {
        beginSuggestionRequest()
    }

    func applySuggestionsForTesting(
        _ suggestions: [String],
        requestToken: UUID,
        conversationId: KotlinUuid?
    ) {
        applySuggestions(
            suggestions,
            requestToken: requestToken,
            conversationId: conversationId
        )
    }

    /// Test accessor for the resolved generation params (reads real
    /// Assistant/Model values + resolveSessionDefaults).
    func textGenerationParamsForTesting(includePhoneControlTools: Bool = false) -> TextGenerationParams {
        makeTextGenerationParams(includePhoneControlTools: includePhoneControlTools)
    }

    /// P0-a: the run bridge built by the latest assembly (nil until
    /// makeTextGenerationParams ran). Test accessor for the exposure contract.
    func toolExposureBridgeForTesting() -> IosToolExposureBridge? {
        lastAssembledToolExposureBridge
    }

    func persistPendingAssistantRegenerationForTesting(
        conversationId: KotlinUuid,
        targetMessageIndex: Int,
        generatedMessageIndex: Int,
        snapshot: [UIMessage]
    ) async -> Bool {
        guard let store = conversationStore, let conversation = store.currentConversation else { return false }
        let node = conversation.messageNodes[targetMessageIndex]
        let pending = PendingAssistantRegeneration(
            conversationId: conversationId,
            targetNodeId: node.id, selectedMessageId: node.currentMessage.id,
            precedingUserId: snapshot[generatedMessageIndex - 1].id,
            originalTail: Array(conversation.currentMessages.dropFirst(generatedMessageIndex))
        )
        pendingAssistantRegeneration = pending
        messages = snapshot
        return await persistMessagesSnapshot(
            snapshot,
            targetConversationId: conversationId,
            pendingRegeneration: pending,
            regenerationOutput: Array(snapshot.dropFirst(generatedMessageIndex)),
            store: store,
            writeBaseline: store.writeBaseline(for: conversationId)
        )
    }
    #endif

    static func isLocalBackgroundLifecycleMessage(_ rawMessage: String) -> Bool {
        let trimmed = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let knownPrefixes = [
            "后台生成已停止",
            "后台生成被系统中断",
            "后台任务包含不能安全自动重放的操作",
            "后台回复连接中断",
            "回复已恢复，但工具阶段未能继续",
            "子代理已达到运行时限",
        ]
        return knownPrefixes.contains { trimmed.hasPrefix($0) }
    }

    static func userFacingGenerationError(_ rawMessage: String, modelId: String? = nil) -> String {
        let raw = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.contains(IOSChatGptSiwcConstants.regionDeniedMessage) {
            return IOSChatGptSiwcConstants.regionDeniedMessage
        }
        if raw.contains(OutboundMedia.unsupportedInput) || raw.contains("subscription_sharing_unsupported_capability") {
            return OutboundMedia.unsupportedInput
        }
        if isLocalBackgroundLifecycleMessage(raw) {
            return raw
        }
        let lowercased = raw.lowercased()
        // NSError diagnostics contain addresses and task IDs whose digits are not HTTP status codes.
        let isURLSessionFailure = lowercased.contains("nsurlerrordomain")
        let prefix: String
        if lowercased.contains("request snapshot ledger write failed") {
            prefix = IOSAppLocalization.string(
                "请求尚未发送，因为本地运行记录写入失败。请重试；若问题持续，请检查设备可用存储空间。",
                defaultValue: "请求尚未发送，因为本地运行记录写入失败。请重试；若问题持续，请检查设备可用存储空间。"
            )
        } else if !isURLSessionFailure && isContentSafetyRejection(lowercased) {
            prefix = IOSAppLocalization.string(
                "上游模型触发了内容安全拦截，可换个说法或切换模型重试。",
                defaultValue: "上游模型触发了内容安全拦截，可换个说法或切换模型重试。"
            )
        } else if !isURLSessionFailure && (lowercased.contains("invalid api key") ||
            lowercased.contains("incorrect api key") ||
            lowercased.contains("unauthorized") ||
            lowercased.contains("401")) {
            prefix = IOSAppLocalization.string(
                "API Key 无效或没有权限。请回到「服务商」确认 Key 是否填写正确，并确认它有访问当前服务商的权限。",
                defaultValue: "API Key 无效或没有权限。请回到「服务商」确认 Key 是否填写正确，并确认它有访问当前服务商的权限。"
            )
        } else if !isURLSessionFailure && (lowercased.contains("model_not_found") ||
                    lowercased.contains("model not found") ||
                    lowercased.contains("does not exist") ||
                    lowercased.contains("not found") ||
                    lowercased.contains("404")) {
            let trimmedModelId = modelId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let suffix = trimmedModelId.isEmpty
                ? ""
                : IOSAppLocalization.formatted(
                    "当前 Model ID：%@。",
                    defaultValue: "当前 Model ID：%@。",
                    arguments: [trimmedModelId]
                )
            prefix = IOSAppLocalization.string(
                "模型不可用、模型不存在，或当前 Base URL 不支持这个聊天路径。请在「默认模型」选择当前服务商支持的模型。",
                defaultValue: "模型不可用、模型不存在，或当前 Base URL 不支持这个聊天路径。请在「默认模型」选择当前服务商支持的模型。"
            ) + suffix
        } else if lowercased.contains("network") ||
                    lowercased.contains("internet") ||
                    lowercased.contains("offline") ||
                    lowercased.contains("timed out") ||
                    lowercased.contains("timeout") ||
                    lowercased.contains("cannot connect") ||
                    lowercased.contains("could not connect") ||
                    lowercased.contains("dns") ||
                    lowercased.contains("connection refused") ||
                    lowercased.contains("nsurlerror") {
            prefix = IOSAppLocalization.string(
                "网络连接失败。请检查网络、Base URL 和服务商状态后重试。",
                defaultValue: "网络连接失败。请检查网络、Base URL 和服务商状态后重试。"
            )
        } else {
            prefix = IOSAppLocalization.string(
                "请求失败。请检查服务商配置后重试。",
                defaultValue: "请求失败。请检查服务商配置后重试。"
            )
        }

        guard !raw.isEmpty else { return prefix }
        return prefix + "\n\n" + IOSAppLocalization.formatted(
            "原始错误：%@",
            defaultValue: "原始错误：%@",
            arguments: [truncatedError(raw)]
        )
    }

    private static func isContentSafetyRejection(_ lowercased: String) -> Bool {
        if let status = IOSSubAgentModelPool.providerHTTPStatus(in: lowercased),
           status != 400 && status != 422 {
            return false
        }
        if lowercased.contains("new_sensitive")
            || lowercased.contains("(1027)")
            || lowercased.firstMatch(of: /"(?:code|type)"\s*:\s*"(?:content_filter|content_policy|content_policy_violation)"/) != nil
            || lowercased.contains("blocked by content")
            || lowercased.contains("sensitive_content")
            || lowercased.contains("data_inspection_failed")
            || lowercased.contains("moderation_blocked")
            || lowercased.contains("内容安全")
            || lowercased.contains("敏感内容") {
            return true
        }
        if lowercased.contains("1027")
            && (lowercased.contains("sensitive") || lowercased.contains("422") || lowercased.contains("output")) {
            return true
        }
        if lowercased.contains("unprocessable_entity_error")
            && (lowercased.contains("sensitive")
                || lowercased.contains("safety")
                || lowercased.contains("content filter")
                || lowercased.contains("content policy")) {
            return true
        }
        if lowercased.contains("safety")
            && (lowercased.contains("block")
                || lowercased.contains("filter")
                || lowercased.contains("violat")
                || lowercased.contains("reject")
                || lowercased.contains("prohibited")
                || lowercased.contains("intercept")) {
            return true
        }
        return false
    }

    private static func truncatedError(_ value: String, maxLength: Int = 700) -> String {
        guard value.count > maxLength else { return value }
        return String(value.prefix(maxLength)) + "..."
    }

    var isMiniAppRuntimeEnabled: Bool {
        sharedSettings.agentRuntime.miniApp.enabled
    }

    private var isWebMountRuntimeEnabled: Bool {
        true
    }

    private func isSlice3ToolEnabled(_ toolName: String) -> Bool {
        switch toolName {
        case "mcp_call", "mcp_test":
            isCapabilityPolicyEnabled("ios.mcp.tool_call")
        case "mcp_list", "mcp_import_from_skill",
             "skills_list", "use_skill", "skill_validate", "skill_import", "soul_import", "skill_enable", "skill_disable":
            true
        case let name where AgentSoulToolCatalog.toolNames.contains(name):
            true
        case let name where IOSRecipeToolCatalog.toolNames.contains(name):
            true
        case let name where IOSPluginToolCatalog.toolNames.contains(name):
            true
        case "subagent_dispatch":
            isCapabilityPolicyEnabled("ios.agent.subagent_dispatch")
        case "model_council_run":
            isCapabilityPolicyEnabled("ios.agent.model_council_run")
        default:
            false
        }
    }

    // 工具暴露只取决于用户设置的能力策略。不走 permissionsStatus()：它会逐个探测
    // 系统授权（定位、相册、钱包、录屏等），每次发送在主线程上同步阻塞近百毫秒。
    private func isCapabilityPolicyEnabled(_ capabilityId: String) -> Bool {
        guard let localToolExecutor else { return true }
        return localToolExecutor.permissionPolicy(capabilityId: capabilityId) != .disabled
    }

    private func enabledModelToolNamesForDefaultBundle(_ names: Set<String>) -> [String] {
        let entitledMap = ChatStaticToolDeclarationCache.defaultEntitledCapabilityByToolName
        return names.filter { toolName in
            guard let capabilityId = entitledMap[toolName] else { return false }
            guard let localToolExecutor else { return true }
            return localToolExecutor.permissionPolicy(capabilityId: capabilityId) != .disabled
        }
        .sorted()
    }

    func enabledModelToolNames(
        _ names: Set<String>,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> [String] {
        names.filter { toolName in
            guard let capability = IOSCapabilityRegistry.capabilities.first(where: { $0.modelToolNames.contains(toolName) }),
                  capability.status != .unsupported,
                  IOSSystemPermissionCoordinator.missingEntitlements(
                      for: capability,
                      bundleIdentifier: bundleIdentifier,
                      infoDictionary: infoDictionary
                  ).isEmpty else {
                return false
            }
            guard let localToolExecutor else { return true }
            return localToolExecutor.permissionPolicy(capabilityId: capability.id) != .disabled
        }
        .sorted()
    }
}

/// Process-lifetime bounded cache for immutable Kotlin `Tool` declaration catalogs
/// and default-bundle entitlement lookups used by `ChatViewModel.makeTextGenerationParams`.
@MainActor
final class ChatStaticToolDeclarationCache {
    static let shared = ChatStaticToolDeclarationCache()
    private static let maxEntries = 8

    struct MCPToolFingerprint: Equatable {
        let serverName: String
        let toolName: String
        let description: String?
        let inputSchema: String?
    }

    struct CatalogKey: Equatable {
        let searchEnabled: Bool
        let memoryWikiEnabled: Bool
        let imageGenerationConfigured: Bool
        let hasLocalToolExecutor: Bool
        let isWebMountRuntimeEnabled: Bool
        let ishToolNames: [String]
        let appleToolNames: [String]
        let includesPhoneTools: Bool
        let mcpNetworkEnabled: Bool
        let mcpFingerprint: [MCPToolFingerprint]
        let isOrchestratedChild: Bool
        let miniAppEnabled: Bool
        let canCreateSpecialistBot: Bool
        let isSpecialistBot: Bool
        let onlineDevices: [IOSPairedDeviceCapabilitiesSnapshot]
        let execJavaScriptEnabled: Bool
        let modelCouncilEnabled: Bool
        let dynamicCatalogRevision: Int64?
        let dynamicCatalogContentHash: String?
        let excludedToolNames: Set<String>
    }

    struct CachedCatalog {
        let toolDeclarations: [Tool]
        let availableToolNames: Set<String>
        let recipeSearchInfo: [String: String]
    }

    /// Precomputed once from `Bundle.main` (which is immutable for the app process lifetime).
    static let defaultEntitledCapabilityByToolName: [String: String] = {
        let bundleIdentifier = Bundle.main.bundleIdentifier
        let infoDictionary = Bundle.main.infoDictionary
        var mapping: [String: String] = [:]
        for capability in IOSCapabilityRegistry.capabilities where capability.status != .unsupported {
            guard IOSSystemPermissionCoordinator.missingEntitlements(
                for: capability,
                bundleIdentifier: bundleIdentifier,
                infoDictionary: infoDictionary
            ).isEmpty else {
                continue
            }
            for toolName in capability.modelToolNames where mapping[toolName] == nil {
                mapping[toolName] = capability.id
            }
        }
        return mapping
    }()

    static let searchTools: [Tool] = [
        ToolKt.createSearchWebToolDeclaration(),
        ToolKt.createScrapeWebToolDeclaration(),
    ]
    static let memoryWikiTool: Tool = IOSMemoryToolExecutor.declaration()
    static let imageGenTool: Tool = ToolKt.createImageGenToolDeclaration()
    static let workspaceTools: [Tool] = ToolKt.iosToolDeclarations(
        names: Array(IOSWorkspaceToolCatalog.supportedToolNames).sorted()
    )
    static let webMountTools: [Tool] = ToolKt.iosToolDeclarations(
        names: IOSWebMountToolCatalog.supportedToolNames.subtracting([PageReading.name]).sorted()
    ) + [IOSWebMountToolCatalog.readPageDeclaration]
    static let baseBlock1Tools: [Tool] = {
        var tools: [Tool] = []
        tools.append(contentsOf: ToolKt.iosToolDeclarations(names: Array(IOSSkillToolCatalog.toolNames).sorted()))
        tools.append(ToolKt.createSoulImportToolDeclaration())
        tools.append(contentsOf: AgentSoulToolDeclarationsKt.createAgentSoulToolDeclarations())
        tools.append(contentsOf: ToolKt.iosToolDeclarations(names: IOSRecipeToolCatalog.toolNames.subtracting(IOSScriptManifest.managementNames).sorted()))
        tools.append(contentsOf: IOSScriptManifest.declarations)
        tools.append(contentsOf: IOSPluginToolCatalog.declarations)
        return tools
    }()
    static let baseBlock2Tools: [Tool] = {
        var tools: [Tool] = []
        tools.append(contentsOf: IOSWakeToolCatalog.declarations)
        tools.append(contentsOf: IOSShortcutAuthoringToolCatalog.declarations)
        tools.append(contentsOf: IOSShortcutRunnerToolCatalog.declarations)
        tools.append(IOSPhoneControlToolCatalog.preflightDeclaration)
        return tools
    }()
    static let mcpCallTool: Tool = ToolKt.createMcpCallToolDeclaration()
    static let mcpManagementAllTools: [Tool] = ToolKt.iosToolDeclarations(
        names: Array(IOSMcpManagementToolCatalog.toolNames).sorted()
    )
    static let mcpManagementOfflineTools: [Tool] = {
        var names = Array(IOSMcpManagementToolCatalog.toolNames)
        names.removeAll { $0 == "mcp_test" || $0 == "mcp_import_from_skill" }
        return ToolKt.iosToolDeclarations(names: names.sorted())
    }()
    static let baseBlock3Tools: [Tool] = {
        var tools: [Tool] = []
        tools.append(contentsOf: ToolKt.iosToolDeclarations(
            names: ["spawn_agent", "list_agents", "interrupt_agent", "send_message", "followup_task", "wait_agent"]
        ).map { tool in
            guard tool.name == "spawn_agent",
                  let json = tool.parametersJsonSchema(),
                  var schema = ChatToolCallParsing.jsonObject(json),
                  var properties = schema["properties"] as? [String: Any] else { return tool }
            properties["execution_mode"] = [
                "type": "string",
                "enum": ["ephemeral", "durable"],
                "description": "Use ephemeral for a one-shot read-only check, or durable when the user may need the transcript or followup."
            ]
            schema["properties"] = properties
            let declaration = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
                toolId: tool.name, version: "1", description: tool.description_,
                inputsJson: IOSWorkspaceStore.json(schema), effectClass: "pure"
            )
            return tool.doCopy(
                name: tool.name, description: tool.description_, parameters: declaration.parameters,
                systemPrompt: tool.systemPrompt, needsApproval: tool.needsApproval,
                allowsAutoApproval: tool.allowsAutoApproval, mandatoryApproval: tool.mandatoryApproval,
                execute: tool.execute
            )
        })
        tools.append(contentsOf: ToolKt.iosToolDeclarations(names: ["session_search", "session_read"]))
        tools.append(contentsOf: ToolKt.iosToolDeclarations(names: ["history_search", "history_fetch"]))
        tools.append(contentsOf: IOSCurrentTimeToolCatalog.declarations)
        return tools
    }()
    static let baseBlock4Tools: [Tool] = {
        var tools: [Tool] = []
        tools.append(contentsOf: ToolKt.iosToolDeclarations(names: IOSProviderConfigToolCatalog.toolNames.sorted()).map { tool in
            guard tool.name == "settings_set_model_slot" else { return tool }
            let slots = IOSProviderConfigToolService.availableSlots
            let schema: [String: Any] = ["type": "object", "required": ["slot"], "properties": [
                "slot": ["type": "string", "enum": slots] as [String: Any],
                "model_id": ["type": "string"], "model_ref": ["type": "string"]
            ]]
            return IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
                toolId: tool.name, version: "1", description: "按模型 UUID 或唯一匹配的 model_ref 设置模型槽。voice 或 automation 的 model_id 传空字符串跟随对话。",
                inputsJson: IOSWorkspaceStore.json(schema), effectClass: "pure")
        })
        tools.append(contentsOf: ToolKt.iosToolDeclarations(names: Array(IOSThemePackToolCatalog.toolNames).sorted()))
        tools.append(contentsOf: ToolKt.iosToolDeclarations(names: Array(IOSSSHProfileToolCatalog.toolNames).sorted()))
        tools.append(contentsOf: ToolKt.iosToolDeclarations(names: Array(IOSSSHKeyToolCatalog.toolNames).sorted()))
        tools.append(contentsOf: ToolKt.iosToolDeclarations(names: ["tools_list"]))
        tools.append(contentsOf: ToolKt.iosToolDeclarations(names: ["runtime_status"]))
        return tools
    }()
    static let execTools: [Tool] = [
        ToolKt.createExecToolDeclaration(),
        ToolKt.createWaitToolDeclaration(),
    ]
    static let modelCouncilTool: Tool = ToolKt.createModelCouncilRunToolDeclaration()
    static let askUserTool: Tool = ToolKt.createAskUserToolDeclaration()

    private var entries: [(key: CatalogKey, value: CachedCatalog)] = []

    #if DEBUG
    private(set) var buildCountForTesting = 0

    func resetForTesting() {
        entries.removeAll(keepingCapacity: false)
        buildCountForTesting = 0
    }
    #endif

    func catalog(for key: CatalogKey, build: () -> CachedCatalog) -> CachedCatalog {
        if let index = entries.firstIndex(where: { $0.key == key }) {
            let hit = entries[index]
            if index != entries.count - 1 {
                entries.remove(at: index)
                entries.append(hit)
            }
            return hit.value
        }
        #if DEBUG
        buildCountForTesting += 1
        #endif
        let built = build()
        if entries.count >= Self.maxEntries {
            entries.removeFirst()
        }
        entries.append((key: key, value: built))
        return built
    }
}

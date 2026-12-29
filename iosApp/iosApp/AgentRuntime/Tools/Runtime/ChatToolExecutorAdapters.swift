import Foundation
@preconcurrency import Shared

@MainActor
extension ChatToolRuntime {
    func backgroundToolExecutors(
        providerSetting: ProviderSetting,
        params: TextGenerationParams,
        runId: String,
        toolExposureBridge: IosToolExposureBridge? = nil,
        conversationId: KotlinUuid? = nil,
        /// Job-owned display messages for image enrichment and transcript-scoped tools.
        /// Must be the snapshot that owns this tool call — not a live store read.
        messages: [UIMessage] = [],
        mediaSnapshot: IOSChatBackgroundMessagesSnapshot? = nil,
        executionPolicy: IOSExecutionPolicySnapshot? = nil,
        dynamicToolSnapshot: IOSDynamicToolCatalogSnapshot? = nil,
        voiceCallEpoch: Int? = nil
    ) -> [String: any IOSToolExecutor] {
        // Restored jobs from before policy snapshots still need a policy Jev can tighten.
        let policy = executionPolicy ?? IOSExecutionPolicyContext.snapshot
            ?? localToolExecutor?.executionPolicySnapshot(
                execJavaScriptEnabled: effectiveExecJavaScriptEnabled,
                webSearchEnabled: effectiveWebSearchEnabled,
                mcpEnabled: sharedSettings.isCapabilityGateEnabled(.mcp)
            )
        return backgroundToolExecutorsWithCurrentPolicy(
            providerSetting: providerSetting,
            params: params,
            runId: runId,
            toolExposureBridge: toolExposureBridge,
            conversationId: conversationId,
            messages: messages,
            mediaSnapshot: mediaSnapshot,
            executionPolicy: policy,
            dynamicToolSnapshot: dynamicToolSnapshot,
            voiceCallEpoch: voiceCallEpoch
        )
    }

    private func backgroundToolExecutorsWithCurrentPolicy(
        providerSetting: ProviderSetting,
        params: TextGenerationParams,
        runId: String,
        toolExposureBridge: IosToolExposureBridge?,
        conversationId: KotlinUuid?,
        messages: [UIMessage],
        mediaSnapshot: IOSChatBackgroundMessagesSnapshot?,
        executionPolicy: IOSExecutionPolicySnapshot?,
        dynamicToolSnapshot: IOSDynamicToolCatalogSnapshot?,
        voiceCallEpoch: Int?
    ) -> [String: any IOSToolExecutor] {
        var executors: [String: any IOSToolExecutor] = [:]
        let availableToolNames = Set(params.tools.map(\.name))
        if availableToolNames.contains(CloudStorylineTool.name) {
            executors[CloudStorylineTool.name] = storylineExecutor(conversationId: conversationId) { messages }
        }
        if availableToolNames.contains(IOSWatchVideo.name) {
            // Only the original display messages retain the video and its part index after upload projection.
            executors[IOSWatchVideo.name] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { [self] _, input, _ in
                .filled(await IOSWatchVideo.execute(input, conversationId: conversationId?.toHexDashString(), messages: messages, runtime: self,
                                                   runId: runId, progress: { _ in }))
            }
        }
        if availableToolNames.contains(MediaPlaybackTool.name) {
            executors[MediaPlaybackTool.name] = IOSClosureToolExecutor { _, input, _ in
                .filled(AgentMediaPlayback.shared.execute(input, messages: mediaSnapshot?.messages ?? messages))
            }
        }
        if availableToolNames.contains(VoiceMessageTool.name) {
            executors[VoiceMessageTool.name] = voiceMessageExecutor { mediaSnapshot?.messages ?? messages }
        }
        if availableToolNames.contains(VoiceCallTool.name) {
            executors[VoiceCallTool.name] = voiceCallToolExecutor(conversationId: conversationId, epoch: voiceCallEpoch)
        }
        if availableToolNames.contains(VoiceSendToChatRequest.name) {
            executors[VoiceSendToChatRequest.name] = voiceSendToChatToolExecutor(conversationId: conversationId, epoch: voiceCallEpoch)
        }
        if availableToolNames.contains(VoiceCompanionRequest.name) {
            executors[VoiceCompanionRequest.name] = voiceCompanionSetToolExecutor(conversationId: conversationId, epoch: voiceCallEpoch)
        }
        if availableToolNames.contains(VoiceCompanionRequest.statusToolName) {
            executors[VoiceCompanionRequest.statusToolName] = voiceCompanionStatusToolExecutor(conversationId: conversationId, epoch: voiceCallEpoch)
        }
        for name in IOSShortcutAuthoringToolCatalog.toolNames where availableToolNames.contains(name) {
            executors[name] = IOSClosureToolExecutor { _, arguments, _ in
                .filled(await IOSShortcutAuthoringToolExecutor.execute(input: arguments))
            }
        }
        for name in IOSShortcutRunnerToolCatalog.toolNames where availableToolNames.contains(name) {
            executors[name] = IOSClosureToolExecutor { _, _, _ in
                .failed(IOSShortcutRunnerToolExecutor.backgroundDeniedJSON())
            }
        }
        let phoneExecutor = IOSPhoneControlToolExecutor(runID: runId,
            highRiskAutoApprove: executionPolicy?.highRiskAutoApproveEnabled, observabilityStore: observabilityStore)
        for name in IOSPhoneControlToolCatalog.toolNames where availableToolNames.contains(name) {
            if name == "phone_add_app" {
                executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] toolName, arguments, isUserInitiated in
                    guard let self else { return .failed("Chat runtime is unavailable.") }
                    if !isUserInitiated,
                       !self.effectiveHighRiskAutoApproveEnabled,
                       IOSPhoneControlController.shared.ownerRunID == runId,
                       IOSPhoneControlToolExecutor.requiresBackgroundAddAppDenial(
                           arguments: arguments,
                           controller: .shared
                       ) {
                        return .denied(IOSPhoneControlToolExecutor.backgroundAddAppDenialJSON())
                    }
                    return await phoneExecutor.execute(
                        name: toolName,
                        arguments: arguments,
                        isUserInitiated: isUserInitiated
                    )
                }
            } else {
                executors[name] = phoneExecutor
            }
        }
        for name in IOSWakeToolCatalog.toolNames where availableToolNames.contains(name) {
            executors[name] = IOSToolCallClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] tool in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                return .filled(await IOSWakeToolExecutor.execute(
                    tool: tool,
                    runID: runId,
                    conversationID: conversationId?.toHexDashString(),
                    messages: messages,
                    scheduler: self.wakeScheduler
                ))
            }
        }
        // Jev 自动批准复核：后台没有审批卡，收紧后各执行器按原逻辑返回"需回到 App 确认"。
        let recentUserTexts = messages.filter { $0.role == MessageRole.user }.suffix(3).map { $0.toText() }
        let tighten: @MainActor (String, String) async -> Bool = { [weak self] name, arguments in
            guard let self else { return false }
            return await self.shouldTightenAutoApproval(
                toolCall: self.toolCall(name: name, input: arguments),
                recentUserTexts: recentUserTexts,
                runId: runId,
                conversationId: conversationId,
                toolExposureBridge: toolExposureBridge
            )
        }

        // P0-a: tool_search is a local discovery call, safe in background. The
        // background job owns its own bridge instance (rebuilt from the handoff
        // declarations with exposure reset — the foreground's expanded hits are
        // not transferred). IOSAgentToolEngine re-derives params from the same
        // bridge after every batch (Fix C), so hits expanded inside a
        // background round become callable on the next background round.
        if availableToolNames.contains("tool_search") {
            executors["tool_search"] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { _, arguments, _ in
                guard let bridge = toolExposureBridge else {
                    return .failed("tool_search is unavailable in this run.")
                }
                // Jev Phase 1：后台与前台共用语义发现服务（off 零网络）。
                let output = await IOSJevToolDiscoveryService.execute(
                    argumentsJson: arguments,
                    selectedTaskText: messages.reversed().first(where: { $0.role == MessageRole.user })?.toText() ?? "",
                    bridge: bridge,
                    identity: IOSJevToolDiscoveryService.RunIdentity(
                        runId: runId,
                        turnBudgetKey: IOSJevToolDiscoveryService.turnBudgetKey(runId: runId)
                    )
                )
                return .filled(output)
            }
        }
        // M5: tools_list 与 tool_search 同属本地目录调用（discovery 引导引用它）——
        // 后台安全，注册为桥的本地执行（返回全目录 {name, description} 清单）。
        if availableToolNames.contains("tools_list") {
            executors["tools_list"] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { _, _, _ in
                guard let bridge = toolExposureBridge else {
                    return .failed("tools_list is unavailable in this run.")
                }
                return .filled(bridge.executeToolsList())
            }
        }

        // Dynamic plugins are background-capable only when the exact
        // process-local snapshot opted in and the handler is declarative or
        // remote read-only. Restricted JS, side effects, Shell/Python/iSH and
        // cold-restored name-only payloads never enter this table.
        for descriptor in dynamicToolSnapshot?.backgroundEligibleDescriptors ?? []
        where availableToolNames.contains(descriptor.toolId) {
            executors[descriptor.toolId] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] _, arguments, _ in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                return await self.pluginExecution.executeBackgroundPlugin(
                    descriptor: descriptor,
                    argumentsJSON: arguments,
                    providerSetting: providerSetting,
                    params: params,
                    runId: runId,
                    conversationId: conversationId,
                    bridge: toolExposureBridge,
                    executionPolicy: executionPolicy
                )
            }
        }

        for name in IOSSearchExecutor.supportedToolNames where availableToolNames.contains(name) {
            executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] toolName, arguments, _ in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                switch self.searchToolPermission() {
                case .denied(let reason): return .denied(reason)
                case .needsApproval:
                    return .denied("后台生成期间需要回到 App 确认网络搜索或网页读取。")
                case .allow: break
                }
                let result = await self.dispatchSearchToolOutput(self.toolCall(name: toolName, input: arguments))
                // P2-a: 后台 run 标记到 run 锚定会话（conversationId 由 job 传入），
                // 不得标到前台当前会话。
                self.markMemoryPollutionIfNeeded(
                    toolName: toolName,
                    outputText: result.text,
                    conversationId: conversationId
                )
                return .filledParts(result.parts)
            }
        }

        if localToolExecutor != nil {
            for name in IOSWorkspaceToolCatalog.supportedToolNames where availableToolNames.contains(name) {
                executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy, tighten: tighten) { [weak self] toolName, arguments, _ in
                    guard let self else { return .failed("Chat runtime is unavailable.") }
                    let toolCall = self.toolCall(name: toolName, input: arguments)
                    let output = await self.workspaceToolExecutionOutput(toolCall, isUserInitiated: false)
                    if case .needsUserAction(let reason) = output {
                        return .denied("后台生成期间需要回到 App 确认 Workspace 操作：\(reason)")
                    }
                    return .filled(ChatToolOutputFormatter.workspaceResultText(for: toolCall, output: output))
                }
            }

            for name in IOSAgentTerminalToolCatalog.supportedToolNames
            where availableToolNames.contains(name) {
                executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy, tighten: tighten) { [weak self] toolName, arguments, _ in
                    guard let self else { return .failed("Chat runtime is unavailable.") }
                    let toolCall = self.toolCall(name: toolName, input: arguments)
                    let output = await self.ishToolExecutionOutput(
                        toolCall,
                        isUserInitiated: self.isIshAutoApproved(
                            toolName: toolName,
                            input: arguments,
                            runId: runId,
                            conversationId: conversationId
                        )
                    )
                    if case .needsUserAction(let reason) = output {
                        return .denied("后台生成期间需要回到 App 确认终端操作：\(reason)")
                    }
                    return .filled(ChatToolOutputFormatter.ishHandoffResultText(for: toolCall, output: output))
                }
            }
        }

        if isWebMountRuntimeEnabled {
            for name in IOSWebMountToolCatalog.supportedToolNames.union(IOSWebMountToolCatalog.unsupportedToolNames)
            where availableToolNames.contains(name) {
                executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy, tighten: tighten) { [weak self] toolName, arguments, _ in
                    guard let self else { return .failed("Chat runtime is unavailable.") }
                    let toolCall = self.toolCall(name: toolName, input: arguments)
                    let output = await self.webMountToolExecutionOutput(
                        toolCall,
                        isUserInitiated: false,
                        runId: runId,
                        conversationId: conversationId
                    )
                    if case .needsUserAction(let reason) = output {
                        return .denied("后台生成期间需要回到 App 确认 WebMount 操作：\(reason)")
                    }
                    let resultText = ChatToolOutputFormatter.webMountResultText(for: toolCall, output: output)
                    if output.isWebMountOutcomeUnknown {
                        return .outcomeUnknown([UIMessagePart.Text(text: resultText, metadata: nil)])
                    }
                    return .filled(resultText)
                }
            }
        }

        if availableToolNames.contains("memory_tool") {
            executors["memory_tool"] = IOSClosureToolExecutor(executionPolicy: executionPolicy, tighten: tighten) { [weak self] _, arguments, _ in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                let policy = self.memoryToolWritePolicy(input: arguments, isUserInitiated: false, conversationId: conversationId)
                if case .needsUserAction(let reason) = policy {
                    return .denied("后台生成期间需要回到 App 确认记忆写入：\(reason)")
                }
                return .filled(self.dispatchMemoryToolCall(self.toolCall(name: "memory_tool", input: arguments), writePolicy: policy, conversationId: conversationId))
            }
        }

        if availableToolNames.contains("generate_image") {
            let enrichMessages = messages
            executors["generate_image"] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] _, arguments, _ in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                return .filledParts(
                    await self.dispatchImageToolCall(
                        self.toolCall(name: "generate_image", input: arguments),
                        messages: enrichMessages
                    )
                )
            }
        }

        // Advanced tools in background. The foreground approval UI cannot surface
        // during a BGContinuedProcessingTask, so:
        //  - subagent_dispatch: orchestration may run when enabled. The worker is
        //    read-only and every nested tool keeps its own permission boundary.
        //  - mcp_call uses the foreground high-risk policy.
        //  - model_council_run: DENIED in background. A council run is a long,
        //    multi-seat/multi-round streaming sequence (many sequential HTTP calls,
        //    potentially tens of minutes) that occupies a single executor step. The
        //    BGTask expirationHandler cannot interrupt an in-flight streamText, so a
        //    background council would overrun the BGTask window and be force-killed,
        //    leaving an incomplete run. It also drives the council-room @Observable
        //    UI, which has no subscriber in background. Revert to foreground.
        if availableToolNames.contains("subagent_dispatch") {
            executors["subagent_dispatch"] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] toolName, arguments, _ in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                let toolCall = self.toolCall(name: toolName, input: arguments)
                guard self.isAdvancedToolEnabled(toolName) else {
                    return .failed("\(toolName) 未开启。请先在设置中启用对应能力。")
                }
                let result = await self.dispatchAdvancedToolCall(
                    toolCall,
                    providerSetting: providerSetting,
                    params: params,
                    runId: runId,
                    conversationId: conversationId,
                    baseMessages: messages,
                    toolExposureBridge: toolExposureBridge
                )
                return .filled(result)
            }
        }

        if availableToolNames.contains("model_council_run") {
            executors["model_council_run"] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { _, _, _ in
                .denied("模型委员会运行时间较长且依赖前台房间界面，请回到 App 内执行。")
            }
        }

        if availableToolNames.contains(IOSPhoneControlToolCatalog.preflightToolName) {
            executors[IOSPhoneControlToolCatalog.preflightToolName] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { _, _, _ in
                .filled(IOSPhoneControlToolExecutor.preflightJSON(controller: .shared))
            }
        }
        if availableToolNames.contains(GenUINativeSurface.renderNativeToolName) {
            executors[GenUINativeSurface.renderNativeToolName] = IOSToolCallClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] call in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                let setting = self.sharedSettings.snapshot.agentRuntime.generativeUi
                let arbiter = self.genUiTurnArbiter(for: runId, conversationId: conversationId, messages: messages)
                return IOSGenUIWave2Runtime.executeRenderNativeUITool(
                    arguments: call.input,
                    toolCallID: call.toolCallId,
                    sourceMessageID: "",
                    setting: setting,
                    arbiter: arbiter
                )
            }
        }
        if availableToolNames.contains(GenUINativeSurface.renderLiveToolName) {
            executors[GenUINativeSurface.renderLiveToolName] = IOSToolCallClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] call in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                let setting = self.sharedSettings.snapshot.agentRuntime.generativeUi
                let arbiter = self.genUiTurnArbiter(for: runId, conversationId: conversationId, messages: messages)
                return IOSGenUIWave2Runtime.executeRenderLiveWidgetTool(
                    arguments: call.input,
                    toolCallID: call.toolCallId,
                    sourceMessageID: "",
                    setting: setting,
                    arbiter: arbiter
                )
            }
        }
        for name in IOSNearbyTools.names.intersection(availableToolNames) {
            executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy, tighten: tighten) { [weak self] tool, input, _ in
                guard let self, self.isAdvancedToolEnabled(tool),
                      !self.nearbyNeedsApproval(tool, input: input),
                      !(IOSTaintEgressGate.requiresHumanApproval && self.enforcesTaintProtection) else {
                    return .denied("请回到前台确认设备访问权限。")
                }
                return .filled(await IOSNearbyTools.execute(tool, input: input))
            }
        }
        if availableToolNames.contains(IOSWeatherToolCatalog.toolName) {
            executors[IOSWeatherToolCatalog.toolName] = IOSToolCallClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] call in
                guard !IOSWeatherToolExecutor.requestsCurrentLocation(input: call.input) else {
                    return .denied("后台生成期间不能申请当前位置，请回到 App 内使用天气工具。")
                }
                let raw = await IOSWeatherToolExecutor.execute(input: call.input)
                guard let self else { return .filled(raw) }
                let setting = self.sharedSettings.snapshot.agentRuntime.generativeUi
                let arbiter = self.genUiTurnArbiter(for: runId, conversationId: conversationId, messages: messages)
                let parts = IOSGenUIWave2Runtime.attachDirectBoundSurfaceIfEligible(
                    toolName: call.toolName,
                    rawStructuredJSON: raw,
                    userPrompt: messages.last(where: { $0.role == .user }).map(ChatRuntimeContextBuilder.realUserText) ?? "",
                    existingParts: [UIMessagePart.Text(text: raw, metadata: nil)],
                    toolCallID: call.toolCallId,
                    sourceMessageID: "",
                    setting: setting,
                    arbiter: arbiter
                )
                return .filledParts(parts)
            }
        }
        if availableToolNames.contains(IOSAppleAgentToolCatalog.workoutPlanPreview) {
            executors[IOSAppleAgentToolCatalog.workoutPlanPreview] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { name, arguments, _ in
                .filled(await IOSWorkoutAgentToolExecutor.execute(toolName: name, input: arguments))
            }
        }
        for name in IOSAppleAgentToolCatalog.approvalRequiredToolNames
        where availableToolNames.contains(name) {
            executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { _, _, _ in
                .denied("Apple 健康、日历、提醒事项、通知与闹钟工具需要回到 App 前台确认。")
            }
        }
        for name in IOSAppleAgentToolCatalog.pickerToolNames
        where availableToolNames.contains(name) {
            executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { _, _, _ in
                .denied("个人资料选取需要回到 App 前台使用系统选择器。")
            }
        }
        // ask_user is a foreground HITL node. Background cannot present the card or
        // Watch decision, so deny with an explicit return-to-app reason instead of
        // leaving the tool unregistered (engine would otherwise error-fill and continue).
        if availableToolNames.contains("ask_user") {
            executors["ask_user"] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { _, _, _ in
                .denied("后台生成期间需要回到 App 回答问题。")
            }
        }

        for name in availableToolNames where isMcpCallTool(name) {
            executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy, tighten: tighten) { [weak self] toolName, arguments, _ in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                guard self.isMcpNetworkAllowed() else {
                    return .denied("外部工具调用已关闭。")
                }
                guard self.shouldAutoApproveMcpTool() else {
                    return .denied("后台生成期间需要回到 App 确认外部工具调用。")
                }
                let result = await self.dispatchMcpToolOutput(self.toolCall(name: toolName, input: arguments))
                // P2-a: 后台 run 标记到 run 锚定会话。
                self.markMemoryPollutionIfNeeded(
                    toolName: toolName,
                    outputText: result.text,
                    conversationId: conversationId
                )
                return .filledParts(result.parts)
            }
        }

        for name in AgentSoulToolCatalog.toolNames
            .union(BotCollaborationToolCatalog.toolNames)
            .union(IOSMiniAppTools.names)
            .union([IOSMessageReactionToolCatalog.toolName, IOSQuoteReply.name])
            .union(IOSCurrentTimeToolCatalog.supportedToolNames)
            .union(PersonalTodoToolCatalog.toolNames)
            .union([LeaveNoteToolCatalog.toolName])
            .union(IOSRelayToolCatalog.toolNames) where availableToolNames.contains(name) {
            executors[name] = IOSToolCallClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] call in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                let toolName = call.toolName
                let arguments = call.input
                let isOrchestratedChild: Bool
                if let cid = conversationId, let svc = self.orchestrationToolService {
                    isOrchestratedChild = await svc.isOrchestratedChild(conversationId: cid)
                } else {
                    isOrchestratedChild = false
                }
                let needsApproval = self.needsMiniAppApproval(toolName)
                var grant: CrossDeviceEgressAuthorization?
                if needsApproval || CrossDeviceToolNames.isEgressTool(toolName, arguments: arguments) {
                    guard let owner = conversationId?.toHexDashString(),
                          let request = needsApproval ? IOSMiniAppTools.approval(call)
                            : self.egressApprovalRequest(for: call, conversationId: owner) else {
                        if toolName == CrossDeviceToolNames.sendToDevice {
                            return .filled(IOSRelayToolService.unresolvedSendTargetErrorJSON(arguments: arguments))
                        }
                        return .failed("请先选择可用的目标端，再发起发送。")
                    }
                    if self.shouldAutoApproveCrossDeviceTool(
                        toolName: toolName,
                        arguments: arguments,
                        conversationId: owner,
                        isOrchestratedChild: isOrchestratedChild
                    ), let autoGrant = request.egressAuthorization {
                        grant = autoGrant
                    } else {
                        let coordinator = IOSChatBackgroundGenerationCoordinator.shared
                        let ledger = coordinator.toolLedger
                        guard await ledger.recordToolCallFinished(runId: runId, toolCallId: call.toolCallId, outcome: "paused_for_approval"),
                              (try? await coordinator.runStore.transition(runId: runId, expected: .running, to: .awaitingPermission,
                                inputSnapshotRef: "tool_call:\(call.toolCallId)")) == true else {
                            return .durabilityFailure("无法保存待确认状态。")
                        }
                        let parentOwner: String?
                        if isOrchestratedChild, let svc = self.orchestrationToolService {
                            parentOwner = await svc.parentConversationHex(forChildHex: owner)
                        } else {
                            parentOwner = nil
                        }
                        let allow = await coordinator.egressApprovals.wait(
                            for: request,
                            conversationId: owner,
                            parentConversationId: parentOwner
                        )
                        guard !Task.isCancelled else { return .denied("任务已取消。") }
                        guard (try? await coordinator.runStore.transition(runId: runId, expected: .awaitingPermission, to: .running)) == true,
                              await ledger.recordToolCallStarted(runId: runId, toolCallId: call.toolCallId, toolName: toolName,
                                argsDigest: chatInputDigest(for: arguments), effectClass: .sideEffect) else {
                            return .durabilityFailure("无法恢复这次操作。")
                        }
                        guard allow, !Task.isCancelled else { return .denied("此次操作未获准。") }
                        grant = request.egressAuthorization
                    }
                } else if CrossDeviceToolNames.requiresSingleApproval(toolName, arguments: arguments),
                          !self.shouldAutoApproveCrossDeviceTool(
                              toolName: toolName,
                              arguments: arguments,
                              conversationId: conversationId?.toHexDashString(),
                              isOrchestratedChild: isOrchestratedChild
                          ) {
                    return .denied("请回到 App 前台确认这一次跨设备操作。")
                }
                let executionCall = grant == nil ? self.toolCall(name: toolName, input: arguments) : call
                let result = await self.dispatchAdvancedToolCall(executionCall, providerSetting: providerSetting, params: params,
                    runId: runId, conversationId: conversationId, baseMessages: messages, egressAuthorization: grant,
                    isOrchestratedChild: isOrchestratedChild, miniAppApproved: needsApproval)
                if let image = CrossDeviceToolNames.imageOutputURL(toolName, output: result) {
                    return .filledParts([UIMessagePart.Text(text: result, metadata: nil), UIMessagePart.Image(url: image, metadata: nil)])
                }
                return .filled(result)
            }
        }

        let skillMcpNames = IOSSkillToolCatalog.toolNames
            .union(IOSMcpManagementToolCatalog.toolNames)
            .union([IOSSoulToolCatalog.toolName])
        for name in skillMcpNames where availableToolNames.contains(name) {
            executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy, tighten: tighten) { [weak self] toolName, arguments, _ in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                if Self.isHostPublishTool(toolName) {
                    return await self.backgroundHostPublishOutcome(
                        toolName: toolName,
                        arguments: arguments
                    )
                }
                let mutating = IOSSkillToolCatalog.mutatingToolNames.contains(toolName)
                    || IOSMcpManagementToolCatalog.mutatingToolNames.contains(toolName)
                let highRisk = IOSMcpManagementToolCatalog.highRiskToolNames.contains(toolName)
                let autoApproved = highRisk
                    ? self.shouldAutoApproveMcpTool()
                    : self.effectiveGlobalAutoApproveEnabled || self.effectiveHighRiskAutoApproveEnabled
                if highRisk, !self.isMcpNetworkAllowed() {
                    return .denied("外部工具调用已关闭。")
                }
                if mutating, !autoApproved {
                    return .denied("后台生成期间需要回到 App 确认 \(toolName)。")
                }
                if IOSMcpManagementToolCatalog.toolNames.contains(toolName),
                   !self.isAdvancedToolEnabled(toolName) {
                    return .failed("\(toolName) 未开启。请先在设置中启用 MCP。")
                }
                let result = await self.dispatchAdvancedToolCall(
                    self.toolCall(name: toolName, input: arguments),
                    providerSetting: providerSetting,
                    params: params,
                    runId: runId,
                    conversationId: conversationId
                )
                return .filled(result)
            }
        }

        // Recipe 管理工具可在后台读取；写操作只有对应自动批准策略已开启时
        // 执行。独立 recipe__* 仍不进入后台目录；显式声明且只读的
        // plugin__* 工具已在上方按固定目录快照注册。
        for name in IOSRecipeToolCatalog.toolNames where availableToolNames.contains(name) {
            executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy, tighten: tighten) { [weak self] toolName, arguments, _ in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                if Self.isHostPublishTool(toolName) {
                    return await self.backgroundHostPublishOutcome(
                        toolName: toolName,
                        arguments: arguments
                    )
                }
                let mutating = IOSRecipeToolCatalog.mutatingToolNames.contains(toolName)
                let highRisk = IOSRecipeToolCatalog.highRiskToolNames.contains(toolName)
                let autoApproved = highRisk
                    ? self.effectiveHighRiskAutoApproveEnabled
                    : self.effectiveGlobalAutoApproveEnabled || self.effectiveHighRiskAutoApproveEnabled
                if mutating, !autoApproved {
                    return .denied("后台生成期间需要回到 App 确认 \(toolName)。")
                }
                let result = await self.dispatchAdvancedToolCall(
                    self.toolCall(name: toolName, input: arguments),
                    providerSetting: providerSetting,
                    params: params,
                    runId: runId,
                    conversationId: conversationId
                )
                return .filled(result)
            }
        }

        if availableToolNames.contains("plugin_import") {
            executors["plugin_import"] = IOSClosureToolExecutor(executionPolicy: executionPolicy, tighten: tighten) { [weak self] name, arguments, _ in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                guard self.effectiveHighRiskAutoApproveEnabled else {
                    return .denied("后台生成期间需要回到 App 确认插件导入。")
                }
                do {
                    let prepared = try self.pluginToolService.preparePluginImport(arguments: arguments)
                    return .filled(try await self.pluginExecution.applyAutoApprovedImport(
                        prepared, toolCall: self.toolCall(name: name, input: arguments), runId: runId
                    ))
                } catch {
                    return .failed(error.localizedDescription)
                }
            }
        }

        // P1-c/P1-d: 线程编排工具后台注册——子线程在后台引擎里同样可 spawn 孙线程 /
        // list / interrupt / 收发消息 / wait（深度与并发上限由服务内检查兜底）。
        // 与 mcp 先例同：只注册当前轮 params 可见的名字。conversationId = 本 job
        // 的 run 锚定会话（由后台协调器传入），生成中切会话不串到当前会话。
        for name in ["spawn_agent", "list_agents", "interrupt_agent", "send_message", "followup_task", "wait_agent"]
            where availableToolNames.contains(name) {
            executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] toolName, arguments, _ in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                guard let service = self.orchestrationToolService else {
                    return .failed("线程编排工具当前不可用。")
                }
                let result = await service.execute(
                    toolName: toolName,
                    arguments: arguments,
                    providerSetting: providerSetting,
                    params: params,
                    runId: runId,
                    conversationId: conversationId,
                    // M3: 传 run 的桥——子 run 的 fullToolNames 取全目录而非当轮
                    // 可见子集（闭包捕获的是本 job 的桥实例，全 run 不变）。
                    toolExposureBridge: toolExposureBridge,
                    executionPolicy: IOSExecutionPolicyContext.snapshot
                )
                return .filled(result)
            }
        }

        // 跨会话读取（session_search/session_read）：本地只读、无审批，前后台
        // 同注册（照 tool_search 先例）。只注册当前轮 params 可见的名字。
        for name in ["session_search", "session_read", "history_search", "history_fetch", ChatEpisodeRecallTool.name] where availableToolNames.contains(name) {
            executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] toolName, arguments, _ in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                return .filled(await self.dispatchSessionReadToolCall(
                    self.toolCall(name: toolName, input: arguments),
                    conversationId: conversationId
                ))
            }
        }

        // runtime_status：本地运行时自省（Jev 模式/凭据存在性/门控/目录计数），
        // 无网络无副作用——前后台同注册（照 session_read 先例）。
        if availableToolNames.contains("runtime_status") {
            executors["runtime_status"] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] toolName, arguments, _ in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                return .filled(self.dispatchRuntimeStatusToolCall(
                    self.toolCall(name: toolName, input: arguments),
                    toolExposureBridge: toolExposureBridge
                ))
            }
        }

        for name in IOSEditableTool.names.intersection(availableToolNames) {
            executors[name] = IOSToolCallClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] tool in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                let args = ChatToolCallParsing.jsonObject(tool.input) ?? [:]
                guard name != "composer_draft",
                      await self.allowsEditableTool(name, conversationId: conversationId),
                      !IOSEditableTool.requiresConfirmation(name, args),
                      self.effectiveHighRiskAutoApproveEnabled || !IOSEditableTool.needsApproval(name, args) else {
                    return .denied("请回到 App 前台确认后再试")
                }
                let pending = ChatPendingToolApproval(toolCall: tool, providerSetting: providerSetting, params: params,
                    runId: runId, startedAt: 0, inputDigest: "", conversationId: conversationId,
                    baseMessages: messages, executionPolicy: executionPolicy)
                let result = await self.executeEditable(pending, input: tool.input)
                if !self.changedMcpServers.isEmpty, let toolExposureBridge {
                    self.refreshEditableMcpCatalog(toolExposureBridge, recipes: dynamicToolSnapshot)
                }
                return .filled(result)
            }
        }

        // Provider/model 配置：后台仅 status（纯读）；写工具拒绝（审批卡只在前台）。
        for name in IOSProviderConfigToolCatalog.toolNames where availableToolNames.contains(name) {
            executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] toolName, arguments, _ in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                if !IOSProviderConfigToolCatalog.backgroundAllowedToolNames.contains(toolName) {
                    return .denied("provider 配置写入仅前台可用，请回到 App 确认后再试。")
                }
                let result = await self.providerConfigToolService.execute(
                    toolName: toolName,
                    argumentsJSON: arguments
                )
                return .filled(result)
            }
        }

        // SSH profile：后台仅 list（纯读）；创建/修改/删除需要前台高风险审批卡。
        for name in IOSSSHProfileToolCatalog.toolNames where availableToolNames.contains(name) {
            executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] toolName, arguments, _ in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                if !IOSSSHProfileToolCatalog.backgroundAllowedToolNames.contains(toolName) {
                    return .denied("SSH Profile 的创建、修改与删除需要回到 App 前台确认。")
                }
                return .filled(IOSSSHProfileToolExecutor.execute(
                    toolName: toolName,
                    argumentsJSON: arguments,
                    settingsStore: self.settingsStore
                ))
            }
        }

        // SSH key：后台仅 list（纯读）；生成/导入/删除需要前台高风险审批卡。
        for name in IOSSSHKeyToolCatalog.toolNames where availableToolNames.contains(name) {
            executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] toolName, arguments, _ in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                if !IOSSSHKeyToolCatalog.backgroundAllowedToolNames.contains(toolName) {
                    return .denied("SSH 密钥的生成、导入与删除需要回到 App 前台确认。")
                }
                return .filled(IOSSSHKeyToolExecutor.execute(
                    toolName: toolName,
                    argumentsJSON: arguments,
                    settingsStore: self.settingsStore
                ))
            }
        }

        // Theme pack: background only status (pure read); import needs the try-on card.
        for name in IOSThemePackToolCatalog.toolNames where availableToolNames.contains(name) {
            executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] toolName, arguments, _ in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                if !IOSThemePackToolCatalog.backgroundAllowedToolNames.contains(toolName) {
                    return .denied("主题试穿仅前台可用，请回到 App 确认后再试。")
                }
                let result = self.themePackToolService.execute(
                    toolName: toolName,
                    argumentsJSON: arguments
                )
                return .filled(result)
            }
        }

        // P3-a: exec 求值——后台 run 也能跑（每次求值独立队列/context，与
        // 前台生命周期无关）。只注册当前轮 params 可见的名字；开关关时声明侧
        // 零痕迹（params 不会含 exec），此处双重门控避免陈旧轮次执行。
        // P3-b: 后台 run 没有协调器级嵌套 runner（账本与审批卡都归前台
        // 协调器），所以 tools 对象按当轮可见集注入白名单、但每个嵌套调用都
        // 报 "tool not available in exec"——诚实拒绝而不是静默缺失。
        // P3-c: 后台 run 同样按会话注册 cell（conversationId 由 job 传入），
        // 前台 yield 的 cell 后台可以 wait，反之亦然——注册表跨 run/前后台共享。
        if availableToolNames.contains("exec") {
            // store 分支可见性：写入按真实 toolCallId 标记来源，可见集取 job 冻结
            // 的分支消息（本轮写入经 runId 始终可见），所以用携带 tool 的执行器。
            executors["exec"] = IOSToolCallClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] tool in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                guard self.effectiveExecJavaScriptEnabled else {
                    return .failed("exec 未开启。请先在设置中启用 JavaScript 执行工具。")
                }
                let whitelist = ChatToolRuntime.execNestedToolWhitelist(
                    visibleToolNames: availableToolNames
                )
                let nestedTools = IOSJsSandboxTools(
                    availableToolNames: whitelist.sorted(),
                    hostCall: { _, _ in nil },
                    // P3-d: 后台同样注入 ALL_TOOLS 发现元数据——描述来自同一轮
                    // params.tools 声明（与白名单同源）。嵌套调用仍诚实拒绝
                    // （hostCall nil → "tool not available in exec"），但脚本可以
                    // 用 ALL_TOOLS 发现工具名，避免在后续轮次猜名字。
                    toolDescriptions: Self.execToolDescriptions(
                        from: params.tools,
                        whitelist: whitelist
                    ),
                    toolSchemas: Self.execToolSchemas(from: params.tools, whitelist: whitelist)
                )
                return .filled(await self.dispatchExecToolCall(
                    tool,
                    nestedTools: nestedTools,
                    conversationId: conversationId,
                    storeScope: Self.execStoreScope(toolCall: tool, runId: runId, branchMessages: messages)
                ))
            }
        }
        // P3-c: wait 与 exec 同开关同池——后台 run 可 wait 本会话的 cell。
        if availableToolNames.contains("wait") {
            executors["wait"] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] toolName, arguments, _ in
                guard let self else { return .failed("Chat runtime is unavailable.") }
                guard self.effectiveExecJavaScriptEnabled else {
                    return .failed("wait 未开启。请先在设置中启用 JavaScript 执行工具。")
                }
                return .filled(await self.dispatchWaitToolCall(
                    self.toolCall(name: toolName, input: arguments),
                    conversationId: conversationId
                ))
            }
        }

        return observedExecutors(executors, runId: runId)
    }

    private func observedExecutors(
        _ executors: [String: any IOSToolExecutor], runId: String
    ) -> [String: any IOSToolExecutor] {
        executors.mapValues { executor in
            // Foreground dispatch already records at ChatToolRuntime.execute. The engine
            // also needs the concrete phone executor for ownership and voice navigation.
            if executor is IOSForegroundKernelToolExecutor || executor is IOSPhoneControlToolExecutor {
                return executor
            }
            return IOSObservabilityToolExecutor(
                inner: executor,
                observabilityStore: observabilityStore,
                runId: runId
            )
        }
    }

    // MARK: - P0-2 B2: 前台内核执行器适配

    /// 审批卡暂存盒:引擎执行器回调(nonisolated 上下文)命中 `.waitingForApproval`
    /// 时按 toolCallId 登记 prompt;`ChatRunKernelAdapter` 在引擎返回
    /// `pendingApproval` 后取出、走 bindings 发布。审批请求类型未标 Sendable,
    /// 照 `IOSMailboxDrainResult` 先例用锁 + @unchecked Sendable 跨边界。
    final class IOSForegroundApprovalPromptBox: @unchecked Sendable {
        private let lock = NSLock()
        private var prompts: [String: ChatToolApprovalPrompt] = [:]

        func put(_ toolCallId: String, _ prompt: ChatToolApprovalPrompt) {
            lock.withLock { prompts[toolCallId] = prompt }
        }

        func take(_ toolCallId: String) -> ChatToolApprovalPrompt? {
            lock.withLock { prompts.removeValue(forKey: toolCallId) }
        }
    }

    /// 工具名 → 前台 kind 分类。与 `nextPendingToolCall` 的逐类扫描同源
    /// (各名字集互斥,单名分类与扫描序无关);实例级闸门保持一致:
    /// workspace/ish 需 localToolExecutor,webMount 需运行时开关,exec/wait
    /// 需 execJavaScriptEnabled。全部集合之外的名字返回 nil(= CGC 的
    /// 「未知名」档位,由调用方决定硬失败,不在此伪装成 advanced)。
    func pendingKindForForegroundTool(
        named name: String,
        executionPolicy: IOSExecutionPolicySnapshot? = nil
    ) -> ChatPendingToolKind? {
        if ["tool_search", "tools_list"].contains(name) { return .toolSearch }
        if IOSSearchExecutor.supportedToolNames.contains(name) { return .search }
        if localToolExecutor != nil {
            if IOSWorkspaceToolCatalog.supportedToolNames.contains(name) { return .workspace }
            if IOSAgentTerminalToolCatalog.supportedToolNames.contains(name) { return .ish }
        }
        if isWebMountRuntimeEnabled {
            let webMountNames = IOSWebMountToolCatalog.supportedToolNames
                .union(IOSWebMountToolCatalog.unsupportedToolNames)
            if webMountNames.contains(name) { return .webMount }
        }
        if name == "memory_tool" { return .memory }
        if name == "generate_image" { return .image }
        if name == "ask_user" { return .askUser }
        if ["session_search", "session_read", "history_search", "history_fetch", ChatEpisodeRecallTool.name].contains(name) { return .sessionRead }
        if name == "runtime_status" { return .runtimeStatus }
        var advancedNames = IOSRecipePrimitiveCatalog.advancedNames
        advancedNames.insert(IOSPhoneControlToolCatalog.preflightToolName)
        if IOSDynamicToolRegistry.isDynamicWorkflowToolName(name) { return .advanced }
        if executionPolicy?.execJavaScriptEnabled ?? effectiveExecJavaScriptEnabled {
            advancedNames.formUnion(["exec", "wait"])
        }
        if advancedNames.contains(name) || name.hasPrefix("mcp__") { return .advanced }
        return nil
    }

    /// 前台策略的内核执行器表:与 `backgroundToolExecutors` 同构,但走
    /// `execute(...)` 前台分发(kind 分发、审批卡、记忆污染置位全部沿用),
    /// `isUserInitiated` 由调用点语义决定。审批命中时 prompt 登记进
    /// `approvalPromptBox`(引擎的 `.needsApproval` 只有 reason 字符串,
    /// 审批卡对象经盒子交接),引擎随后以 `pendingApproval` 暂停,由
    /// `ChatRunKernelAdapter` 决定批准/拒绝并调用对应 finish*Approval。
    ///
    /// - parameter baseMessagesProvider: 执行器被引擎调用时取当前 run 的
    ///   工作消息,充当 `ChatPendingToolApproval.baseMessages`(回填锚点)。
    ///   适配器必须返回引擎当轮 working 的最新值。
    func foregroundToolExecutors(  // swiftlint:disable:this function_parameter_count
        providerSetting: ProviderSetting,
        params: TextGenerationParams,
        runId: String,
        startedAt: Int64,
        inputDigest: String,
        conversationId: KotlinUuid?,
        toolExposureBridge: IosToolExposureBridge?,
        baseMessagesProvider: @escaping @MainActor @Sendable () -> [UIMessage],
        videoProgress: @escaping @MainActor (IOSWatchVideo.Stage) -> Void = { _ in },
        approvalPromptBox: IOSForegroundApprovalPromptBox,
        nestedToolRunner: IosExecNestedToolRunner? = nil,
        nestedOutcomeUnknownProvider: (@MainActor () -> IOSToolOutcomeUnknownSignal?)? = nil,
        recipeCatalogSnapshot: IOSDynamicToolCatalogSnapshot? = nil,
        executionPolicy: IOSExecutionPolicySnapshot? = nil,
        phoneControl: IOSPhoneControlController? = nil,
        voiceCallEpoch: Int? = nil
    ) -> [String: any IOSToolExecutor] {
        var executors: [String: any IOSToolExecutor] = [:]
        for tool in params.tools {
            let name = tool.name
            if name == CloudStorylineTool.name {
                executors[name] = storylineExecutor(conversationId: conversationId, messages: baseMessagesProvider)
                continue
            }
            if name == IOSWatchVideo.name {
                executors[name] = IOSClosureToolExecutor(executionPolicy: executionPolicy) { [self] _, input, _ in
                    .filled(await IOSWatchVideo.execute(input, conversationId: conversationId?.toHexDashString(), messages: baseMessagesProvider(), runtime: self,
                                                       runId: runId, progress: videoProgress))
                }
                continue
            }
            if name == MediaPlaybackTool.name {
                executors[name] = IOSClosureToolExecutor { _, input, _ in
                    .filled(AgentMediaPlayback.shared.execute(input, messages: baseMessagesProvider()))
                }
                continue
            }
            if name == VoiceMessageTool.name {
                executors[name] = voiceMessageExecutor(messages: baseMessagesProvider)
                continue
            }
            if name == VoiceCallTool.name {
                executors[name] = voiceCallToolExecutor(conversationId: conversationId, epoch: voiceCallEpoch)
                continue
            }
            if name == VoiceSendToChatRequest.name {
                executors[name] = voiceSendToChatToolExecutor(conversationId: conversationId, epoch: voiceCallEpoch)
                continue
            }
            if name == VoiceCompanionRequest.name {
                executors[name] = voiceCompanionSetToolExecutor(conversationId: conversationId, epoch: voiceCallEpoch)
                continue
            }
            if name == VoiceCompanionRequest.statusToolName {
                executors[name] = voiceCompanionStatusToolExecutor(conversationId: conversationId, epoch: voiceCallEpoch)
                continue
            }
            if name == GenUINativeSurface.renderNativeToolName {
                executors[name] = IOSToolCallClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] call in
                    guard let self else { return .failed("Chat runtime is unavailable.") }
                    let currentMessages = baseMessagesProvider()
                    let sourceMsgID = currentMessages.last(where: { $0.role == MessageRole.assistant })?.id.toHexDashString() ?? ""
                    let setting = self.sharedSettings.snapshot.agentRuntime.generativeUi
                    let arbiter = self.genUiTurnArbiter(for: runId, conversationId: conversationId, messages: currentMessages)
                    return IOSGenUIWave2Runtime.executeRenderNativeUITool(
                        arguments: call.input,
                        toolCallID: call.toolCallId,
                        sourceMessageID: sourceMsgID,
                        setting: setting,
                        arbiter: arbiter
                    )
                }
                continue
            }
            if name == GenUINativeSurface.renderLiveToolName {
                executors[name] = IOSToolCallClosureToolExecutor(executionPolicy: executionPolicy) { [weak self] call in
                    guard let self else { return .failed("Chat runtime is unavailable.") }
                    let currentMessages = baseMessagesProvider()
                    let sourceMsgID = currentMessages.last(where: { $0.role == MessageRole.assistant })?.id.toHexDashString() ?? ""
                    let setting = self.sharedSettings.snapshot.agentRuntime.generativeUi
                    let arbiter = self.genUiTurnArbiter(for: runId, conversationId: conversationId, messages: currentMessages)
                    return IOSGenUIWave2Runtime.executeRenderLiveWidgetTool(
                        arguments: call.input,
                        toolCallID: call.toolCallId,
                        sourceMessageID: sourceMsgID,
                        setting: setting,
                        arbiter: arbiter
                    )
                }
                continue
            }
            if IOSPhoneControlToolCatalog.isPhoneTool(name: name) {
                let resolvedController = phoneControl ?? .shared
                if name == "phone_add_app" {
                    executors[name] = IOSForegroundPhoneAddAppExecutor(
                        runtime: self,
                        runID: runId,
                        controller: resolvedController,
                        approvalPromptBox: approvalPromptBox,
                        executionPolicy: executionPolicy
                    )
                } else {
                    executors[name] = IOSPhoneControlToolExecutor(
                        runID: runId, controller: resolvedController, approvalBox: approvalPromptBox,
                        highRiskAutoApprove: executionPolicy?.highRiskAutoApproveEnabled,
                        observabilityStore: observabilityStore
                    )
                }
                continue
            }
            let kind = pendingKindForForegroundTool(named: name, executionPolicy: executionPolicy)
            guard let kind else { continue }
            executors[name] = IOSForegroundKernelToolExecutor(
                runtime: self,
                kind: kind,
                providerSetting: providerSetting,
                params: params,
                runId: runId,
                startedAt: startedAt,
                inputDigest: inputDigest,
                conversationId: conversationId,
                toolExposureBridge: toolExposureBridge,
                baseMessagesProvider: baseMessagesProvider,
                approvalPromptBox: approvalPromptBox,
                nestedToolRunner: nestedToolRunner,
                nestedOutcomeUnknownProvider: nestedOutcomeUnknownProvider,
                recipeCatalogSnapshot: recipeCatalogSnapshot,
                executionPolicy: executionPolicy,
                phoneControl: phoneControl
            )
        }
        return observedExecutors(executors, runId: runId)
    }

    private func storylineExecutor(
        conversationId: KotlinUuid?, messages: @escaping @MainActor () -> [UIMessage]
    ) -> any IOSToolExecutor {
        IOSClosureToolExecutor { [weak self] _, input, _ in
            guard let self, let conversationId else { return .failed("找不到原对话。") }
            let owner = conversationId.toHexDashString()
            guard !SpecialistBotStore.shared.isSpecialistBotConversation(owner),
                  await self.orchestrationToolService?.isOrchestratedChild(conversationId: conversationId) != true
            else { return .failed("仅本机主对话可管理跟进。") }
            let cloud = MacGatewayStore.shared.slot(for: .cloud)
            do {
                return .filled(try await CloudStorylineTool.execute(
                    input, client: cloud.client, device: cloud.connection?.deviceId,
                    conversation: owner, messages: messages()
                ) { await CloudProactiveStore.shared.refreshStorylines() })
            } catch { return .failed(error.localizedDescription) }
        }
    }

    private func voiceMessageExecutor(messages: @escaping @MainActor () -> [UIMessage]) -> any IOSToolExecutor {
        IOSClosureToolExecutor { [sharedSettings] _, input, _ in
            // Capture the input before synthesis. A new press or steer can arrive while awaiting it.
            let snapshot = messages()
            let user = RingReadout.lastUserIndex(snapshot).map { snapshot[$0] }
            let result = await VoiceMessageTool.execute(input, store: sharedSettings)
            if let user, case .filledParts(let parts) = result,
               let audio = parts.first as? UIMessagePart.Audio, let clip = VoiceClip(audio) {
                RingReadout.shared.voiceSent(clip, replyingTo: user)
            }
            return result
        }
    }

    private func voiceCallToolExecutor(conversationId: KotlinUuid?, epoch: Int?) -> any IOSToolExecutor {
        let id = conversationId?.toHexDashString()
        return IOSClosureToolExecutor { _, arguments, _ in
            .filled(await VoiceCallSession.executeTool(arguments, conversationID: id, expectedEpoch: epoch))
        }
    }

    private func voiceSendToChatToolExecutor(conversationId: KotlinUuid?, epoch: Int?) -> any IOSToolExecutor {
        let id = conversationId?.toHexDashString()
        return IOSClosureToolExecutor { _, arguments, _ in
            .filled(await VoiceCallSession.executeSendToChatTool(arguments, conversationID: id, expectedEpoch: epoch))
        }
    }

    private func voiceCompanionSetToolExecutor(conversationId: KotlinUuid?, epoch: Int?) -> any IOSToolExecutor {
        let id = conversationId?.toHexDashString()
        return IOSClosureToolExecutor { _, arguments, _ in
            .filled(await VoiceCallSession.executeSetCompanionTool(arguments, conversationID: id, expectedEpoch: epoch))
        }
    }

    private func voiceCompanionStatusToolExecutor(conversationId: KotlinUuid?, epoch: Int?) -> any IOSToolExecutor {
        let id = conversationId?.toHexDashString()
        return IOSClosureToolExecutor { _, _, _ in
            .filled(VoiceCallSession.executeGetCompanionStatusTool(conversationID: id, expectedEpoch: epoch))
        }
    }

}

// MARK: - P0-2 B2: 前台内核执行器

/// 前台工具面的引擎执行器:把引擎的 (tool) 调用桥进 `ChatToolRuntime.execute`
/// 的 kind 分发——审批卡、记忆污染置位、回填格式化全部沿用前台实现,不复制
/// dispatch 逻辑。命中审批时 prompt 登记进盒子(引擎的 `.needsApproval` 只有
/// reason 字符串),`ChatRunKernelAdapter` 后续从盒子取出发布。
///
/// 三参 legacy 入口不被引擎调用(引擎优先 `execute(tool:)`);返回诚实失败,
/// 防止绕过 toolCallId 键控语义的直连。
///
/// @unchecked Sendable:引擎从 nonisolated 上下文调 `execute(tool:)`,随即
/// hop 到 MainActor 的 `dispatch`——跨域发送 self 是这次 hop 本身;全部
/// 存储属性 init 后不可变,且只在 MainActor 上读取。
private final class IOSForegroundKernelToolExecutor: IOSToolExecutor, @unchecked Sendable {
    private weak var runtime: ChatToolRuntime?
    private let kind: ChatPendingToolKind
    private let providerSetting: ProviderSetting
    private let params: TextGenerationParams
    private let runId: String
    private let startedAt: Int64
    private let inputDigest: String
    private let conversationId: KotlinUuid?
    private let toolExposureBridge: IosToolExposureBridge?
    private let baseMessagesProvider: @MainActor @Sendable () -> [UIMessage]
    private let approvalPromptBox: ChatToolRuntime.IOSForegroundApprovalPromptBox
    private let nestedToolRunner: IosExecNestedToolRunner?
    private let nestedOutcomeUnknownProvider: (@MainActor () -> IOSToolOutcomeUnknownSignal?)?
    private let recipeCatalogSnapshot: IOSDynamicToolCatalogSnapshot?
    private let executionPolicy: IOSExecutionPolicySnapshot?
    private let phoneControl: IOSPhoneControlController?

    init(
        runtime: ChatToolRuntime,
        kind: ChatPendingToolKind,
        providerSetting: ProviderSetting,
        params: TextGenerationParams,
        runId: String,
        startedAt: Int64,
        inputDigest: String,
        conversationId: KotlinUuid?,
        toolExposureBridge: IosToolExposureBridge?,
        baseMessagesProvider: @escaping @MainActor @Sendable () -> [UIMessage],
        approvalPromptBox: ChatToolRuntime.IOSForegroundApprovalPromptBox,
        nestedToolRunner: IosExecNestedToolRunner?,
        nestedOutcomeUnknownProvider: (@MainActor () -> IOSToolOutcomeUnknownSignal?)?,
        recipeCatalogSnapshot: IOSDynamicToolCatalogSnapshot?,
        executionPolicy: IOSExecutionPolicySnapshot?,
        phoneControl: IOSPhoneControlController?
    ) {
        self.runtime = runtime
        self.kind = kind
        self.providerSetting = providerSetting
        self.params = params
        self.runId = runId
        self.startedAt = startedAt
        self.inputDigest = inputDigest
        self.conversationId = conversationId
        self.toolExposureBridge = toolExposureBridge
        self.baseMessagesProvider = baseMessagesProvider
        self.approvalPromptBox = approvalPromptBox
        self.nestedToolRunner = nestedToolRunner
        self.nestedOutcomeUnknownProvider = nestedOutcomeUnknownProvider
        self.recipeCatalogSnapshot = recipeCatalogSnapshot
        self.executionPolicy = executionPolicy
        self.phoneControl = phoneControl
    }

    func execute(
        tool: UIMessagePart.Tool,
        isUserInitiated: Bool
    ) async -> IOSAgentToolOutcome {
        await dispatch(tool: tool)
    }

    func execute(
        name: String,
        arguments: String,
        isUserInitiated: Bool
    ) async -> IOSAgentToolOutcome {
        .failed("[engine] foreground kernel executor requires the tool-carrying execute(tool:) entry")
    }

    @MainActor
    private func dispatch(tool: UIMessagePart.Tool) async -> IOSAgentToolOutcome {
        guard let runtime else { return .failed("Chat runtime is unavailable.") }
        let context = ChatPendingToolApproval(
            toolCall: tool,
            providerSetting: providerSetting,
            params: params,
            runId: runId,
            startedAt: startedAt,
            inputDigest: inputDigest,
            conversationId: conversationId,
            baseMessages: baseMessagesProvider(),
            executionPolicy: executionPolicy,
            phoneControl: phoneControl
        )
        let result = await runtime.execute(
            ChatPendingToolCall(kind: kind, toolCall: tool),
            context: context,
            toolExposureBridge: toolExposureBridge,
            nestedToolRunner: nestedToolRunner,
            recipeCatalogSnapshot: recipeCatalogSnapshot
        )
        switch result {
        case .completed(let messages):
            // 引擎只认 output parts:从回填后的消息里按 toolCallId 提取。
            // 回填函数(messagesByFinishingToolCall)已把结构化结果写进
            // 该 part 的 output。
            for message in messages where message.role == MessageRole.assistant {
                for part in message.parts {
                    guard let toolPart = part as? UIMessagePart.Tool,
                          toolPart.toolCallId == tool.toolCallId else { continue }
                    guard !toolPart.output.isEmpty else {
                        return .failed("foreground tool produced no output")
                    }
                    if nestedOutcomeUnknownProvider?() != nil {
                        return .outcomeUnknown(toolPart.output)
                    }
                    return .filledParts(toolPart.output)
                }
            }
            return .failed("foreground tool output not found in completed messages")
        case .outcomeUnknown(let messages):
            for message in messages where message.role == MessageRole.assistant {
                for part in message.parts {
                    guard let toolPart = part as? UIMessagePart.Tool,
                          toolPart.toolCallId == tool.toolCallId else { continue }
                    return toolPart.output.isEmpty
                        ? .durabilityFailure("WebMount outcome-unknown output was not persisted in the transcript.")
                        : .outcomeUnknown(toolPart.output)
                }
            }
            return .durabilityFailure("WebMount outcome-unknown tool output was not found.")
        case .waitingForApproval(let prompt):
            approvalPromptBox.put(tool.toolCallId, prompt)
            return .needsApproval(prompt.toolTitle)
        case .durabilityFailure(let message):
            return .durabilityFailure(message)
        }
    }
}

private final class IOSForegroundPhoneAddAppExecutor: IOSToolExecutor, @unchecked Sendable {
    private weak var runtime: ChatToolRuntime?
    private let runID: String
    private let controller: IOSPhoneControlController
    private let approvalPromptBox: ChatToolRuntime.IOSForegroundApprovalPromptBox
    private let executionPolicy: IOSExecutionPolicySnapshot?

    init(
        runtime: ChatToolRuntime,
        runID: String,
        controller: IOSPhoneControlController,
        approvalPromptBox: ChatToolRuntime.IOSForegroundApprovalPromptBox,
        executionPolicy: IOSExecutionPolicySnapshot?
    ) {
        self.runtime = runtime
        self.runID = runID
        self.controller = controller
        self.approvalPromptBox = approvalPromptBox
        self.executionPolicy = executionPolicy
    }

    func execute(
        tool: UIMessagePart.Tool,
        isUserInitiated: Bool
    ) async -> IOSAgentToolOutcome {
        await dispatch(tool: tool, isUserInitiated: isUserInitiated)
    }

    func execute(
        name: String,
        arguments: String,
        isUserInitiated: Bool
    ) async -> IOSAgentToolOutcome {
        .failed("[engine] foreground phone_add_app executor requires the tool-carrying execute(tool:) entry")
    }

    @MainActor
    private func dispatch(
        tool: UIMessagePart.Tool,
        isUserInitiated: Bool
    ) async -> IOSAgentToolOutcome {
        guard let runtime else { return .failed("Chat runtime is unavailable.") }
        let executor = IOSPhoneControlToolExecutor(runID: runID, controller: controller)
        let autoApprove = isUserInitiated
            || (executionPolicy?.highRiskAutoApproveEnabled ?? runtime.effectiveHighRiskAutoApproveEnabled)
        if autoApprove {
            // This adapter owns the outer tool call and its observation.
            return await executor.execute(name: tool.toolName, arguments: tool.input, isUserInitiated: isUserInitiated)
        }
        switch await executor.prepareAddAppApproval(arguments: tool.input) {
        case .immediate(let outcome):
            return outcome
        case .requiresApproval(let bundleID, let appName):
            let request = ChatToolApprovalRequestBuilder.phoneAddApp(
                for: tool,
                bundleID: bundleID,
                appName: appName,
                reason: "请确认是否允许当前及后续手机控制任务访问并操作该应用。"
            )
            let prompt = ChatToolApprovalPrompt.mcp(request)
            approvalPromptBox.put(tool.toolCallId, prompt)
            return .needsApproval(prompt.toolTitle)
        }
    }
}

private final class IOSObservabilityToolExecutor: IOSToolExecutor {
    private let inner: any IOSToolExecutor
    private let observabilityStore: IOSAgentObservabilityStore
    private let runId: String

    init(
        inner: any IOSToolExecutor,
        observabilityStore: IOSAgentObservabilityStore,
        runId: String
    ) {
        self.inner = inner
        self.observabilityStore = observabilityStore
        self.runId = runId
    }

    func execute(
        name: String,
        arguments: String,
        isUserInitiated: Bool
    ) async -> IOSAgentToolOutcome {
        let startedAt = Date()
        let outcome = await inner.execute(name: name, arguments: arguments, isUserInitiated: isUserInitiated)
        observabilityStore.recordOutcome(runId: runId, callId: UUID().uuidString, name: name,
                                         arguments: arguments, outcome: outcome, startedAt: startedAt)
        return outcome
    }

    func execute(
        tool: UIMessagePart.Tool,
        isUserInitiated: Bool
    ) async -> IOSAgentToolOutcome {
        let startedAt = Date()
        let outcome = await inner.execute(tool: tool, isUserInitiated: isUserInitiated)
        observabilityStore.recordOutcome(runId: runId, callId: tool.toolCallId, name: tool.toolName,
                                         arguments: tool.input, outcome: outcome, startedAt: startedAt)
        return outcome
    }
}

extension IOSAgentObservabilityStore {
    func recordOutcome(
        runId: String,
        callId: String,
        name: String,
        arguments: String,
        outcome: IOSAgentToolOutcome,
        startedAt: Date,
        phoneReadback: (bundle: String, priorObservation: String)? = nil
    ) {
        var status: IOSObservabilityExecutionStatus?
        var code: String?
        var output: String?
        switch outcome {
        case .filled(let text):
            output = text
        case .filledParts(let parts):
            // Additional parts can contain a UI tree or image. Only the receipt
            // in the first part is structured metadata.
            output = (parts.first as? UIMessagePart.Text)?.text
        case .replanRequired:
            status = .cancelled
            code = "replan_required"
        case .denied:
            status = .denied
            code = "denied"
        case .failed:
            status = Task.isCancelled ? .cancelled : .failed
            code = status?.rawValue
        case .outcomeUnknown:
            status = .failed
            code = "outcome_unknown"
        case .durabilityFailure:
            status = .failed
            code = "durability_failure"
        case .needsApproval:
            recordEvent(kind: .lifecycle, target: name, outcome: "paused", code: "approval_required")
            return
        }
        recordExecution(
            runId: runId, callId: callId, toolName: name, argumentsJSON: arguments,
            outputText: output, status: status,
            durationMs: max(0, Int((Date().timeIntervalSince(startedAt) * 1_000).rounded())),
            errorCode: code, phoneReadback: phoneReadback
        )
    }
}

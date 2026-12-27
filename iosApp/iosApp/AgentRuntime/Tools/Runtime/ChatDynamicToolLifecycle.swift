import Foundation
@preconcurrency import Shared

extension IOSEditableTool {
    @MainActor
    static func allowed(in conversationId: String?, isOrchestratedChild: Bool,
                        bots: SpecialistBotStore = .shared) -> Bool {
        !isOrchestratedChild && IOSMemoryToolExecutor.allowedAgentId(for: conversationId, bots: bots) == "global"
    }
}

@MainActor
extension ChatToolRuntime {
    // A frozen policy can restrict this run but must not undo a later revocation.
    func isToolCapabilityEnabledNow(_ name: String, policy: IOSExecutionPolicySnapshot? = nil) -> Bool {
        guard let capability = IOSCapabilityRegistry.capability(forToolName: name) else { return false }
        return policy?.policy(for: capability) != .disabled && isCapabilityPolicyEnabled(capability.id)
            && localToolExecutor?.permissionPolicy(capabilityId: capability.id) != .disabled
    }

    func allowsEditableTool(_ name: String, conversationId: KotlinUuid?, isOrchestratedChild: Bool? = nil) async -> Bool {
        let child: Bool
        if let isOrchestratedChild {
            child = isOrchestratedChild
        } else if let conversationId {
            child = await orchestrationToolService?.isOrchestratedChild(conversationId: conversationId) == true
        } else {
            child = false
        }
        return IOSEditableTool.allowed(in: conversationId?.toHexDashString(), isOrchestratedChild: child)
            && isAdvancedToolEnabled(name)
            && localToolExecutor?.permissionPolicy(capabilityId: IOSEditableTool.capability(name)) != .disabled
    }

    func executeAdvancedToolCall(
        _ pending: ChatPendingToolApproval,
        nestedTools: IOSJsSandboxTools? = nil,
        toolExposureBridge: IosToolExposureBridge? = nil,
        recipeCatalogSnapshot: IOSDynamicToolCatalogSnapshot? = nil
    ) async -> ChatToolRuntimeResult {
        await dynamicToolLifecycle.execute(
            pending, nestedTools: nestedTools,
            toolExposureBridge: toolExposureBridge,
            recipeCatalogSnapshot: recipeCatalogSnapshot
        )
    }
}

@MainActor
final class ChatDynamicToolLifecycle {
    unowned let runtime: ChatToolRuntime
    let sshArguments = IOSPendingSSHArguments()
    private var eventTestApprovals: [String: (runId: String, hash: String)] = [:]
    private var preparedSkillImportsForApproval: [String: IOSPreparedSkillImport] = [:]
    private var preparedSoulImportsForApproval: [String: IOSPreparedSoulImport] = [:]
    private var preparedMcpImportsForApproval: [String: IOSPreparedMcpImport] = [:]

    init(runtime: ChatToolRuntime) { self.runtime = runtime }

    func takePreparedSkillImport(toolCallId: String) -> IOSPreparedSkillImport? {
        preparedSkillImportsForApproval.removeValue(forKey: toolCallId)
    }

    func takePreparedSoulImport(toolCallId: String) -> IOSPreparedSoulImport? {
        preparedSoulImportsForApproval.removeValue(forKey: toolCallId)
    }

    func takePreparedMcpImport(toolCallId: String) -> IOSPreparedMcpImport? {
        preparedMcpImportsForApproval.removeValue(forKey: toolCallId)
    }

    func takeEventTestHash(runId: String, toolCallId: String) -> String? {
        guard eventTestApprovals[toolCallId]?.runId == runId else { return nil }
        return eventTestApprovals.removeValue(forKey: toolCallId)?.hash
    }

    func discardPreparedImports(toolCallId: String) {
        eventTestApprovals.removeValue(forKey: toolCallId)
        preparedSkillImportsForApproval.removeValue(forKey: toolCallId)
        preparedSoulImportsForApproval.removeValue(forKey: toolCallId)
        preparedMcpImportsForApproval.removeValue(forKey: toolCallId)
    }


    func execute(
        _ pending: ChatPendingToolApproval,
        nestedTools: IOSJsSandboxTools? = nil,
        toolExposureBridge: IosToolExposureBridge? = nil,
        recipeCatalogSnapshot: IOSDynamicToolCatalogSnapshot? = nil
    ) async -> ChatToolRuntimeResult {
        let toolName = pending.toolCall.toolName

        let isOrchestratedChild: Bool
        if let cid = pending.conversationId, let svc = runtime.orchestrationToolService {
            isOrchestratedChild = await svc.isOrchestratedChild(conversationId: cid)
        } else {
            isOrchestratedChild = false
        }

        let input: String
        if IOSSecretArgumentRedaction.needsRedaction(toolName),
           let original = sshArguments.take(runId: pending.runId, toolCallId: pending.toolCall.toolCallId),
           IOSSecretArgumentRedaction.containsRedactedSecretArgument(pending.toolCall.input) {
            input = original
        } else {
            input = pending.toolCall.input
        }
        if IOSNearbyTools.names.contains(toolName) {
            let call = pending.toolCall
            guard runtime.isAdvancedToolEnabled(toolName) else {
                return .completed(runtime.messagesByFinishingToolCall(call, outputText: IOSBlockCall.failure("disabled"),
                    in: pending.baseMessages, conversationId: pending.conversationId))
            }
            if runtime.nearbyNeedsApproval(toolName, input: input) ||
                (IOSTaintEgressGate.requiresHumanApproval && runtime.enforcesTaintProtection) {
                sshArguments.stage(runId: pending.runId, toolCallId: call.toolCallId, arguments: input, retainForApproval: true)
                let reason = IOSNearbyTools.tier(toolName, input) == .l2HighRiskExternal
                    ? "将向指定设备发送控制指令。" : "将访问附近设备的信息。"
                return .waitingForApproval(.mcp(McpToolApprovalRequest(
                    id: ChatToolCallParsing.requestId(for: call), serverName: "Amber", toolName: toolName,
                    argumentsPreview: IOSNearbyTools.preview(toolName, input), reason: reason)))
            }
            let output = await IOSNearbyTools.execute(toolName, input: input)
            return .completed(runtime.messagesByFinishingToolCall(call, outputText: output,
                in: pending.baseMessages, conversationId: pending.conversationId))
        }
        let dataArgs = toolName == "data_manage" ? ChatToolCallParsing.jsonObject(input) : nil
        let recipeUpdate = dataArgs?["domain"] as? String == "recipe" && dataArgs?["action"] as? String == "update"
        if IOSEditableTool.names.contains(toolName),
           await !runtime.allowsEditableTool(toolName, conversationId: pending.conversationId, isOrchestratedChild: isOrchestratedChild) {
            return .completed(runtime.messagesByFinishingToolCall(pending.toolCall,
                outputText: IOSWorkspaceStore.json(["ok": false, "status": "denied", "error": "当前会话无权使用此工具或对应能力已停用"]),
                in: pending.baseMessages, conversationId: pending.conversationId))
        }
        if IOSEditableTool.names.contains(toolName), !recipeUpdate {
            let call = pending.toolCall
            let args = dataArgs ?? ChatToolCallParsing.jsonObject(input) ?? [:]
            if IOSEditableTool.requiresConfirmation(toolName, args) ||
                (!runtime.effectiveHighRiskAutoApproveEnabled && IOSEditableTool.needsApproval(toolName, args)) {
                var reviewedCloud: IOSCloudConfigSnapshot?
                var preview = IOSEditableTool.preview(toolName, args)
                if toolName == "app_config", args["domain"] as? String == "cloud" {
                    do {
                        let snapshot = try await MacGatewayStore.shared.slot(for: .cloud).refreshForTool()
                        reviewedCloud = snapshot
                        preview += "\n\(snapshot.gatewayId) · 版本 \(snapshot.revision)"
                    } catch {
                        return .completed(runtime.messagesByFinishingToolCall(call,
                            outputText: IOSWorkspaceStore.json(["ok": false, "error": IOSCredentialRedactor.redactCredentials(error.localizedDescription)]),
                            in: pending.baseMessages, conversationId: pending.conversationId))
                    }
                }
                sshArguments.stage(runId: pending.runId, toolCallId: call.toolCallId, arguments: input,
                                   retainForApproval: true, reviewedCloud: reviewedCloud)
                return .waitingForApproval(.mcp(McpToolApprovalRequest(
                    id: ChatToolCallParsing.requestId(for: call), serverName: "Amber", toolName: toolName,
                    argumentsPreview: preview, reason: IOSEditableTool.reason(toolName, args))))
            }
            let output = await runtime.executeEditable(pending, input: input)
            return .completed(runtime.messagesByFinishingToolCall(call, outputText: output,
                in: pending.baseMessages, conversationId: pending.conversationId))
        }

        // H-01: Local chat model suggestions for `handoff_to_device` / `delegate_to` / `device_call(mac_run_task)`
        // always require host-issued scoped egress authorization before reading local history or emitting data.
        // In Full Autonomous mode inside a normal user turn targeting a paired device, the host issues and consumes
        // that authorization automatically without prompting; Cautious, Standard, SubAgent, and unpaired targets still prompt.
        if CrossDeviceToolNames.isEgressTool(toolName, arguments: pending.toolCall.input) {
            let convHex = pending.conversationId?.toHexDashString()
            guard let request = runtime.egressApprovalRequest(for: pending.toolCall, conversationId: convHex) else {
                let fallbackOutput = toolName == CrossDeviceToolNames.sendToDevice
                    ? IOSRelayToolService.unresolvedSendTargetErrorJSON(arguments: pending.toolCall.input)
                    : IOSWorkspaceStore.json(["ok": false, "message": "请先选择可用的目标端，再发起发送。"])
                return .completed(runtime.messagesByFinishingToolCall(pending.toolCall,
                    outputText: fallbackOutput,
                    in: pending.baseMessages))
            }
            if runtime.shouldAutoApproveCrossDeviceTool(
                toolName: toolName,
                arguments: pending.toolCall.input,
                conversationId: convHex,
                isOrchestratedChild: isOrchestratedChild
            ), let grant = request.egressAuthorization {
                let output = await runtime.dispatchAdvancedToolCall(
                    pending.toolCall,
                    providerSetting: pending.providerSetting,
                    params: pending.params,
                    runId: pending.runId,
                    conversationId: pending.conversationId,
                    baseMessages: pending.baseMessages,
                    nestedTools: nestedTools,
                    toolExposureBridge: toolExposureBridge,
                    phoneControlOverride: pending.phoneControl,
                    egressAuthorization: grant,
                    isOrchestratedChild: isOrchestratedChild
                )
                if let image = CrossDeviceToolNames.imageOutputURL(toolName, output: output) {
                    return .completed(runtime.messagesByFinishingToolCall(
                        pending.toolCall,
                        outputParts: [UIMessagePart.Text(text: output, metadata: nil), UIMessagePart.Image(url: image, metadata: nil)],
                        in: pending.baseMessages
                    ))
                }
                return .completed(runtime.messagesByFinishingToolCall(
                    pending.toolCall,
                    outputText: output,
                    in: pending.baseMessages,
                    conversationId: pending.conversationId
                ))
            }
            return .waitingForApproval(.mcp(request))
        }

        if CrossDeviceToolNames.requiresSingleApproval(toolName, arguments: pending.toolCall.input),
           !runtime.shouldAutoApproveCrossDeviceTool(
               toolName: toolName,
               arguments: pending.toolCall.input,
               conversationId: pending.conversationId?.toHexDashString(),
               isOrchestratedChild: isOrchestratedChild
           ) {
            let request = runtime.crossDeviceSingleApprovalRequest(
                for: pending.toolCall,
                conversationId: pending.conversationId?.toHexDashString()
            )
            return .waitingForApproval(.mcp(request))
        }

        if IOSAppleAgentToolCatalog.pickerToolNames.contains(toolName) {
            guard runtime.isAdvancedToolEnabled(toolName) else {
                let output = IOSWorkspaceStore.json([
                    "ok": false,
                    "tool": toolName,
                    "status": "denied",
                    "denied": true,
                    "policy": "disabled",
                    "reason": "\(toolName) 未开启。请先在设置中启用对应能力。"
                ])
                return .completed(runtime.messagesByFinishingToolCall(
                    pending.toolCall,
                    outputText: output,
                    in: pending.baseMessages
                ))
            }
            let result = await IOSPersonalContextPickerCoordinator.shared.requestResult(
                toolName: toolName,
                input: pending.toolCall.input
            )
            return .completed(runtime.messagesByFinishingToolCall(
                pending.toolCall,
                outputParts: result.messageParts,
                in: pending.baseMessages
            ))
        }

        if IOSAppleAgentToolCatalog.approvalRequiredToolNames.contains(toolName) {
            if runtime.isAppleToolDisabled(toolName) {
                let output = IOSWorkspaceStore.json([
                    "ok": false,
                    "tool": toolName,
                    "status": "denied",
                    "denied": true,
                    "policy": "disabled",
                    "reason": "\(toolName) 已在权限设置中停用。"
                ])
                return .completed(runtime.messagesByFinishingToolCall(
                    pending.toolCall,
                    outputText: output,
                    in: pending.baseMessages,
                    conversationId: pending.conversationId
                ))
            }
            if !runtime.shouldAutoApproveAppleTool(toolName),
               let request = ChatToolApprovalRequestBuilder.appleCapability(
                   for: pending.toolCall,
                   reason: runtime.recipeExecution.appleCapabilityApprovalReason(toolName: toolName)
               ) {
                return .waitingForApproval(.mcp(request))
            }
        }

        if toolName == IOSShortcutRunnerToolCatalog.toolName {
            switch IOSShortcutRunnerToolExecutor.prepareExecution(
                arguments: pending.toolCall.input,
                allowlist: .shared
            ) {
            case .invalid(let errorJSON), .denied(let errorJSON):
                return .completed(runtime.messagesByFinishingToolCall(
                    pending.toolCall,
                    outputText: errorJSON,
                    in: pending.baseMessages,
                    conversationId: pending.conversationId
                ))
            case .requiresApproval(let request):
                let approval = ChatToolApprovalRequestBuilder.iosShortcutRun(
                    for: pending.toolCall,
                    request: request
                )
                return .waitingForApproval(.mcp(approval))
            case .allowAutomatically(let request):
                if IOSTaintEgressGate.requiresHumanApproval, runtime.enforcesTaintProtection {
                    let approval = ChatToolApprovalRequestBuilder.iosShortcutRun(
                        for: pending.toolCall,
                        request: request,
                        reason: IOSTaintEgressGate.reasonLabel
                    )
                    return .waitingForApproval(.mcp(approval))
                }
                break
            }
        }

        if toolName == "phone_add_app" {
            let controller = pending.phoneControl ?? runtime.phoneControl
            let executor = IOSPhoneControlToolExecutor(runID: pending.runId, controller: controller)
            if runtime.effectiveHighRiskAutoApproveEnabled {
                let text = await executor.executeApprovedAddApp(arguments: pending.toolCall.input)
                return .completed(runtime.messagesByFinishingToolCall(
                    pending.toolCall,
                    outputText: text,
                    in: pending.baseMessages
                ))
            }
            switch await executor.prepareAddAppApproval(arguments: pending.toolCall.input) {
            case .requiresApproval(let bundleID, let appName):
                let request = ChatToolApprovalRequestBuilder.phoneAddApp(
                    for: pending.toolCall,
                    bundleID: bundleID,
                    appName: appName,
                    reason: "请确认是否允许当前及后续手机控制任务访问并操作该应用。"
                )
                return .waitingForApproval(.mcp(request))
            case .immediate(let outcome):
                let text: String
                switch outcome {
                case .filled(let s), .failed(let s), .denied(let s), .durabilityFailure(let s), .needsApproval(let s):
                    text = s
                case .filledParts(let parts), .replanRequired(let parts), .outcomeUnknown(let parts):
                    text = parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined()
                }
                return .completed(runtime.messagesByFinishingToolCall(
                    pending.toolCall,
                    outputText: text,
                    in: pending.baseMessages
                ))
            }
        }

        // Wave B2: `recipe__*` 通用前缀路由（§13.2.5 / §16.1）——镜像 mcp__*
        // 模式，单一路由不为每个 recipe 写分支。manifest 从「当前 round 的
        // registry snapshot」解析（in-flight pinning，不用 live store）；
        // snapshot 无此 recipe → 结构化错误（不崩、不静默）。mutation step
        // 走现有审批（invariant 11），在这里与 skill_import 同层拦截。
        if IOSDynamicToolRegistry.isDynamicWorkflowToolName(toolName) {
            guard let descriptor = recipeCatalogSnapshot?.recipeTools.first(where: { $0.toolId == toolName }) else {
                return .completed(runtime.messagesByFinishingToolCall(
                    pending.toolCall,
                    outputText: ChatToolOutputFormatter.toolFailureJSON(
                        toolName: toolName,
                        reason: "此动态工具不在当前目录中；请先调用 tool_search 获取最新工具。",
                        status: "failed"
                    ),
                    in: pending.baseMessages
                ))
            }
            switch descriptor.implementation {
            case .script(let script):
                let output = await script.execute(input: pending.toolCall.input, tools: IOSBlockCall.current.tools,
                    jsEnabled: runtime.effectiveExecJavaScriptEnabled, engine: runtime.jsSandboxEngine)
                return .completed(runtime.messagesByFinishingToolCall(pending.toolCall, outputText: output, in: pending.baseMessages))
            case .recipe:
                return await runtime.recipeExecution.executeRecipeToolCall(
                    pending,
                    snapshot: recipeCatalogSnapshot,
                    bridge: toolExposureBridge
                )
            case .javascript, .remote, .command:
                return await runtime.pluginExecution.executePluginToolCall(
                    pending,
                    descriptor: descriptor,
                    bridge: toolExposureBridge
                )
            }
        }

        if toolName == IOSSoulToolCatalog.toolName {
            preparedSoulImportsForApproval.removeValue(forKey: pending.toolCall.toolCallId)
            do {
                let prepared = try runtime.soulService.prepareImport()
                guard let request = ChatToolApprovalRequestBuilder.extensionMutation(
                    for: pending.toolCall,
                    reason: "请核对 /workspace/SOUL.md 的核心指令变更；批准后会复核当前版本与候选 hash。",
                    soulImportPreview: SoulImportPreview(
                        baseHash: prepared.preview.baseHash,
                        candidateHash: prepared.preview.candidateHash,
                        changedLineCount: prepared.preview.changedLineCount,
                        diffPreview: prepared.preview.diffPreview,
                        afterSummary: prepared.preview.afterSummary
                    )
                ) else {
                    return .completed(runtime.messagesByFinishingToolCall(
                        pending.toolCall,
                        outputText: ChatToolOutputFormatter.toolFailureJSON(
                            toolName: toolName,
                            reason: "无法构造核心指令审批请求。",
                            status: "failed"
                        ),
                        in: pending.baseMessages
                    ))
                }
                if runtime.effectiveHighRiskAutoApproveEnabled {
                    let resultText = try runtime.soulService.applyPreparedImport(prepared)
                    return .completed(runtime.messagesByFinishingToolCall(
                        pending.toolCall,
                        outputText: resultText,
                        in: pending.baseMessages
                    ))
                }
                preparedSoulImportsForApproval[pending.toolCall.toolCallId] = prepared
                return .waitingForApproval(.mcp(request))
            } catch {
                return .completed(runtime.messagesByFinishingToolCall(
                    pending.toolCall,
                    outputText: ChatToolOutputFormatter.toolFailureJSON(
                        toolName: toolName,
                        reason: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
                        status: "failed"
                    ),
                    in: pending.baseMessages
                ))
            }
        }

        if toolName == "mcp_import_from_skill" {
            preparedMcpImportsForApproval.removeValue(forKey: pending.toolCall.toolCallId)
            guard runtime.isMcpNetworkAllowed() else {
                return .completed(runtime.messagesByFinishingToolCall(
                    pending.toolCall,
                    outputText: ChatToolOutputFormatter.toolFailureJSON(
                        toolName: toolName, reason: "外部工具调用已关闭。", status: "denied"
                    ),
                    in: pending.baseMessages,
                    conversationId: pending.conversationId
                ))
            }
            do {
                let prepared = try runtime.skillMcpToolService.prepareMcpImport(arguments: pending.toolCall.input)
                guard let request = ChatToolApprovalRequestBuilder.extensionMutation(
                    for: pending.toolCall,
                    reason: "请核对将导入的 MCP 服务；批准后会复核 digest、临时连通测试，再一次写入。",
                    mcpImportPreview: prepared.preview
                ) else {
                    return .completed(runtime.messagesByFinishingToolCall(
                        pending.toolCall,
                        outputText: ChatToolOutputFormatter.toolFailureJSON(
                            toolName: toolName,
                            reason: "无法构造 MCP 导入审批请求。",
                            status: "failed"
                        ),
                        in: pending.baseMessages
                    ))
                }
                if runtime.shouldAutoApproveMcpTool() {
                    let resultText = await runtime.skillMcpToolService.applyPreparedMcpImport(prepared) { [weak self] in
                        self?.runtime.isMcpNetworkAllowed() ?? false
                    }
                    return .completed(runtime.messagesByFinishingToolCall(
                        pending.toolCall,
                        outputText: resultText,
                        in: pending.baseMessages,
                        conversationId: pending.conversationId
                    ))
                }
                preparedMcpImportsForApproval[pending.toolCall.toolCallId] = prepared
                return .waitingForApproval(.mcp(request))
            } catch {
                return .completed(runtime.messagesByFinishingToolCall(
                    pending.toolCall,
                    outputText: ChatToolOutputFormatter.toolFailureJSON(
                        toolName: toolName,
                        reason: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
                        status: "failed"
                    ),
                    in: pending.baseMessages
                ))
            }
        }

        // Provider 配置写入：高风险自动批准开启时沿用同一安全写入服务并跳过逐次审批。
        if IOSProviderConfigToolCatalog.highRiskToolNames.contains(toolName) {
            let fields = ChatToolCallParsing.jsonObject(input) ?? [:]
            if runtime.effectiveHighRiskAutoApproveEnabled, fields["api_key"] == nil, fields["base_url"] == nil {
                let resultText = await runtime.providerConfigToolService.execute(
                    toolName: toolName,
                    argumentsJSON: pending.toolCall.input
                )
                return .completed(runtime.messagesByFinishingToolCall(
                    pending.toolCall,
                    outputText: resultText,
                    in: pending.baseMessages,
                    conversationId: pending.conversationId
                ))
            }
            let request = McpToolApprovalRequest(
                id: ChatToolCallParsing.requestId(for: pending.toolCall),
                serverName: "local",
                toolName: toolName,
                argumentsPreview: IOSProviderConfigToolCatalog.redactedApprovalPreview(
                    argumentsJSON: pending.toolCall.input
                ),
                reason: IOSProviderConfigToolCatalog.approvalReason(
                    argumentsJSON: pending.toolCall.input
                )
            )
            return .waitingForApproval(.mcp(request))
        }

        // SSH profile/key writes share one high-risk gate and one pending-secret lifetime.
        let isSSHKeyWrite = IOSSSHKeyToolCatalog.highRiskToolNames.contains(toolName)
        if isSSHKeyWrite || IOSSSHProfileToolCatalog.highRiskToolNames.contains(toolName) {
            let fields = ChatToolCallParsing.jsonObject(input) ?? [:]
            let credentialChange = isSSHKeyWrite || toolName == "ssh_profile_delete" ||
                !Set(fields.keys).isDisjoint(with: ["password", "private_key", "passphrase", "key_id", "host", "clear_credential"])
            if runtime.effectiveHighRiskAutoApproveEnabled && !credentialChange {
                let resultText = isSSHKeyWrite
                    ? IOSSSHKeyToolExecutor.execute(toolName: toolName, argumentsJSON: input, settingsStore: runtime.settingsStore)
                    : IOSSSHProfileToolExecutor.execute(toolName: toolName, argumentsJSON: input, settingsStore: runtime.settingsStore)
                return .completed(runtime.messagesByFinishingToolCall(
                    pending.toolCall, outputText: resultText, in: pending.baseMessages,
                    conversationId: pending.conversationId
                ))
            }
            sshArguments.stage(runId: pending.runId, toolCallId: pending.toolCall.toolCallId, arguments: input)
            let preview = isSSHKeyWrite
                ? IOSSSHKeyToolCatalog.approvalPreview(toolName: toolName, argumentsJSON: input, store: runtime.settingsStore)
                : IOSSSHProfileToolCatalog.approvalPreview(toolName: toolName, argumentsJSON: input, store: runtime.settingsStore)
            let reason = isSSHKeyWrite
                ? IOSSSHKeyToolCatalog.approvalReason(toolName: toolName)
                : IOSSSHProfileToolCatalog.approvalReason(toolName: toolName)
            return .waitingForApproval(.mcp(McpToolApprovalRequest(
                id: ChatToolCallParsing.requestId(for: pending.toolCall), serverName: "local",
                toolName: toolName, argumentsPreview: preview, reason: reason
            )))
        }

        // Theme pack import: try-on immediately, always show 套用/还原 (never skip the card).
        if toolName == "theme_pack_import" {
            do {
                let document = try runtime.themePackToolService.prepareImport(
                    argumentsJSON: pending.toolCall.input,
                    approval: AmberThemeTryOnApproval(
                        runId: pending.runId,
                        requestId: ChatToolCallParsing.requestId(for: pending.toolCall)
                    )
                )
                let request = McpToolApprovalRequest(
                    id: ChatToolCallParsing.requestId(for: pending.toolCall),
                    serverName: "local",
                    toolName: toolName,
                    argumentsPreview: IOSThemePackToolCatalog.argumentsPreview(for: document),
                    reason: IOSThemePackToolCatalog.approvalReason(
                        displayName: document.displayName,
                        replacesInstalled: AmberThemePackLibrary.shared.contains(id: document.id)
                    ),
                    themePackPreview: document
                )
                return .waitingForApproval(.mcp(request))
            } catch {
                return .completed(runtime.messagesByFinishingToolCall(
                    pending.toolCall,
                    outputText: ChatToolOutputFormatter.toolFailureJSON(
                        toolName: toolName,
                        reason: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
                        status: "failed"
                    ),
                    in: pending.baseMessages
                ))
            }
        }

        if runtime.isMcpNetworkTool(toolName), !runtime.isMcpNetworkAllowed() {
            return .completed(runtime.messagesByFinishingToolCall(
                pending.toolCall,
                outputText: ChatToolOutputFormatter.toolFailureJSON(
                    toolName: toolName,
                    reason: "MCP 调用已关闭。",
                    status: "denied"
                ),
                in: pending.baseMessages
            ))
        }

        if toolName == "skill_import" {
            preparedSkillImportsForApproval.removeValue(forKey: pending.toolCall.toolCallId)
            do {
                let prepared = try runtime.skillMcpToolService.prepareSkillImport(
                    arguments: pending.toolCall.input
                )
                guard let request = ChatToolApprovalRequestBuilder.extensionMutation(
                    for: pending.toolCall,
                    reason: "请核对候选 Skill 的文件变更；批准后会复核 CAS 并原子替换技能包。",
                    skillImportPreview: ChatToolRuntime.mcpSkillImportPreview(from: prepared.preview)
                ) else {
                    return .completed(runtime.messagesByFinishingToolCall(
                        pending.toolCall,
                        outputText: ChatToolOutputFormatter.toolFailureJSON(
                            toolName: toolName,
                            reason: "无法构造 Skill 导入审批请求。",
                            status: "failed"
                        ),
                        in: pending.baseMessages
                    ))
                }
                if runtime.effectiveHighRiskAutoApproveEnabled {
                    let resultText = try runtime.skillMcpToolService.applyPreparedSkillImport(prepared)
                    return .completed(runtime.messagesByFinishingToolCall(
                        pending.toolCall,
                        outputText: resultText,
                        in: pending.baseMessages
                    ))
                }
                preparedSkillImportsForApproval[pending.toolCall.toolCallId] = prepared
                return .waitingForApproval(.mcp(request))
            } catch {
                return .completed(runtime.messagesByFinishingToolCall(
                    pending.toolCall,
                    outputText: ChatToolOutputFormatter.toolFailureJSON(
                        toolName: toolName,
                        reason: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
                        status: "failed"
                    ),
                    in: pending.baseMessages
                ))
            }
        }

        if toolName == "recipe_import" || recipeUpdate {
            runtime.recipeExecution.discardPreparedImport(toolCallId: pending.toolCall.toolCallId)
            do {
                let prepared: IOSPreparedRecipeImport
                if let dataArgs {
                    prepared = try runtime.recipeToolService.prepareRecipeUpdate(dataArgs)
                } else {
                    prepared = try runtime.recipeToolService.prepareRecipeImport(arguments: pending.toolCall.input)
                }
                let request = RecipeToolApprovalRequestBuilder.importRequest(
                    for: pending.toolCall,
                    prepared: prepared
                )
                if !recipeUpdate && runtime.effectiveHighRiskAutoApproveEnabled {
                    let resultText = try await runtime.recipeToolService.applyPreparedRecipeImport(prepared)
                    return .completed(runtime.messagesByFinishingToolCall(
                        pending.toolCall,
                        outputText: resultText,
                        in: pending.baseMessages
                    ))
                }
                runtime.recipeExecution.storePreparedImport(prepared, toolCallId: pending.toolCall.toolCallId)
                return .waitingForApproval(.recipe(request))
            } catch {
                return .completed(runtime.messagesByFinishingToolCall(
                    pending.toolCall,
                    outputText: ChatToolOutputFormatter.toolFailureJSON(
                        toolName: toolName,
                        reason: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
                        status: "failed"
                    ),
                    in: pending.baseMessages
                ))
            }
        }

        if toolName == "plugin_test" {
            do {
                let args = ChatToolCallParsing.jsonObject(pending.toolCall.input) ?? [:]
                if IOSPluginToolCatalog.isEventTest(args) {
                    let package = try runtime.pluginToolService.prepareEventTest(args)
                    let domains = package.manifest.capabilities.networkDomains
                    let readsHistory = package.manifest.capabilities.historyRead
                    if (readsHistory || !domains.isEmpty) && !runtime.effectiveHighRiskAutoApproveEnabled {
                        let scopes = domains + (readsHistory ? ["对话历史（只读）"] : [])
                        guard let request = ChatToolApprovalRequestBuilder.extensionMutation(
                            for: pending.toolCall,
                            reason: "插件试运行可能访问 \(scopes.joined(separator: "、"))，需要你确认。"
                        ) else { throw IOSWakeError.invalid("无法创建试运行确认。") }
                        eventTestApprovals[pending.toolCall.toolCallId] = (pending.runId, package.hash)
                        return .waitingForApproval(.mcp(request))
                    }
                    let output = try await runtime.pluginToolService.testEvent(args, package: package, approvedCandidate: runtime.effectiveHighRiskAutoApproveEnabled)
                    return .completed(runtime.messagesByFinishingToolCall(
                        pending.toolCall, outputText: output, in: pending.baseMessages
                    ))
                }
                let test = try runtime.pluginToolService.preparePluginTest(arguments: pending.toolCall.input)
                if case .recipe = test.descriptor.implementation {
                    return await runtime.recipeExecution.executeRecipeToolCall(
                        pending, snapshot: nil, bridge: toolExposureBridge,
                        candidate: test.descriptor, argumentsJSON: test.argumentsJSON,
                        candidateTest: test.context
                    )
                }
                return await runtime.pluginExecution.executePluginToolCall(
                    pending, descriptor: test.descriptor, bridge: toolExposureBridge,
                    argumentsJSON: test.argumentsJSON, candidateTest: test.context
                )
            } catch {
                return .completed(runtime.messagesByFinishingToolCall(
                    pending.toolCall,
                    outputText: ChatToolOutputFormatter.toolFailureJSON(
                        toolName: toolName, reason: error.localizedDescription, status: "failed"
                    ),
                    in: pending.baseMessages
                ))
            }
        }

        if toolName == "plugin_import" {
            runtime.pluginExecution.discardPreparedImport(toolCallId: pending.toolCall.toolCallId)
            do {
                let prepared = try runtime.pluginToolService.preparePluginImport(arguments: pending.toolCall.input)
                if runtime.effectiveHighRiskAutoApproveEnabled {
                    let resultText = try await runtime.pluginExecution.applyAutoApprovedImport(
                        prepared, toolCall: pending.toolCall, runId: pending.runId
                    )
                    return .completed(runtime.messagesByFinishingToolCall(
                        pending.toolCall,
                        outputText: resultText,
                        in: pending.baseMessages,
                        conversationId: pending.conversationId
                    ))
                }
                let request = RecipeToolApprovalRequestBuilder.pluginImportRequest(
                    for: pending.toolCall,
                    prepared: prepared
                )
                runtime.pluginExecution.storePreparedImport(prepared, toolCallId: pending.toolCall.toolCallId)
                return .waitingForApproval(.recipe(request))
            } catch {
                return .completed(runtime.messagesByFinishingToolCall(
                    pending.toolCall,
                    outputText: ChatToolOutputFormatter.toolFailureJSON(
                        toolName: toolName,
                        reason: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
                        status: "failed"
                    ),
                    in: pending.baseMessages
                ))
            }
        }

        let highRiskWorkflow = IOSRecipeToolCatalog.highRiskToolNames.contains(toolName)
            || IOSPluginToolCatalog.highRiskToolNames.contains(toolName)
        if highRiskWorkflow,
           !runtime.effectiveHighRiskAutoApproveEnabled,
           let request = ChatToolApprovalRequestBuilder.extensionMutation(
               for: pending.toolCall,
               reason: "该操作会替换或移除本机工作流包与回退版本，需要你确认。"
           ) {
            return .waitingForApproval(.mcp(request))
        }

        let mutatingWorkflow = IOSRecipeToolCatalog.mutatingToolNames.contains(toolName)
            || IOSPluginToolCatalog.mutatingToolNames.contains(toolName)
        let statusOnly = toolName == "plugin_trigger_control"
            && (ChatToolCallParsing.jsonObject(pending.toolCall.input)?["action"] as? String) == "status"
        if mutatingWorkflow, !statusOnly,
           !runtime.effectiveGlobalAutoApproveEnabled,
           !runtime.effectiveHighRiskAutoApproveEnabled,
           let request = ChatToolApprovalRequestBuilder.extensionMutation(
               for: pending.toolCall,
               reason: toolName == "plugin_trigger_control" ? "将调整插件或立即真实运行，可能触发通知或唤醒。" : "将修改本机工作流的启用状态，需要你确认。"
           ) {
            return .waitingForApproval(.mcp(request))
        }

        // MCP calls and MCP management can access remote services or import
        // connection configuration. Ordinary global auto-approve must not cross
        // this high-risk boundary.
        let highRiskMcp = toolName == "mcp_call"
            || ToolKt.isExpandedMcpToolName(name: toolName)
            || IOSMcpManagementToolCatalog.highRiskToolNames.contains(toolName)
        if highRiskMcp, !runtime.shouldAutoApproveMcpTool() {
            let request: McpToolApprovalRequest?
            if toolName == "mcp_call" {
                request = ChatToolApprovalRequestBuilder.mcp(
                    for: pending.toolCall,
                    reason: "MCP 工具可能访问外部服务或执行远端操作，需要你确认。"
                )
            } else if ToolKt.isExpandedMcpToolName(name: toolName),
                      let target = runtime.resolvedMcpTarget(forExpandedName: toolName) {
                // P0-b: flattened calls carry the tool's own arguments; the
                // approval card resolves server/tool from the directory —
                // same gate and resume path as mcp_call.
                request = ChatToolApprovalRequestBuilder.expandedMcp(
                    for: pending.toolCall,
                    server: target.server,
                    tool: target.tool,
                    reason: "MCP 工具可能访问外部服务或执行远端操作，需要你确认。"
                )
            } else {
                request = ChatToolApprovalRequestBuilder.extensionMutation(
                    for: pending.toolCall,
                    reason: "MCP 管理操作可能访问外部服务或写入连接配置，需要你确认。"
                )
            }
            if let request {
                return .waitingForApproval(.mcp(request))
            }
        }

        if runtime.needsMiniAppApproval(toolName) {
            return .waitingForApproval(.mcp(IOSMiniAppTools.approval(pending.toolCall)))
        }

        let mutatingSkill = IOSSkillToolCatalog.mutatingToolNames.contains(pending.toolCall.toolName)
        if mutatingSkill,
           !runtime.effectiveGlobalAutoApproveEnabled,
           !runtime.effectiveHighRiskAutoApproveEnabled,
           let request = ChatToolApprovalRequestBuilder.extensionMutation(
               for: pending.toolCall,
               reason: "将写入本机 Skill 或 MCP 配置，需要你确认。"
           ) {
            return .waitingForApproval(.mcp(request))
        }

        if pending.toolCall.toolName == "model_council_run",
           runtime.requiresCouncilApproval,
           let request = ChatToolApprovalRequestBuilder.council(
               for: pending.toolCall,
               reason: "模型议会会发起多次模型请求，需要你确认。"
           ) {
            return .waitingForApproval(.council(request))
        }

        if runtime.isMcpCallTool(toolName) {
            let output = await runtime.dispatchMcpToolOutput(pending.toolCall)
            return .completed(runtime.messagesByFinishingMcpToolCall(pending, output: output))
        }

        let resultText = await runtime.dispatchAdvancedToolCall(
            pending.toolCall,
            providerSetting: pending.providerSetting,
            params: pending.params,
            runId: pending.runId,
            conversationId: pending.conversationId,
            baseMessages: pending.baseMessages,
            nestedTools: nestedTools,
            toolExposureBridge: toolExposureBridge,
            // store 分支可见性：run 的 working 消息就是它所在分支（重新生成时
            // 已不含旧变体；压缩只作用于上传，不裁剪 working）。
            execStoreScope: toolName == "exec"
                ? ChatToolRuntime.execStoreScope(toolCall: pending.toolCall, runId: pending.runId, branchMessages: pending.baseMessages)
                : nil,
            isOrchestratedChild: isOrchestratedChild
        )
        return .completed(runtime.messagesByFinishingToolCall(
            pending.toolCall,
            outputText: resultText,
            in: pending.baseMessages,
            conversationId: pending.conversationId
        ))
    }

    // MARK: - Wave B2: `recipe__*` generic route (§13.2.5 / §16.1 / §10.3)

}

import Foundation
@preconcurrency import Shared

@MainActor
extension ChatToolRuntime {
    /// Aligns with Android `5222eb301`: in full autonomous mode (`effectiveHighRiskAutoApproveEnabled`)
    /// inside a normal (non-subagent) user turn, the 7 unified cross-device tools (plus legacy relay send)
    /// targeting the user's own paired devices auto-approve without prompting while keeping H-01 egress
    /// authorization intact. Cautious, Standard, SubAgent, and unpaired targets still require approval.
    nonisolated static func isPairedCrossDeviceTarget(
        toolName: String,
        arguments: String,
        pairedDeviceIds: Set<String>,
        hasMacConnection: Bool,
        hasCloudConnection: Bool,
        originDeviceId: String? = nil,
        originConversationId: String? = nil
    ) -> Bool {
        let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] ?? [:]
        func optStr(_ keys: String...) -> String? {
            for key in keys {
                if let raw = args[key] as? String {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
            return nil
        }
        let hasPaired = !pairedDeviceIds.isEmpty
        func isKnownPairedDevice(_ id: String) -> Bool {
            pairedDeviceIds.contains(id)
        }
        switch toolName {
        case CrossDeviceToolNames.deviceList:
            return hasCloudConnection || hasMacConnection || hasPaired
        case CrossDeviceToolNames.sendToDevice:
            if let explicitId = optStr("deviceId") {
                return isKnownPairedDevice(explicitId)
            }
            return pairedDeviceIds.count == 1
        case CrossDeviceToolNames.delegateTo:
            switch optStr("target")?.lowercased() {
            case "cloud":
                return hasCloudConnection
            default:
                return false
            }
        case CrossDeviceToolNames.deviceCall,
             CrossDeviceToolNames.deviceSendFile:
            guard let deviceId = optStr("deviceId") else { return false }
            return isKnownPairedDevice(deviceId)
        case CrossDeviceToolNames.handoffToDevice:
            let kind = optStr("kind")?.lowercased()
            if kind == "return_result" {
                guard let origDev = originDeviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !origDev.isEmpty,
                      let origConv = originConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !origConv.isEmpty else {
                    return false
                }
                return isKnownPairedDevice(origDev)
            }
            if let explicitId = optStr("deviceId") {
                return isKnownPairedDevice(explicitId)
            }
            return pairedDeviceIds.count == 1
        case CrossDeviceToolNames.deviceScreenSnapshot,
             CrossDeviceToolNames.deviceScreenRecord:
            if let explicitId = optStr("deviceId") {
                return isKnownPairedDevice(explicitId)
            }
            return hasCloudConnection || hasMacConnection || hasPaired
        case CrossDeviceToolNames.relaySendToDevice:
            if let explicitId = optStr("deviceId", "targetDeviceId", "target_device_id") {
                return isKnownPairedDevice(explicitId)
            }
            let rawPlatform = optStr("targetPlatform", "target_platform")?.lowercased()
            let knownPlatforms: Set<String> = ["ios", "iphone", "ipad", "mac", "macos", "osx", "darwin", "android", "harmony", "harmonyos", "ohos", "cloud"]
            return (rawPlatform == nil || knownPlatforms.contains(rawPlatform!)) && (hasCloudConnection || hasMacConnection || hasPaired)
        default:
            return false
        }
    }

    func shouldAutoApproveCrossDeviceTool(
        toolName: String,
        arguments: String,
        conversationId: String?,
        isOrchestratedChild: Bool,
        store: MacGatewayStore = .shared
    ) -> Bool {
        guard effectiveHighRiskAutoApproveEnabled, !isOrchestratedChild else { return false }
        var pairedIds = Set(store.effectivePairedDevicesCapabilities.map(\.deviceId))
        if let selfId = store.connection?.deviceId {
            pairedIds.remove(selfId)
        }
        if let macId = store.macSlot?.connection?.deviceId, !macId.isEmpty {
            pairedIds.insert(macId)
        }
        let origin = conversationId.flatMap { IOSHandoffOriginStore.origin(for: $0) }
        return Self.isPairedCrossDeviceTarget(
            toolName: toolName,
            arguments: arguments,
            pairedDeviceIds: pairedIds,
            hasMacConnection: store.hasMacConnection || store.effectivePairedDevicesCapabilities.contains(where: { $0.platform.lowercased().contains("mac") }),
            hasCloudConnection: store.hasCloudConnection,
            originDeviceId: origin?.sourceDeviceId,
            originConversationId: origin?.sourceConversationId
        )
    }

    static func humanizedCrossDeviceApprovalPreview(
        toolName: String,
        arguments: String,
        targetDeviceName: String?
    ) -> String {
        let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] ?? [:]
        func optStr(_ keys: String...) -> String? {
            for key in keys {
                if let raw = args[key] as? String {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return IOSCredentialRedactor.redactCredentials(trimmed) }
                }
            }
            return nil
        }
        let target = targetDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank ?? "已配对设备"
        var lines: [String] = []
        switch toolName {
        case CrossDeviceToolNames.sendToDevice:
            lines.append("目标设备：\(target)")
            if let message = optStr("message") {
                lines.append("发送内容：\(String(message.prefix(180)))")
            }
            if (args["includeContext"] as? Bool) == true {
                lines.append("附带内容：包含当前对话背景")
            }
            if let attachments = args["attachmentIds"] as? [String], !attachments.isEmpty {
                lines.append("附带附件：\(attachments.count) 项")
            }
        case CrossDeviceToolNames.handoffToDevice:
            let kind = optStr("kind")?.lowercased()
            lines.append("目标设备：\(target)")
            lines.append(kind == "return_result" ? "方式：把当前处理结果与附件带回原对话" : "方式：把当前对话背景接力到对方继续")
            if let pending = optStr("pendingTask") {
                lines.append("待继续：\(String(pending.prefix(120)))")
            }
        case CrossDeviceToolNames.delegateTo:
            let rawTarget = optStr("target")?.lowercased()
            let label = rawTarget == "mac" ? "Mac" : (rawTarget == "cloud" ? "Amber 云端" : target)
            lines.append("执行终端：\(label)")
            if args["ifBackgroundExpires"] as? Bool == true {
                lines.append("仅在后台保活失败时接力，附公开检索次数")
            }
            if let task = optStr("task") {
                lines.append("任务内容：\(String(task.prefix(160)))")
            }
        case CrossDeviceToolNames.deviceCall:
            let subTool = optStr("tool") ?? ""
            lines.append("目标设备：\(target)")
            lines.append("操作：\(CrossDeviceCapabilityDisplay.humanLabel(for: subTool))")
            if let inner = args["arguments"] as? [String: Any] {
                for key in ["task", "prompt", "url", "path", "text", "query"] {
                    if let val = inner[key] as? String, !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        lines.append("内容：\(String(IOSCredentialRedactor.redactCredentials(val.trimmingCharacters(in: .whitespacesAndNewlines)).prefix(140)))")
                        break
                    }
                }
            }
        case CrossDeviceToolNames.deviceScreenSnapshot:
            lines.append("目标设备：\(target)")
            lines.append("操作：截取一张当前屏幕画面")
        case CrossDeviceToolNames.deviceScreenRecord:
            lines.append("目标设备：\(target)")
            if let seconds = (args["durationSeconds"] as? NSNumber)?.intValue, seconds > 0 {
                lines.append("操作：录制对方屏幕（约 \(seconds) 秒）")
            } else {
                lines.append("操作：录制对方屏幕画面")
            }
        case CrossDeviceToolNames.deviceSendFile:
            lines.append("目标设备：\(target)")
            if let path = optStr("path") {
                lines.append("文件：\((path as NSString).lastPathComponent)")
            } else {
                lines.append("操作：发送对话附件")
            }
        case CrossDeviceToolNames.relaySendToDevice:
            lines.append("目标设备：\(target)")
            if let filename = optStr("filename") {
                lines.append("文件：\(filename)")
            } else if let path = optStr("path") {
                lines.append("文件：\((path as NSString).lastPathComponent)")
            } else {
                lines.append("操作：发送内容到另一台设备")
            }
        default:
            lines.append("目标设备：\(target)")
            lines.append("操作：\(ChatToolStepModel.friendlyToolTitle(toolName, executed: false))")
        }
        return IOSCredentialRedactor.redactCredentials(lines.joined(separator: "\n"))
    }

    func egressApprovalRequest(for tool: UIMessagePart.Tool, conversationId: String?) -> McpToolApprovalRequest? {
        let resolved = resolveCrossDeviceEgressTarget(toolName: tool.toolName, arguments: tool.input, conversationId: conversationId)
        guard let grant = CrossDeviceEgressAuthorization(name: tool.toolName, arguments: tool.input, conversationId: conversationId,
            target: resolved.deviceId, targetConversationId: resolved.targetConversationId,
            pairingDeviceId: MacGatewayStore.shared.connection?.deviceId) else { return nil }
        return McpToolApprovalRequest(
            id: UUID().uuidString,
            serverName: "跨设备协作",
            toolName: tool.toolName,
            argumentsPreview: Self.humanizedCrossDeviceApprovalPreview(
                toolName: tool.toolName,
                arguments: tool.input,
                targetDeviceName: resolved.displayName
            ),
            reason: CrossDeviceToolNames.egressApprovalReason(for: tool.toolName, arguments: tool.input, targetDeviceName: resolved.displayName),
            egressAuthorization: grant
        )
    }

    func crossDeviceSingleApprovalRequest(for tool: UIMessagePart.Tool, conversationId: String?) -> McpToolApprovalRequest {
        let args = (try? JSONSerialization.jsonObject(with: Data(tool.input.utf8))) as? [String: Any] ?? [:]
        let rawDeviceId = ((args["deviceId"] as? String) ?? (args["targetDeviceId"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceName = rawDeviceId.flatMap { id in
            MacGatewayStore.shared.effectivePairedDevicesCapabilities.first(where: { $0.deviceId == id })?.deviceName
        } ?? "已配对设备"
        let reason: String = switch tool.toolName {
        case CrossDeviceToolNames.deviceScreenSnapshot:
            "需要查看 \(deviceName) 的当前屏幕画面，请确认是否继续。"
        case CrossDeviceToolNames.deviceScreenRecord:
            "需要录制 \(deviceName) 的屏幕画面，请确认是否继续。"
        case CrossDeviceToolNames.deviceSendFile, CrossDeviceToolNames.relaySendToDevice:
            "需要将本地文件发送到 \(deviceName)，请确认是否继续。"
        default:
            "需要在 \(deviceName) 上执行跨设备操作，请确认是否继续。"
        }
        return McpToolApprovalRequest(
            id: ChatToolCallParsing.requestId(for: tool),
            serverName: "跨设备协作",
            toolName: tool.toolName,
            argumentsPreview: Self.humanizedCrossDeviceApprovalPreview(
                toolName: tool.toolName,
                arguments: tool.input,
                targetDeviceName: deviceName
            ),
            reason: reason
        )
    }

    private func resolveCrossDeviceEgressTarget(
        toolName: String,
        arguments: String,
        conversationId: String?
    ) -> (deviceId: String?, displayName: String?, targetConversationId: String?) {
        let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] ?? [:]
        let store = MacGatewayStore.shared
        if toolName == CrossDeviceToolNames.sendToDevice {
            let message = (args["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !message.isEmpty else { return (nil, nil, nil) }
            let selfId = store.connection?.deviceId
            let peers = store.effectivePairedDevicesCapabilities.filter { $0.deviceId != selfId }
            let explicit = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let explicit, !explicit.isEmpty {
                guard let matched = peers.first(where: { $0.deviceId == explicit }) else {
                    return (nil, nil, nil)
                }
                return (matched.deviceId, matched.deviceName, nil)
            }
            if peers.count == 1 {
                return (peers[0].deviceId, peers[0].deviceName, nil)
            }
            return (nil, nil, nil)
        }
        if toolName == CrossDeviceToolNames.delegateTo {
            let target = (args["target"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard target == "cloud" || (target == "mac" && store.shouldRouteMacThroughCloud) else { return (nil, nil, nil) }
            let route = store.delegationTarget(target)
            return (route.id, route.name, nil)
        }
        if toolName == CrossDeviceToolNames.deviceCall {
            let id = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (id, store.effectivePairedDevicesCapabilities.first { $0.deviceId == id }?.deviceName ?? id, nil)
        }
        if toolName == IOSRelayToolCatalog.handoffToDeviceToolName {
            let kind = (args["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if kind == "return_result" {
                if let convId = conversationId,
                   let origin = IOSHandoffOriginStore.origin(for: convId) {
                    let sourceId = origin.sourceDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
                    let resolvedId = sourceId.isEmpty ? nil : sourceId
                    let originConv = origin.sourceConversationId.trimmingCharacters(in: .whitespacesAndNewlines)
                    let name = origin.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let resolvedName = name.isEmpty
                        ? resolvedId.flatMap { id in store.pairedDevicesCapabilities.first(where: { $0.deviceId == id })?.deviceName }
                        : name
                    return originConv.isEmpty ? (nil, nil, nil) : (resolvedId, resolvedName, originConv)
                }
                return (nil, nil, nil)
            }
            let explicit = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            var resolvedId = (explicit?.isEmpty == false) ? explicit : nil
            if resolvedId == nil {
                let selfId = store.connection?.deviceId
                let onlinePeers = store.pairedDevicesCapabilities.filter { $0.live && $0.deviceId != selfId }
                if onlinePeers.count == 1 {
                    resolvedId = onlinePeers[0].deviceId
                }
            }
            let displayName = resolvedId.flatMap { id in
                store.pairedDevicesCapabilities.first(where: { $0.deviceId == id })?.deviceName
            }
            return (resolvedId, displayName ?? resolvedId, nil)
        }
        return (nil, nil, nil)
    }

    func dispatchAdvancedToolCall(
        _ toolCall: UIMessagePart.Tool,
        providerSetting: ProviderSetting,
        params: TextGenerationParams,
        runId: String,
        conversationId: KotlinUuid? = nil,
        baseMessages: [UIMessage] = [],
        nestedTools: IOSJsSandboxTools? = nil,
        toolExposureBridge: IosToolExposureBridge? = nil,
        execStoreScope: IOSJsStoreScope? = nil,
        phoneControlOverride: IOSPhoneControlController? = nil,
        egressAuthorization: CrossDeviceEgressAuthorization? = nil,
        isOrchestratedChild: Bool? = nil,
        miniAppApproved: Bool = false
    ) async -> String {
        guard isAdvancedToolEnabled(toolCall.toolName) else {
            return IOSWorkspaceStore.json([
                "ok": false,
                "tool": toolCall.toolName,
                "status": "denied",
                "denied": true,
                "policy": "disabled",
                "reason": "\(toolCall.toolName) 未开启。请先在设置中启用对应能力。"
            ])
        }
        switch toolCall.toolName {
        case let name where IOSNearbyTools.names.contains(name):
            return await IOSNearbyTools.execute(name, input: toolCall.input)
        case let name where IOSMiniAppTools.names.contains(name):
            return await executeMiniApp(toolCall, conversationId: conversationId, messages: baseMessages,
                                        approved: miniAppApproved)
        case "phone_add_app":
            return await IOSPhoneControlToolExecutor(
                runID: runId,
                controller: phoneControlOverride ?? phoneControl
            ).executeApprovedAddApp(arguments: toolCall.input)
        case IOSPhoneControlToolCatalog.preflightToolName:
            return IOSPhoneControlToolExecutor.preflightJSON(controller: phoneControlOverride ?? phoneControl)
        case let name where IOSShortcutAuthoringToolCatalog.toolNames.contains(name):
            return await IOSShortcutAuthoringToolExecutor.execute(input: toolCall.input)
        case IOSShortcutRunnerToolCatalog.toolName:
            return await IOSShortcutRunnerToolExecutor.execute(arguments: toolCall.input)
        case let name where IOSWakeToolCatalog.toolNames.contains(name):
            return await IOSWakeToolExecutor.execute(
                tool: toolCall,
                runID: runId,
                conversationID: conversationId?.toHexDashString(),
                messages: baseMessages,
                scheduler: wakeScheduler
            )
        case IOSWeatherToolCatalog.toolName:
            return await IOSWeatherToolExecutor.execute(input: toolCall.input)
        case IOSHealthAgentToolCatalog.toolName:
            return await IOSHealthAgentToolExecutor.execute(input: toolCall.input)
        case IOSHealthAgentToolCatalog.detailToolName:
            return await IOSHealthDetailToolExecutor.execute(input: toolCall.input)
        case let name where IOSAppleAgentToolCatalog.eventKitToolNames.contains(name):
            return await IOSEventKitAgentToolExecutor.execute(toolName: name, input: toolCall.input, runId: runId)
        case let name where IOSAppleAgentToolCatalog.notificationToolNames.contains(name):
            return await IOSNotificationAgentToolExecutor.execute(toolName: name, input: toolCall.input)
        case let name where IOSAppleAgentToolCatalog.alarmToolNames.contains(name):
            return await IOSAlarmAgentToolExecutor.execute(toolName: name, input: toolCall.input)
        case let name where IOSAppleAgentToolCatalog.workoutToolNames.contains(name):
            return await IOSWorkoutAgentToolExecutor.execute(toolName: name, input: toolCall.input)
        case "subagent_dispatch":
            let args = ChatToolCallParsing.jsonObject(toolCall.input)
            let maxLegacySubAgents = min(10, max(1, sharedSettings.subAgentMaxConcurrentRuns))
            guard activeLegacySubAgentRuns < maxLegacySubAgents else {
                return ChatToolOutputFormatter.toolFailureJSON(
                    toolName: toolCall.toolName,
                    reason: "并发运行数已达上限（\(maxLegacySubAgents) 个子代理）。",
                    status: "agent_limit_reached"
                )
            }
            activeLegacySubAgentRuns += 1
            defer { activeLegacySubAgentRuns -= 1 }
            let customRolePrompt = args?["custom_role_prompt"] as? String
            let isCustomRole = customRolePrompt?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty == false
            if !sharedSettings.allowsDynamicSubAgents, isCustomRole {
                return ChatToolOutputFormatter.toolFailureJSON(
                    toolName: toolCall.toolName, reason: "动态子代理开关已关闭，请使用已配置的内置角色。"
                )
            }
            let objective = args?["objective"] as? String ?? toolCall.input
            let roleId = args?["role_id"] as? String ?? args?["subagent_id"] as? String ?? "explorer"
            let scope = ChatToolCallParsing.stringArray(args?["tool_scope"])
                ?? ChatToolCallParsing.stringArray(args?["tools"])
                ?? []
            let settingsSnapshot = sharedSettings.snapshot
            let roleOverride = settingsSnapshot.agentRuntime.subAgent.overrides[roleId]
            let expandedMcpDeclarations = expandedMcpToolDeclarations(mcpManager: mcpManager)
            let expandedMcpNames = Set(expandedMcpDeclarations.map(\.name))
            let roleDefaultToolNames = IOSSubAgentRoleCatalog.defaultToolNames(
                roleId: roleId,
                availableToolNames: ToolKt.iosToolDeclarationNames() + expandedMcpDeclarations.map(\.name),
                mcpServers: mcpManager.servers
            )
            let requestedMcpNames = Set(scope.filter { expandedMcpNames.contains($0) })
            let allowedMcpNames: Set<String>
            if isCustomRole {
                // A one-off role gets MCP only when this invocation names the
                // currently enabled/discovered tool explicitly.
                allowedMcpNames = requestedMcpNames
            } else if let configuredToolNames = roleOverride?.toolAllowlist {
                // A saved built-in allowlist is the upper bound for task-level
                // scope; an explicit task scope cannot grant another MCP tool.
                allowedMcpNames = Set(configuredToolNames).intersection(expandedMcpNames)
            } else {
                allowedMcpNames = Set(roleDefaultToolNames).intersection(expandedMcpNames)
            }
            var mcpDeclarations = expandedMcpDeclarations.filter { allowedMcpNames.contains($0.name) }
            var effectiveToolAllowlistOverride = roleOverride?.toolAllowlist.map { Array($0) }
            if isCustomRole, !requestedMcpNames.isEmpty {
                effectiveToolAllowlistOverride = Array(
                    IOSSubAgentToolPolicy.readOnlyParentToolNames.union(requestedMcpNames)
                )
            } else if !isCustomRole, roleOverride?.toolAllowlist == nil, !allowedMcpNames.isEmpty {
                effectiveToolAllowlistOverride = roleDefaultToolNames
            }
            let miniAppId = args?["miniapp_id"] as? String
            if !IOSMiniAppTools.reads.isDisjoint(with: scope) {
                let parentTools = toolExposureBridge?.fullToolDeclarations() ?? params.tools
                let requested = Set(scope).intersection(IOSMiniAppTools.reads)
                guard let miniAppId, let owner = conversationId?.toHexDashString(),
                      let service = orchestrationToolService,
                      requested.isSubset(of: parentTools.map(\.name)),
                      roleOverride?.toolAllowlist.map({ requested.isSubset(of: $0) }) ?? true else {
                    return #"{"ok":false,"error":"denied"}"#
                }
                await IOSMiniAppRepository.shared.hydrateAsyncIfNeeded()
                do {
                    guard try await service.miniAppParent(owner) == nil, miniAppPolicy.miniAppEnabled,
                          IOSMiniAppRepository.shared.access(miniAppId, botId: try SpecialistBotStore.shared.miniAppBotId(owner)) != nil
                    else { throw MiniAppFailure.denied }
                    try IOSMiniAppRepository.shared.checkReady(miniAppId)
                } catch { return IOSWorkspaceStore.json(["ok": false, "error": MiniAppFailure.code(error)]) }
                mcpDeclarations += parentTools.filter { requested.contains($0.name) }
                let base = effectiveToolAllowlistOverride ?? (isCustomRole
                    ? Array(IOSSubAgentToolPolicy.readOnlyParentToolNames) : roleDefaultToolNames)
                effectiveToolAllowlistOverride = base + requested.sorted()
            }
            let skillContext: String?
            if let defaultSkillNames = roleOverride?.defaultSkillNames, !defaultSkillNames.isEmpty {
                do {
                    skillContext = try IOSSkillMcpToolService.loadEnabledSkillContext(
                        skillNames: defaultSkillNames,
                        enabledSkillNames: sharedSettings.currentAssistantEnabledSkillNames
                    )
                } catch {
                    return ChatToolOutputFormatter.toolFailureJSON(
                        toolName: toolCall.toolName,
                        reason: "子代理默认技能不可用：\(error.localizedDescription)"
                    )
                }
            } else {
                skillContext = nil
            }
            let poolCandidates = subAgentModelPool.candidates(
                settings: settingsSnapshot,
                sharedSettings: sharedSettings
            )
            let explicitModelId = (args?["model_id"] as? String).flatMap { raw -> String? in
                let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? nil : value
            }
            let explicitReasoningRaw = (args?["reasoning_level"] as? String).flatMap { raw -> String? in
                let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? nil : value
            }
            let selectedPoolCandidate: IOSSubAgentModelPool.Candidate?
            if let explicitModelId {
                guard let parsed = Self.parseSubAgentModelUUID(explicitModelId),
                      let candidate = subAgentModelPool.candidate(
                        for: parsed.toHexDashString(),
                        from: poolCandidates
                      ) else {
                    return ChatToolOutputFormatter.toolFailureJSON(
                        toolName: toolCall.toolName,
                        reason: "显式 model_id 必须是当前用户模型池中的可用模型：\(explicitModelId)"
                    )
                }
                selectedPoolCandidate = candidate
            } else if roleOverride?.modelId == nil, !poolCandidates.isEmpty {
                selectedPoolCandidate = subAgentModelPool.select(
                    from: poolCandidates,
                    activeModelCounts: [:],
                    activeProviderCounts: [:]
                )
            } else if roleOverride?.modelId == nil,
                      settingsSnapshot.agentRuntime.subAgent.modelPool.isEmpty == false {
                return ChatToolOutputFormatter.toolFailureJSON(
                    toolName: toolCall.toolName,
                    reason: "模型池中的模型均已停用、移除或配置不可用。"
                )
            } else {
                selectedPoolCandidate = nil
            }
            let selectedModel = selectedPoolCandidate?.model
                ?? roleOverride?.modelId.flatMap { settingsSnapshot.findModelById(uuid: $0) }
            let selectedProvider = selectedPoolCandidate?.provider ?? selectedModel.flatMap {
                ChatProviderConfiguration.provider(for: $0, providers: settingsSnapshot.providers)
            }
            if roleOverride?.modelId != nil, selectedPoolCandidate == nil {
                guard let selectedModel else {
                    return ChatToolOutputFormatter.toolFailureJSON(
                        toolName: toolCall.toolName, reason: "子代理配置的模型已不存在，请重新选择模型。"
                    )
                }
                if let issue = ChatProviderConfiguration.issue(for: selectedModel, provider: selectedProvider) {
                    return ChatToolOutputFormatter.toolFailureJSON(toolName: toolCall.toolName, reason: issue.message)
                }
            }
            let effectiveReasoningOverride: ReasoningLevel?
            if let explicitReasoningRaw {
                guard let parsed = Self.reasoningLevel(named: explicitReasoningRaw) else {
                    return ChatToolOutputFormatter.toolFailureJSON(
                        toolName: toolCall.toolName,
                        reason: "reasoning_level 无效：\(explicitReasoningRaw)"
                    )
                }
                let reasoningModelId = selectedModel?.id.toHexDashString() ?? params.model.id.toHexDashString()
                let supported = sharedSettings.subAgentReasoningLevels(modelId: reasoningModelId)
                guard supported.contains(parsed) else {
                    return ChatToolOutputFormatter.toolFailureJSON(
                        toolName: toolCall.toolName,
                        reason: "模型不支持 reasoning_level=\(explicitReasoningRaw)。"
                    )
                }
                effectiveReasoningOverride = parsed
            } else if let selectedPoolCandidate {
                effectiveReasoningOverride = selectedPoolCandidate.configuredReasoning
                    .flatMap { selectedPoolCandidate.supportedReasoning.contains($0) ? $0 : nil }
                    ?? subAgentModelPool.defaultReasoning(for: selectedPoolCandidate)
            } else {
                let supported = sharedSettings.subAgentReasoningLevels(
                    modelId: selectedModel?.id.toHexDashString() ?? params.model.id.toHexDashString()
                )
                effectiveReasoningOverride = roleOverride?.reasoningLevel
                    ?? IOSSubAgentModelPool.preferredReasoning(in: supported, fallback: params.reasoningLevel)
            }
            let runParams: TextGenerationParams
            if let selectedModel, let selectedProvider,
               selectedModel.id != params.model.id || effectiveReasoningOverride != nil {
                let assistant = settingsSnapshot.getCurrentAssistant()
                runParams = TextGenerationParams(
                    model: selectedModel,
                    temperature: params.temperature,
                    topP: params.topP,
                    maxTokens: params.maxTokens,
                    tools: params.tools,
                    reasoningLevel: effectiveReasoningOverride ?? params.reasoningLevel,
                    customHeaders: IOSProviderRequestHeaderStore.headers(for: selectedProvider.id.description())
                        + assistant.customHeaders + selectedModel.customHeaders,
                    customBody: assistant.customBodies + selectedModel.customBodies
                )
            } else {
                runParams = effectiveReasoningOverride.map { params.replacingReasoningLevel($0) } ?? params
            }
            let modelReservation = selectedPoolCandidate.map { subAgentModelPool.reserve($0) }
            defer { subAgentModelPool.release(modelReservation) }
            let globalTimeoutSeconds = min(
                3_600,
                max(1, Double(settingsSnapshot.agentRuntime.subAgent.timeoutMs) / 1_000)
            )
            let roleTimeoutSeconds = roleOverride?.timeoutMsOverride.map {
                min(3_600, max(1, Double(truncating: $0) / 1_000))
            } ?? TimeInterval(IOSSubAgentRoleCatalog.resolve(roleId: roleId)?.timeoutSeconds ?? 300)
            let timeoutSeconds = min(globalTimeoutSeconds, roleTimeoutSeconds)
            return await subAgentRunner.runViaEngine(
                objective: objective,
                roleId: roleId,
                requestedToolScope: scope,
                customRoleName: args?["custom_role_name"] as? String,
                customRoleLens: args?["custom_role_lens"] as? String,
                customRolePrompt: customRolePrompt,
                skillContext: skillContext,
                savedRolePromptOverride: roleOverride?.systemPrompt,
                toolAllowlistOverride: effectiveToolAllowlistOverride,
                maxTurnsOverride: (args?["max_turns"] as? Int)
                    ?? roleOverride?.maxTurnsOverride.map { Int(truncating: $0) },
                outputBudgetCharsOverride: (args?["output_budget_chars"] as? Int)
                    ?? roleOverride?.outputBudgetOverride.map { Int(truncating: $0) },
                providerSetting: selectedProvider ?? providerSetting,
                modelId: selectedModel?.modelId ?? params.model.modelId,
                baseParams: runParams,
                modelOverride: selectedModel,
                temperatureOverride: roleOverride?.temperature.map { Float(truncating: $0) },
                reasoningLevelOverride: effectiveReasoningOverride,
                additionalToolDeclarations: mcpDeclarations,
                parentToolExecutors: subAgentParentToolExecutors(
                    runId: runId,
                    conversationId: conversationId?.description() ?? "",
                    miniAppId: miniAppId,
                    additionalToolNames: Set(mcpDeclarations.map(\.name))
                ),
                toolCallId: toolCall.toolCallId,
                sourceConversationId: conversationId?.toHexDashString(),
                timeoutSeconds: timeoutSeconds,
                fallbackCandidates: poolCandidates,
                modelPool: subAgentModelPool,
                modelReservation: modelReservation,
                approvedToolExecutor: { [weak self] approvedTool in
                    guard let self else {
                        return .failed("Chat runtime is unavailable.")
                    }
                    return await self.executeSubAgentParentTool(
                        name: approvedTool.toolName,
                        arguments: approvedTool.arguments,
                        runId: runId,
                        conversationId: conversationId?.description() ?? "",
                        miniAppId: miniAppId,
                        isApprovedByParent: true
                    )
                }
            )
        case "model_council_run":
            let args = ChatToolCallParsing.jsonObject(toolCall.input)
            let objective = args?["objective"] as? String ?? toolCall.input
            let maxSeats = args?["max_seats"] as? Int
            return await councilRunner.run(
                objective: objective,
                maxSeats: maxSeats,
                providerSetting: providerSetting,
                currentModel: params.model,
                baseParams: params,
                toolCallId: toolCall.toolCallId
            )
        case let name where isMcpCallTool(name):
            return await dispatchMcpToolOutput(toolCall).text
        case let name where AgentSoulToolCatalog.toolNames.contains(name):
            // 形象人设读写都在本机直通：读只回当前设定，写把旧版压进快照栈可回退；独立记忆沙箱禁止改写全局人设。
            return AgentSoulToolService(
                store: agentSoulStore ?? AgentSoulStore.shared,
                conversationId: conversationId?.toHexDashString()
            )
            .execute(toolName: name, arguments: toolCall.input)
        case let name where BotCollaborationToolCatalog.toolNames.contains(name):
            let resolvedIsOrchestratedChild: Bool
            if let isOrchestratedChild {
                resolvedIsOrchestratedChild = isOrchestratedChild
            } else if let cid = conversationId, let svc = orchestrationToolService {
                resolvedIsOrchestratedChild = await svc.isOrchestratedChild(conversationId: cid)
            } else {
                resolvedIsOrchestratedChild = false
            }
            return await BotCollaborationCoordinator.shared.execute(
                toolName: name,
                arguments: toolCall.input,
                conversationId: conversationId?.toHexDashString(),
                messages: baseMessages,
                isOrchestratedChild: resolvedIsOrchestratedChild,
                canReadWorkspace: isToolCapabilityEnabledNow("workspace_file_read")
            )
        case IOSQuoteReply.name:
            guard isOrchestratedChild == false, !Task.isCancelled, let quoteReply,
                  let store = conversationStoreProvider?(), store.currentConversationID == conversationId else {
                return #"{"ok":false,"error":"quote_unavailable"}"#
            }
            return quoteReply.select(toolCall.input, run: runId, conversation: conversationId?.toHexDashString(),
                                     revision: store.conversationSwitchedRevision, messages: baseMessages)
        case IOSMessageReactionToolCatalog.toolName:
            return IOSMessageReactionToolService.execute(
                arguments: toolCall.input,
                conversationId: conversationId?.toHexDashString(),
                messages: baseMessages,
                interactionStore: conversationStoreProvider?()?.interactionStore
            )
        case CurrentLocationTool.name:
            return await CurrentLocationTool.execute(toolCall.input)
        case let name where IOSCurrentTimeToolCatalog.supportedToolNames.contains(name):
            return IOSCurrentTimeToolService.execute(arguments: toolCall.input)
        case let name where PersonalTodoToolCatalog.toolNames.contains(name):
            return PersonalTodoToolService.execute(
                toolName: name,
                arguments: toolCall.input,
                conversationId: conversationId?.toHexDashString()
            )
        case LeaveNoteToolCatalog.toolName:
            return LeaveNoteToolService.execute(
                arguments: toolCall.input,
                conversationId: conversationId?.toHexDashString(),
                agentSoulStore: agentSoulStore ?? AgentSoulStore.shared
            )
        case let name where IOSRelayToolCatalog.toolNames.contains(name):
            return await IOSRelayToolService.execute(
                name: name,
                arguments: toolCall.input,
                conversationId: conversationId?.toHexDashString(),
                egressAuthorization: egressAuthorization
            )
        case let name where IOSSkillToolCatalog.toolNames.contains(name)
            || IOSMcpManagementToolCatalog.toolNames.contains(name):
            return await skillMcpToolService.execute(
                toolName: name,
                arguments: toolCall.input,
                mcpEnabledOverride: isMcpNetworkAllowed()
            )
        case let name where IOSRecipeToolCatalog.toolNames.contains(name) && name != "recipe_import":
            return await recipeToolService.execute(toolName: name, arguments: toolCall.input)
        case let name where IOSPluginToolCatalog.toolNames.contains(name) && name != "plugin_import":
            return await pluginToolService.execute(toolName: name, arguments: toolCall.input)
        case "recipe_import":
            // Host-publish apply lives in executeAdvancedToolCall / background
            // host-publish; this dispatch table must not silently import.
            return ChatToolOutputFormatter.toolFailureJSON(
                toolName: toolCall.toolName,
                reason: "Recipe 导入需要查看候选变更并显式批准。",
                status: "failed"
            )
        case "plugin_import":
            return ChatToolOutputFormatter.toolFailureJSON(
                toolName: toolCall.toolName,
                reason: "插件导入需要查看候选能力并显式批准。",
                status: "failed"
            )
        case "spawn_agent", "list_agents", "interrupt_agent", "send_message", "followup_task", "wait_agent":
            // P1-c/P1-d: 线程编排工具走独立服务（会话 fork / edge / mailbox / 子 run
            // 启动与取消全部收口在服务内；未注入时诚实报错而非静默缺失）。
            // conversationId = run 锚定会话（前台由 pending/conversationId 透传，
            // 后台由 job 透传）——生成中切会话不会建错边或误拒。
            guard let orchestrationToolService else {
                return ChatToolOutputFormatter.toolFailureJSON(
                    toolName: toolCall.toolName,
                    reason: "线程编排工具当前不可用。",
                    status: "failed"
                )
            }
            return await orchestrationToolService.execute(
                toolName: toolCall.toolName,
                arguments: toolCall.input,
                providerSetting: providerSetting,
                params: params,
                runId: runId,
                conversationId: conversationId,
                // M3: 子 run 的 fullToolNames 取 run 桥全目录（spawn/followup
                // 不被当轮可见子集截断）；nil 时服务回退 params.tools。
                toolExposureBridge: toolExposureBridge,
                executionPolicy: IOSExecutionPolicyContext.snapshot
            )
        case let name where IOSProviderConfigToolCatalog.toolNames.contains(name):
            return await providerConfigToolService.execute(
                toolName: name,
                argumentsJSON: toolCall.input
            )
        case let name where IOSThemePackToolCatalog.toolNames.contains(name):
            return themePackToolService.execute(
                toolName: name,
                argumentsJSON: toolCall.input
            )
        case let name where IOSSSHProfileToolCatalog.toolNames.contains(name):
            return IOSSSHProfileToolExecutor.execute(
                toolName: name,
                argumentsJSON: toolCall.input,
                settingsStore: settingsStore
            )
        case let name where IOSSSHKeyToolCatalog.toolNames.contains(name):
            return IOSSSHKeyToolExecutor.execute(
                toolName: name,
                argumentsJSON: toolCall.input,
                settingsStore: settingsStore
            )
        case "exec":
            guard effectiveExecJavaScriptEnabled else {
                return IOSWorkspaceStore.json([
                    "ok": false,
                    "tool": toolCall.toolName,
                    "status": "denied",
                    "denied": true,
                    "policy": "disabled",
                    "reason": "\(toolCall.toolName) 未开启。请先在设置中启用对应能力。"
                ])
            }
            // P3-b: exec 求值可带嵌套 tools 桥（白名单 + 宿主 runner 由
            // executeAdvancedToolCall 传入；nil = 纯求值，同 P3-a）。
            // P3-c: conversationId = 会话作用域键（cell 注册表 + store/load）。
            return await dispatchExecToolCall(
                toolCall,
                nestedTools: nestedTools,
                conversationId: conversationId,
                storeScope: execStoreScope
            )
        case "wait":
            guard effectiveExecJavaScriptEnabled else {
                return IOSWorkspaceStore.json([
                    "ok": false,
                    "tool": toolCall.toolName,
                    "status": "denied",
                    "denied": true,
                    "policy": "disabled",
                    "reason": "\(toolCall.toolName) 未开启。请先在设置中启用对应能力。"
                ])
            }
            // P3-c: 续取本会话的 exec cell（yield/wait/terminate 三路径）。
            return await dispatchWaitToolCall(toolCall, conversationId: conversationId)
        default:
            return "未知工具：\(toolCall.toolName)"
        }
    }

    /// P3-c: wait timeout clamp (declaration contract: [1000, 60000], default 10000).
    private func subAgentParentToolExecutors(
        runId: String,
        conversationId: String,
        miniAppId: String? = nil,
        additionalToolNames: Set<String> = []
    ) -> [String: any IOSToolExecutor] {
        // Browser-capable roles opt into this second set. The LocalToolExecutor
        // still applies the normal WebMount permission and session-binding
        // checks; registering the adapter only makes the selected names
        // executable when that parent gate allows them.
        let allowedNames = IOSSubAgentToolPolicy.readOnlyParentToolNames
            .union(IOSSubAgentToolPolicy.browserAutomationToolNames)
            .union(additionalToolNames)
        return Dictionary(uniqueKeysWithValues: allowedNames.map { name in
            (name, IOSClosureToolExecutor { [weak self] toolName, arguments, _ in
                guard let self else {
                    return .failed("Chat runtime is unavailable.")
                }
                return await self.executeSubAgentParentTool(
                    name: toolName,
                    arguments: arguments,
                    runId: runId,
                    conversationId: conversationId,
                    miniAppId: miniAppId
                )
            } as any IOSToolExecutor)
        })
    }

    func executeSubAgentParentTool(
        name: String,
        arguments: String,
        runId: String,
        conversationId: String,
        miniAppId: String? = nil,
        isApprovedByParent: Bool = false
    ) async -> IOSAgentToolOutcome {
        if let miniAppId, IOSMiniAppTools.reads.contains(name) {
            let repo = IOSMiniAppRepository.shared
            await repo.hydrateAsyncIfNeeded()
            return .filled(repo.performTool(name, input: arguments, owner: conversationId, policy: miniAppPolicy,
                                            delegatedId: miniAppId))
        }
        guard IOSSubAgentToolPolicy.readOnlyParentToolNames.contains(name)
            || IOSSubAgentToolPolicy.browserAutomationToolNames.contains(name)
            || ToolKt.isExpandedMcpToolName(name: name) else {
            return .denied("SubAgent parent scope does not allow \(name).")
        }

        // This adapter dispatches directly, outside the foreground auto-approval review.
        if !isApprovedByParent, IOSTaintEgressGate.requiresHumanApproval, enforcesTaintProtection {
            return .needsApproval(IOSTaintEgressGate.reasonLabel)
        }

        if IOSSearchExecutor.supportedToolNames.contains(name) {
            if !isApprovedByParent {
                switch searchToolPermission() {
                case .denied(let reason): return .denied(reason)
                case .needsApproval(let reason): return .needsApproval(reason)
                case .allow: break
                }
            }
            let output = await dispatchSearchToolCall(
                toolCall(name: name, input: arguments),
                isUserInitiated: isApprovedByParent
            )
            recordSubAgentParentToolApproval(
                toolName: name,
                arguments: arguments,
                action: .allowed,
                runId: runId
            )
            return .filled(output)
        }

        // runtime_status：本地自省只读，不经 localToolExecutor（无 capability
        // 映射）；子代理 catalog 无桥上下文，传 nil 只省略目录计数。
        if name == "runtime_status" {
            return .filled(dispatchRuntimeStatusToolCall(
                toolCall(name: name, input: arguments),
                toolExposureBridge: nil
            ))
        }

        if ToolKt.isExpandedMcpToolName(name: name) {
            guard let target = resolvedMcpTarget(forExpandedName: name),
                  let mcpArguments = ChatToolCallParsing.jsonObject(arguments) else {
                return .failed("MCP tool \(name) is unavailable or its arguments are not a JSON object.")
            }
            guard let discovered = mcpManager.tools.first(where: {
                $0.serverName == target.server
                    && $0.tool.name == target.tool
            }) else {
                return .failed("MCP tool \(name) is no longer in the current discovery directory.")
            }
            // Third-party MCP tools remain gated by the parent network switch and
            // require explicit parent-session approval unless high-risk auto-approval is on.
            guard isMcpNetworkAllowed() else {
                return .denied("外部工具调用已关闭。")
            }
            if !isApprovedByParent, !(discovered.tool.readOnlyHint == true || shouldAutoApproveMcpTool()) {
                return .needsApproval("子代理请求调用 MCP 工具 \(target.server).\(target.tool)，需要父会话确认。")
            }
            do {
                let output = try await mcpManager.callTool(
                    serverName: target.server,
                    toolName: target.tool,
                    arguments: mcpArguments,
                    enabledOverride: isMcpNetworkAllowed()
                )
                recordSubAgentParentToolApproval(
                    toolName: name,
                    arguments: arguments,
                    action: .allowed,
                    runId: runId
                )
                return .filled(output)
            } catch {
                recordSubAgentParentToolApproval(
                    toolName: name,
                    arguments: arguments,
                    action: .denied,
                    runId: runId
                )
                return .failed("MCP 调用失败（server: \(target.server)，tool: \(target.tool)）：\(error.localizedDescription)")
            }
        }

        guard let localToolExecutor else {
            return .failed("Local iOS tool executor is unavailable.")
        }

        let request = localToolExecutor.executionRequest(
            toolName: name,
            operation: arguments,
            isUserInitiated: name == "file_read_selected" || isApprovedByParent,
            runId: runId,
            conversationId: conversationId,
            executionPolicy: IOSExecutionPolicyContext.snapshot
        )
        let output = await localToolExecutor.execute(request)
        recordSubAgentParentToolApproval(
            toolName: name,
            arguments: arguments,
            action: output.isSuccessfulToolResult ? .allowed : .denied,
            runId: runId,
            request: request
        )
        return ChatToolOutputFormatter.subAgentOutcome(for: name, output: output)
    }

    private func recordSubAgentParentToolApproval(
        toolName: String,
        arguments: String,
        action: IOSToolApprovalAction,
        runId: String,
        request: IOSLocalToolExecutionRequest? = nil
    ) {
        guard let localToolExecutor,
              let capability = IOSCapabilityRegistry.capability(forToolName: toolName) else { return }
        let auditRequest = request ?? localToolExecutor.executionRequest(
            toolName: toolName,
            operation: arguments,
            isUserInitiated: false,
            runId: runId,
            executionPolicy: IOSExecutionPolicyContext.snapshot
        )
        localToolExecutor.recordApproval(
            capabilityId: capability.id,
            toolName: toolName,
            action: action,
            reason: "SubAgent read-only parent tool \(action == .allowed ? "executed" : "denied").",
            runId: runId,
            scopeDigest: auditRequest.scopeDigest,
            payloadDigest: auditRequest.payloadDigest,
            policyDigest: auditRequest.executionPolicy?.digest
        )
    }

    private static func parseSubAgentModelUUID(_ value: String) -> KotlinUuid? {
        let normalized = value.lowercased()
        guard UUID(uuidString: normalized) != nil else { return nil }
        return KotlinUuid.companion.parse(uuidString: normalized)
    }

    private static func reasoningLevel(named raw: String) -> ReasoningLevel? {
        switch raw.lowercased() {
        case "off": return .off
        case "auto": return .auto_
        case "low": return .low
        case "medium": return .medium
        case "high": return .high
        case "xhigh": return .xhigh
        case "max": return .max
        default: return nil
        }
    }

    static func isHostPublishTool(_ toolName: String) -> Bool {
        toolName == IOSSoulToolCatalog.toolName
            || toolName == "skill_import"
            || toolName == "mcp_import_from_skill"
            || toolName == "recipe_import"
    }

    /// Soul / Skill / MCP / Recipe 导入：普通自动批准仍弹卡；高风险自动批准
    /// 走与前台相同的 prepare → CAS apply。Disabled MCP 仍由 apply 内复核拦下。
    func backgroundHostPublishOutcome(
        toolName: String,
        arguments: String
    ) async -> IOSAgentToolOutcome {
        if toolName == "mcp_import_from_skill", !isMcpNetworkAllowed() {
            return .denied("外部工具调用已关闭。")
        }
        let autoApproved = toolName == "mcp_import_from_skill" ? shouldAutoApproveMcpTool() : effectiveHighRiskAutoApproveEnabled
        guard autoApproved else {
            return .denied("后台生成期间需要回到 App 确认 \(toolName)。")
        }
        do {
            switch toolName {
            case IOSSoulToolCatalog.toolName:
                return .filled(try soulService.applyPreparedImport(try soulService.prepareImport()))
            case "skill_import":
                return .filled(try skillMcpToolService.applyPreparedSkillImport(
                    try skillMcpToolService.prepareSkillImport(arguments: arguments)
                ))
            case "mcp_import_from_skill":
                let prepared = try skillMcpToolService.prepareMcpImport(arguments: arguments)
                return .filled(await skillMcpToolService.applyPreparedMcpImport(prepared) { [weak self] in
                    self?.isMcpNetworkAllowed() ?? false
                })
            case "recipe_import":
                return .filled(try await recipeToolService.applyPreparedRecipeImport(
                    try recipeToolService.prepareRecipeImport(arguments: arguments)
                ))
            default:
                return .failed("未知发布工具：\(toolName)")
            }
        } catch {
            return .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

}

import Foundation

extension DesktopWorkspace {
    // A manually launched Recipe retains the same conversation, bot identity and relay
    // authorization as chat. Only chat supplies the hooks for its live generation.
    func toolRunContext(
        conversationID: UUID, toolsEnabled: Bool, subagentsEnabled: Bool, disableTools: Bool = false, allowMacUI: Bool = false,
        genUIPolicy: DesktopGenUIRunPolicy = .disabled, relayHop: Int = 0, taskTitle: String? = nil,
        replyTools: DesktopReplyTools? = nil, roundtripId: String? = nil,
        storylineAnchor: DesktopMessage? = nil,
        persistTurns: (@MainActor @Sendable ([DesktopMessage]) async -> Bool)? = nil,
        hasPendingSteer: @escaping @MainActor @Sendable () -> Bool = { false },
        drainSteer: (@MainActor @Sendable () async -> [DesktopMessage])? = nil,
        consumeEmittedImmediateAck: (@MainActor @Sendable () -> String?)? = nil,
        loadAPIKey: (@Sendable () throws -> String)? = nil
    ) -> DesktopRunContext {
        let isSpecialistBotSession = specialistBots.find(conversationID: conversationID) != nil
        let executeVoiceCall = disableTools ? nil : voiceCallExecutor(for: conversationID)
        let executeRelayTool: (@MainActor @Sendable (String, String, CrossDeviceEgressAuthorization?) async -> String)?
        let executeHealthTool: (@MainActor @Sendable (String, String) async -> String)?
        let resolveEgressTarget: (@MainActor @Sendable (String, String) -> (deviceId: String?, displayName: String?, targetConversationId: String?, pairingDeviceId: String?))?
        if !disableTools && cloudSelf != nil {
            let ownerHex = conversationID.uuidString.lowercased()
            executeHealthTool = { [weak self] toolName, argsJSON in
                guard let store = self?.cloudSelf else {
                    return DesktopCloudHealthTools.encodeJSON([
                        "ok": false,
                        "tool": toolName,
                        "error": "cloud_not_paired",
                        "message": "当前 Mac 尚未连接 Amber 云端，无法读取 iPhone 同步的健康数据。",
                    ])
                }
                return await store.executeHealthTool(name: toolName, argumentsJSON: argsJSON)
            }
            executeRelayTool = { [weak self] toolName, argsJSON, egressAuthorization in
                guard let store = self?.cloudSelf else {
                    return #"{"ok":false,"error":"cloud_not_paired"}"#
                }
                return await store.executeRelayAgentTool(
                    name: toolName,
                    argumentsJSON: argsJSON,
                    conversationId: ownerHex,
                    egressAuthorization: egressAuthorization
                )
            }
            resolveEgressTarget = { [weak self] toolName, argsJSON in
                guard let store = self?.cloudSelf else { return (nil, nil, nil, nil) }
                let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8))) as? [String: Any] ?? [:]
                if toolName == DesktopCrossDevicePhase2ToolNames.sendToDevice {
                    let others = store.pairedDevicesCapabilities.filter { $0.deviceId != store.connection?.deviceId }
                    let explicit = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let matched: DesktopCloudClient.PairedDeviceCapabilitiesSnapshot?
                    if let explicit, !explicit.isEmpty {
                        matched = others.first(where: { $0.deviceId == explicit })
                    } else if others.count == 1 {
                        matched = others.first
                    } else {
                        matched = nil
                    }
                    return (matched?.deviceId, matched?.deviceName, nil, store.connection?.deviceId)
                }
                if toolName == CrossDeviceToolNames.delegateTo {
                    return (store.connection?.gatewayId, store.connection?.name, nil, store.connection?.deviceId)
                }
                if toolName == CrossDeviceToolNames.deviceCall {
                    let id = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    return (id, store.pairedDevicesCapabilities.first { $0.deviceId == id }?.deviceName ?? id, nil, store.connection?.deviceId)
                }
                let explicit = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                var resolvedId = (explicit?.isEmpty == false) ? explicit : nil
                if resolvedId == nil {
                    let otherOnline = store.pairedDevicesCapabilities.filter { $0.live && $0.deviceId != store.connection?.deviceId }
                    if otherOnline.count == 1 { resolvedId = otherOnline[0].deviceId }
                }
                let displayName = resolvedId.flatMap { id in
                    store.pairedDevicesCapabilities.first(where: { $0.deviceId == id })?.deviceName
                }
                return (resolvedId, displayName ?? resolvedId, nil, store.connection?.deviceId)
            }
        } else {
            executeRelayTool = nil
            executeHealthTool = nil
            resolveEgressTarget = nil
        }
        var macUIAccess: MacUIAccess?
        if allowMacUI, !disableTools, roundtripId == nil, relayHop == 0 {
            macUIAccess = MacUIAccess(hasPending: hasPendingSteer) { [weak self] in self?.agentTasks.toolsEnabled == true }
        }
        var context = DesktopRunContext(
            conversationID: conversationID,
            toolsEnabled: toolsEnabled,
            localChat: allowMacUI && !disableTools && storylineAnchor?.ordinaryChatKind == "user_direct",
            subagentsEnabled: subagentsEnabled,
            macUIAccess: macUIAccess,
            genUIPolicy: genUIPolicy,
            toolRounds: settings.agentToolRoundLimit,
            runMinutes: settings.agentRunMinutes,
            isSpecialistBot: isSpecialistBotSession,
            relayHop: relayHop,
            taskTitle: taskTitle,
            persistTurns: persistTurns, drainSteer: drainSteer,
            liveInterjections: drainSteer != nil && !disableTools && roundtripId == nil,
            historySnapshot: historySnapshotProvider(for: conversationID),
            executeBotTool: { [weak self] toolName, argsJSON, senderConvID, hop in
                guard let self else {
                    return #"{"ok":false,"error":"workspace_released"}"#
                }
                let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
                return await self.botCollaboration.executeTool(
                    name: toolName,
                    arguments: args,
                    senderConversationID: senderConvID,
                    currentHop: hop,
                    isSubagent: false
                )
            },
            replyTools: replyTools,
            applyLocalReaction: { [weak self] targetConvID, targetMessageID, emoji in
                guard let self else {
                    return DesktopLocalMessageReactionResult(applied: false, error: "workspace_released")
                }
                return self.applyLocalAgentReaction(
                    conversationID: targetConvID,
                    targetMessageID: targetMessageID,
                    emoji: emoji
                )
            },
            executeTodoTool: { [weak self] toolName, argsJSON, ownerConvID in
                guard let self else {
                    return #"{"ok":false,"error":"workspace_released"}"#
                }
                // Bind evidence to the triggering user turn, even if a second
                // message arrives before the tool call.
                let direct = ownerConvID == conversationID && roundtripId == nil && relayHop == 0
                    && storylineAnchor?.role == .user && storylineAnchor?.remoteSourceLabel == nil
                return self.executeTodoTool(name: toolName, argumentsJSON: argsJSON, conversationID: ownerConvID,
                    userText: direct ? storylineAnchor?.text : nil)
            },
            executeNoteTool: { [weak self] argsJSON, ownerConvID in
                guard let self else {
                    return #"{"ok":false,"error":"workspace_released"}"#
                }
                return self.executeNoteTool(argumentsJSON: argsJSON, conversationID: ownerConvID)
            },
            executeVoiceCall: executeVoiceCall,
            executeRelayTool: executeRelayTool,
            executeHealthTool: executeHealthTool,
            storylineTool: toolsEnabled && !disableTools && !isSpecialistBotSession && relayHop == 0 && roundtripId == nil
                ? DesktopStorylineTool(store: cloudSelf, owner: conversationID, anchor: storylineAnchor) : nil,
            consumeEmittedImmediateAck: consumeEmittedImmediateAck,
            resolveEgressTarget: resolveEgressTarget,
            currentPairedDeviceIDs: { [weak self] in
                guard let store = self?.cloudSelf, let selfID = store.connection?.deviceId else { return [] }
                return Set(store.pairedDevicesCapabilities.map(\.deviceId)).subtracting([selfID])
            },
            onlineDevicesForToolSpecs: cloudSelf?.pairedDevicesCapabilities ?? [],
            roundtripId: roundtripId,
            loadAPIKey: loadAPIKey
        )
        context.canManageWatches = toolsEnabled && !disableTools && persistTurns != nil
            && !isSpecialistBotSession && relayHop == 0 && roundtripId == nil
            && storylineAnchor?.role == .user && storylineAnchor?.botRelay == nil
            && conversationID == resolvedMainConversationID && plugins.isCoreEnabled(.taskBoard)
        if context.canManageWatches { context.mediaSource = storylineAnchor?.workMediaSource }
        return context
    }
}

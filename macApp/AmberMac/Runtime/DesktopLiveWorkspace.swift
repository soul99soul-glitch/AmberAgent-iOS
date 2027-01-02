import AppKit
import Foundation
@preconcurrency import GatewayCore

@MainActor extension DesktopWorkspace {
    convenience init() {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Amber", isDirectory: true)
        let settings = DesktopSettings()
        let notifications = DesktopNotifications(settings: settings)
        let files = DesktopWorkspaceFiles(directory: directory.appendingPathComponent("workspaces", isDirectory: true),
            locationsFile: directory.appendingPathComponent("workspace-locations.json"))
        let tasks = DesktopAgentTasks(
            directory: directory.appendingPathComponent("agent-runs", isDirectory: true),
            notifications: notifications,
            isExistingInstall: settings.hadPersistedSettingsOnLaunch
        )
        let knowledge = DesktopKnowledgeStore()
        let agentSoul = DesktopAgentSoulStore(
            knowledge: knowledge,
            gatewayRevisionFile: GatewayPaths.resolve().soulRevision
        )
        let specialistBots = DesktopSpecialistBotStore(
            storageFile: directory.appendingPathComponent("specialist_bots/specialist_bots.json")
        )
        let personalTodos = DesktopPersonalTodoStore(
            storageFile: directory.appendingPathComponent("personal_todos/personal_todos.json")
        )
        let agentNotes = DesktopAgentNotesStore(
            storageFile: directory.appendingPathComponent("agent_notes/agent_notes.json")
        )
        let mcp = DesktopMCPManager(store: DesktopMCPStore())
        let webDAV = DesktopWebDAVManager()
        let searchSettings = DesktopSearchSettings()
        let imageGeneration = DesktopImageGeneration(settings: settings, files: files, enabled: true)
        let text = DesktopKMPProvider(settings: settings)
        let collaborations = DesktopCollaborations(settings: settings, provider: text,
            directory: directory.appendingPathComponent("collaborations", isDirectory: true), notifications: notifications)
        let calendarService = DesktopEventKitCalendarService()
        let plugins = DesktopPluginStore(directory: directory.appendingPathComponent("plugins", isDirectory: true), calendarService: calendarService)
        let provider = DesktopAgentProvider(text: text, tasks: tasks, files: files, knowledge: knowledge, mcp: mcp,
            collaborations: collaborations, searchSettings: searchSettings, plugins: plugins)
        let names = plugins.activeRecipeRegisteredTools()
        // The P3 workflows ship as Recipes the user can inspect and edit; without them the plugins exist but
        // nothing ever runs them. Existing user edits are never overwritten.
        DesktopBuiltInRecipes.install(into: directory,
            hasFeishu: plugins.plugins.contains { $0.id == "feishu_calendar" && $0.enabled })
        let recipes = DesktopRecipeRuns(store: DesktopRecipeStore(directory: directory, registeredTools: names), tasks: tasks) {
            try await provider.performRecipeTool(runID: $0, owner: $1, name: $2, argumentsJSON: $3)
        }
        self.init(settings: settings, storage: DesktopKMPConversationStorage(directory: directory.appendingPathComponent("conversations", isDirectory: true)),
            provider: provider, insights: DesktopConversationInsights(directory: directory.appendingPathComponent("conversation-insights", isDirectory: true)),
            files: files, agentTasks: tasks,
            workDecisions: DesktopWorkDecisionStore(directory: directory.appendingPathComponent("schedules")),
            knowledge: knowledge, agentSoul: agentSoul, specialistBots: specialistBots,
            personalTodos: personalTodos, agentNotes: agentNotes,
            mcp: mcp, collaborations: collaborations, recipes: recipes, webDAV: webDAV,
            notifications: notifications, storageUsageSources: DesktopStorageUsage.sources(
                amberRoot: directory, knowledgeDirectory: knowledge.directory),
            imageGeneration: imageGeneration, searchSettings: searchSettings,
            artifactShelf: DesktopArtifactShelf(fileURL: directory.appendingPathComponent("artifact-shelf.json")),
            plugins: plugins,
            intelligentUIStateStore: IOSIntelligentUIStateStore(fileURL: directory.appendingPathComponent("intelligent-ui-state.json")),
            intelligentUIReceiptsFileURL: directory.appendingPathComponent("intelligent-ui-receipts.json"))
        provider.controlWorkspace = self
        statusProvider = text
        let scheduler = DesktopScheduler(store: DesktopScheduleStore(directory: directory.appendingPathComponent("schedules", isDirectory: true)),
            runner: { [weak self] task, slot in
                guard let self else {
                    return DesktopScheduleRunRecord(scheduledFor: slot, startedAt: Date(), finishedAt: Date(), status: .failed, error: "应用正在退出。")
                }
                return await self.runScheduled(task, scheduledFor: slot)
            })
        scheduler.onRunFinished = { [weak self] task, record in
            Task { await notifications.notifySchedule(taskName: task.name, record: record) }
            self?.cloudSelf?.macCloudBridge?.scheduleTasksSnapshotPush(delaySeconds: 0.5)
        }
        plugins.deliverPluginWake = { [weak self] plugin, wake in
            guard let self else { throw CancellationError() }
            try await self.deliverPluginWake(plugin, wake)
        }
        scheduler.attachPlugins(plugins)
        scheduler.startObservingSystem()
        self.scheduler = scheduler
        let key = "desktop.taskWatch.deviceID"
        let deviceID = settings.defaults.string(forKey: key) ?? UUID().uuidString
        settings.defaults.set(deviceID, forKey: key)
        let source = DesktopSynaraWatchSource(deviceID: deviceID) { [weak self] in self?.gatewaySessions() ?? [] }
        let watches = DesktopTaskWatches(directory: directory.appendingPathComponent("schedules"),
                                         deviceID: deviceID, tasks: tasks, source: source)
        watches.external = DesktopSynaraWatchMCP(manager: mcp, deviceID: deviceID)
        attachTaskWatches(watches)
        Task { [weak self] in
            await self?.waitUntilLoaded()
            await watches.restore()
            await self?.restoreBackgroundTasks()
            self?.pruneOrphanedWorkDecisions()
        }
        autonomy = DesktopAutonomy(workspace: self, directory: directory.appendingPathComponent("schedules"))
        scheduler.autonomy = autonomy
        autonomy?.reconcile()
        let triggers = DesktopScheduleTriggers(scheduler: scheduler)
        Task { await scheduler.waitUntilLoaded(); triggers.start() }
        scheduleTriggers = triggers
        agentProvider?.scheduler = scheduler
        let gateway = DesktopGateway()
        self.gateway = gateway
        let reporter = DesktopGatewayReporter { gateway.isEnabled }
        gatewayReporter = reporter
        tasks.onWorkspaceRead = { reporter.recordRead(conversationID: $0, path: $1, text: $2) }
        tasks.onUnattendedApproval = { [weak self] conversationID, approval in
            reporter.approval(conversationID: conversationID, approval)
            self?.handleDialogueApprovalUpdate(conversationID: conversationID, approval: approval)
        }
        let dialogueCoordinator = DesktopMacDialogueCoordinator(
            fileURL: directory.appendingPathComponent("mac-dialogue-state.json"),
            soulRevisionProvider: { [weak agentSoul] in agentSoul?.revision ?? 0 }
        )
        attachMacDialogue(dialogueCoordinator)
        let control = DesktopGatewayControl(tasks: tasks, reporter: reporter, scheduler: scheduler)
        control.workspace = self
        control.board = { [weak self] in self?.boardItems() ?? [] }
        control.soulStore = agentSoul
        control.dialogue = dialogueCoordinator
        gatewayControl = control
        boardWriter = DesktopBoardWriter(provider: text, available: { [weak self] in self?.settings.configuration(for: .title) != nil }) { [weak self] in
            self?.boardWriterRequest()
        }
        let delegatedAuditStore = DesktopDelegatedApprovalAuditStore(
            directory: directory.appendingPathComponent("delegated-approvals", isDirectory: true)
        )
        delegatedApprover = DesktopDelegatedApprover(
            provider: text,
            auditStore: delegatedAuditStore,
            reviewTimeout: { [weak self] in
                .seconds(self?.settings.delegatedApprovalTimeoutSeconds ?? DesktopDelegatedApprover.defaultReviewTimeoutSeconds)
            }
        )
        let retentionDays = settings.delegatedApprovalRetentionDays
        Task { [agentTasks] in
            await delegatedAuditStore.prune(olderThanDays: retentionDays)
            await agentTasks.reconcileInterruptedDelegatedAudits(into: delegatedAuditStore)
        }
        // Outbound cloud pairing (Mac → cloud amberd). Independent of the local gateway above.
        let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        cloudSelf = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: searchSettings,
            soulStore: agentSoul,
            calendarService: calendarService,
            conversationStorage: storage,
            knowledgeStore: knowledge,
            autoStartDeviceToolLoop: !isTestHost
        )
        if let cloudSelf {
            cloudSelf.chatSync.workspace = self
            insights.deliveryStore = cloudSelf
            if !isTestHost {
                Task { [weak self] in
                    await self?.waitUntilLoaded()
                    try? await self?.reconcileCollabHistory()
                }
            }
            cloudSelf.chatSync.schedule(cloudSelf)
        }
        cloudSelf?.boundPersonalTodoStore = personalTodos
        cloudSelf?.boundAgentNotes = agentNotes
        if !isTestHost, let cloudSelf {
            Task { [weak cloudSelf] in await cloudSelf?.syncNoteArchives() }
        }
        cloudSelf?.notifications = notifications
        cloudSelf?.localDialogueCoordinator = dialogueCoordinator
        if let cloudStore = cloudSelf {
            cloudStore.activeCrossDeviceCardInserter = { [weak self] card, conversationId in
                await self?.persistCrossDeviceCard(card, conversationIdHex: conversationId) ?? false
            }
            cloudStore.activeScreenVideoCardInserter = { [weak self] card, video, conversationId in
                await self?.persistScreenVideoCard(card, video: video, conversationIdHex: conversationId) ?? false
            }
            cloudStore.activeOrchestrationCardInserter = { [weak self] card, conversationId in
                await self?.persistOrchestrationCard(card, conversationIdHex: conversationId) ?? false
            }
            cloudStore.activeReturnResultHandoffHandler = { [weak self] handoff in
                await self?.applyReturnResultHandoff(handoff) ?? false
            }
            cloudStore.activeReturnResultConversationBusy = { [weak self] conversationId in
                self?.isConversationBusyForReturnResult(conversationIdHex: conversationId) ?? false
            }
            cloudStore.activeIncomingHandoffAutoAcceptor = { [weak self] handoff in
                guard let self else { return false }
                await self.waitUntilLoaded()
                if handoff.isUnifiedRoundtrip {
                    return await self.ingestCrossDeviceRoundtripMessage(handoff, switchToChatSurface: false) != nil
                }
                return await self.continueFromHandoffInCurrentConversation(handoff, autoGreet: true, switchToChatSurface: false) != nil
            }
            cloudStore.activeConversationRecentContextProvider = { [weak self] sourceId, limit in
                guard let self else { return [] }
                await self.waitUntilLoaded()
                return await self.recentCrossDeviceContextMessages(for: sourceId, limit: limit)
            }
            cloudStore.activeRoundtripResumeHandler = { [weak self] in
                guard let self else { return }
                await self.waitUntilLoaded()
                await self.resumePendingCrossDeviceRoundtrips()
            }
            cloudStore.activeRemoteAssistantMessageInserter = { [weak self] resultID, sourceLabel, text, images, conversationId in
                await self?.persistRemoteAssistantReply(
                    resultID: resultID,
                    sourceLabel: sourceLabel,
                    text: text,
                    images: images,
                    conversationIdHex: conversationId
                ) ?? false
            }
            cloudStore.activeCrossDeviceCardStatusUpdater = { [weak self] cardId, status in
                await self?.persistCrossDeviceCardStatus(cardId: cardId, status: status)
            }
        }
        if let cloudStore = cloudSelf {
            let bridge = DesktopCloudMacBridge(
                tasks: tasks,
                scheduler: scheduler,
                boardProvider: { [weak self] in self?.boardItems() ?? [] },
                transportProvider: { [weak cloudStore] in cloudStore?.activeCloudClient },
                availabilityProvider: { [weak cloudStore] in cloudStore?.phase2FeatureAvailability ?? DesktopCloudPhase2FeatureAvailability() },
                availabilityUpdater: { [weak cloudStore] mutate in
                    guard let cloudStore else { return }
                    mutate(&cloudStore.phase2FeatureAvailability)
                },
                deviceIdProvider: { [weak cloudStore] in cloudStore?.connection?.deviceId },
                verifyPeer: { [weak cloudStore] peer in await cloudStore?.isPairedMacUIPeer(peer) == true }
            )
            cloudStore.macCloudBridge = bridge
            tasks.reportingBridge = bridge
            cloudStore.deviceToolLoop?.reportingBridge = bridge
            cloudStore.deviceToolLoop?.executor.scheduleControlHandler = { [weak bridge] args in
                guard let bridge else { return (false, ["reason": "bridge_unavailable"]) }
                return await bridge.executeScheduleControl(args: args)
            }
            if !isTestHost, cloudStore.connection != nil {
                bridge.scheduleTasksSnapshotPush(delaySeconds: 1.5)
            }
        }
        remoteMacUIAccess = { [weak self, weak dialogueCoordinator] work, call in
            guard let cloud = self?.cloudSelf, let client = cloud.activeCloudClient else { return nil }
            return MacUIAccess(verifyPeer: { [weak cloud] in
                guard let sender = cloud?.deviceToolLoop?.macUIRequester(workItem: work, call: call) else { return false }
                return await cloud?.isPairedMacUIPeer(sender) == true
            }, allowed: { [weak self, weak cloud, weak dialogueCoordinator] in
                guard let cloud, cloud.activeCloudClient === client, self?.agentTasks.toolsEnabled == true,
                      dialogueCoordinator?.isStoppingOrTerminal(work) == false,
                      cloud.deviceToolLoop?.macUIRequester(workItem: work, call: call) != nil else { return false }
                return cloud.deviceToolConsent.macRunTask && cloud.deviceToolConsent.screenSnapshot
            })
        }
        cloudSelf?.deviceToolLoop?.executor.videoSettings = settings
        cloudSelf?.deviceToolLoop?.executor.runBlock = { [weak self] call, name, inputs in
            guard let self, let cloud = self.cloudSelf, let client = cloud.activeCloudClient,
                  await cloud.authorizesBlockRequester(call), let provider = self.agentProvider else { return nil }
            return try await provider.runRemoteBlock(name, inputs: inputs, callID: call.callId) { [weak cloud] in
                cloud?.activeCloudClient === client && cloud?.deviceToolConsent.macRunTask == true
            }
        }
        cloudSelf?.deviceToolLoop?.executor.runMacTask = { [weak self, weak dialogueCoordinator] callId, task, relayIds in
            guard let dialogueCoordinator else { throw DesktopDialogueError.storageUnavailable }
            var attachments: [DesktopDialogueAttachmentInput] = []
            if !relayIds.isEmpty {
                guard let cloud = self?.cloudSelf, let client = cloud.activeCloudClient else { throw DesktopCloudError.unreachable }
                var attachmentBytes: Int64 = 0
                for id in relayIds {
                    let item = try await client.getRelayItem(id: id)
                    guard cloud.activeCloudClient === client, item.id == id,
                          item.byteSize > 0, item.byteSize <= RelayStore.maxItemBytes else {
                        throw DesktopDialogueError.invalidAttachment
                    }
                    attachmentBytes += item.byteSize
                    guard attachmentBytes <= RelayStore.maxItemBytes else { throw DesktopDialogueError.attachmentTooLarge }
                    attachments.append(.init(
                        relayId: item.id, mimeType: item.mimeType, filename: item.filename,
                        dataBase64: item.dataBase64, text: item.text
                    ))
                }
                guard cloud.deviceToolConsent.macRunTask else { return nil }
            }
            try Task.checkCancellation()
            let (_, receipt) = try dialogueCoordinator.submit(deviceId: DesktopDialogueWorkItem.deviceToolOrigin, requestId: callId,
                text: task, kind: "message", conversationId: callId, attachments: attachments)
            return receipt.workItemIds.first
        }
        dialogueCoordinator.onWorkItemSettled = { [weak self] workItemId, outcome, text, artifacts in
            Task { @MainActor [weak self] in
                _ = await self?.cloudSelf?.deviceToolLoop?.completeMacRunTask(
                    workItemId: workItemId,
                    succeeded: outcome == "completed", cancelled: outcome == "cancelled",
                    summary: text,
                    detailText: text,
                    artifacts: artifacts
                )
            }
        }
        if !isTestHost {
            memoryPressureCoordinator = DesktopMemoryPressureCoordinator(workspace: self)
            workspaceRefreshTask = Task { @MainActor [weak self] in
                await self?.cloudSelf?.refresh()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(20 * DesktopThermalPowerPolicy.shared.backgroundMultiplier))
                    guard !Task.isCancelled, let self else { return }
                    await self.cloudSelf?.macCloudBridge?.reconcile()
                    if let cloud = self.cloudSelf, cloud.connection != nil {
                        // §2.2: When SSE is live, skip redundant 20s full polling.
                        if cloud.sseState != .connected {
                            await cloud.refresh()
                        } else if cloud.chatSync.needsRetry {
                            cloud.chatSync.schedule(cloud)
                        }
                    }
                }
            }
        }
        // Listening is harmless when the gateway is off (nobody connects), and it means enabling needs no restart.
        control.start()
        // The phone can only reach Amber through this socket; take the path back whenever Amber comes to front.
        appDidBecomeActiveObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self, weak control] _ in
            MainActor.assumeIsolated {
                control?.ensureListening()
                if self?.cloudSelf?.connection != nil {
                    Task { @MainActor [weak self] in await self?.cloudSelf?.refresh() }
                }
            }
        }
        gatewayControlKeepAliveTask = Task { @MainActor [weak control] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch is CancellationError {
                    break
                } catch {
                    break
                }
                guard let control else { break }
                control.ensureListening()
            }
        }
    }
}

@MainActor extension DesktopWorkspace {
    /// The tool-running provider in the live app (and agent tests); nil for previews and plain-text fakes.
    var agentProvider: DesktopAgentProvider? { provider as? DesktopAgentProvider }
}

private extension DesktopCloudSelfStore {
    func isPairedMacUIPeer(_ peer: String) async -> Bool {
        guard !peer.isEmpty, let client = activeCloudClient, let local = connection?.deviceId,
              peer.caseInsensitiveCompare(local) != .orderedSame,
              let peers = try? await client.fetchDeviceCapabilities(fullRoster: true, negotiate: collabEnabled)
        else { return false }
        return activeCloudClient === client && peers.contains { $0.deviceId == peer }
    }
}

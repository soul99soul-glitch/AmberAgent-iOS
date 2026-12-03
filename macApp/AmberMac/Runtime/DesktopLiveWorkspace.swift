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
        let tasks = DesktopAgentTasks(directory: directory.appendingPathComponent("agent-runs", isDirectory: true), notifications: notifications)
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
        let text = DesktopKMPProvider()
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
            files: files, agentTasks: tasks, knowledge: knowledge, agentSoul: agentSoul, specialistBots: specialistBots,
            personalTodos: personalTodos, agentNotes: agentNotes,
            mcp: mcp, collaborations: collaborations, recipes: recipes, webDAV: webDAV,
            notifications: notifications, storageUsageSources: DesktopStorageUsage.sources(
                amberRoot: directory, knowledgeDirectory: knowledge.directory),
            imageGeneration: imageGeneration, searchSettings: searchSettings,
            artifactShelf: DesktopArtifactShelf(fileURL: directory.appendingPathComponent("artifact-shelf.json")),
            plugins: plugins,
            intelligentUIStateStore: IOSIntelligentUIStateStore(fileURL: directory.appendingPathComponent("intelligent-ui-state.json")),
            intelligentUIReceiptsFileURL: directory.appendingPathComponent("intelligent-ui-receipts.json"))
        statusProvider = text
        let scheduler = DesktopScheduler(store: DesktopScheduleStore(directory: directory.appendingPathComponent("schedules", isDirectory: true)),
            runner: { [weak self] task, slot in
                guard let self else {
                    return DesktopScheduleRunRecord(scheduledFor: slot, startedAt: Date(), finishedAt: Date(), status: .failed, error: "应用正在退出。")
                }
                return await self.runScheduled(task, scheduledFor: slot)
            })
        scheduler.onRunFinished = { task, record in
            Task { await notifications.notifySchedule(taskName: task.name, record: record) }
        }
        scheduler.startObservingSystem()
        self.scheduler = scheduler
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
        control.board = { [weak self] in self?.boardItems() ?? [] }
        control.soulStore = agentSoul
        control.dialogue = dialogueCoordinator
        gatewayControl = control
        boardWriter = DesktopBoardWriter(provider: text, available: { [weak self] in self?.settings.configuration(for: .title) != nil }) { [weak self] in
            self?.boardWriterRequest()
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
        cloudSelf?.localDialogueCoordinator = dialogueCoordinator
        cloudSelf?.deviceToolLoop?.executor.runMacTask = { [weak dialogueCoordinator] callId, task in
            guard let dialogueCoordinator else { throw DesktopDialogueError.storageUnavailable }
            let (_, receipt) = try dialogueCoordinator.submit(deviceId: "cloud", requestId: callId,
                text: task, kind: "message", conversationId: callId)
            return receipt.workItemIds.first
        }
        // Not as a test host: the title model's key is a Keychain read, which prompts an unsigned test build.
        if !isTestHost {
            Task { @MainActor [weak self] in
                await self?.cloudSelf?.refresh()
                while true {
                    try? await Task.sleep(for: .seconds(20))
                    self?.writeBoardTitles()
                    if self?.cloudSelf?.connection != nil {
                        await self?.cloudSelf?.refresh()
                    }
                }
            }
        }
        // Listening is harmless when the gateway is off (nobody connects), and it means enabling needs no restart.
        control.start()
        // The phone can only reach Amber through this socket; take the path back whenever Amber comes to front.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                control.ensureListening()
                if self?.cloudSelf?.connection != nil {
                    Task { @MainActor [weak self] in await self?.cloudSelf?.refresh() }
                }
            }
        }
        Task { @MainActor in
            while true {
                try? await Task.sleep(for: .seconds(30))
                control.ensureListening()
            }
        }
    }
}

@MainActor extension DesktopWorkspace {
    /// The tool-running provider in the live app (and agent tests); nil for previews and plain-text fakes.
    var agentProvider: DesktopAgentProvider? { provider as? DesktopAgentProvider }
}

import AppKit
import SwiftUI
@preconcurrency import UserNotifications

@MainActor
final class AmberMacAppDelegate: NSObject, NSApplicationDelegate, @preconcurrency UNUserNotificationCenterDelegate {
    weak var workspace: DesktopWorkspace?
    var openMainWindow: (@MainActor () -> Void)?
    var backgroundMode: DesktopBackgroundMode?
    private let notificationRouter = DesktopNotificationRouter()

    func applicationDidBecomeActive(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let store = self?.workspace?.cloudSelf else { return }
            guard NSApp.isActive else { return }
            store.updateSSEDeviceState(active: true)
            if store.sseState != .connected || !store.deviceEventsSupported {
                store.startForegroundCrossDeviceInboxPolling()
            }
            _ = await store.reportLiveDevicePresence(foregroundState: "active")
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let store = self?.workspace?.cloudSelf else { return }
            guard !NSApp.isActive else { return }
            // §2.2: Mac stays SSE-connected in background; stop redundant inbox polling only.
            store.updateSSEDeviceState(active: false)
            store.stopForegroundCrossDeviceInboxPolling()
            _ = await store.reportLiveDevicePresence(foregroundState: "background")
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        if backgroundMode?.startsInBackground == true { backgroundMode?.enterMenuBarOnly() }
        UNUserNotificationCenter.current().delegate = self
        DesktopSystemNotificationDelivery.registerCategories()
    }

    /// SwiftUI quits a single-Window app when its window closes; keep running in the menu bar instead when asked to.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(backgroundMode?.keepsRunning ?? false)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag || backgroundMode?.isMenuBarOnly == true {
            openMainWindow?()
        }
        return true
    }

    func bind(workspace: DesktopWorkspace, openMainWindow: @escaping @MainActor () -> Void) {
        self.workspace = workspace
        self.openMainWindow = openMainWindow
        notificationRouter.bind(workspace: workspace) {
            openMainWindow()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let action = response.actionIdentifier
        if action == DesktopNotificationAction.approve || action == DesktopNotificationAction.deny {
            guard let workspace, let runID = (info["runID"] as? String).flatMap(UUID.init(uuidString:)),
                  let toolID = info["toolID"] as? String else { return }
            await workspace.agentTasks.decideFromNotification(runID: runID, toolID: toolID,
                allow: action == DesktopNotificationAction.approve)
            return
        }
        if info["crossDeviceType"] as? String == "handoff" {
            openMainWindow?()
            NSApp.activate(ignoringOtherApps: true)
            if let workspace {
                await workspace.waitUntilLoaded()
                workspace.activeSurface = .chat
                workspace.cloudDialoguePresented = false
                if let handoffId = info["handoffId"] as? String,
                   !handoffId.isEmpty,
                   info["handoffKind"] as? String != "return_result",
                   let store = workspace.cloudSelf {
                    if let existing = store.unifiedIncomingHandoffs.first(where: { $0.id == handoffId }) {
                        if existing.isUnifiedRoundtrip {
                            _ = await workspace.ingestCrossDeviceRoundtripMessage(existing, switchToChatSurface: true)
                        } else {
                            _ = await workspace.continueFromHandoffInCurrentConversation(existing, autoGreet: true, switchToChatSurface: true)
                        }
                    } else if let client = store.activeCloudClient,
                              let items = try? await client.fetchUnifiedHandoffs(),
                              let fetched = items.first(where: { $0.id == handoffId }) {
                        if fetched.isUnifiedRoundtrip {
                            _ = await workspace.ingestCrossDeviceRoundtripMessage(fetched, switchToChatSurface: true)
                        } else {
                            _ = await workspace.continueFromHandoffInCurrentConversation(fetched, autoGreet: true, switchToChatSurface: true)
                        }
                    } else {
                        await store.refreshIncomingHandoffs()
                    }
                }
            }
            return
        }
        guard let id = info["conversationID"] as? String,
              let id = UUID(uuidString: id) else { return }
        let request = response.notification.request
        let autoDial = action == UNNotificationDefaultActionIdentifier
            && !(request.trigger is UNPushNotificationTrigger)
            && request.identifier == VoiceCallTool.invitationIdentifierPrefix + id.uuidString.lowercased()
            && info["autoDial"] as? String == "true"
        await notificationRouter.receive(conversationID: id, autoDial: autoDial)?.value
    }

    #if DEBUG
    var testTerminationReply: ((Bool) -> Void)?
    #endif

    var confirmDiscardUnsent: (Int) -> Bool = { count in
        let alert = NSAlert()
        alert.messageText = "还有 \(count) 条消息未发送"
        alert.informativeText = "退出会丢弃这些消息。你可以返回对话处理。"
        alert.addButton(withTitle: "返回处理")
        alert.addButton(withTitle: "放弃并退出").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let workspace else { return .terminateNow }
        guard !workspace.isTerminating else { return .terminateLater }
        workspace.beginTermination()
        workspace.cancelBackup()
        workspace.imageGeneration.cancel()
        workspace.speech.stop()
        workspace.titles.cancelAll()
        workspace.webDAV.cancel()
        workspace.collaborations.cancelAll()
        workspace.recipes.cancelAll()
        workspace.scheduler?.cancelAll(reason: "应用退出，本次运行已中断。")
        workspace.cancelScheduledRuns()
        workspace.gatewayControl?.stop()
        let dialogueTasks = Array(workspace.dialogueRunTasks.values)
        if let coordinator = workspace.macDialogue {
            for workItemId in Array(workspace.dialogueRunTasks.keys) {
                workspace.stopMacDialogueWorkItem(workItemId, coordinator: coordinator)
            }
        }
        workspace.scheduler?.taskWatches?.shutdown()
        workspace.agentTasks.cancelAll(except: Set(workspace.scheduler?.taskWatches?.watches.map(\.id) ?? []).union(workspace.backgroundGenerations.keys))
        workspace.insights.cancelAll()
        workspace.stopAll()
        Task {
            await workspace.suspendBackgroundForTermination()
            #if !AMBER_MAC_PREVIEW && canImport(Shared)
            await workspace.autonomy?.flush()
            #endif
            for task in dialogueTasks { await task.value }
            await workspace.mcp.shutdown()
            await workspace.imageGeneration.shutdown()
            await workspace.titles.flush()
            await workspace.waitUntilBackupFinished()
            await workspace.recipes.flush()
            await workspace.scheduler?.flush()
            await workspace.scheduler?.flushWrites()
            let collaborationsSaved = await workspace.collaborations.flush()
            await workspace.insights.flush()
            let conversationsSaved = await workspace.flush()
            let saved = conversationsSaved && collaborationsSaved
            let unsent = workspace.instructionQueue.filter { $0.status == .pending }.count
            let shouldQuit = saved && (unsent == 0 || confirmDiscardUnsent(unsent))
            if !shouldQuit {
                workspace.resumeAfterCancelledTermination(resumeQueue: unsent == 0)
                workspace.scheduler?.taskWatches?.resumeAfterCancelledTermination()
                await workspace.restoreBackgroundTasks()
                if !saved {
                    workspace.errorMessage = "仍有会话未能保存，已取消退出。请检查磁盘空间或文件权限，并导出重要会话备份。"
                }
                workspace.gatewayControl?.start()
                openMainWindow?()
            }
            #if DEBUG
            if let testTerminationReply { testTerminationReply(shouldQuit); return }
            #endif
            sender.reply(toApplicationShouldTerminate: shouldQuit)
        }
        return .terminateLater
    }
}

extension EnvironmentValues {
    @Entry var desktopWindowVisible = true
    @Entry var desktopWindowRefreshRate = 60
}

struct DesktopWindowVisibilityScope: ViewModifier {
    @State private var visible = false
    @State private var refreshRate = 60

    func body(content: Content) -> some View {
        content
            .environment(\.desktopWindowVisible, visible)
            .environment(\.desktopWindowRefreshRate, refreshRate)
            .background {
                DesktopWindowVisibility { nextVisible, nextRate in
                    if visible != nextVisible { visible = nextVisible }
                    if refreshRate != nextRate { refreshRate = nextRate }
                }
            }
    }
}

struct DesktopWindowLifecycleView: View {
    let workspace: DesktopWorkspace
    let delegate: AmberMacAppDelegate
    let searchRequest: Int
    var historyToggleRequest = 0
    var findRequest = 0
    var commandPaletteRequest = 0
    let windowID: String
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        DesktopWorkspaceView(
            workspace: workspace,
            searchRequest: searchRequest,
            historyToggleRequest: historyToggleRequest,
            findRequest: findRequest,
            commandPaletteRequest: commandPaletteRequest
        )
            .modifier(DesktopWindowVisibilityScope())
            .task {
                // Preview has no background scene binding.
                guard delegate.openMainWindow == nil else { return }
                delegate.bind(workspace: workspace) {
                    delegate.backgroundMode?.showDockIcon()
                    openWindow(id: windowID)
                }
            }
            .onDisappear {
                // The window closed but the app stays for scheduled tasks: drop the Dock icon, keep the menu bar item.
                if let mode = delegate.backgroundMode, mode.keepsRunning { mode.enterMenuBarOnly() }
            }
    }
}


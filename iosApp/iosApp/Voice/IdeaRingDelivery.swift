import UIKit
@preconcurrency import Shared

/// One assertion per press. Ownership moves to the async delivery when recognition finishes.
@MainActor
final class IdeaRingBackgroundTime {
    private var id: UIBackgroundTaskIdentifier = .invalid
    private let end: BackgroundGenerationKeepAlive.EndBackgroundTask
    var onExpire: (() -> Void)?

    init(begin: BackgroundGenerationKeepAlive.BeginBackgroundTask = {
        UIApplication.shared.beginBackgroundTask(withName: $0, expirationHandler: $1)
    }, end: @escaping BackgroundGenerationKeepAlive.EndBackgroundTask = { UIApplication.shared.endBackgroundTask($0) }) {
        self.end = end
        id = begin("IdeaRing") { [weak self] in
            guard let self, self.id != .invalid else { return }
            self.onExpire?()
            self.finish()
        }
    }

    func finish() {
        onExpire = nil
        guard id != .invalid else { return }
        let current = id
        id = .invalid
        end(current)
    }
}

/// App-level delivery intentionally sends only the ring utterance, never the visible editor or attachments.
@MainActor
final class IdeaRingDelivery {
    static let shared = IdeaRingDelivery()
    private let gateway: MacGatewayStore
    private let modelProvider: () async -> ChatViewModel?
    private let notify: (Bool) async -> Void
    private let defaults: UserDefaults
    private let pendingKey = "ideaRing.pendingMainDraft"
    private let hostKey = "ideaRing.lastHost"
    private var restoredHost: String?

    // The unified composer choice lives in memory. A BLE-only relaunch has no host picker.
    func rememberHost() {
        defaults.set(gateway.isCloudMainDialogueSelected ? "mainCloud" : gateway.composerExecutionTarget.rawValue,
                     forKey: hostKey)
    }

    func restoreHost() { restoredHost = defaults.string(forKey: hostKey) }
    func useLiveHost() { restoredHost = nil }

    init(gateway: MacGatewayStore = .shared, defaults: UserDefaults = .standard,
         modelProvider: @escaping () async -> ChatViewModel? = {
             let coordinator = IOSChatBackgroundGenerationCoordinator.shared
             if let model = coordinator.interjectionOwner { return model }
             return await coordinator.prepareHeadlessChatViewModelForWatch()
         }, notify: @escaping (Bool) async -> Void = { await IOSLocalNotificationService.shared.notifyIdeaRing(sent: $0) }) {
        self.gateway = gateway
        self.defaults = defaults
        self.modelProvider = modelProvider
        self.notify = notify
    }

    private func append(_ text: String, to draft: String) -> String {
        draft.isEmpty ? text : draft + "\n" + text
    }

    // Transfer once on foreground binding. The OS may evict a Bluetooth-only process
    // before an in-memory draft ever reaches its editor.
    func restorePendingDraft(in model: ChatViewModel) {
        guard let id = model.currentConversationId, !model.currentConversationIsOrchestratedChild,
              !SpecialistBotStore.shared.isSpecialistBotConversation(id.toHexDashString()) else { return }
        for key in [pendingKey, pendingKey + "." + id.toHexDashString()] {
            guard let text = defaults.string(forKey: key) else { continue }
            model.inputText = append(text, to: model.inputText)
            defaults.removeObject(forKey: key)
        }
    }

    private func savePending(_ text: String, conversation: KotlinUuid? = nil) {
        let key = conversation.map { pendingKey + "." + $0.toHexDashString() } ?? pendingKey
        defaults.set(append(text, to: defaults.string(forKey: key) ?? ""), forKey: key)
    }

    func submit(_ text: String, autoSend: Bool, time: IdeaRingBackgroundTime) {
        let host = restoredHost
        if autoSend { RingReadout.shared.beginSubmission() }
        let task = Task { @MainActor in
            defer { time.finish() }
            let sent = await deliver(text, autoSend: autoSend, restoredHost: host)
            RingReadout.shared.finishSubmission()
            guard !Task.isCancelled else { return }
            time.onExpire = nil
            IdeaRingDictation.trace(sent ? "background: accepted" : "background: draft")
            await notify(sent)
        }
        time.onExpire = { [weak self] in
            task.cancel()
            self?.savePending(text)
            IdeaRingDictation.trace("background: expired, draft saved")
        }
    }

    private func mainConversation(in model: ChatViewModel) async -> KotlinUuid? {
        guard let store = model.conversationStore else { return nil }
        if store.currentConversationID == nil && !store.isBootstrapped { await store.bootstrap() }
        let bots = SpecialistBotStore.shared
        if let current = store.currentConversationID, !bots.isSpecialistBotConversation(current.toHexDashString()),
           !(await model.isOrchestratedChild(conversationId: current)) { return current }
        guard let remembered = bots.mainConversationId, !bots.isSpecialistBotConversation(remembered),
              let id = IOSOrchestrationLaunchPolicy.parseKotlinUuid(remembered),
              await store.conversationExists(id: id), !(await model.isOrchestratedChild(conversationId: id)) else { return nil }
        return id
    }

    private func deliver(_ text: String, autoSend: Bool, restoredHost: String?) async -> Bool {
        let model = await modelProvider()
        var mainID: KotlinUuid?
        if let model { mainID = await mainConversation(in: model) }
        guard !Task.isCancelled else { return false }
        if autoSend {
            gateway.restorePairingIfNeeded()
            gateway.macSlot?.restorePairingIfNeeded()
            await gateway.initialPayloadHydrationTask?.value
            guard !Task.isCancelled else { return false }
            let targetHost = restoredHost.flatMap(AmberComposerExecutionTarget.init(rawValue:)) ?? gateway.composerExecutionTarget
            if restoredHost.map({ $0 == "mainCloud" }) ?? gateway.isCloudMainDialogueSelected {
                let target = ChatView.resolvedCloudDialogueTarget(composerState: .init(), store: gateway)
                let result: Result<MacGatewayCloudDialogueReceipt, Error>
                if let id = target?.workItemId {
                    result = await gateway.sendCloudWorkItemInput(workItemId: id, text: text, requestId: UUID().uuidString.lowercased())
                } else {
                    result = await gateway.sendCloudDialogueMessage(text: text, conversationId: gateway.cloudMainConversationScope)
                }
                RingReadout.shared.track(result, on: gateway)
                if case .success(let receipt) = result, receipt.state != .cancelled, receipt.outcomeUnknown != true { return true }
            } else if let mainID {
                if let role = targetHost.endpointRole {
                    if await sendRemote(text, role: role, conversation: mainID.toHexDashString()) { return true }
                } else if let model, await model.sendRingMessage(text, to: mainID) { return true }
            }
        }
        guard !Task.isCancelled else { return false }
        if let model, let mainID, !gateway.isApplicationInBackground() {
            let state = model.runRegistry.current(for: mainID).state
            state.inputText = append(text, to: state.inputText)
        } else {
            savePending(text, conversation: mainID)
        }
        return false
    }

    private func sendRemote(_ text: String, role: MacGatewayEndpointRole, conversation: String) async -> Bool {
        if role == .mac, let client = gateway.client, gateway.onlineCloudMacDevice == nil {
            await gateway.refreshPairedDevicesCapabilities()
            guard !Task.isCancelled, gateway.client === client else { return false }
        }
        if role == .mac, gateway.shouldRouteMacThroughCloud, let mac = gateway.onlineCloudMacDevice {
            var args: [String: CrossDeviceJSONValue] = ["task": .string(text), "conversationId": .string(conversation)]
            if let hint = RingReadout.submission?.hint { args["turnContext"] = .string(hint) }
            let result = await gateway.invokeRemoteDeviceCall(
                deviceId: mac.deviceId, tool: "mac_run_task", arguments: args,
                waitSeconds: 20, conversationId: conversation
            )
            RingReadout.shared.trackRelay(result, on: gateway)
            guard case .success(let response) = result else { return false }
            return ["pending", "completed", "ok"].contains(response.status)
        }
        guard gateway.slot(for: role).connection != nil else { return false }
        let result = await gateway.delegateInUnifiedTimeline(to: role, text: text, conversationId: conversation)
        RingReadout.shared.track(result, on: gateway.slot(for: role))
        guard case .success(let receipt) = result else { return false }
        return receipt.state != .cancelled && receipt.outcomeUnknown != true
    }
}

extension ChatViewModel {
    /// Reuse the normal kernel and its BackgroundGenerationKeepAlive without moving the user's selected chat.
    func sendRingMessage(_ text: String, to id: KotlinUuid) async -> Bool {
        guard let store = conversationStore, !store.isImportingConversationDocuments else { return false }
        let run = runRegistry.current(for: id)
        if run.state.messages.isEmpty {
            guard let stored = await store.messages(for: id), !Task.isCancelled,
                  runRegistry.run(for: id) === run else { return false }
            if run.state.messages.isEmpty { run.state.messages = stored }
        }
        guard !Task.isCancelled, !rejectMessageMutationIfNeeded(in: run.state),
              !run.hasPendingToolApproval, !hasPendingUserGate(in: run.state) else { return false }
        let isCurrent = currentConversationId == id
        if isCurrent ? isGenerationActive : isGenerationActive(conversationId: id) {
            let slot = isCurrent ? focusedActiveTask : run.orderedSlots.last(where: { $0.isActiveOrQueued })
            let target = slot?.runId ?? IOSChatBackgroundGenerationCoordinator.shared.activeRunId(conversationId: id)
            return enqueueSteerMessage(text: text, targetRunId: target, consumesComposer: false, in: run)
        }
        if isCurrent { return sendInboxSuggestion(text, fromRing: true) }
        guard configurationIssue == nil else { return false }
        let message = makeUserMessage(prompt: text, images: [])
        RingReadout.shared.trackLocal(message)
        run.state.messages.append(message)
        guard await persistMessages(state: run.state) else {
            run.state.messages.removeAll { $0.id == message.id }
            return false
        }
        if autoGenerateResponses && !Task.isCancelled {
            generateResponse(inputDigest: chatInputDigest(for: text), conversationId: id,
                             anchorUserMessageId: ChatMessageProjector.messageId(for: message), personaMessage: text, voiceInput: true)
        }
        return true
    }
}

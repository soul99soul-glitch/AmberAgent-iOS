@preconcurrency import Shared

@MainActor
final class ChatConversationRun {
    let state: ChatConversationRunState
    var primaryHost: ChatKernelRunHost?
    private(set) var taskSlots: [String: ChatAsyncTaskSlot] = [:]
    private(set) var taskOrder: [String] = []

    var host: ChatKernelRunHost? {
        get {
            if let runningSlotHost = orderedSlots.last(where: { $0.host?.isRunning == true })?.host {
                return runningSlotHost
            }
            if let primaryHost, primaryHost.isRunning {
                return primaryHost
            }
            return primaryHost ?? orderedSlots.last?.host
        }
        set {
            primaryHost = newValue
        }
    }

    var orderedSlots: [ChatAsyncTaskSlot] {
        var seen = Set<String>()
        var result: [ChatAsyncTaskSlot] = []
        for id in taskOrder {
            guard let slot = taskSlots[id], seen.insert(slot.slotId).inserted else { continue }
            result.append(slot)
        }
        return result
    }

    var allActiveHosts: [ChatKernelRunHost] {
        var hosts: [ChatKernelRunHost] = []
        for slot in orderedSlots {
            if let h = slot.host, h.isRunning, !hosts.contains(where: { $0 === h }) {
                hosts.append(h)
            }
        }
        if let primaryHost, primaryHost.isRunning, !hosts.contains(where: { $0 === primaryHost }) {
            hosts.append(primaryHost)
        }
        return hosts
    }

    var hasActiveOrQueuedTask: Bool {
        orderedSlots.contains(where: \.isActiveOrQueued) || primaryHost?.isRunning == true
    }

    var hasPendingToolApproval: Bool {
        orderedSlots.contains(where: { $0.host?.hasPendingToolApproval == true })
            || primaryHost?.hasPendingToolApproval == true
    }

    func releaseAllTerminalResources() {
        var retainedSlots: [String: ChatAsyncTaskSlot] = [:]
        var retainedOrder: [String] = []
        for slot in orderedSlots {
            let isProtected = slot.isActiveOrQueued
                || slot.host?.isRunning == true
                || slot.host?.hasPendingToolApproval == true
            if isProtected {
                retainedSlots[slot.slotId] = slot
                retainedSlots[slot.runId] = slot
                retainedOrder.append(slot.slotId)
                continue
            }
            slot.isTerminal = true
            slot.isQueuedForConcurrencySlot = false
            slot.keepaliveMonitorTask?.cancel()
            slot.keepaliveMonitorTask = nil
            slot.releaseTerminalPayloads()
            let releasedHost = slot.host
            slot.host = nil
            if let releasedHost, primaryHost === releasedHost {
                primaryHost = nil
            }
        }
        taskSlots = retainedSlots
        taskOrder = retainedOrder
        if let primaryHost,
           primaryHost.isRunning != true,
           primaryHost.hasPendingToolApproval != true {
            self.primaryHost = nil
        }
    }

    func registerSlot(_ slot: ChatAsyncTaskSlot) {
        taskSlots[slot.slotId] = slot
        taskSlots[slot.runId] = slot
        if !taskOrder.contains(slot.slotId) {
            taskOrder.append(slot.slotId)
        }
    }

    func rebindSlotRunId(slot: ChatAsyncTaskSlot, newRunId: String) {
        slot.runId = newRunId
        taskSlots[slot.slotId] = slot
        taskSlots[newRunId] = slot
    }

    func slot(forRunId runId: String) -> ChatAsyncTaskSlot? {
        if let direct = taskSlots[runId] { return direct }
        return orderedSlots.first { $0.runId == runId || $0.slotId == runId || $0.host?.currentRunId == runId }
    }

    func host(forRunId runId: String) -> ChatKernelRunHost? {
        if let slotHost = slot(forRunId: runId)?.host {
            return slotHost
        }
        if primaryHost?.currentRunId == runId {
            return primaryHost
        }
        return nil
    }

    init(conversationId: KotlinUuid?) {
        state = ChatConversationRunState(conversationId: conversationId)
    }
}

/// Owns the conversation-to-run identity map and local task concurrency queue for the App-held view model.
@MainActor
final class ChatConversationRunRegistry {
    private var runs: [String: ChatConversationRun] = [:]
    var maxConcurrentLocalRuns: Int = 2
    private(set) var pendingTaskQueue: [(conversationKey: String, slotId: String)] = []
    var onConversationFeedbackIdle: ((KotlinUuid?) -> Void)?

    var allRuns: [ChatConversationRun] { Array(runs.values) }

    var activeMarkdownMessageIDs: Set<String> {
        var ids = Set<String>()
        for run in runs.values {
            let state = run.state
            ids.formUnion(state.completionFeedback.drainingMessageIDs)
            ids.formUnion(state.liveTaskMessageIds)
            ids.formUnion(state.liveTaskTailMessageIds)
            if state.isLoading || run.hasActiveOrQueuedTask,
               let tail = state.untrackedMessages.last, tail.role == .assistant {
                ids.insert(ChatMessageProjector.messageId(for: tail))
            }
        }
        return ids
    }

    var activeForegroundRunCount: Int {
        runs.values.reduce(0) { count, run in
            count + run.allActiveHosts.count
        }
    }

    func current(for conversationId: KotlinUuid?) -> ChatConversationRun {
        let key = conversationId?.toHexDashString() ?? ""
        if let run = runs[key] { return run }
        let run = ChatConversationRun(conversationId: conversationId)
        run.state.completionFeedback.onDidBecomeIdle = { [weak self] in
            self?.onConversationFeedbackIdle?(conversationId)
        }
        runs[key] = run
        return run
    }

    func existingRun(for conversationId: KotlinUuid?) -> ChatConversationRun? {
        runs[conversationId?.toHexDashString() ?? ""]
    }

    func run(for conversationId: KotlinUuid) -> ChatConversationRun? {
        runs[conversationId.toHexDashString()]
    }

    func run(forHex conversationId: String) -> ChatConversationRun? {
        runs[conversationId]
    }

    func findSlot(runId: String) -> (ChatConversationRun, ChatAsyncTaskSlot)? {
        for run in runs.values {
            if let slot = run.slot(forRunId: runId) {
                return (run, slot)
            }
        }
        return nil
    }

    func enqueuePendingTask(conversationKey: String, slotId: String) {
        guard !pendingTaskQueue.contains(where: { $0.slotId == slotId }) else { return }
        pendingTaskQueue.append((conversationKey: conversationKey, slotId: slotId))
    }

    func popNextPendingTask() -> (conversationKey: String, slotId: String)? {
        guard !pendingTaskQueue.isEmpty else { return nil }
        return pendingTaskQueue.removeFirst()
    }

    func removePendingTask(slotId: String) {
        pendingTaskQueue.removeAll { $0.slotId == slotId }
    }

    func host(for conversationId: KotlinUuid) -> ChatKernelRunHost? {
        run(for: conversationId)?.host
    }

    func host(runId: String) -> ChatKernelRunHost? {
        for run in runs.values {
            if let matched = run.host(forRunId: runId) {
                return matched
            }
        }
        return nil
    }

    func retainActive(keeping selected: ChatConversationRun) {
        var kept: [String: ChatConversationRun] = [:]
        kept.reserveCapacity(runs.count)
        for (key, run) in runs {
            let shouldKeep = run === selected
                || run.hasActiveOrQueuedTask
                || run.hasPendingToolApproval
                || run.state.pendingDeleteMessageCount > 0
                || run.state.routingTail != nil
                || run.state.steerQueueAutoContinueTask != nil
                || run.state.waitingForChildRunId != nil
                || !run.state.inputText.isEmpty
            if shouldKeep {
                kept[key] = run
            } else {
                run.releaseAllTerminalResources()
            }
        }
        runs = kept
    }
}

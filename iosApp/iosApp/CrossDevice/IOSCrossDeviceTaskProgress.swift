import Foundation

typealias IOSCrossDeviceTaskSnapshot = CrossDeviceTaskSnapshot

struct IOSCrossDeviceTask: Equatable, Identifiable {
    let id: String
    let conversationId: String
    let targetDeviceId: String
    var snapshot: IOSCrossDeviceTaskSnapshot
    var clockOffsetMs: Int64
    var createdAt = Date()
    var decision: String?
    var resumed = false

    var signalID: String { "device-task:\(id)" }
    var isSettled: Bool { snapshot.phase.isTerminal && snapshot.status != "pending" }
    var waiting: Bool { snapshot.phase == .waitingApproval && decision == nil }
    var statusLine: String {
        if snapshot.phase.isTerminal && !isSettled { return "正在带回结果" }
        switch snapshot.phase {
        case .waitingApproval:
            if decision == "approved" { return "已批准，等待 Mac 继续" }
            if decision == "denied" { return "已拒绝，等待 Mac 响应" }
            return snapshot.statusLine ?? "正在等你确认"
        case .running:
            if resumed { return "Mac 正在继续处理" }
            return snapshot.statusLine ?? "正在处理任务"
        case .queued: return snapshot.statusLine ?? "等待接手"
        case .completed: return "已完成"
        case .failed: return "任务未完成"
        case .cancelled: return "已取消"
        }
    }

    func elapsedLabel(at date: Date) -> String {
        guard snapshot.phase != .queued else { return "等待接手" }
        guard let start = snapshot.startedAtMs else {
            if snapshot.phase.isTerminal { return statusLine }
            return waiting ? "待确认" : "处理中"
        }
        let now = Int64(date.timeIntervalSince1970 * 1_000) + clockOffsetMs
        let end = snapshot.finishedAtMs ?? now
        let seconds = max(0, end - start) / 1_000
        let time = seconds >= 3_600
            ? String(format: "%lld:%02lld:%02lld", seconds / 3_600, seconds / 60 % 60, seconds % 60)
            : String(format: "%02lld:%02lld", seconds / 60, seconds % 60)
        return (waiting ? "◷ " : "▸ ") + time
    }

    func matches(_ item: IOSPendingApprovalItem) -> Bool {
        waiting && !item.isAskUser && item.endpointRole == .cloud &&
            !item.id.isEmpty && item.id == snapshot.approvalId && item.sourceDeviceId == targetDeviceId &&
            (item.originDeviceId == nil || item.originDeviceId == item.pairingDeviceId) &&
            (item.callId ?? item.roundtripId ?? id) == id &&
            (item.originConversationId ?? conversationId).lowercased() == conversationId.lowercased()
    }

    // Never project tool arguments, diagnostic fragments or command lines into the compact dock.
    static func displayText(_ raw: String?) -> String? {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              IOSCredentialRedactor.redactCredentials(text) == text,
              text.range(of: #"[\r\n{}\[\]`$|;<>]|\w+_\w+|://|(?i)\b(?:bearer|password|token|api[- ]?key|query|curl|sudo|bash|zsh|chmod|rm|grep|ssh)\b|(?:^|\s)(?:/|--|sk-)"#,
                         options: .regularExpression) == nil else { return nil }
        return String(text.prefix(80))
    }
}

struct IOSActiveCrossDeviceTasks: Decodable {
    var items: [IOSCrossDeviceTaskSnapshot]
    var serverTimeMs: Int64?
}

extension MacGatewayStore {
    func tasksForDock(conversationId: String?) -> [IOSCrossDeviceTask] {
        guard let conversationId else { return [] }
        return crossDeviceTasks.values.filter {
            !$0.isSettled && $0.conversationId.lowercased() == conversationId.lowercased()
        }.sorted {
            if $0.waiting != $1.waiting { return $0.waiting }
            return $0.id < $1.id
        }
    }

    func taskApproval(_ task: IOSCrossDeviceTask) -> IOSPendingApprovalItem? {
        let candidates = allPendingCrossDeviceApprovals.filter(task.matches)
        guard candidates.count == 1, candidates.first?.pairingDeviceId == connection?.deviceId else { return nil }
        return candidates.first
    }

    func approvalOwner(_ item: IOSPendingApprovalItem) -> String? {
        guard item.originDeviceId == nil || item.originDeviceId == connection?.deviceId else { return nil }
        if let id = item.callId ?? item.roundtripId {
            if let task = crossDeviceTasks[id] {
                guard task.targetDeviceId == item.sourceDeviceId else { return nil }
                return task.conversationId
            }
            if let device = connection?.deviceId, item.callId != nil,
               let owner = CrossDevicePendingCall.load(from: defaults, deviceId: device)[id] {
                return owner.deviceId == item.sourceDeviceId ? owner.conversationId : nil
            }
            if item.roundtripId != nil, let owner = PendingDeviceReply.load(defaults)[id] {
                return owner.target == item.sourceDeviceId ? owner.conversationId : nil
            }
        }
        if let task = crossDeviceTasks.values.first(where: { $0.matches(item) }) { return task.conversationId }
        return item.originConversationId?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A legacy conversationId can be the executor's local UUID. Verify it before projection.
    func inlineApprovalOwner(_ item: IOSPendingApprovalItem) async -> String? {
        let linked = item.callId != nil || item.roundtripId != nil || item.originConversationId != nil || item.originDeviceId != nil
        let known = approvalOwner(item)
        guard let owner = known ?? (linked ? nil : item.conversationId), !owner.isEmpty else { return nil }
        if let exists = activeCrossDeviceConversationExists {
            guard await exists(owner) == true else { return nil }
        } else if known == nil {
            return nil
        }
        return owner
    }

    func recordTaskDecision(_ status: String, item: IOSPendingApprovalItem) {
        guard let task = crossDeviceTasks.values.first(where: { $0.matches(item) }) else { return }
        crossDeviceTasks[task.id]?.decision = status == "rejected" ? "denied" : status
    }

    func registerOutgoingTask(callId: String? = nil, roundtripId: String? = nil, conversationId: String,
                              target: String, name: String?, progress: IOSCrossDeviceTaskSnapshot? = nil) {
        guard let id = callId ?? roundtripId, !id.isEmpty else { return }
        var initial = progress ?? IOSCrossDeviceTaskSnapshot(phase: .queued, revision: -1)
        initial.callId = callId
        initial.roundtripId = roundtripId
        initial.conversationId = conversationId
        initial.targetDeviceId = target
        initial.targetDeviceName = name ?? initial.targetDeviceName
        applyTaskProgress(initial)
    }

    @discardableResult
    func applyTaskProgress(_ incoming: IOSCrossDeviceTaskSnapshot, now: Date = Date()) -> Bool {
        guard let device = connection?.deviceId, incoming.originDeviceId == nil || incoming.originDeviceId == device,
              let id = incoming.taskId, !id.isEmpty else { return false }
        let prior = crossDeviceTasks[id]
        guard prior?.isSettled != true, incoming.revision >= (prior?.snapshot.revision ?? -1),
              prior?.snapshot.phase.isTerminal != true || incoming.phase.isTerminal else { return false }
        if let prior, prior.snapshot.revision == incoming.revision,
           prior.snapshot.phase != incoming.phase { return false }
        var owner = prior?.conversationId
        var target = prior?.targetDeviceId
        if prior == nil {
            if incoming.callId != nil, let call = CrossDevicePendingCall.load(from: defaults, deviceId: device)[id] {
                owner = call.conversationId
                target = call.deviceId
            } else if incoming.callId == nil, let request = PendingDeviceReply.load(defaults)[id] {
                owner = request.conversationId
                target = request.target
            }
        }
        guard let conversation = owner ?? incoming.conversationId, !conversation.isEmpty,
              let source = target ?? incoming.targetDeviceId, !source.isEmpty,
              incoming.targetDeviceId == nil || incoming.targetDeviceId == source,
              incoming.conversationId == nil || incoming.conversationId?.lowercased() == conversation.lowercased() else { return false }

        var snapshot = incoming
        snapshot.startedAtMs = incoming.startedAtMs ?? prior?.snapshot.startedAtMs
        snapshot.workItemId = incoming.workItemId ?? prior?.snapshot.workItemId
        snapshot.statusLine = IOSCrossDeviceTask.displayText(incoming.statusLine)
        snapshot.steps = incoming.steps?.map { step in
            var step = step
            step.title = IOSCrossDeviceTask.displayText(step.title) ?? step.statusDisplayText
            return step
        } ?? prior?.snapshot.steps
        let local = Int64(now.timeIntervalSince1970 * 1_000)
        // A replayed frame may predate the clock sample taken by the reconnect GET.
        let offset: Int64
        if let server = incoming.serverTimeMs, server > (prior?.snapshot.serverTimeMs ?? 0) {
            offset = server - local
        } else {
            offset = prior?.clockOffsetMs ?? 0
            snapshot.serverTimeMs = prior?.snapshot.serverTimeMs
        }
        if snapshot.phase.isTerminal {
            let measuredEnd = snapshot.startedAtMs.flatMap { start in snapshot.durationMs.map { start + $0 } }
            snapshot.finishedAtMs = snapshot.finishedAtMs ?? measuredEnd ?? snapshot.updatedAtMs ?? (local + offset)
        }
        var task = IOSCrossDeviceTask(id: id, conversationId: conversation, targetDeviceId: source,
                                      snapshot: snapshot, clockOffsetMs: offset, createdAt: prior?.createdAt ?? now)
        if snapshot.phase == .waitingApproval, snapshot.approvalId == prior?.snapshot.approvalId {
            task.decision = prior?.decision
        }
        task.resumed = snapshot.phase == .running && (prior?.snapshot.phase == .waitingApproval ||
            (prior?.resumed == true && prior?.snapshot.revision == snapshot.revision))
        if task != prior { crossDeviceTasks[id] = task }
        return true
    }

    func finishOutgoingTask(id: String, status: String, at time: Int64) {
        guard status != "pending", var task = crossDeviceTasks[id], !task.isSettled else { return }
        if task.snapshot.phase != .cancelled {
            task.snapshot.phase = status == "cancelled" ? .cancelled : (status == "completed" ? .completed : .failed)
        }
        task.snapshot.finishedAtMs = task.snapshot.finishedAtMs ?? time
        task.snapshot.status = status
        crossDeviceTasks[id] = task
    }

    func expectedProgressSource(task: String, call: Bool, device: String) -> String? {
        if let current = crossDeviceTasks[task] {
            return (current.snapshot.callId != nil) == call ? current.targetDeviceId : nil
        }
        if call { return CrossDevicePendingCall.load(from: defaults, deviceId: device)[task]?.deviceId }
        return PendingDeviceReply.load(defaults)[task]?.target
    }

    func receiveTaskProgress(_ snapshot: IOSCrossDeviceTaskSnapshot, now: Date = Date()) async {
        guard let delivery = snapshot.deliveryId else {
            if snapshot.scope == nil && snapshot.messageKind == nil { applyTaskProgress(snapshot, now: now) }
            return
        }
        guard let task = snapshot.taskId, let device = connection?.deviceId, snapshot.originDeviceId == device,
              snapshot.owner == device, let source = snapshot.targetDeviceId, snapshot.executor == source,
              let target = snapshot.conversationId, let event = snapshot.eventId, let version = snapshot.resultVersion,
              snapshot.scope == "collaboration", snapshot.messageKind == "progress",
              let mode = snapshot.deliveryMode, let store = collabModel?.conversationStore else { return }
        let type = snapshot.callId == nil ? "roundtrip_id" : "call_id"
        guard let alias = try? await store.alias(realm: collabRealm, type: type, value: task),
              alias.originDeviceId == device, alias.taskId == task, alias.targetConversationId == target.lowercased(),
              expectedProgressSource(task: task, call: snapshot.callId != nil, device: device) == source else { return }
        let origin = snapshot.origin ?? IOSCollabDelivery.Origin(deviceId: device, conversationId: target)
        guard origin.deviceId == device, origin.conversationId.lowercased() == target.lowercased() else { return }
        var row = IOSCollabDelivery(taskId: task, eventId: event, origin: origin,
            executor: source, owner: device, aliases: .init(), revision: snapshot.revision, resultVersion: version,
            messageKind: "progress", deliveryMode: mode, deliveryId: delivery)
        row.aliases.workItemId = snapshot.workItemId
        row.phase = snapshot.phase.rawValue
        row.snapshot = .object(["phase": .string(snapshot.phase.rawValue),
                                "revision": .int(snapshot.revision),
                                "statusLine": .string(snapshot.statusLine ?? "")])
        guard let result = try? await store.receiveDelivery(row, realm: collabRealm, device: device,
            source: source, conversation: target), connection?.deviceId == device else { return }
        if result.status == "progress" || result.status == "orphaned" { collabBoardRevision &+= 1 }
        // The center can persist this revision before the live frame reaches the dock.
        guard result.acceptsTaskProgress else { return }
        applyTaskProgress(snapshot, now: now)
        if snapshot.phase.isTerminal && mode != "raw" {
            Task { await resumeCollabDeliveries() }
        }
    }

    func refreshActiveCrossDeviceTasks() async {
        guard let client, endpointRole == .cloud else { return }
        do {
            let response = try await client.fetchActiveCrossDeviceTasks()
            guard self.client === client, !Task.isCancelled else { return }
            let now = Date()
            let cutoff = (response.serverTimeMs ?? Int64(now.timeIntervalSince1970 * 1_000)) - 3_600_000
            let activeIDs = Set(response.items.compactMap(\.taskId))
            let retained = crossDeviceTasks.filter { id, task in
                // Local placeholders use the local clock. Late results still have a persisted owner.
                if task.snapshot.phase == .queued && task.snapshot.revision == -1 {
                    return now.timeIntervalSince(task.createdAt) < 3_600 || activeIDs.contains(id)
                }
                return !task.isSettled || (task.snapshot.finishedAtMs ?? 0) >= cutoff
            }
            if retained.count != crossDeviceTasks.count { crossDeviceTasks = retained }
            for var snapshot in response.items {
                snapshot.serverTimeMs = response.serverTimeMs ?? snapshot.serverTimeMs
                await receiveTaskProgress(snapshot, now: now)
            }
            guard let device = connection?.deviceId else { return }
            for (id, owner) in CrossDevicePendingCall.load(from: defaults, deviceId: device) {
                guard let task = crossDeviceTasks[id], task.isSettled else { continue }
                let snapshot = task.snapshot
                guard self.client === client, !Task.isCancelled else { return }
                let result: CrossDeviceCallResponse
                do {
                    result = try await client.fetchDeviceCall(callId: id)
                } catch {
                    if forgetIfRevoked(error, for: client) { return }
                    continue
                }
                guard self.client === client, !Task.isCancelled else { return }
                guard result.callId == id, result.status != "pending" else { continue }
                let receipt = CrossDeviceInboxCallReceipt(callId: id, targetDeviceId: owner.deviceId,
                    targetDeviceName: owner.deviceName, tool: owner.tool, status: result.status,
                    error: result.error, result: result.result, createdAtMs: snapshot.finishedAtMs)
                await writeBackCrossDeviceCall(receipt, now: snapshot.finishedAtMs ?? Int64(now.timeIntervalSince1970 * 1_000))
            }
        } catch {
            _ = forgetIfRevoked(error, for: client)
        }
    }
}

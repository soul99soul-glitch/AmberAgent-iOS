import Foundation
import Observation
@preconcurrency import GatewayCore

/// A delegated job, never a free-form prompt or an autonomous intent.
struct DesktopWatchBinding: Codable, Equatable {
    let requirement: String
    let hubID: String
    let workItemID: String
    let threadIDs: [String]
    let targetVersion: String
    let regression: String
    let observationSeconds: Int
    var mcpServerID: UUID?
    var projectID: String?

    var valid: Bool {
        guard (mcpServerID == nil) == (projectID == nil) else { return false }
        let keys = [hubID, workItemID, targetVersion] + threadIDs + [projectID].compactMap { $0 }
        return (1...16).contains(threadIDs.count) && !threadIDs.contains(hubID)
            && Set(threadIDs).count == threadIDs.count && (1...86400).contains(observationSeconds)
            && keys.allSatisfy { (1...160).contains($0.count) && !$0.contains(where: \.isWhitespace) }
            && (keys + [requirement, regression]).allSatisfy { DesktopBackgroundWork.redact($0) == $0 }
            && [requirement, regression].allSatisfy {
                (1...300).contains($0.count) && !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
    }
}

/// A complete snapshot from the owner, scoped to one attempt. No tool argument or inbox
/// text can supply evidence, grant an action, or choose the device that owns the job.
struct DesktopWatchReceipt: Equatable {
    enum State: String { case pending, running, finished, failed, cancelled, permission }
    enum Action: String, Codable {
        case dispatch, repair, build, update, verify, supplement
        var title: String {
            switch self {
            case .dispatch: "确认派工"
            case .repair: "跟进修复"
            case .build: "构建目标版本"
            case .update: "更新目标版本"
            case .verify: "复验目标功能"
            case .supplement: "向原委托补充"
            }
        }
    }
    struct Request: Equatable {
        let id: String
        let action: Action
        let requiresApproval: Bool
    }
    struct Evidence: Equatable, Codable {
        let attempt: String
        let installedVersion: String
        let regression: String
        let passed: Bool
        let launchedAt: Date
        let observedThrough: Date
        let relatedErrors: Int
    }
    let workItemID: String
    var ownerDeviceID: String
    var revision: Int64
    var hub: State
    var threads: [String: State]
    var attempt: String = ""
    var evidence: Evidence?
    var next: Request?
    var acknowledgedRequestID: String?
    var permissionTool: String?
    var ownerMessageID: String?
    var readOnlyReason: String?

    func phase(for job: DesktopWatchBinding, now: Date) -> DesktopTaskWatch.Phase {
        let children = job.threadIDs.map { threads[$0] ?? .pending } + threads.compactMap { job.threadIDs.contains($0.key) ? nil : $0.value }
        let states = [hub] + children
        if states.contains(.cancelled) { return .cancelled }
        if states.contains(.permission) { return .permission }
        if states.contains(.failed) { return .failed }
        if hub == .pending || threads.isEmpty { return .dispatching }
        if states.contains(.pending) || states.contains(.running) {
            return hub == .finished ? .children : .working
        }
        guard readOnlyReason == nil, !attempt.isEmpty, let proof = evidence, proof.attempt == attempt,
              proof.installedVersion == job.targetVersion, proof.regression == job.regression,
              proof.launchedAt <= proof.observedThrough, proof.observedThrough <= now else { return .acceptance }
        guard proof.passed, proof.relatedErrors == 0 else { return .failed }
        guard proof.observedThrough.timeIntervalSince(proof.launchedAt) >= Double(job.observationSeconds)
        else { return .acceptance }
        return .verified
    }
}

@MainActor protocol DesktopWatchSource: AnyObject {
    /// Local cached reads. A missing receipt means unknown, never permission to (re)dispatch.
    func receipt(for job: DesktopWatchBinding) -> DesktopWatchReceipt?
    /// Queue only an owner-issued, previously authorized next step. Acknowledgement arrives via receipt.
    func enqueue(_ request: DesktopWatchReceipt.Request, for watch: DesktopTaskWatch)
}

/// Gateway hooks know host sessions, not Hub work-item topology, install state or acceptance.
/// Never infer any of those from a title, transcript, Stop hook or an external CLI letter.
@MainActor final class DesktopSynaraWatchSource: DesktopWatchSource {
    let deviceID: String
    let sessions: () -> [SessionRecord]

    init(deviceID: String, sessions: @escaping () -> [SessionRecord]) {
        self.deviceID = deviceID
        self.sessions = sessions
    }

    func receipt(for job: DesktopWatchBinding) -> DesktopWatchReceipt? {
        let keys = Set(job.threadIDs + [job.hubID])
        let matches = sessions().filter {
            $0.host == "Synara" && ($0.agent == .codex || $0.agent == .claude) && keys.contains($0.key)
        }
        guard let hub = matches.first(where: { $0.key == job.hubID }) else { return nil }
        func state(_ record: SessionRecord) -> DesktopWatchReceipt.State {
            if record.state == .waiting && record.waitReason == .permission { return .permission }
            if record.abnormal || record.state == .stalled { return .failed }
            switch record.state {
            case .completed, .stopped, .waiting: return .finished
            case .running: return .running
            case .stalled: return .failed
            }
        }
        let children = matches.filter { $0.key != hub.key }
        let newest = matches.map(\.updatedAt).max() ?? hub.updatedAt
        return .init(workItemID: job.workItemID, ownerDeviceID: deviceID,
                     revision: Int64(newest.timeIntervalSince1970 * 1_000_000), hub: state(hub),
                     threads: Dictionary(uniqueKeysWithValues: children.map { ($0.key, state($0)) }),
                     permissionTool: matches.first { state($0) == .permission }?.waitingTool,
                     readOnlyReason: "网关仅显示会话进度，工作项归属待核对")
    }

    func enqueue(_ request: DesktopWatchReceipt.Request, for watch: DesktopTaskWatch) {
        // This read-only adapter never offers a request.
    }
}

struct DesktopTaskWatch: Codable, Identifiable, Equatable {
    enum Phase: String, Codable {
        case dispatching = "等待派工回执", working = "正在处理", children = "Hub 已回复，子任务还在进行"
        case permission = "等待原任务审批", failed = "执行或复验失败，修复后待验收"
        case acceptance = "待验收", verified = "版本、功能和运行观察均已通过"
        case cancelled = "原任务已取消", stopped = "已停止盯守", expired = "盯守到期，待验收"
        case offline = "回执暂不可用，待核对", transferred = "已有其他设备负责"
        var terminal: Bool { [.verified, .cancelled, .stopped, .expired, .transferred].contains(self) }
    }
    let id: UUID
    let sessionID: UUID
    let originConversationID: UUID
    let ownerDeviceID: String
    let binding: DesktopWatchBinding
    let deadline: Date
    var createdAt: Date? = nil
    var paused = false
    var pausedAt: Date? = nil
    var phase = Phase.dispatching
    var revision: Int64 = -1
    var detail = ""
    var activeThreadStates: [String: String]? = nil
    var evidence: DesktopWatchReceipt.Evidence?
    var supplement: String?
    var supplementID: UUID?
    var issued: [String: DesktopWatchReceipt.Action] = [:]
    var awaitingReceipt: String?
    var ownerMessageID: String?
    var acceptedMessageID: String?
    var sendFailure: String?
    var denied: String?
    var pendingNotice: UUID?
    var active: Bool { !paused && !phase.terminal }
    var needsCheck: Bool { !paused && (active || pendingNotice != nil) }
    var summary: String {
        if paused { return detail.contains("保存失败") ? detail : "盯守已暂停" }
        if binding.mcpServerID != nil, revision < 0, phase == .dispatching { return "正在核对原任务" }
        return phase.rawValue + (detail.isEmpty ? "" : " · " + detail)
    }
}

/// The checkpoint owns the lifetime. The agent journal owns cancellation and one-use
/// approval decisions. A watch never enters DesktopWorkspace.activeTasks or its steer queue.
@MainActor @Observable final class DesktopTaskWatches {
    private struct State: Codable {
        var schemaVersion = 1
        var watches: [DesktopTaskWatch] = []
        var archivedWorkItems: Set<String>?
    }
    private(set) var watches: [DesktopTaskWatch] = []
    private(set) var errorMessage: String?
    private let file: URL
    private let deviceID: String
    private let tasks: DesktopAgentTasks
    private let source: any DesktopWatchSource
    private let clock: () -> Date
    @ObservationIgnored private var archivedWorkItems = Set<String>()
    @ObservationIgnored private var starting = Set<String>()
    @ObservationIgnored private var due: [UUID: Date] = [:]
    @ObservationIgnored private var delay: [UUID: TimeInterval] = [:]
    @ObservationIgnored private var approvals: [UUID: (call: String, request: DesktopWatchReceipt.Request, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var withdrawing: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var delivering = Set<UUID>()
    @ObservationIgnored var deliver: ((DesktopTaskWatch) async -> Bool)?
    @ObservationIgnored var onWatchFinished: (@MainActor (UUID) -> Void)?
    @ObservationIgnored var onSupplementSettled: (@MainActor (_ watchID: UUID, _ supplementID: UUID, _ delivered: Bool, _ failureReason: String?) -> Void)?
    @ObservationIgnored var flushBackground: (() -> Bool)?
    @ObservationIgnored private var retryBrief: Date?
    func scheduleBrief() {
        retryBrief = clock().addingTimeInterval(15)
        reschedule?()
    }
    @ObservationIgnored var reschedule: (() -> Void)?
    @ObservationIgnored var permitted: (UUID) -> Bool = { _ in true }
    private var shuttingDown = false
    @ObservationIgnored var external: DesktopSynaraWatchMCP?
    @ObservationIgnored private var reads: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var dirtyReads = Set<UUID>()
    @ObservationIgnored private var snapshots: [UUID: DesktopWatchReceipt] = [:]

    private func receipt(_ watch: DesktopTaskWatch) -> DesktopWatchReceipt? {
        watch.binding.mcpServerID == nil ? source.receipt(for: watch.binding) : snapshots[watch.id]
    }

    private func refresh(_ item: DesktopTaskWatch, event: Bool) {
        let id = item.id
        guard let external else {
            due[id] = clock().addingTimeInterval(300)
            return
        }
        if reads[id] != nil {
            if event { dirtyReads.insert(id) }
            return
        }
        due[id] = clock().addingTimeInterval(300)
        reads[id] = Task { [weak self] in
            let snapshot: DesktopWatchReceipt?
            do { snapshot = try await external.read(item) }
            catch {
                if !Task.isCancelled, let self, !shuttingDown, item.revision < 0,
                   (error is DesktopSynaraWatchMCP.BindingMismatch || !external.canRead(item.binding)),
                   let current = watches.first(where: { $0.id == id && $0.revision < 0 && $0.active }) {
                    do {
                        try save(current, discardUnconfirmed: true)
                        let reason = error is DesktopSynaraWatchMCP.BindingMismatch ? error.localizedDescription : "Synara 读取工具已停用。"
                        tasks.showHandoffProblem(reason)
                        await tasks.finish(id, status: .failed, error: reason, notify: false)
                        reschedule?()
                    } catch { reads[id] = nil } // save already surfaced the persistence error
                    return
                }
                snapshot = nil
            }
            guard !Task.isCancelled, let self, !shuttingDown else { return }
            reads[id] = nil
            guard let current = watches.first(where: { $0.id == id && $0.active }) else { return }
            let again = dirtyReads.remove(id) != nil
            if current.awaitingReceipt != item.awaitingReceipt || current.supplementID != item.supplementID ||
                current.acceptedMessageID != item.acceptedMessageID || current.issued != item.issued {
                refresh(current, event: true)
                return
            }
            snapshots[id] = snapshot
            tick(event: event, refreshed: id)
            if again, let latest = watches.first(where: { $0.id == id && $0.active }) { refresh(latest, event: false) }
        }
    }

    init(directory: URL, deviceID: String, tasks: DesktopAgentTasks, source: any DesktopWatchSource,
         clock: @escaping () -> Date = Date.init) {
        file = directory.appendingPathComponent("task-watch/state-v1.json")
        self.deviceID = deviceID
        self.tasks = tasks
        self.source = source
        self.clock = clock
    }

    var hasActive: Bool { !shuttingDown && errorMessage == nil && watches.contains(where: \.active) }
    var hasGatewayWatch: Bool { hasActive && watches.contains { $0.active && $0.binding.mcpServerID == nil } }
    var nextCheck: Date? {
        guard !shuttingDown, errorMessage == nil else { return nil }
        let earliest = watches.filter(\.needsCheck).compactMap { due[$0.id] }.min()
        return [retryBrief, earliest].compactMap { $0 }.min()
    }

    func registryChanged(_ keys: Set<String>) {
        for item in watches where item.active && item.binding.mcpServerID == nil &&
            (keys.contains(item.binding.hubID) || !keys.isDisjoint(with: item.binding.threadIDs)) {
            tick(event: true, refreshed: item.id)
        }
    }
    func shutdown() {
        shuttingDown = true
        for task in reads.values { task.cancel() }
        reads.removeAll()
        for item in watches { external?.cancel(item.id) }
        for id in Array(approvals.keys) { withdrawApproval(id) }
    }

    func resumeAfterCancelledTermination() {
        shuttingDown = false
        tick(event: true)
    }

    private func withdrawApproval(_ id: UUID) {
        guard let pending = approvals.removeValue(forKey: id) else { return }
        pending.task.cancel()
        let previous = withdrawing[id]
        withdrawing[id] = Task { [weak self, tasks] in
            await previous?.value
            await pending.task.value
            _ = await tasks.decide(runID: id, toolID: pending.call, allow: false)?.value
            if self?.approvals[id] == nil { self?.withdrawing[id] = nil }
        }
    }

    func restore() async {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
            guard state.schemaVersion == 1, state.watches.allSatisfy({ $0.binding.valid }),
                  Set(state.watches.map(\.id)).count == state.watches.count,
                  Set(state.watches.map(\.binding.workItemID)).count == state.watches.count
            else { throw CocoaError(.fileReadCorruptFile) }
            archivedWorkItems = state.archivedWorkItems ?? []
            watches = state.watches.map {
                var item = $0
                item.supplement = item.supplement.map(DesktopBackgroundWork.redact)
                return item
            }
            for item in watches where item.ownerDeviceID == deviceID {
                if !item.phase.terminal { try await register(item) }
                if item.needsCheck { due[item.id] = clock() }
            }
            tick()
        } catch { errorMessage = "无法恢复后台盯守，已保留检查点，未重派任务。" }
    }

    private func register(_ item: DesktopTaskWatch) async throws {
        _ = try await tasks.begin(id: item.id, conversationID: item.sessionID, title: item.binding.requirement,
                                  source: .background, independentPolicy: true) { [weak self] in
            guard let self, !shuttingDown else { return }
            try? control(.stop, id: item.id)
        }
    }

    private func save(_ item: DesktopTaskWatch, discardUnconfirmed: Bool = false) throws {
        if let errorMessage { throw DesktopRuntimeError.message(errorMessage) }
        var updated = watches
        if discardUnconfirmed {
            updated.removeAll { $0.id == item.id && $0.revision < 0 }
        } else if let index = updated.firstIndex(where: { $0.id == item.id }) {
            guard updated[index] != item else { return }
            updated[index] = item
        } else {
            updated.insert(item, at: 0)
        }
        // Archive only fully delivered results. Keep the deduplication key.
        var archive = archivedWorkItems
        let old = updated.filter { $0.phase.terminal && $0.pendingNotice == nil && $0.awaitingReceipt == nil }.dropFirst(50)
        if !old.isEmpty {
            let ids = Set(old.map(\.id))
            archive.formUnion(old.map { DesktopSynaraWatchMCP.digest($0.binding.workItemID) })
            updated.removeAll { ids.contains($0.id) }
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(State(watches: updated, archivedWorkItems: archive)).write(to: file, options: .atomic)
        } catch {
            let message = "盯守检查点写入失败，已暂停执行。重启前请核对原任务。"
            errorMessage = message
            throw DesktopRuntimeError.message(message)
        }
        let finished = item.phase.terminal && watches.first(where: { $0.id == item.id })?.phase.terminal != true
        archivedWorkItems = archive
        watches = updated
        if discardUnconfirmed || item.phase.terminal || item.paused {
            due[item.id] = nil
            delay[item.id] = nil
            reads.removeValue(forKey: item.id)?.cancel()
            dirtyReads.remove(item.id)
            external?.cancel(item.id)
            snapshots[item.id] = nil
            withdrawApproval(item.id)
        }
        if finished || discardUnconfirmed {
            onWatchFinished?(item.id)
        }
        if finished {
            Task { await tasks.finish(item.id, status: item.phase == .verified ? .completed : .cancelled) }
        }
    }

    func start(_ binding: DesktopWatchBinding, origin: UUID,
               checkRemotelyInBackground: Bool = false) async throws -> DesktopTaskWatch {
        guard binding.valid, permitted(origin), !shuttingDown, errorMessage == nil else {
            throw DesktopRuntimeError.message("接管失败，请核对原委托、目标版本、子任务和验收条件。")
        }
        guard !archivedWorkItems.contains(DesktopSynaraWatchMCP.digest(binding.workItemID)) else {
            throw DesktopRuntimeError.message("原任务已有归档，未重复接管。")
        }
        if let existing = watches.first(where: { $0.binding.workItemID == binding.workItemID }) {
            guard existing.binding == binding, existing.originConversationID == origin,
                  existing.ownerDeviceID == deviceID, existing.active else {
                throw DesktopRuntimeError.message("原任务已有盯守记录，请先查看，不能重复接管。")
            }
            return existing
        }
        guard watches.filter({ !$0.phase.terminal }).count + starting.count < 8,
              starting.insert(binding.workItemID).inserted else {
            throw DesktopRuntimeError.message("正在接管或已达盯守上限，请查回执，勿重派。")
        }
        defer { starting.remove(binding.workItemID) }
        let watch = DesktopTaskWatch(id: UUID(), sessionID: UUID(), originConversationID: origin,
                                     ownerDeviceID: deviceID, binding: binding, deadline: clock().addingTimeInterval(86400),
                                     createdAt: clock())
        tasks.showHandoffProblem(nil)
        let checking = binding.mcpServerID != nil && checkRemotelyInBackground
        if binding.mcpServerID != nil {
            guard let external, external.canRead(binding) else {
                throw DesktopRuntimeError.message("请先发现并启用 Synara 读取工具，核对 MCP 授权。")
            }
            if !checking { snapshots[watch.id] = try await external.read(watch) }
        }
        try await register(watch)
        do {
            try Task.checkCancellation()
            guard !shuttingDown, permitted(origin) else { throw CancellationError() }
            if !checking {
                guard let receipt = receipt(watch), receipt.workItemID == binding.workItemID,
                      receipt.ownerDeviceID == deviceID else {
                    throw DesktopRuntimeError.message("接管失败，缺少本机原任务回执或已有其他负责人。未重派，请核对来源。")
                }
            }
            try save(watch)
        } catch {
            snapshots[watch.id] = nil
            await tasks.finish(watch.id, status: .cancelled)
            throw error
        }
        if checking {
            refresh(watch, event: false)
            reschedule?()
            return watch
        }
        due[watch.id] = clock()
        tick(refreshed: watch.id)
        if let errorMessage { throw DesktopRuntimeError.message(errorMessage) }
        return watches.first { $0.id == watch.id } ?? watch
    }

    enum Control: String { case pause, resume, stop, supplement }

    func control(_ action: Control, id: UUID, text: String? = nil) throws {
        guard var watch = watches.first(where: { $0.id == id }), !watch.phase.terminal,
              watch.ownerDeviceID == deviceID, !shuttingDown else {
            throw DesktopRuntimeError.message("本机没有可控制的这项盯守。")
        }
        var supersededSupplementID: UUID?
        switch action {
        case .pause:
            watch.paused = true
            watch.pausedAt = clock()
        case .resume:
            watch.paused = false
            watch.pausedAt = nil
            if watch.awaitingReceipt == nil { watch.sendFailure = nil }
        case .stop:
            watch.paused = false
            watch.pausedAt = nil
            watch.phase = .stopped
            watch.detail = "原任务未取消"
            watch.pendingNotice = nil
        case .supplement:
            guard let note = text?.trimmingCharacters(in: .whitespacesAndNewlines), (1...500).contains(note.count) else {
                throw DesktopRuntimeError.message("请补充 1–500 字。")
            }
            guard DesktopBackgroundWork.redact(note) == note else { throw DesktopRuntimeError.message("补充中含凭据，请移除后再发。") }
            supersededSupplementID = watch.supplementID
            if watch.awaitingReceipt == nil {
                watch.sendFailure = nil
            }
            watch.supplement = note
            watch.supplementID = UUID()
        }
        try save(watch)
        if let supersededSupplementID {
            if approvals[id]?.request.action == .supplement {
                withdrawApproval(id)
            }
            onSupplementSettled?(id, supersededSupplementID, false, "补充已被新内容覆盖")
        }
        if watch.active { due[id] = clock() }
        tick()
    }

    /// The same reconciliation handles registry changes, cold start, resume and timer fallback.
    func tick(event: Bool = false, refreshed: UUID? = nil) {
        guard !shuttingDown, errorMessage == nil else { return }
        let now = clock()
        if let retryBrief, retryBrief <= now {
            self.retryBrief = flushBackground?() == true ? now.addingTimeInterval(15) : nil
        }
        for old in watches where old.ownerDeviceID == deviceID && old.needsCheck {
            if let refreshed {
                guard old.id == refreshed else { continue }
            } else {
                guard event || (due[old.id] ?? .distantFuture) <= now else { continue }
                if old.active, old.binding.mcpServerID != nil, now < old.deadline, permitted(old.originConversationID) {
                    refresh(old, event: event)
                    continue
                }
            }
            do {
                var watch = old
                var next: DesktopWatchReceipt.Request?
                if old.active {
                    if now >= old.deadline {
                        watch.phase = .expired
                        watch.detail = ""
                    } else if !permitted(old.originConversationID) {
                        watch.paused = true
                    } else {
                        next = reconcile(&watch, now: now)
                    }
                }
                let changed = watch.phase != old.phase || watch.detail != old.detail
                if changed {
                    if old.revision < 0 && watch.phase == .transferred { tasks.showHandoffProblem(watch.summary) }
                    let statusOnly = [.offline, .permission, .transferred, .working, .dispatching].contains(watch.phase)
                    watch.pendingNotice = !statusOnly && next?.requiresApproval != true && next?.action != .update ? UUID() : nil
                }
                if approvals[watch.id]?.request != next { withdrawApproval(watch.id) }
                if let next, next.requiresApproval || next.action == .update {
                    try save(watch)
                    if approvals[watch.id] == nil { requestApproval(next, watch: watch) }
                } else if let next {
                    try issue(next, watch: &watch)
                } else {
                    try save(watch)
                }
                if watch.active {
                    if changed || !event || watch.binding.mcpServerID != nil {
                        let interval = changed ? 15 : min(300, (delay[watch.id] ?? 7.5) * 2)
                        delay[watch.id] = interval
                        due[watch.id] = min(watch.deadline, now.addingTimeInterval(interval))
                    }
                }
                if watch.pendingNotice != nil, !watch.paused {
                    due[watch.id] = min(due[watch.id] ?? .distantFuture, now.addingTimeInterval(15))
                    report(watch)
                }
            } catch { break }
        }
        reschedule?()
    }

    private func reconcile(_ watch: inout DesktopTaskWatch, now: Date) -> DesktopWatchReceipt.Request? {
        guard let receipt = receipt(watch), receipt.workItemID == watch.binding.workItemID else {
            watch.phase = .offline
            watch.detail = ""
            return nil
        }
        guard receipt.ownerDeviceID == deviceID else {
            watch.phase = .transferred
            watch.detail = ""
            return nil
        }
        guard receipt.revision >= watch.revision else { return nil }
        watch.revision = receipt.revision
        watch.phase = receipt.phase(for: watch.binding, now: now)
        watch.detail = ""
        watch.activeThreadStates = receipt.threads.isEmpty ? nil : receipt.threads.mapValues(\.rawValue)
        watch.evidence = receipt.evidence
        if let reason = receipt.readOnlyReason {
            watch.detail = reason
            return nil
        }
        if let owner = receipt.ownerMessageID { watch.ownerMessageID = owner }
        if watch.phase == .permission {
            watch.detail = DesktopBackgroundWork.excerpt(receipt.permissionTool ?? "请在 Synara 处理", limit: 80)
        }
        if let pending = watch.awaitingReceipt {
            guard receipt.acknowledgedRequestID == pending else {
                if watch.phase == .verified { watch.phase = .acceptance }
                if !watch.phase.terminal { watch.detail = watch.sendFailure ?? "正在核对上次操作回执" }
                return nil
            }
            if let note = watch.supplementID, pending.hasSuffix(note.uuidString) {
                watch.supplementID = nil
                onSupplementSettled?(watch.id, note, true, nil)
            }
            watch.awaitingReceipt = nil
            watch.acceptedMessageID = nil
            watch.sendFailure = nil
        }
        if let failure = watch.sendFailure { watch.detail = failure; return nil }
        guard !watch.phase.terminal, watch.phase != .permission, let request = receipt.next,
              !request.id.isEmpty, watch.issued[request.id] == nil else { return nil }
        if watch.binding.mcpServerID != nil && external?.canSend(watch.binding) != true {
            watch.detail = "发送工具未授权或未连接，仅查看进度"
            return nil
        }
        guard watch.issued.count < 12,
              request.action != .repair || watch.issued.values.filter({ $0 == .repair }).count < 2 else {
            watch.detail = "已达跟进上限"
            return nil
        }
        if request.requiresApproval || request.action == .update {
            guard watch.denied != request.id else { watch.detail = "本次操作未获批准"; return nil }
            watch.detail = "等你确认「\(request.action.title)」"
        } else {
            watch.detail = "正在核对上次操作回执"
        }
        return request
    }

    private func issue(_ request: DesktopWatchReceipt.Request, watch: inout DesktopTaskWatch) throws {
        watch.issued[request.id] = request.action
        watch.awaitingReceipt = request.id
        watch.detail = "正在核对上次操作回执"
        try save(watch) // Charge and reserve before enqueue. Unknown outcomes never replay.
        if watch.binding.mcpServerID != nil {
            let id = watch.id
            external?.send(request, watch: watch, valid: { [weak self] in
                guard let self, !shuttingDown, errorMessage == nil,
                      let current = watches.first(where: { $0.id == id }) else { return false }
                return current.active && current.awaitingReceipt == request.id &&
                    clock() < current.deadline && permitted(current.originConversationID)
            }, completion: { [weak self] result in
                guard let self, var current = watches.first(where: { $0.id == id && !$0.phase.terminal }),
                      current.awaitingReceipt == request.id else { return }
                switch result {
                case .accepted(let messageID):
                    current.acceptedMessageID = messageID
                case .notSent:
                    current.issued[request.id] = nil
                    current.awaitingReceipt = nil
                    current.sendFailure = "跟进未送达，请检查权限后暂停再恢复，重新确认"
                    if request.action == .supplement, let supID = current.supplementID {
                        onSupplementSettled?(current.id, supID, false, current.sendFailure)
                    }
                case .unknown:
                    // Keep pending confirmation state so a late receipt ACK can still confirm delivery.
                    current.sendFailure = "发送结果不明，请在 Synara 核对，未重发"
                }
                if let failure = current.sendFailure {
                    current.detail = failure
                    current.pendingNotice = UUID()
                }
                try? save(current)
                if current.active && !shuttingDown {
                    if current.sendFailure != nil { report(current) }
                    due[id] = clock()
                    tick()
                }
            })
        } else {
            source.enqueue(request, for: watch)
        }
    }

    private func requestApproval(_ request: DesktopWatchReceipt.Request, watch: DesktopTaskWatch) {
        let id = watch.id
        let call = UUID().uuidString
        let previous = withdrawing[id]
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            if approvals[id]?.call == call { withdrawing[id] = nil }
            var handedOffOrSettled = false
            defer {
                if approvals[id]?.call == call { approvals[id] = nil }
                if !handedOffOrSettled, !shuttingDown, request.action == .supplement, let supID = watch.supplementID {
                    let latest = watches.first(where: { $0.id == id })
                    let abandoned = latest == nil
                        || latest?.phase.terminal == true
                        || latest?.supplementID != supID
                        || latest?.denied == request.id
                    if abandoned && latest?.awaitingReceipt != request.id {
                        onSupplementSettled?(id, supID, false, "外发审批未完成")
                    }
                }
            }
            do {
                try Task.checkCancellation()
                var args = ["action": request.action.title, "work_item": watch.binding.workItemID,
                            "target": watch.binding.targetVersion]
                if let server = watch.binding.mcpServerID {
                    args["server_id"] = server.uuidString
                    args["thread_id"] = watch.binding.hubID
                    args["message"] = external?.instruction(request, watch: watch)
                }
                try await tasks.requestApproval(runID: id, approval: .init(id: call, name: "task_watch_action",
                    arguments: String(decoding: try JSONEncoder().encode(args), as: UTF8.self),
                    reason: (watch.binding.mcpServerID == nil ? "" : "向 Synara 发送一次跟进 · ") + request.action.title + " · " + watch.binding.targetVersion))
                guard !Task.isCancelled, approvals[id]?.call == call else {
                    return
                }
                let allowed = await tasks.awaitDecision(runID: id, toolID: call)
                guard !Task.isCancelled, !shuttingDown, approvals[id]?.call == call else { return }
                if allowed && watch.binding.mcpServerID != nil {
                    let latest = try? await external?.read(watch)
                    guard !Task.isCancelled, approvals[id]?.call == call else { return }
                    if let latest, let current = watches.first(where: { $0.id == id }), latest.revision >= current.revision {
                        snapshots[id] = latest
                    } else { snapshots[id] = nil }
                }
                guard !Task.isCancelled, !shuttingDown, approvals[id]?.call == call,
                      var current = watches.first(where: { $0.id == id && $0.active }) else { return }
                approvals[id] = nil
                defer { tick(event: true, refreshed: id) }
                guard permitted(current.originConversationID), clock() < current.deadline,
                      let receipt = receipt(current), receipt.revision >= current.revision,
                      receipt.ownerDeviceID == deviceID, receipt.workItemID == current.binding.workItemID,
                      receipt.readOnlyReason == nil, receipt.next == request,
                      !receipt.phase(for: current.binding, now: clock()).terminal,
                      receipt.phase(for: current.binding, now: clock()) != .permission,
                      request.action != .supplement || watch.supplementID == current.supplementID,
                      current.issued[request.id] == nil, current.awaitingReceipt == nil else { return }
                if allowed {
                    try issue(request, watch: &current)
                    handedOffOrSettled = true
                } else {
                    current.denied = request.id
                    let deniedSupID = request.action == .supplement ? current.supplementID : nil
                    try save(current)
                    handedOffOrSettled = true
                    if let deniedSupID {
                        onSupplementSettled?(current.id, deniedSupID, false, "本次外发补充未获批准")
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard var item = watches.first(where: { $0.id == id && $0.active }) else { return }
                item.paused = true
                item.detail = "后台审批保存失败，未派发操作。"
                try? save(item)
                reschedule?()
            }
        }
        approvals[id] = (call, request, task)
    }

    private func report(_ watch: DesktopTaskWatch) {
        let id = watch.id
        guard let deliver, delivering.insert(id).inserted else { return }
        Task {
            defer { delivering.remove(id) }
            // A newer receipt can supersede the pending summary while the chat write is in flight.
            while !shuttingDown, let latest = watches.first(where: { $0.id == id }),
                  latest.pendingNotice != nil, !latest.paused {
                let saved = await deliver(latest)
                guard var current = watches.first(where: { $0.id == id }) else { return }
                if current.pendingNotice != latest.pendingNotice { continue }
                guard saved else { return }
                current.pendingNotice = nil
                try? save(current)
                reschedule?()
                return
            }
        }
    }
}

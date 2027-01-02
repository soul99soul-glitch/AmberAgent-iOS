import CryptoKit
import Foundation
import Observation

struct DesktopInspectorRun: Identifiable {
    let id: UUID
    let title: String
    let started: Date
    let record: DesktopAgentTask?
    var token: UUID?
    var workItem: String?
    var waiting: Bool { record?.approval != nil }
    var inactiveLabel: String? {
        if record?.status == .interrupted { return "后台已中断" }
        if record?.background?.paused == true { return "后台已暂停" }
        return nil
    }

    static func ordered(_ items: [Self]) -> [Self] {
        items.sorted {
            if $0.waiting != $1.waiting { return $0.waiting }
            let delta = $0.started.timeIntervalSince($1.started)
            return delta == 0 ? $0.id.uuidString < $1.id.uuidString : delta < 0
        }
    }
}

extension DesktopWorkspace {
    var inspectorRuns: [DesktopInspectorRun] {
        var records = agentTasks.records.filter {
            $0.status == .running || $0.status == .waiting || ($0.status == .interrupted && $0.background != nil) || $0.background?.paused == true
        }
        var result = [DesktopInspectorRun]()
        for token in generatingTaskIDs {
            guard let active = activeTasks[token] else { continue }
            let match = records.firstIndex { $0.responseID == active.initialAssistantID }
            let run = match.map { records.remove(at: $0) }
            result.append(.init(id: token, title: active.title, started: active.startedAt, record: run, token: token))
        }
        for run in records {
            let work = dialogueWorkItemByConversation[run.conversationID]
            result.append(.init(id: run.id, title: run.title, started: run.createdAt, record: run, workItem: work))
        }
        return DesktopInspectorRun.ordered(result)
    }

    func submitDialogueTask(_ id: String, followup: String? = nil) throws {
        guard let macDialogue else {
            throw DesktopRuntimeError.message("跨端对话协调服务暂不可用。")
        }
        guard !macDialogue.isStoppingOrTerminal(id) else {
            throw DesktopRuntimeError.message("原跨端任务已停止或结束，无法送达。")
        }
        _ = try macDialogue.submit(deviceId: "local-mac", requestId: UUID().uuidString,
            text: followup ?? "", kind: followup == nil ? "stop" : "followup", workItemId: id)
    }

    func changeDialogueTask(_ id: String, followup: String? = nil) {
        guard let macDialogue, !macDialogue.isStoppingOrTerminal(id) else { return }
        do { try submitDialogueTask(id, followup: followup) }
        catch { errorMessage = error.localizedDescription }
    }
}

/// A structured decision prompt for a long-running task.
/// Distinct from formal tool approvals (`DesktopToolApprovalCard`), which always remain on the approval gate.
struct DesktopWorkDecisionReminder: Codable, Identifiable, Equatable, Sendable {
    enum Status: String, Codable, Equatable, Sendable {
        case pending
        case deferred
        /// User chose an answer for an external Synara MCP watch; waiting for per-action send approval & receipt confirmation.
        case pendingApproval
        case answered
    }

    let id: UUID
    let decisionKey: String
    let taskID: UUID
    var workItemID: String?
    /// Non-nil when backed by an active `ask_user` tool approval on `DesktopAgentTasks`.
    var approvalID: String?
    let question: String
    let options: [String]
    var recommendation: String?
    var rationale: String?
    /// Dependent branch paused waiting for this decision.
    var affectedPart: String?
    /// Independent work that continues running while this decision waits.
    var continuingPart: String?
    let createdAt: Date
    var status: Status = .pending
    var deferredAt: Date?
    var pendingAnswer: String?
    var pendingSupplementID: UUID?
    var pendingActorDeviceID: String?
    var answer: String?
    var answeredAt: Date?
    var answeredByDeviceID: String?

    var isPending: Bool { status == .pending }
    var isDeferred: Bool { status == .deferred }
    var isPendingApproval: Bool { status == .pendingApproval }
    var isActive: Bool { status == .pending || status == .deferred || status == .pendingApproval }
}

/// Durable deduplication record for an already-answered decision (local or cross-device).
struct DesktopAnsweredDecision: Codable, Equatable, Sendable {
    let decisionKey: String
    var taskID: UUID?
    var workItemID: String?
    var approvalID: String?
    let question: String
    let answer: String
    let answeredAt: Date
    let answeredByDeviceID: String
}

/// Persists non-blocking decision reminders, deferred states, and cross-device answered decision deduplication.
/// Uses an isolated directory (or in-memory when `directory == nil`) and never touches real user settings or keychain.
@MainActor @Observable
final class DesktopWorkDecisionStore {
    enum RaiseOutcome: Equatable {
        case created(DesktopWorkDecisionReminder)
        case alreadyActive(DesktopWorkDecisionReminder)
        case alreadyAnswered(DesktopAnsweredDecision)
    }

    private struct Snapshot: Codable {
        var schemaVersion = 1
        var reminders: [DesktopWorkDecisionReminder] = []
        var answered: [String: DesktopAnsweredDecision] = [:]
    }

    /// Internal default retention window (30 days) to prevent `decisions-v1.json` from growing unboundedly;
    /// independent of any single task's lifecycle and intentionally not exposed as a user setting.
    static let defaultAnsweredRetentionInterval: TimeInterval = 30 * 24 * 3600

    private(set) var reminders: [DesktopWorkDecisionReminder] = []
    private(set) var answered: [String: DesktopAnsweredDecision] = [:]
    /// Session-local deferred state for `ask_user`-backed approvals keyed by `approvalID`.
    private(set) var deferredApprovalIDs: Set<String> = []
    private(set) var errorMessage: String?
    /// True when reading `decisions-v1.json` failed or encountered an unsupported schema version; blocks overwriting disk.
    private(set) var persistenceBlocked = false

    private let file: URL?
    private let clock: () -> Date
    private let answeredRetentionInterval: TimeInterval

    init(
        directory: URL? = nil,
        clock: @escaping () -> Date = Date.init,
        answeredRetentionInterval: TimeInterval = DesktopWorkDecisionStore.defaultAnsweredRetentionInterval
    ) {
        self.file = directory?.appendingPathComponent("task-watch/decisions-v1.json")
        self.clock = clock
        self.answeredRetentionInterval = max(60, answeredRetentionInterval)
        loadIfPresent()
    }

    private func loadIfPresent() {
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let state = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file))
            guard state.schemaVersion == 1 else {
                persistenceBlocked = true
                errorMessage = "历史决策记录版本不受支持（v\(state.schemaVersion)），已保留原文件且暂停写入。"
                return
            }
            reminders = state.reminders.filter(\.isActive)
            answered = state.answered
            pruneExpiredAnsweredInMemory()
        } catch {
            persistenceBlocked = true
            errorMessage = "无法读取历史决策记录，已保留原文件且暂停写入。"
        }
    }

    private func persist() {
        guard let file, !persistenceBlocked else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let snapshot = Snapshot(reminders: reminders.filter(\.isActive), answered: answered)
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
            if errorMessage != nil { errorMessage = nil }
        } catch {
            errorMessage = "保存决策记录失败，请检查存储权限。"
        }
    }

    /// Computes a deterministic deduplication key across devices for a decision question.
    nonisolated static func canonicalKey(
        taskID: UUID? = nil,
        workItemID: String? = nil,
        explicitKey: String? = nil,
        question: String
    ) -> String {
        let scope = normalizedToken(workItemID) ?? taskID?.uuidString.lowercased() ?? "global"
        if let rawExplicit = normalizedToken(explicitKey) {
            return "explicit:" + digest(scope + "\n" + rawExplicit.lowercased())
        }
        let normalizedQuestion = question
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return "q:" + digest(scope + "\n" + normalizedQuestion)
    }

    nonisolated private static func normalizedToken(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated private static func digest(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func answeredDecision(forKey key: String) -> DesktopAnsweredDecision? {
        answered[key]
    }

    func answeredDecision(
        taskID: UUID? = nil,
        workItemID: String? = nil,
        explicitKey: String? = nil,
        question: String
    ) -> DesktopAnsweredDecision? {
        let exact = Self.canonicalKey(taskID: taskID, workItemID: workItemID, explicitKey: explicitKey, question: question)
        if let hit = answered[exact] { return hit }
        // Cross-device fallback: when workItemID matches (e.g. Mac taskID differs from remote workItemID), match on workItemID + question/explicitKey.
        if let workItemID = Self.normalizedToken(workItemID) {
            let byWorkItem = Self.canonicalKey(taskID: nil, workItemID: workItemID, explicitKey: explicitKey, question: question)
            if let hit = answered[byWorkItem] { return hit }
        }
        if let taskID {
            let byTask = Self.canonicalKey(taskID: taskID, workItemID: nil, explicitKey: explicitKey, question: question)
            if let hit = answered[byTask] { return hit }
        }
        return nil
    }

    @discardableResult
    func raise(
        taskID: UUID,
        workItemID: String? = nil,
        approvalID: String? = nil,
        explicitKey: String? = nil,
        question: String,
        options: [String] = [],
        recommendation: String? = nil,
        rationale: String? = nil,
        affectedPart: String? = nil,
        continuingPart: String? = nil
    ) -> RaiseOutcome {
        let fullQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanQuestion = DesktopBackgroundWork.excerpt(fullQuestion, limit: 400)
        let key = Self.canonicalKey(taskID: taskID, workItemID: workItemID, explicitKey: explicitKey, question: fullQuestion)
        if let prior = answeredDecision(taskID: taskID, workItemID: workItemID, explicitKey: explicitKey, question: fullQuestion) {
            return .alreadyAnswered(prior)
        }
        if let existingIndex = reminders.firstIndex(where: { $0.decisionKey == key && $0.isActive }) {
            // Same question is never reminded twice; refresh metadata in place without waking a deferred item.
            if let recommendation = Self.cleanOptional(recommendation, limit: 120) {
                reminders[existingIndex].recommendation = recommendation
            }
            if let rationale = Self.cleanOptional(rationale, limit: 240) {
                reminders[existingIndex].rationale = rationale
            }
            if let affected = Self.cleanOptional(affectedPart, limit: 120) {
                reminders[existingIndex].affectedPart = affected
            }
            if let continuing = Self.cleanOptional(continuingPart, limit: 160) {
                reminders[existingIndex].continuingPart = continuing
            }
            persist()
            return .alreadyActive(reminders[existingIndex])
        }

        var seen = Set<String>()
        let cleanOptions = options
            .map { DesktopBackgroundWork.excerpt($0.trimmingCharacters(in: .whitespacesAndNewlines), limit: 120) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .prefix(8)

        let reminder = DesktopWorkDecisionReminder(
            id: UUID(),
            decisionKey: key,
            taskID: taskID,
            workItemID: Self.normalizedToken(workItemID),
            approvalID: Self.normalizedToken(approvalID),
            question: cleanQuestion,
            options: Array(cleanOptions),
            recommendation: Self.cleanOptional(recommendation, limit: 120),
            rationale: Self.cleanOptional(rationale, limit: 240),
            affectedPart: Self.cleanOptional(affectedPart, limit: 120),
            continuingPart: Self.cleanOptional(continuingPart, limit: 160),
            createdAt: clock(),
            status: .pending
        )
        reminders.insert(reminder, at: 0)
        persist()
        return .created(reminder)
    }

    func deferReminder(id: UUID) {
        guard let index = reminders.firstIndex(where: { $0.id == id && $0.status == .pending }) else { return }
        reminders[index].status = .deferred
        reminders[index].deferredAt = clock()
        persist()
    }

    func reopenDeferred(id: UUID) {
        guard let index = reminders.firstIndex(where: { $0.id == id && $0.status == .deferred }) else { return }
        reminders[index].status = .pending
        reminders[index].deferredAt = nil
        persist()
    }

    func deferApproval(id: String) {
        deferredApprovalIDs.insert(id)
    }

    func reopenDeferredApproval(id: String) {
        deferredApprovalIDs.remove(id)
    }

    func isApprovalDeferred(_ id: String) -> Bool {
        deferredApprovalIDs.contains(id)
    }

    func markPendingApproval(
        id: UUID,
        answer: String,
        supplementID: UUID,
        deviceID: String
    ) {
        guard let index = reminders.firstIndex(where: { $0.id == id && $0.isActive }) else { return }
        reminders[index].status = .pendingApproval
        reminders[index].deferredAt = nil
        reminders[index].pendingAnswer = DesktopBackgroundWork.excerpt(answer.trimmingCharacters(in: .whitespacesAndNewlines), limit: 4000)
        reminders[index].pendingSupplementID = supplementID
        reminders[index].pendingActorDeviceID = deviceID
        persist()
    }

    /// Commits a pending external-watch decision to the answered dedup ledger ONLY after send approval & receipt confirmation.
    @discardableResult
    func confirmPendingApprovalDelivered(taskID: UUID, supplementID: UUID) -> DesktopAnsweredDecision? {
        guard let reminder = reminders.first(where: {
            $0.taskID == taskID && $0.status == .pendingApproval && $0.pendingSupplementID == supplementID
        }),
        let answer = reminder.pendingAnswer, !answer.isEmpty else { return nil }
        return recordAnswer(
            decisionKey: reminder.decisionKey,
            answer: answer,
            deviceID: reminder.pendingActorDeviceID ?? "local-mac",
            taskID: reminder.taskID,
            workItemID: reminder.workItemID,
            approvalID: nil,
            question: reminder.question
        )
    }

    /// Reverts a pending external-watch decision back to `.pending` when external send approval is denied or delivery fails.
    func revertPendingApproval(taskID: UUID, supplementID: UUID) {
        guard let index = reminders.firstIndex(where: {
            $0.taskID == taskID && $0.status == .pendingApproval && $0.pendingSupplementID == supplementID
        }) else { return }
        reminders[index].status = .pending
        reminders[index].pendingAnswer = nil
        reminders[index].pendingSupplementID = nil
        reminders[index].pendingActorDeviceID = nil
        persist()
    }

    @discardableResult
    func recordAnswer(
        decisionKey: String,
        answer: String,
        deviceID: String,
        taskID: UUID? = nil,
        workItemID: String? = nil,
        approvalID: String? = nil,
        question: String = ""
    ) -> DesktopAnsweredDecision {
        let cleanAnswer = DesktopBackgroundWork.excerpt(answer.trimmingCharacters(in: .whitespacesAndNewlines), limit: 4000)
        let now = clock()
        let existingReminder = reminders.first { $0.decisionKey == decisionKey }
        let fullQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedQuestion = fullQuestion.isEmpty ? (existingReminder?.question ?? "") : DesktopBackgroundWork.excerpt(fullQuestion, limit: 400)
        let hashQuestion = fullQuestion.isEmpty ? (existingReminder?.question ?? "") : fullQuestion
        let resolvedWorkItem = Self.normalizedToken(workItemID) ?? existingReminder?.workItemID
        let resolvedTaskID = taskID ?? existingReminder?.taskID
        let resolvedApprovalID = Self.normalizedToken(approvalID) ?? existingReminder?.approvalID

        let entry = DesktopAnsweredDecision(
            decisionKey: decisionKey,
            taskID: resolvedTaskID,
            workItemID: resolvedWorkItem,
            approvalID: resolvedApprovalID,
            question: resolvedQuestion,
            answer: cleanAnswer,
            answeredAt: now,
            answeredByDeviceID: deviceID
        )
        answered[decisionKey] = entry
        if let resolvedWorkItem, !hashQuestion.isEmpty {
            let workItemKey = Self.canonicalKey(taskID: nil, workItemID: resolvedWorkItem, explicitKey: nil, question: hashQuestion)
            answered[workItemKey] = entry
        }
        reminders.removeAll { $0.decisionKey == decisionKey || (resolvedApprovalID != nil && $0.approvalID == resolvedApprovalID) }
        if let resolvedApprovalID { deferredApprovalIDs.remove(resolvedApprovalID) }
        pruneExpiredAnsweredInMemory()
        persist()
        return entry
    }

    /// Mirrors an approval/ask_user resolution (local or remote device) into the answered decision dedup ledger.
    func recordApprovalResolution(
        taskID: UUID,
        workItemID: String?,
        approval: DesktopToolApproval,
        allow: Bool,
        answer: String?,
        actorDeviceID: String
    ) {
        deferredApprovalIDs.remove(approval.id)
        guard allow, let question = approval.question,
              let cleanAnswer = Self.cleanOptional(answer, limit: 4000) else { return }
        let primaryKey = Self.canonicalKey(
            taskID: taskID,
            workItemID: workItemID,
            explicitKey: question.decisionKey,
            question: question.question
        )
        _ = recordAnswer(
            decisionKey: primaryKey,
            answer: cleanAnswer,
            deviceID: actorDeviceID,
            taskID: taskID,
            workItemID: workItemID,
            approvalID: approval.id,
            question: question.question
        )
        if let explicit = question.decisionKey {
            let taskOnlyKey = Self.canonicalKey(taskID: taskID, workItemID: nil, explicitKey: explicit, question: question.question)
            if answered[taskOnlyKey] == nil {
                answered[taskOnlyKey] = answered[primaryKey]
            }
            if let workItemID = Self.normalizedToken(workItemID) {
                let workItemExplicitKey = Self.canonicalKey(taskID: nil, workItemID: workItemID, explicitKey: explicit, question: question.question)
                if answered[workItemExplicitKey] == nil {
                    answered[workItemExplicitKey] = answered[primaryKey]
                }
            }
            pruneExpiredAnsweredInMemory()
            persist()
        }
    }

    func activeReminder(for taskID: UUID, workItemID: String? = nil) -> DesktopWorkDecisionReminder? {
        if let direct = reminders.first(where: { $0.taskID == taskID && $0.isActive }) {
            return direct
        }
        if let workItemID = Self.normalizedToken(workItemID) {
            return reminders.first(where: { $0.workItemID == workItemID && $0.isActive })
        }
        return nil
    }

    func clearReminder(id: UUID) {
        let before = reminders.count
        reminders.removeAll { $0.id == id }
        if reminders.count != before { persist() }
    }

    func clearReminders(for taskID: UUID) {
        let before = reminders.count
        reminders.removeAll { $0.taskID == taskID }
        if reminders.count != before { persist() }
    }

    /// Removes persisted reminders whose originating task/watch is no longer active after restart.
    func pruneOrphanedReminders(activeTaskIDs: Set<UUID>, activeWorkItemIDs: Set<String>) {
        let before = reminders.count
        reminders.removeAll { reminder in
            if activeTaskIDs.contains(reminder.taskID) { return false }
            if let workItem = reminder.workItemID, activeWorkItemIDs.contains(workItem) { return false }
            return true
        }
        if reminders.count != before { persist() }
    }

    private func pruneExpiredAnsweredInMemory() {
        let now = clock()
        let cutoff = now.addingTimeInterval(-answeredRetentionInterval)
        answered = answered.filter { $0.value.answeredAt.timeIntervalSince(cutoff) >= 0 }
    }

    private static func cleanOptional(_ value: String?, limit: Int) -> String? {
        guard let value else { return nil }
        let trimmed = DesktopBackgroundWork.excerpt(value.trimmingCharacters(in: .whitespacesAndNewlines), limit: limit)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Unified read-only projection of a continuous/active work item for both the Work Bar above the composer
/// and the right-hand Inspector detail panel above 「委派与来信」.
/// Reuses existing task watches, background work, foreground/dialogue runs, and collaborations without inventing a new task system.
struct DesktopContinuousWorkItem: Identifiable, Equatable {
    enum Kind: String, Equatable, Sendable {
        case watch
        case background
        case foreground
        case dialogue
        case collaboration
        case standalone
    }

    struct Capabilities: Equatable, Sendable {
        let canSupplement: Bool
        let supplementPlaceholder: String
        let canPauseResume: Bool
        let canStop: Bool
        /// True when stopping only stops local watching and preserves the original task (Synara watch).
        let stopsWatchOnly: Bool
        let stopActionTitle: String
        let stopActionHelp: String
        let canTransferToBackground: Bool
        let canOpenDetail: Bool
    }

    let id: String
    let kind: Kind
    let taskID: UUID?
    let token: UUID?
    let workItemID: String?
    let collaborationRunID: UUID?
    let title: String
    let startedAt: Date
    let updatedAt: Date
    let stage: String
    /// Only non-nil when the task has an explicit, genuinely known total (e.g. recipe steps or council seats).
    /// When total is unknown, this MUST remain `nil` and no percentage is shown.
    let progressLabel: String?
    let latestProgress: String
    let executionDevice: String
    let isLocalDevice: Bool
    let blockedReason: String?
    let isPaused: Bool
    let isInterrupted: Bool
    let isWaitingApproval: Bool
    let decision: DesktopWorkDecisionReminder?
    let formalApprovalTask: DesktopAgentTask?
    let steps: [DesktopTaskStep]
    let watch: DesktopTaskWatch?
    let capabilities: Capabilities

    var isWaitingDecision: Bool { decision?.isPending == true }
    var hasDeferredDecision: Bool { decision?.isDeferred == true }
    var needsImmediateAttention: Bool { isWaitingApproval || isWaitingDecision }

    var pausedPartNote: String? {
        guard let decision, decision.isActive else { return nil }
        return decision.affectedPart
    }

    var continuingPartNote: String? {
        guard let decision, decision.isActive else { return nil }
        return decision.continuingPart
    }

    var statusPriority: Int {
        if isWaitingApproval { return 0 }
        if isWaitingDecision { return 1 }
        if blockedReason != nil && !isPaused { return 2 }
        if !isPaused && !isInterrupted { return 3 }
        if hasDeferredDecision { return 4 }
        return 5
    }
}

/// Pure projection helper that deduplicates watches, agent runs, dialogue runs, and collaborations
/// into a single ordered list so neither the work bar nor the inspector ever renders duplicate tasks.
@MainActor
enum DesktopContinuousWorkProjector {
    static func project(
        watches: [DesktopTaskWatch],
        inspectorRuns: [DesktopInspectorRun],
        agentRecords: [DesktopAgentTask],
        collaborations: [DesktopCollaborationRun],
        decisions: DesktopWorkDecisionStore,
        localDeviceName: String,
        transferableCallIDs: Set<UUID> = [],
        deviceNameResolver: (String) -> String? = { _ in nil }
    ) -> [DesktopContinuousWorkItem] {
        var items: [DesktopContinuousWorkItem] = []
        var claimedTaskIDs = Set<UUID>()
        var claimedWorkItemIDs = Set<String>()
        var claimedCollaborationIDs = Set<UUID>()

        // 1. Active Synara / Gateway Task Watches (explicitly stop-watch-only semantics)
        for watch in watches where !watch.phase.terminal {
            claimedTaskIDs.insert(watch.id)
            claimedWorkItemIDs.insert(watch.binding.workItemID)
            let record = agentRecords.first { $0.id == watch.id }
            let formalTask = (record?.approval != nil && record?.approval?.question == nil) ? record : nil
            let reminder = resolveDecision(
                taskID: watch.id,
                workItemID: watch.binding.workItemID,
                record: record,
                decisions: decisions
            )
            let startedAt = watch.createdAt ?? record?.createdAt ?? watch.deadline.addingTimeInterval(-86_400)
            let device = watchExecutionDevice(watch: watch, localDeviceName: localDeviceName, resolve: deviceNameResolver)
            let (stage, latest, blocked, progressLabel) = watchDetails(watch: watch, record: record, decision: reminder)
            let steps = watchDynamicSteps(watch: watch)

            items.append(DesktopContinuousWorkItem(
                id: "watch:\(watch.id.uuidString)",
                kind: .watch,
                taskID: watch.id,
                token: nil,
                workItemID: watch.binding.workItemID,
                collaborationRunID: nil,
                title: DesktopWorkspace.shortTaskTitle(from: watch.binding.requirement),
                startedAt: startedAt,
                updatedAt: watch.pausedAt ?? record?.updatedAt ?? watch.createdAt ?? startedAt,
                stage: stage,
                progressLabel: progressLabel,
                latestProgress: latest,
                executionDevice: device.name,
                isLocalDevice: device.isLocal,
                blockedReason: blocked,
                isPaused: watch.paused,
                isInterrupted: false,
                isWaitingApproval: formalTask != nil,
                decision: reminder,
                formalApprovalTask: formalTask,
                steps: steps,
                watch: watch,
                capabilities: .init(
                    canSupplement: true,
                    supplementPlaceholder: watch.binding.mcpServerID == nil ? "补充到这项盯守（不会重派原任务）" : "发送补充给原 Synara 委托（需逐次批准）",
                    canPauseResume: true,
                    canStop: true,
                    stopsWatchOnly: true,
                    stopActionTitle: "停止盯守",
                    stopActionHelp: "仅停止本机盯守，不取消原任务；取消原任务请在 Synara 来源端操作",
                    canTransferToBackground: false,
                    canOpenDetail: false
                )
            ))
        }

        // 2. Active Background, Foreground, and Cross-Device Dialogue Runs (from existing inspectorRuns)
        for run in inspectorRuns {
            if claimedTaskIDs.contains(run.id) { continue }
            if let workItem = run.workItem, claimedWorkItemIDs.contains(workItem) { continue }
            claimedTaskIDs.insert(run.id)
            if let workItem = run.workItem { claimedWorkItemIDs.insert(workItem) }

            let record = run.record
            let steps = record.map(DesktopTaskStep.project) ?? []
            let formalTask = (record?.approval != nil && record?.approval?.question == nil) ? record : nil
            let reminder = resolveDecision(
                taskID: record?.id ?? run.id,
                workItemID: run.workItem,
                record: record,
                decisions: decisions
            )

            let kind: DesktopContinuousWorkItem.Kind
            if record?.background != nil {
                kind = .background
            } else if run.token != nil {
                kind = .foreground
            } else if run.workItem != nil {
                kind = .dialogue
            } else {
                kind = .standalone
            }

            let isPaused = record?.background?.paused == true
            let isInterrupted = record?.status == .interrupted
            let progressLabel = explicitProgressLabel(for: record)
            let stage = runStage(run: run, steps: steps, formalTask: formalTask, decision: reminder)
            let latest = runLatestProgress(run: run, steps: steps, decision: reminder)
            let blocked = runBlockedReason(run: run, formalTask: formalTask, decision: reminder)
            let device = runExecutionDevice(kind: kind, record: record, localDeviceName: localDeviceName, resolve: deviceNameResolver)

            let canSupplement: Bool
            let supplementPlaceholder: String
            let canPauseResume: Bool
            switch kind {
            case .background:
                let work = record?.background
                canSupplement = work?.tools == true && [.running, .waiting, .interrupted].contains(record?.status ?? .cancelled)
                supplementPlaceholder = "定向补充给这项后台任务"
                canPauseResume = work != nil
            case .foreground:
                canSupplement = run.token != nil
                supplementPlaceholder = "定向补充给当前进行中的任务"
                canPauseResume = false
            case .dialogue:
                canSupplement = run.workItem != nil
                supplementPlaceholder = "向原跨端任务补充说明"
                canPauseResume = false
            default:
                canSupplement = false
                supplementPlaceholder = "补充说明"
                canPauseResume = false
            }

            items.append(DesktopContinuousWorkItem(
                id: "\(kind.rawValue):\(run.id.uuidString)",
                kind: kind,
                taskID: record?.id ?? run.id,
                token: run.token,
                workItemID: run.workItem,
                collaborationRunID: nil,
                title: run.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "持续任务" : run.title,
                startedAt: run.started,
                updatedAt: record?.updatedAt ?? run.started,
                stage: stage,
                progressLabel: progressLabel,
                latestProgress: latest,
                executionDevice: device.name,
                isLocalDevice: device.isLocal,
                blockedReason: blocked,
                isPaused: isPaused,
                isInterrupted: isInterrupted,
                isWaitingApproval: formalTask != nil,
                decision: reminder,
                formalApprovalTask: formalTask,
                steps: steps,
                watch: nil,
                capabilities: .init(
                    canSupplement: canSupplement,
                    supplementPlaceholder: supplementPlaceholder,
                    canPauseResume: canPauseResume,
                    canStop: true,
                    stopsWatchOnly: false,
                    stopActionTitle: "取消原任务",
                    stopActionHelp: "停止并取消这项执行中的原任务",
                    canTransferToBackground: run.token.map { transferableCallIDs.contains($0) } == true,
                    canOpenDetail: false
                )
            ))
        }

        // 3. Active Model Council / Sub-Agent Collaborations (merged here to avoid duplicating DesktopCollaborationProgress)
        for collab in collaborations where !collab.status.isTerminal {
            guard claimedCollaborationIDs.insert(collab.id).inserted,
                  !claimedTaskIDs.contains(collab.id) else { continue }
            let activeMember = collab.outputs.last { $0.status == .running }
            let doneCount = collab.outputs.filter { $0.status.isTerminal }.count
            let totalCount = collab.outputs.count
            let progressLabel = totalCount > 0 ? "\(doneCount)/\(totalCount) 席" : nil
            let stage: String
            let latest: String
            if collab.isCouncil {
                stage = activeMember.map { "\($0.name) 正在发言" } ?? (collab.outputs.isEmpty ? "安排席位" : "综合结论")
                latest = collab.objective
            } else {
                stage = activeMember.map { "\(DesktopPixelAgent.displayName($0.name)) 调研中" } ?? "小队出发"
                latest = activeMember?.steps.last?.tool.map { "正在\(DesktopHumanStatusPhrase.stepTitle($0))" }
                    ?? collab.objective
            }
            let steps: [DesktopTaskStep] = collab.outputs.enumerated().map { idx, out in
                let st: String = switch out.status {
                case .running: "running"
                case .completed: "done"
                case .failed: "failed"
                case .cancelled: "skipped"
                default: "pending"
                }
                return DesktopTaskStep(stepId: "c\(idx + 1)", title: out.name, status: st)
            }
            let reminder = decisions.activeReminder(for: collab.id, workItemID: nil)
            items.append(DesktopContinuousWorkItem(
                id: "collab:\(collab.id.uuidString)",
                kind: .collaboration,
                taskID: collab.id,
                token: nil,
                workItemID: nil,
                collaborationRunID: collab.id,
                title: collab.isCouncil ? "模型议会 · \(DesktopWorkspace.shortTaskTitle(from: collab.objective))" : DesktopWorkspace.shortTaskTitle(from: collab.objective),
                startedAt: collab.createdAt,
                updatedAt: collab.createdAt,
                stage: stage,
                progressLabel: progressLabel,
                latestProgress: latest,
                executionDevice: localDeviceName,
                isLocalDevice: true,
                blockedReason: nil,
                isPaused: false,
                isInterrupted: false,
                isWaitingApproval: false,
                decision: reminder,
                formalApprovalTask: nil,
                steps: steps,
                watch: nil,
                capabilities: .init(
                    canSupplement: false,
                    supplementPlaceholder: "",
                    canPauseResume: false,
                    canStop: true,
                    stopsWatchOnly: false,
                    stopActionTitle: "取消原任务",
                    stopActionHelp: "停止并取消这项协作任务",
                    canTransferToBackground: false,
                    canOpenDetail: true
                )
            ))
        }

        return items.sorted { lhs, rhs in
            if lhs.statusPriority != rhs.statusPriority { return lhs.statusPriority < rhs.statusPriority }
            let delta = lhs.startedAt.timeIntervalSince(rhs.startedAt)
            return delta == 0 ? lhs.id < rhs.id : delta < 0
        }
    }

    // MARK: - Helpers

    private static func resolveDecision(
        taskID: UUID,
        workItemID: String?,
        record: DesktopAgentTask?,
        decisions: DesktopWorkDecisionStore
    ) -> DesktopWorkDecisionReminder? {
        if let approval = record?.approval, let q = approval.question {
            let key = DesktopWorkDecisionStore.canonicalKey(
                taskID: taskID,
                workItemID: workItemID,
                explicitKey: q.decisionKey,
                question: q.question
            )
            let isDeferred = decisions.isApprovalDeferred(approval.id)
            return DesktopWorkDecisionReminder(
                id: taskID,
                decisionKey: key,
                taskID: taskID,
                workItemID: workItemID,
                approvalID: approval.id,
                question: q.question,
                options: q.options ?? [],
                recommendation: q.recommendation,
                rationale: q.rationale,
                affectedPart: q.affectedPart,
                continuingPart: q.continuingPart,
                createdAt: record?.updatedAt ?? Date(),
                status: isDeferred ? .deferred : .pending
            )
        }
        return decisions.activeReminder(for: taskID, workItemID: workItemID)
    }

    private static func explicitProgressLabel(for record: DesktopAgentTask?) -> String? {
        guard let plan = record?.recipeSteps, !plan.isEmpty else { return nil }
        let done = plan.filter { $0.status == "done" || $0.status == "skipped" }.count
        return "\(done)/\(plan.count) 步"
    }

    private static func watchExecutionDevice(
        watch: DesktopTaskWatch,
        localDeviceName: String,
        resolve: (String) -> String?
    ) -> (name: String, isLocal: Bool) {
        if watch.binding.mcpServerID != nil {
            return ("Synara · 外部协作", false)
        }
        if let resolved = resolve(watch.ownerDeviceID), !resolved.isEmpty {
            return (resolved, resolved == localDeviceName)
        }
        return (localDeviceName, true)
    }

    private static func runExecutionDevice(
        kind: DesktopContinuousWorkItem.Kind,
        record: DesktopAgentTask?,
        localDeviceName: String,
        resolve: (String) -> String?
    ) -> (name: String, isLocal: Bool) {
        if kind == .dialogue {
            return ("\(localDeviceName)（跨端执行）", true)
        }
        if let route = record?.route {
            switch route {
            case .call, .roundtrip:
                return ("\(localDeviceName)（跨端委派）", true)
            }
        }
        _ = resolve
        return (localDeviceName, true)
    }

    private static func watchDetails(
        watch: DesktopTaskWatch,
        record: DesktopAgentTask?,
        decision: DesktopWorkDecisionReminder?
    ) -> (stage: String, latest: String, blocked: String?, progressLabel: String?) {
        let stage: String
        if watch.paused {
            stage = "已暂停盯守"
        } else if record?.approval != nil, record?.approval?.question == nil {
            stage = "等待审批"
        } else if decision?.isPendingApproval == true {
            stage = "待批准发送"
        } else if decision?.isPending == true {
            stage = "等待拍板"
        } else if watch.binding.mcpServerID != nil, watch.revision < 0, watch.phase == .dispatching {
            stage = "核对原任务"
        } else {
            stage = watch.phase.rawValue
        }

        let latest: String
        if !watch.detail.isEmpty {
            latest = watch.detail
        } else if let note = watch.supplement, !note.isEmpty {
            latest = "已记录补充：\(note)"
        } else {
            latest = "目标版本 \(watch.binding.targetVersion) · 回归项：\(watch.binding.regression)"
        }

        var blocked: String? = nil
        if let approval = record?.approval, approval.question == nil {
            blocked = approval.reason.isEmpty ? "等待你批准外部跟进操作" : approval.reason
        } else if watch.paused {
            blocked = watch.detail.contains("保存失败") ? watch.detail : "本机盯守已暂停"
        } else if let failure = watch.sendFailure, !failure.isEmpty {
            blocked = failure
        } else if watch.phase == .permission {
            blocked = watch.detail.isEmpty ? "原任务正在来源端等待审批" : "来源端审批：\(watch.detail)"
        } else if watch.phase == .offline {
            blocked = "暂未读取到最新回执，等待恢复连接"
        } else if watch.phase == .failed {
            blocked = "执行或复验失败，修复后待验收"
        }

        let progressLabel: String?
        if let states = watch.activeThreadStates, !states.isEmpty {
            let allThreads = Set(watch.binding.threadIDs).union(states.keys)
            let finished = allThreads.filter { states[$0] == "finished" }.count
            progressLabel = "\(finished)/\(allThreads.count) 子线程"
        } else {
            progressLabel = nil
        }
        return (stage, latest, blocked, progressLabel)
    }

    private static func watchDynamicSteps(watch: DesktopTaskWatch) -> [DesktopTaskStep] {
        if let states = watch.activeThreadStates, !states.isEmpty {
            return watch.binding.threadIDs.enumerated().map { idx, tid in
                let raw = states[tid] ?? "pending"
                let mapped: String = switch raw {
                case "finished": "done"
                case "running": "running"
                case "permission": "waiting_approval"
                case "failed", "cancelled": "failed"
                default: "pending"
                }
                return DesktopTaskStep(stepId: "w\(idx + 1)", title: "子线程 \(tid)", status: mapped)
            }
        }
        let phaseOrder: [(DesktopTaskWatch.Phase, String)] = [
            (.dispatching, "确认派工回执"),
            (.working, "执行与跟进"),
            (.acceptance, "核验目标版本与回归")
        ]
        let currentIndex: Int = switch watch.phase {
        case .dispatching: 0
        case .working, .children, .permission, .failed, .offline: 1
        case .acceptance, .verified: 2
        default: 1
        }
        return phaseOrder.enumerated().map { idx, pair in
            let status: String
            if idx < currentIndex { status = "done" }
            else if idx == currentIndex {
                if watch.phase == .permission { status = "waiting_approval" }
                else if watch.phase == .failed { status = "failed" }
                else { status = "running" }
            } else { status = "pending" }
            return DesktopTaskStep(stepId: "wp\(idx + 1)", title: pair.1, status: status)
        }
    }

    private static func hasRealContinuingEvidence(
        run: DesktopInspectorRun,
        decision: DesktopWorkDecisionReminder
    ) -> Bool {
        guard decision.isPending,
              decision.approvalID == nil,
              let continuing = decision.continuingPart, !continuing.isEmpty else { return false }
        if let record = run.record {
            return record.status == .running && record.approval == nil && record.background?.paused != true
        }
        return run.token != nil
    }

    private static func runStage(
        run: DesktopInspectorRun,
        steps: [DesktopTaskStep],
        formalTask: DesktopAgentTask?,
        decision: DesktopWorkDecisionReminder?
    ) -> String {
        if let inactive = run.inactiveLabel { return inactive }
        if formalTask != nil { return "等待审批" }
        if let decision, decision.isPending {
            return hasRealContinuingEvidence(run: run, decision: decision) ? "局部等待拍板 · 其余推进中" : "等待拍板"
        }
        if let active = steps.last(where: { $0.status == "running" }) {
            return active.title
        }
        return DesktopHumanStatusPhrase.taskLine(phase: "running", steps: steps)
    }

    private static func runLatestProgress(
        run: DesktopInspectorRun,
        steps: [DesktopTaskStep],
        decision: DesktopWorkDecisionReminder?
    ) -> String {
        if let checkpoint = run.record?.background?.checkpoint
            .split(separator: "\n")
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .last(where: { !$0.isEmpty }) {
            return String(checkpoint.prefix(120))
        }
        if let decision, hasRealContinuingEvidence(run: run, decision: decision),
           let continuing = decision.continuingPart {
            return continuing.hasPrefix("其余") ? continuing : "其余继续：\(continuing)"
        }
        if let running = steps.last(where: { $0.status == "running" }) {
            return "正在\(running.title)"
        }
        if let done = steps.last(where: { $0.status == "done" }) {
            return "已完成「\(done.title)」，继续推进中"
        }
        if let notes = run.record?.background?.notes, let lastNote = notes.last?.text, !lastNote.isEmpty {
            return "已收到定向补充：\(String(lastNote.prefix(80)))"
        }
        return DesktopHumanStatusPhrase.taskLine(phase: run.waiting ? "waiting_approval" : "running", steps: steps)
    }

    private static func runBlockedReason(
        run: DesktopInspectorRun,
        formalTask: DesktopAgentTask?,
        decision: DesktopWorkDecisionReminder?
    ) -> String? {
        if let approval = formalTask?.approval {
            let clean = DesktopToolHumanDetailFormatter.sanitizeApprovalText(
                approval.reason,
                fallbackTitle: approval.hostSummary ?? DesktopToolHumanDetailFormatter.humanTitle(for: approval.name, arguments: approval.arguments)
            )
            return clean
        }
        if let inactive = run.inactiveLabel {
            if let err = run.record?.error, !err.isEmpty { return err }
            return inactive == "后台已暂停" ? "你已手动暂停这项任务" : "任务已中断，可点击恢复继续"
        }
        return nil
    }
}

extension DesktopWorkspace {
    /// Human-readable display name for the current Mac device.
    var localExecutionDeviceName: String {
        let name = DesktopCloudSelfStore.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "本机 Mac" : name
    }

    /// Unified, deduplicated continuous work items shown in both the Work Bar above the composer
    /// and the right-hand Inspector detail panel above 「委派与来信」.
    func continuousWorkItems(for conversationID: UUID? = nil) -> [DesktopContinuousWorkItem] {
        let targetConversation = conversationID ?? selectedID
        let watches = scheduler?.taskWatches?.watches ?? []
        let activeCollabs = collaborations.runs.filter {
            !$0.status.isTerminal &&
                (targetConversation == nil || $0.parentConversationID == targetConversation) &&
                (!$0.isCouncil || $0.id == composerRunID)
        }
        let transferable = Set(activeTasks.values.compactMap { active -> UUID? in
            transferableCall(active) != nil ? active.token : nil
        })
        let localID = cloudSelf?.connection?.deviceId
        let peers = cloudSelf?.pairedDevicesCapabilities ?? []
        return DesktopContinuousWorkProjector.project(
            watches: watches,
            inspectorRuns: inspectorRuns,
            agentRecords: agentTasks.records,
            collaborations: activeCollabs,
            decisions: workDecisions,
            localDeviceName: localExecutionDeviceName,
            transferableCallIDs: transferable,
            deviceNameResolver: { deviceID in
                if let localID, deviceID.caseInsensitiveCompare(localID) == .orderedSame {
                    return self.localExecutionDeviceName
                }
                if let peer = peers.first(where: { $0.deviceId.caseInsensitiveCompare(deviceID) == .orderedSame }) {
                    let trimmed = peer.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : trimmed
                }
                return nil
            }
        )
    }

    enum DecisionDeliveryOutcome: Equatable, Sendable {
        case delivered
        case queuedForApproval
        case alreadyResolved
    }

    /// Answers a decision reminder:
    /// - Approval-backed (`ask_user`): exclusively routes through `agentTasks.decide` and NEVER falls through to non-blocking
    ///   supplement injection when the approval was already resolved on another device.
    /// - Non-blocking reminder: delivers to the target task BEFORE marking answered so failed deliveries keep the reminder for retry.
    @discardableResult
    func answerWorkDecision(_ reminder: DesktopWorkDecisionReminder, answer: String) async throws -> DecisionDeliveryOutcome {
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DesktopRuntimeError.message("请输入决策内容。")
        }

        if let approvalID = reminder.approvalID {
            guard let task = agentTasks.records.first(where: {
                $0.id == reminder.taskID && $0.status == .waiting && $0.approval?.id == approvalID
            }) else {
                // Stale approval card (already resolved on another device or run ended): never overwrite or supplement.
                return .alreadyResolved
            }
            let applied = await agentTasks.decide(runID: task.id, toolID: approvalID, allow: true, answer: trimmed)?.value ?? false
            cloudSelf?.macCloudBridge?.scheduleTasksSnapshotPush(delaySeconds: 0.2)
            if applied {
                return .delivered
            }
            if let error = agentTasks.errorMessage, !error.isEmpty {
                throw DesktopRuntimeError.message(error)
            }
            return .alreadyResolved
        }

        // Non-blocking decision reminder: re-verify it is still active and unanswered before delivering.
        if workDecisions.answeredDecision(forKey: reminder.decisionKey) != nil
            || workDecisions.answeredDecision(
                taskID: reminder.taskID,
                workItemID: reminder.workItemID,
                explicitKey: nil,
                question: reminder.question
            ) != nil {
            workDecisions.clearReminder(id: reminder.id)
            return .alreadyResolved
        }
        guard workDecisions.reminders.contains(where: { $0.id == reminder.id && $0.isActive }) else {
            return .alreadyResolved
        }

        let item = continuousWorkItems(for: nil).first(where: {
            $0.taskID == reminder.taskID || ($0.workItemID != nil && $0.workItemID == reminder.workItemID)
        })
        let noteText = "决策确认（\(reminder.question)）：\(trimmed)"
        let actorDevice = cloudSelf?.connection?.deviceId ?? localExecutionDeviceName

        guard let item else {
            throw DesktopRuntimeError.message("目标任务已结束，决策未能送达。")
        }

        if item.kind == .watch && item.watch?.binding.mcpServerID == nil {
            throw DesktopRuntimeError.message("只读盯守暂无法将决策回传原任务，请在来源端确认或先配对 Synara 外部协作。")
        }
        guard item.capabilities.canSupplement else {
            throw DesktopRuntimeError.message("当前任务暂不支持接收补充，决策尚未送达。")
        }

        try await supplementWorkItem(item, text: noteText)

        if item.kind == .watch && item.watch?.binding.mcpServerID != nil {
            guard let watchID = item.taskID,
                  let supplementID = scheduler?.taskWatches?.watches.first(where: { $0.id == watchID })?.supplementID else {
                throw DesktopRuntimeError.message("未能记录外部盯守待批准补充，请重试。")
            }
            // Do NOT mark answered until external send approval succeeds and receipt confirms delivery.
            workDecisions.markPendingApproval(
                id: reminder.id,
                answer: trimmed,
                supplementID: supplementID,
                deviceID: actorDevice
            )
            cloudSelf?.macCloudBridge?.scheduleTasksSnapshotPush(delaySeconds: 0.2)
            return .queuedForApproval
        }

        _ = workDecisions.recordAnswer(
            decisionKey: reminder.decisionKey,
            answer: trimmed,
            deviceID: actorDevice,
            taskID: reminder.taskID,
            workItemID: reminder.workItemID,
            approvalID: nil,
            question: reminder.question
        )
        cloudSelf?.macCloudBridge?.scheduleTasksSnapshotPush(delaySeconds: 0.2)
        return .delivered
    }

    /// Prunes persisted decision reminders whose originating task/watch is no longer active after restart.
    func pruneOrphanedWorkDecisions() {
        var activeTaskIDs = Set<UUID>()
        var activeWorkItemIDs = Set<String>()
        for rec in agentTasks.records {
            let isLive = rec.status == .running
                || rec.status == .waiting
                || rec.background?.paused == true
                || (rec.status == .interrupted && rec.background != nil)
            if isLive {
                activeTaskIDs.insert(rec.id)
                if let wi = dialogueWorkItemByConversation[rec.conversationID] {
                    activeWorkItemIDs.insert(wi)
                }
            }
        }
        for token in activeTasks.keys {
            activeTaskIDs.insert(token)
        }
        for watch in scheduler?.taskWatches?.watches ?? [] where !watch.phase.terminal {
            activeTaskIDs.insert(watch.id)
            activeWorkItemIDs.insert(watch.binding.workItemID)
        }
        for collab in collaborations.runs where !collab.status.isTerminal {
            activeTaskIDs.insert(collab.id)
        }
        workDecisions.pruneOrphanedReminders(activeTaskIDs: activeTaskIDs, activeWorkItemIDs: activeWorkItemIDs)
    }

    func deferWorkDecision(_ reminder: DesktopWorkDecisionReminder) {
        if let approvalID = reminder.approvalID {
            workDecisions.deferApproval(id: approvalID)
        } else {
            workDecisions.deferReminder(id: reminder.id)
        }
        cloudSelf?.macCloudBridge?.scheduleTasksSnapshotPush(delaySeconds: 0.2)
    }

    func reopenWorkDecision(_ reminder: DesktopWorkDecisionReminder) {
        if let approvalID = reminder.approvalID {
            workDecisions.reopenDeferredApproval(id: approvalID)
        } else {
            workDecisions.reopenDeferred(id: reminder.id)
        }
    }

    func supplementWorkItem(_ item: DesktopContinuousWorkItem, text: String) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch item.kind {
        case .watch:
            guard let id = item.taskID, let service = scheduler?.taskWatches else {
                throw DesktopRuntimeError.message("后台盯守服务暂不可用。")
            }
            try service.control(.supplement, id: id, text: trimmed)
        case .background:
            guard let id = item.taskID else { throw DesktopRuntimeError.message("找不到目标后台任务。") }
            try await controlBackground(id, action: .supplement, text: trimmed)
        case .foreground:
            guard let token = item.token else {
                throw DesktopRuntimeError.message("当前任务已结束，无法补充。")
            }
            try enqueueDirectForegroundSupplement(text: trimmed, for: token)
        case .dialogue:
            guard let workItemID = item.workItemID else { throw DesktopRuntimeError.message("找不到对应的跨端工作项。") }
            try submitDialogueTask(workItemID, followup: trimmed)
        case .collaboration:
            throw DesktopRuntimeError.message("协作议会暂不支持中途文字补充。")
        case .standalone:
            throw DesktopRuntimeError.message("当前运行任务暂不支持中途文字补充。")
        }
        cloudSelf?.macCloudBridge?.scheduleTasksSnapshotPush(delaySeconds: 0.2)
    }

    func togglePauseWorkItem(_ item: DesktopContinuousWorkItem) async throws {
        switch item.kind {
        case .watch:
            guard let id = item.taskID, let service = scheduler?.taskWatches else { return }
            try service.control(item.isPaused ? .resume : .pause, id: id)
        case .background:
            guard let id = item.taskID else { return }
            try await controlBackground(id, action: (item.isPaused || item.isInterrupted) ? .resume : .pause)
        default:
            break
        }
        cloudSelf?.macCloudBridge?.scheduleTasksSnapshotPush(delaySeconds: 0.2)
    }

    func stopWorkItem(_ item: DesktopContinuousWorkItem) async throws {
        switch item.kind {
        case .watch:
            guard let id = item.taskID, let service = scheduler?.taskWatches else { return }
            try service.control(.stop, id: id)
            workDecisions.clearReminders(for: id)
        case .background:
            guard let id = item.taskID else { return }
            try await controlBackground(id, action: .stop)
            workDecisions.clearReminders(for: id)
        case .foreground:
            if let token = item.token { stopTask(token) }
            if let id = item.taskID { workDecisions.clearReminders(for: id) }
        case .dialogue:
            if let workItemID = item.workItemID { try submitDialogueTask(workItemID, followup: nil) }
            if let id = item.taskID { workDecisions.clearReminders(for: id) }
        case .collaboration:
            if let id = item.collaborationRunID { collaborations.cancel(id) }
        case .standalone:
            guard let id = item.taskID else { throw DesktopRuntimeError.message("找不到目标运行任务。") }
            agentTasks.cancel(id)
            workDecisions.clearReminders(for: id)
        }
        cloudSelf?.macCloudBridge?.scheduleTasksSnapshotPush(delaySeconds: 0.2)
    }
}

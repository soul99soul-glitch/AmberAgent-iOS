import Foundation
import Observation

enum DesktopAgentStatus: String, Codable, Sendable {
    case running, waiting, completed, failed, cancelled, interrupted, outcomeUnknown
}

struct DesktopToolApproval: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var name: String
    var arguments: String
    var reason: String
    var hostRisk: DesktopToolRiskLevel?
    var hostSummary: String?

    var metadata: DesktopToolApprovalMetadata {
        if name == DesktopMacUITools.act {
            let level: DesktopToolRiskLevel = hostRisk == .l2 ? .l2 : .l3
            return .init(riskLevel: level, targetDevice: "Mac", targetSummary: hostSummary ?? "Mac 操作",
                         diffPreview: nil, requiresLocalApproval: level == .l3)
        }
        return DesktopToolRegistry.approvalMetadata(for: name, arguments: arguments)
    }

    struct Question: Decodable, Equatable, Sendable {
        let question: String
        let options: [String]?
        let recommendation: String?
        let rationale: String?
        let decisionKey: String?
        let affectedPart: String?
        let continuingPart: String?

        private enum CodingKeys: String, CodingKey {
            case question, options, recommendation, rationale
            case decisionKey = "decision_key"
            case affectedPart = "affected_part"
            case continuingPart = "continuing_part"
        }

        static func parse(_ arguments: String) -> Self? {
            guard let raw = try? JSONDecoder().decode(Self.self, from: Data(arguments.utf8)) else { return nil }
            let question = DesktopHistoryRedaction.redact(raw.question).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !question.isEmpty else { return nil }
            var seen: Set<String> = []
            let options = (raw.options ?? []).map {
                String(DesktopHistoryRedaction.redact($0).trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
            }.filter { !$0.isEmpty && seen.insert($0).inserted }
            func clean(_ value: String?, limit: Int) -> String? {
                guard let value else { return nil }
                let trimmed = DesktopHistoryRedaction.redact(value).trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : String(trimmed.prefix(limit))
            }
            return Self(
                question: String(question.prefix(600)),
                options: Array(options.prefix(8)),
                recommendation: clean(raw.recommendation, limit: 120),
                rationale: clean(raw.rationale, limit: 240),
                decisionKey: clean(raw.decisionKey, limit: 128),
                affectedPart: clean(raw.affectedPart, limit: 120),
                continuingPart: clean(raw.continuingPart, limit: 160)
            )
        }
    }

    var question: Question? { name == "ask_user" ? Question.parse(arguments) : nil }
}

enum DesktopApprovalDecisionResult: Error, Equatable, Sendable {
    case applied, stale, busy, storageFailed
}

struct DesktopToolTransaction: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var argsDigest: String
    var effect: String
    var state: String
    var outcome: String?
    var resultPayload: String?
    var canonicalInvocation: String?
    /// Set when a run's own policy let this call through without a human; unattended runs list these afterwards.
    var autoApproved: Bool?
    /// Set to `"delegate"` when approved by the unattended delegated reviewer model.
    var approvedBy: String?
    /// Link from a pending `waiting_user` mini-run transaction back to its delegated audit entry (P2-4).
    var delegatedAuditID: UUID?
    var delegatedAuditTime: Date?
}

struct DesktopAgentTask: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var conversationID: UUID
    var title: String
    var status: DesktopAgentStatus
    var createdAt: Date
    var updatedAt: Date
    var approval: DesktopToolApproval?
    var transactions: [DesktopToolTransaction] = []
    var error: String?
    var unattended: Bool?
    var responseID: UUID?
    var route: DesktopTaskRoute?
    var recipeSteps: [DesktopTaskStep]?
    var requestDigests: [String]?
    enum ExecutionSource: String, Codable, Sendable { case chat, scheduled, delegation, recipe, background }
    var executionSource: ExecutionSource?
    var resultText: String?
    var background: DesktopBackgroundWork?

    var hasIndependentWork: Bool {
        if let executionSource { return executionSource != .chat || recipeSteps?.isEmpty == false }
        // Legacy chats can lack a response ID, even when they have many tool calls.
        return route != nil || unattended == true || recipeSteps?.isEmpty == false ||
            resultText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    fileprivate func withoutArchivedToolPayloads() -> Self {
        guard transactions.contains(where: { $0.resultPayload != nil || $0.canonicalInvocation != nil }) else { return self }
        var summary = self
        for index in summary.transactions.indices {
            summary.transactions[index].resultPayload = nil
            summary.transactions[index].canonicalInvocation = nil
        }
        return summary
    }
}

enum DesktopToolPreparation: Sendable, Equatable {
    case ready, replay(String, requiresReplan: Bool = false), blocked(String)
}

actor DesktopAgentJournal {
    private let directory: URL?
    private var records: [UUID: DesktopAgentTask] = [:]
    private var loaded = false
    private var summariesOnDisk: Set<UUID> = []
    private var interruptedDelegatedAudits: [(id: UUID, time: Date)] = []

    init(directory: URL? = nil) { self.directory = directory }

    func load() throws -> [DesktopAgentTask] {
        try ensureLoaded()
        compactFinishedRecords()
        return records.values.sorted { $0.updatedAt.timeIntervalSince($1.updatedAt) > 0 }
    }

    func consumeInterruptedDelegatedAudits() -> [(id: UUID, time: Date)] {
        let items = interruptedDelegatedAudits
        interruptedDelegatedAudits.removeAll()
        return items
    }

    private func ensureLoaded() throws {
        if !loaded {
            if let directory, FileManager.default.fileExists(atPath: directory.path) {
                for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                    where url.pathExtension == "json" {
                    var record = try JSONDecoder().decode(DesktopAgentTask.self, from: Data(contentsOf: url))
                    if record.status == .running || record.status == .waiting {
                        let uncertain = record.transactions.contains { $0.state == "started" }
                        record.status = uncertain ? .outcomeUnknown : .interrupted
                        record.approval = nil
                        record.background?.clearApprovalNotice()
                        record.error = uncertain ? "上次工具执行中断，结果需要核对；不会自动重放。" : "上次任务已中断，可以从原会话继续。"
                        for index in record.transactions.indices {
                            switch record.transactions[index].state {
                            case "started": record.transactions[index].state = "outcome_unknown"
                            // The approval prompt died with the process; the call never ran.
                            case "waiting_user":
                                record.transactions[index].state = "finished"
                                record.transactions[index].outcome = "interrupted"
                                if let auditID = record.transactions[index].delegatedAuditID,
                                   let auditTime = record.transactions[index].delegatedAuditTime {
                                    interruptedDelegatedAudits.append((auditID, auditTime))
                                }
                            default: break
                            }
                        }
                        try save(record)
                    }
                    records[record.id] = record
                }
            }
            loaded = true
        }
    }

    func value(_ id: UUID) throws -> DesktopAgentTask {
        try ensureLoaded()
        if summariesOnDisk.contains(id), let directory {
            let file = directory.appendingPathComponent(id.uuidString + ".json")
            return try JSONDecoder().decode(DesktopAgentTask.self, from: Data(contentsOf: file))
        }
        guard let value = records[id] else { throw DesktopRuntimeError.message("找不到此任务。") }
        return value
    }

    @discardableResult
    func save(_ value: DesktopAgentTask) throws -> DesktopAgentTask {
        let previous = records[value.id]
        var sanitized = value
        if var approval = sanitized.approval, approval.arguments != previous?.approval?.arguments {
            approval.arguments = DesktopMacUITools.contains(approval.name) ? "{}" : DesktopHistoryRedaction.redact(approval.arguments)
            if sanitized.background != nil {
                approval.arguments = DesktopBackgroundWork.redact(approval.arguments)
                approval.reason = DesktopBackgroundWork.redact(approval.reason)
            }
            sanitized.approval = approval
        }
        for index in sanitized.transactions.indices {
            if DesktopMacUITools.contains(sanitized.transactions[index].name) {
                sanitized.transactions[index].canonicalInvocation = nil
            }
            let earlier = previous?.transactions.indices.contains(index) == true ? previous?.transactions[index] : nil
            let transferring = previous?.background == nil && sanitized.background != nil
            let backgroundData = sanitized.background != nil || sanitized.transactions[index].name == DesktopTaskWatchTool.name
            if let payload = sanitized.transactions[index].resultPayload, transferring || payload != earlier?.resultPayload {
                sanitized.transactions[index].resultPayload = !backgroundData
                    ? DesktopHistoryRedaction.redact(payload) : DesktopBackgroundWork.redact(payload)
            }
            if let canonical = sanitized.transactions[index].canonicalInvocation, transferring || canonical != earlier?.canonicalInvocation {
                sanitized.transactions[index].canonicalInvocation = !backgroundData
                    ? DesktopHistoryRedaction.redact(canonical) : DesktopBackgroundWork.redact(canonical)
            }
        }
        if let directory {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(sanitized).write(to: directory.appendingPathComponent(value.id.uuidString + ".json"), options: .atomic)
        }
        records[value.id] = sanitized
        let wasArchived = summariesOnDisk.remove(value.id) != nil
        if loaded && sanitized.status != .running && sanitized.status != .waiting
            && (previous?.status != sanitized.status || wasArchived) {
            compactFinishedRecords()
        }
        return records[value.id] ?? sanitized
    }

    private func compactFinishedRecords() {
        guard directory != nil else { return }
        let terminal = records.values.filter { $0.status != .running && $0.status != .waiting }
            .sorted { $0.updatedAt.timeIntervalSince($1.updatedAt) > 0 }
        for record in terminal.dropFirst(50) where summariesOnDisk.insert(record.id).inserted {
            records[record.id] = record.withoutArchivedToolPayloads()
        }
    }

    func change(_ id: UUID, _ update: @Sendable (inout DesktopAgentTask) throws -> Void) throws -> DesktopAgentTask {
        var record = try value(id)
        try update(&record)
        record.updatedAt = Date()
        return try save(record)
    }

    func prepare(_ runID: UUID, callID: String, name: String, argsDigest: String, effect: String) throws -> DesktopToolPreparation {
        var record = try value(runID)
        guard record.status == .running || record.status == .waiting else { return .blocked("任务已结束，工具未执行。") }
        if let existing = record.transactions.first(where: { $0.id == callID }) {
            guard existing.name == name, existing.argsDigest == argsDigest else { return .blocked("相同call ID的工具参数发生变化，未执行。") }
            switch existing.state {
            case "finished":
                if let payload = existing.resultPayload { return .replay(payload, requiresReplan: existing.outcome == "completed_requires_replan") }
                return .blocked("此工具调用已结束，不会重放。")
            case "prepared", "waiting_user": return .ready
            default: return .blocked("此工具调用已经开始或结果未知，请核对原任务。")
            }
        }
        record.transactions.append(DesktopToolTransaction(id: callID, name: name, argsDigest: argsDigest, effect: effect, state: "prepared"))
        record.updatedAt = Date()
        if effect == "pure" || effect == "networkRead" {
            // Read-only calls still require a durable started record before dispatch.
            records[record.id] = record
        } else {
            try save(record)
        }
        return .ready
    }
}

/// Which tool calls run without a prompt. High risk is decided only by DesktopToolRegistry.isHighRisk.
enum DesktopApprovalScope { case once, conversation, global }

struct DesktopApprovalPolicy: Codable, Equatable, Sendable {
    static let background = Self(autoApproveOrdinary: false, autoApproveHighRisk: false)

    /// User-delegated background task: re-evaluates the initiating session's live execution mode on every call.
    static func inheritingSession(_ origin: UUID) -> Self {
        var policy = Self(autoApproveOrdinary: false, autoApproveHighRisk: false)
        policy.followsOriginSession = origin
        return policy
    }

    // Delegated work has no scheduling tools. Permission is re-evaluated at each call.
    var followsMacProfile: Bool? = nil
    var followsOriginSession: UUID? = nil
    var autoApproveOrdinary: Bool
    var autoApproveHighRisk: Bool
    /// When set, only these tools may auto-run; anything else still asks (and an unattended run will wait).
    var allowedTools: Set<String>?
    /// Unattended runs: approval-gated tools outside `allowedTools` are refused instead of waiting for someone.
    var deniesOutsideAllowList: Bool

    init(autoApproveOrdinary: Bool, autoApproveHighRisk: Bool, allowedTools: Set<String>? = nil, deniesOutsideAllowList: Bool = false) {
        self.autoApproveOrdinary = autoApproveOrdinary; self.autoApproveHighRisk = autoApproveHighRisk; self.allowedTools = allowedTools
        self.deniesOutsideAllowList = deniesOutsideAllowList
    }

    func denies(_ toolName: String) -> Bool {
        guard deniesOutsideAllowList, let allowedTools else { return false }
        return !allowedTools.contains(toolName)
    }

    func autoApproves(
        _ toolName: String,
        arguments: String = "{}",
        hostRisk: DesktopToolRiskLevel? = nil,
        localMacAction: Bool = false,
        mcpEffect: DesktopToolEffect? = nil
    ) -> Bool {
        if toolName == DesktopMacUITools.act || toolName == DesktopMacUITools.run {
            if hostRisk == .l3 {
                return localMacAction && autoApproveHighRisk && followsMacProfile != true && allowedTools == nil
            }
            guard hostRisk == .l2 else { return false }
            if followsMacProfile != true, let allowedTools, !allowedTools.contains(toolName) { return false }
            return autoApproveOrdinary || autoApproveHighRisk
        }
        if let allowedTools, !allowedTools.contains(toolName) { return false }
        return DesktopToolRegistry.isHighRisk(toolName, arguments: arguments, mcpEffect: mcpEffect)
            ? autoApproveHighRisk : (autoApproveOrdinary || autoApproveHighRisk)
    }
}

/// Q1 unified 3-tier trust profile, backward-compatible with `desktop.agent-auto-approve`
/// and `desktop.agent-auto-approve-high-risk`.
enum DesktopTrustProfile: String, CaseIterable, Identifiable, Codable, Sendable {
    case cautious
    case dailyAuto
    case fullAutonomy

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cautious: "逐次确认"
        case .dailyAuto: "日常自动"
        case .fullAutonomy: "完全托管"
        }
    }

    var shortDescription: String {
        switch self {
        case .cautious: "修改数据或调用外部服务前先问你"
        case .dailyAuto: "常用读取与日常操作自动放行，高风险与外发操作先问你"
        case .fullAutonomy: "包括终端、删除和外部服务在内的操作自动执行"
        }
    }

    static func resolved(autoApprove: Bool, autoApproveHighRisk: Bool) -> Self {
        if autoApproveHighRisk { return .fullAutonomy }
        if autoApprove { return .dailyAuto }
        return .cautious
    }

    var storageFlags: (autoApprove: Bool, autoApproveHighRisk: Bool) {
        switch self {
        case .cautious: (false, false)
        case .dailyAuto: (true, false)
        case .fullAutonomy: (true, true)
        }
    }
}

@MainActor @Observable
final class DesktopAgentTasks {
    static let trustProfileDefaultsKey = "desktop.agent-trust-profile"
    static let toolsEnabledDefaultsKey = "desktop.agent-tools-enabled"
    static let subagentsEnabledDefaultsKey = "desktop.agent-subagents-enabled"
    static let autoApproveDefaultsKey = "desktop.agent-auto-approve"
    static let autoApproveHighRiskDefaultsKey = "desktop.agent-auto-approve-high-risk"

    private(set) var records: [DesktopAgentTask] = []
    private static let decisionWriteError = "无法保存审批决定，工具尚未执行，请重试。"
    private(set) var errorMessage: String?
    var toolsEnabled: Bool {
        didSet { defaults.set(toolsEnabled, forKey: Self.toolsEnabledDefaultsKey) }
    }
    /// iOS parity:「日常自动」runs ordinary tools without asking;「完全托管」also runs shell,
    /// deletion and external MCP calls (unless taint-gated).
    /// Fresh installs default to `dailyAuto`; existing users' persisted preferences are NEVER silently migrated.
    var autoApprove: Bool {
        didSet {
            defaults.set(autoApprove, forKey: Self.autoApproveDefaultsKey)
            syncPersistedTrustProfile()
        }
    }
    var autoApproveHighRisk: Bool {
        didSet {
            defaults.set(autoApproveHighRisk, forKey: Self.autoApproveHighRiskDefaultsKey)
            syncPersistedTrustProfile()
        }
    }

    var trustProfile: DesktopTrustProfile {
        get { DesktopTrustProfile.resolved(autoApprove: autoApprove, autoApproveHighRisk: autoApproveHighRisk) }
        set {
            trustedConversations.removeAll()
            let flags = newValue.storageFlags
            if autoApprove != flags.autoApprove { autoApprove = flags.autoApprove }
            if autoApproveHighRisk != flags.autoApproveHighRisk { autoApproveHighRisk = flags.autoApproveHighRisk }
            defaults.set(newValue.rawValue, forKey: Self.trustProfileDefaultsKey)
        }
    }

    private func syncPersistedTrustProfile() {
        let resolved = DesktopTrustProfile.resolved(autoApprove: autoApprove, autoApproveHighRisk: autoApproveHighRisk)
        defaults.set(resolved.rawValue, forKey: Self.trustProfileDefaultsKey)
    }

    private var trustedConversations: Set<UUID> = []
    @ObservationIgnored private var backgroundWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored private var leasedNotes = Set<UUID>()
    @ObservationIgnored private var independentRuns: Set<UUID> = []

    func effectiveProfile(for owner: UUID) -> DesktopTrustProfile {
        trustedConversations.contains(owner) ? .fullAutonomy : trustProfile
    }

    func canExtendApproval(_ run: DesktopAgentTask) -> Bool {
        run.background == nil && run.approval?.name != DesktopMacUITools.act && !independentRuns.contains(run.id) && effectiveProfile(for: run.conversationID) != .fullAutonomy
    }

    func delegatedPolicy(for owner: UUID) -> DesktopApprovalPolicy {
        let flags = effectiveProfile(for: owner).storageFlags
        var policy = DesktopApprovalPolicy(autoApproveOrdinary: flags.autoApprove, autoApproveHighRisk: flags.autoApproveHighRisk,
            allowedTools: flags.autoApproveHighRisk ? nil : DesktopToolRegistry.l2ReversibleWriteTools)
        policy.followsMacProfile = true
        return policy
    }

    func sessionPolicy(for owner: UUID) -> DesktopApprovalPolicy {
        let flags = effectiveProfile(for: owner).storageFlags
        return DesktopApprovalPolicy(autoApproveOrdinary: flags.autoApprove, autoApproveHighRisk: flags.autoApproveHighRisk)
    }

    func revokeSessionTrust(for owner: UUID) {
        trustedConversations.remove(owner)
    }

    @ObservationIgnored var isOriginSessionValid: (@MainActor (UUID) -> Bool)?

    func effectivePolicy(for owner: UUID, policy: DesktopApprovalPolicy?) -> DesktopApprovalPolicy {
        if let policy {
            if let origin = policy.followsOriginSession {
                if let check = isOriginSessionValid, !check(origin) {
                    return .background
                }
                return sessionPolicy(for: origin)
            }
            return policy.followsMacProfile == true ? delegatedPolicy(for: owner) : policy
        }
        return sessionPolicy(for: owner)
    }

    var globalApprovalPolicy: DesktopApprovalPolicy {
        DesktopApprovalPolicy(autoApproveOrdinary: autoApprove || autoApproveHighRisk, autoApproveHighRisk: autoApproveHighRisk)
    }

    /// The single approval decision point. `policy` overrides the global switches (unattended runs pass their own).
    func autoApproves(_ toolName: String, arguments: String = "{}", policy: DesktopApprovalPolicy? = nil,
                      hostRisk: DesktopToolRiskLevel? = nil, localMacAction: Bool = false,
                      mcpEffect: DesktopToolEffect? = nil) -> Bool {
        (policy ?? globalApprovalPolicy).autoApproves(
            toolName, arguments: arguments, hostRisk: hostRisk, localMacAction: localMacAction, mcpEffect: mcpEffect
        )
    }

    /// Lets the model dispatch read-only sub-agents mid-conversation; needs the tool loop, so it runs through it.
    var subagentsEnabled: Bool {
        didSet { defaults.set(subagentsEnabled, forKey: Self.subagentsEnabledDefaultsKey) }
    }
    @ObservationIgnored let journal: DesktopAgentJournal
    @ObservationIgnored private let storesArchivedToolPayloads: Bool
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let notifications: DesktopNotifications?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var decisions: [UUID: [String: Bool]] = [:]
    @ObservationIgnored private var approvalAnswers: [UUID: [String: String]] = [:]
    @ObservationIgnored private var waiters: [UUID: [String: CheckedContinuation<Bool, Never>]] = [:]
    // Only an authorized call actually being dispatched can be handed off from the inspector.
    var transferableCalls: [UUID: String] = [:]
    @ObservationIgnored var handoffs: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored private var cancellations: [UUID: @MainActor () -> Void] = [:]
    @ObservationIgnored private var deciding: Set<UUID> = []
    @ObservationIgnored private var loadFailed = false
    @ObservationIgnored private var invalidated: Set<UUID> = []
    /// Conversations a scheduled task is running in → task name. Their runs notify through the scheduler
    /// (task-named result) and push approval prompts with action buttons instead of the generic notice.
    @ObservationIgnored var unattendedConversations: [UUID: String] = [:]
    /// Approval lifecycle of unattended runs, for reporting to the Mac Gateway: (conversation, approval or nil when answered).
    @ObservationIgnored var onWorkspaceRead: (@MainActor (UUID, String, String) -> Void)?
    @ObservationIgnored weak var reportingBridge: DesktopCloudMacBridge?
    func showHandoffProblem(_ reason: String?) {
        guard errorMessage == nil || errorMessage?.hasPrefix("接管未确认") == true else { return }
        errorMessage = reason.map { "接管未确认，" + DesktopBackgroundWork.excerpt($0, limit: 150) }
    }
    @ObservationIgnored var onUnattendedApproval: (@MainActor (UUID, DesktopToolApproval?) -> Void)?
    @ObservationIgnored var onUnattendedApprovalDecision: (@MainActor (UUID, String, Bool, String?) -> Void)?
    /// Fires whenever any approval or `ask_user` decision is applied (local or cross-device), for answered-decision dedup.
    /// Final Bool parameter is `isRemote` (`true` when resolved via cloud/gateway/notification rather than local Mac UI).
    @ObservationIgnored var onApprovalResolved: (@MainActor (DesktopAgentTask, DesktopToolApproval, Bool, String?, String?, Bool) -> Void)?
    /// Fires when a task reaches a terminal non-interrupted state so orphaned decision reminders can be cleared.
    @ObservationIgnored var onTaskFinished: (@MainActor (UUID, DesktopAgentStatus) -> Void)?
    /// Looks up a previously answered decision (local or cross-device) so `ask_user` never re-prompts the same question.
    @ObservationIgnored var answeredDecisionLookup: (@MainActor (_ runID: UUID, _ explicitKey: String?, _ question: String) -> String?)?

    init(
        directory: URL? = nil,
        defaults: UserDefaults = .standard,
        notifications: DesktopNotifications? = nil,
        isExistingInstall: Bool? = nil
    ) {
        self.defaults = defaults
        self.storesArchivedToolPayloads = directory != nil
        self.notifications = notifications
        toolsEnabled = defaults.bool(forKey: Self.toolsEnabledDefaultsKey)
        subagentsEnabled = defaults.bool(forKey: Self.subagentsEnabledDefaultsKey)
        if let rawProfile = defaults.string(forKey: Self.trustProfileDefaultsKey),
           let savedProfile = DesktopTrustProfile(rawValue: rawProfile) {
            let flags = savedProfile.storageFlags
            autoApprove = flags.autoApprove
            autoApproveHighRisk = flags.autoApproveHighRisk
        } else {
            let hasLegacyAgentKeys = defaults.object(forKey: Self.autoApproveDefaultsKey) != nil
                || defaults.object(forKey: Self.autoApproveHighRiskDefaultsKey) != nil
                || defaults.object(forKey: Self.toolsEnabledDefaultsKey) != nil
                || defaults.object(forKey: Self.subagentsEnabledDefaultsKey) != nil
            let hasExistingInstallMarker = isExistingInstall ?? (defaults.object(forKey: "desktop.settings.v1") != nil)
            if hasLegacyAgentKeys || hasExistingInstallMarker {
                // Existing user: strictly preserve prior preferences without silent migration.
                autoApprove = defaults.bool(forKey: Self.autoApproveDefaultsKey)
                autoApproveHighRisk = defaults.bool(forKey: Self.autoApproveHighRiskDefaultsKey)
            } else {
                // Q1: Fresh install only defaults trust profile to `dailyAuto`.
                autoApprove = true
                autoApproveHighRisk = false
                defaults.set(DesktopTrustProfile.dailyAuto.rawValue, forKey: Self.trustProfileDefaultsKey)
                defaults.set(true, forKey: Self.autoApproveDefaultsKey)
                defaults.set(false, forKey: Self.autoApproveHighRiskDefaultsKey)
            }
        }
        journal = DesktopAgentJournal(directory: directory)
        loading = Task {
            do { records = try await journal.load() }
            catch { loadFailed = true; errorMessage = "读取任务记录失败，原始文件已保留。" }
        }
    }

    func waitUntilLoaded() async { await loading?.value }

    func reconcileInterruptedDelegatedAudits(into auditStore: DesktopDelegatedApprovalAuditStore) async {
        await waitUntilLoaded()
        let items = await journal.consumeInterruptedDelegatedAudits()
        for item in items {
            await auditStore.updateFollowUp(id: item.id, at: item.time, followUp: "interrupted", executionOutcome: "not_executed")
        }
    }

    func begin(id: UUID = UUID(), conversationID: UUID, title: String, responseID: UUID? = nil, route: DesktopTaskRoute? = nil, source: DesktopAgentTask.ExecutionSource? = nil, independentPolicy: Bool = false, cancel: @escaping @MainActor () -> Void) async throws -> UUID {
        await loading?.value
        guard !loadFailed else { throw DesktopRuntimeError.message("任务记录不可读，请先修复读取问题。") }
        let record = DesktopAgentTask(id: id, conversationID: conversationID, title: String(title.prefix(100)),
            status: .running, createdAt: Date(), updatedAt: Date(), unattended: unattendedConversations[conversationID] != nil,
            responseID: responseID, route: route,
            executionSource: source ?? (route != nil ? .delegation : unattendedConversations[conversationID] != nil
                ? .scheduled : responseID == nil ? .background : .chat))
        try await journal.save(record)
        if independentPolicy { independentRuns.insert(id) }
        publish(record)
        cancellations[id] = cancel
        return id
    }

    func updateRecipeProgress(_ id: UUID, steps: [DesktopTaskStep]) {
        guard var run = records.first(where: { $0.id == id && $0.status == .running }) else { return }
        run.recipeSteps = steps
        publish(run)
    }

    func publish(_ incoming: DesktopAgentTask) {
        var record = incoming
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            if records[index].background != nil || record.background != nil {
                guard records[index].updatedAt <= record.updatedAt else { return }
            }
            if record.recipeSteps == nil, let plan = records[index].recipeSteps,
               record.transactions.count == records[index].transactions.count || plan.contains(where: { $0.status == "running" }) {
                record.recipeSteps = plan
            }
            guard records[index] != record else { return }
            records.remove(at: index)
        }
        let index = records.firstIndex { $0.updatedAt.timeIntervalSince(record.updatedAt) < 0 } ?? records.endIndex
        records.insert(record, at: index)
        if record.route != nil { reportingBridge?.reportExecution(record) }
        if storesArchivedToolPayloads && record.status != .running && record.status != .waiting {
            var finished = 0
            for position in records.indices where records[position].status != .running && records[position].status != .waiting {
                finished += 1
                if finished > 50 {
                    let summary = records[position].withoutArchivedToolPayloads()
                    if summary != records[position] { records[position] = summary }
                }
            }
        }
    }

    @ObservationIgnored private var endpointTargets: [UUID: (callID: String, target: DesktopMacUIDecision.EndpointTarget)] = [:]

    func consumeEndpointApproval(runID: UUID, callID: String, target: DesktopMacUIDecision.EndpointTarget) throws {
        guard let pending = endpointTargets[runID], pending.callID == callID,
              decision(runID: runID, toolID: callID) == true else {
            throw DesktopRuntimeError.message("接口地址审批已失效，请重新确认。")
        }
        endpointTargets[runID] = nil
        decisions[runID]?[callID] = nil
        guard pending.target == target else {
            throw DesktopRuntimeError.message("快速判断服务商或接口地址已变化，请重新确认。")
        }
    }

    func requestApproval(runID: UUID, approval: DesktopToolApproval,
                         endpointTarget: DesktopMacUIDecision.EndpointTarget? = nil) async throws {
        guard !invalidated.contains(runID) else { throw CancellationError() }
        try Task.checkCancellation()
        let record = try await journal.change(runID) {
            guard $0.status == .running, $0.approval == nil else { throw CancellationError() }
            $0.status = .waiting
            $0.approval = approval
            $0.background?.clearApprovalNotice()
        }
        guard !invalidated.contains(runID) else { throw CancellationError() }
        endpointTargets[runID] = endpointTarget.map { (approval.id, $0) }
        publish(record)
        if record.route != nil || unattendedConversations[record.conversationID] != nil {
            reportingBridge?.reportApproval(record)
        }
        if let name = unattendedConversations[record.conversationID] {
            if let notifications {
                Task { await notifications.notifyApproval(runID: runID, conversationID: record.conversationID, taskName: name, approval: approval) }
            }
            onUnattendedApproval?(record.conversationID, approval)
        }
    }

    @ObservationIgnored private var localMacDecisions: [UUID: String] = [:]
    func decidedMacUIHere(_ run: UUID, call: String) -> Bool { localMacDecisions[run] == call }
    func approvedMacUIHere(_ run: UUID, call: String) -> Bool {
        decidedMacUIHere(run, call: call) && decision(runID: run, toolID: call) == true
    }

    func decision(runID: UUID, toolID: String) -> Bool? { decisions[runID]?[toolID] }

    func answer(runID: UUID, toolID: String) -> String? { approvalAnswers[runID]?[toolID] }

    func awaitDecision(runID: UUID, toolID: String) async -> Bool {
        if invalidated.contains(runID) { return false }
        if let decision = decisions[runID]?[toolID] { return decision }
        guard !Task.isCancelled, waiters[runID]?[toolID] == nil,
              records.contains(where: { $0.id == runID && $0.approval?.id == toolID }) else { return false }
        return await withTaskCancellationHandler {
            await withCheckedContinuation {
                if Task.isCancelled { $0.resume(returning: false) }
                else { waiters[runID, default: [:]][toolID] = $0 }
            }
        } onCancel: { Task { @MainActor [weak self] in self?.waiters[runID]?.removeValue(forKey: toolID)?.resume(returning: false) } }
    }

    /// The task's value is whether this decision was the one applied (false: already answered, run gone, or unsaved).
    @discardableResult
    func decide(runID: UUID, toolID: String? = nil, allow: Bool, answer: String? = nil, scope: DesktopApprovalScope = .once) -> Task<Bool, Never>? {
        guard let approval = records.first(where: { $0.id == runID && $0.status == .waiting })?.approval,
              toolID == nil || toolID == approval.id,
              let operation = applyDecision(runID: runID, approval: approval, allow: allow, answer: answer, scope: scope) else { return nil }
        return Task { await operation.value == .applied }
    }

    private func applyDecision(
        runID: UUID, approval: DesktopToolApproval, allow: Bool, answer: String?, scope: DesktopApprovalScope = .once, fromCloud: Bool = false, localUI: Bool = true, actorDeviceID: String? = nil
    ) -> Task<DesktopApprovalDecisionResult, Never>? {
        guard !invalidated.contains(runID), cancellations[runID] != nil,
              !allow || approval.name != "ask_user" || answer?.isEmpty == false,
              deciding.insert(runID).inserted else { return nil }
        return Task {
            defer { deciding.remove(runID) }
            do {
                let record = try await journal.change(runID) {
                    guard $0.status == .waiting, $0.approval?.id == approval.id else { throw DesktopApprovalDecisionResult.stale }
                    $0.approval = nil; $0.status = .running
                    $0.background?.clearApprovalNotice()
                }
                guard cancellations[runID] != nil, !invalidated.contains(runID) else { return .stale }
                if errorMessage == Self.decisionWriteError { errorMessage = nil }
                if allow, approval.name != DesktopMacUITools.act, approval.question == nil, canExtendApproval(record) {
                    switch scope {
                    case .once: break
                    case .conversation: trustedConversations.insert(record.conversationID)
                    case .global: trustProfile = .fullAutonomy
                    }
                }
                // Only the exact call id receives this one-use decision. Another call must ask again.
                if localUI, approval.name == DesktopMacUITools.act { localMacDecisions[runID] = approval.id }
                decisions[runID, default: [:]][approval.id] = allow
                if allow, let answer { approvalAnswers[runID, default: [:]][approval.id] = answer }
                publish(record)
                notifications?.clearApproval(runID: runID)
                if !fromCloud { reportingBridge?.handleUnattendedApprovalDecision(runID: runID, toolCallId: approval.id, allow: allow, answer: answer) }
                onApprovalResolved?(record, approval, allow, answer, actorDeviceID, !localUI)
                if unattendedConversations[record.conversationID] != nil {
                    onUnattendedApproval?(record.conversationID, nil)
                    if !fromCloud { onUnattendedApprovalDecision?(runID, approval.id, allow, answer) }
                }
                waiters[runID]?.removeValue(forKey: approval.id)?.resume(returning: allow)
                return .applied
            } catch DesktopApprovalDecisionResult.stale {
                return .stale
            } catch {
                errorMessage = Self.decisionWriteError
                return .storageFailed
            }
        }
    }

    /// 「批准」/「拒绝」from a notification. Only answers the exact pending call it was sent for, and never a
    /// high-risk one (those notifications have no approve button; this guards a stale or forged response too).
    @discardableResult
    func decideFromNotification(runID: UUID, toolID: String, allow: Bool) async -> Bool {
        await resolveRemoteDecision(runID: runID, toolID: toolID, allow: allow) == .applied
    }

    func resolveRemoteDecision(
        runID: UUID,
        toolID: String,
        allow: Bool,
        answer: String? = nil,
        fromCloud: Bool = false,
        verifiedIndependentRemoteActor: Bool = false,
        verifiedGatewayApp: Bool = false,
        actorDeviceID: String? = nil
    ) async -> DesktopApprovalDecisionResult {
        await loading?.value
        guard let approval = records.first(where: { $0.id == runID && $0.status == .waiting })?.approval,
              approval.id == toolID else { return .stale }
        if allow, approval.metadata.riskLevel == .l3 {
            guard (fromCloud && verifiedIndependentRemoteActor) || (!fromCloud && verifiedGatewayApp) else { return .stale }
        }
        if deciding.contains(runID) { return .busy }
        // Waits for the decision to be written, so a remote caller's next status read already reflects it.
        return await applyDecision(runID: runID, approval: approval, allow: allow, answer: answer, fromCloud: fromCloud, localUI: false, actorDeviceID: actorDeviceID)?.value ?? .stale
    }

    // A transferred stream settles once, with its complete result, in consumeBackground.
    func finishProvider(_ id: UUID, status: DesktopAgentStatus, error: String? = nil, notify: Bool = true) async {
        await waitForHandoff(id)
        guard backgroundSession(id) == nil else { return }
        await finish(id, status: status, error: error, notify: notify)
    }

    func finish(_ runID: UUID, status: DesktopAgentStatus, error: String? = nil, result: String? = nil, delivery: String? = nil, notify: Bool = true) async {
        if status != .interrupted { invalidated.insert(runID) }
        resumeBackground(runID)
        do {
            let record = try await journal.change(runID) {
                $0.status = status
                $0.error = error
                $0.approval = nil
                if $0.background != nil {
                    $0.settleBackground(result: result, delivery: delivery)
                }
            }
            publish(record)
            notifications?.clearApproval(runID: runID)
            if notify, let notifications, record.background == nil, unattendedConversations[record.conversationID] == nil,
               status == .completed || status == .failed || status == .outcomeUnknown {
                Task { await notifications.notify(runID: runID, conversationID: record.conversationID,
                    outcome: status == .completed ? .completed : .failed) }
            }
        } catch { errorMessage = "无法保存任务终态，请保留应用并检查存储权限。" }
        waiters.removeValue(forKey: runID)?.values.forEach { $0.resume(returning: false) }
        independentRuns.remove(runID)
        cancellations[runID] = nil
        decisions[runID] = nil
        approvalAnswers[runID] = nil
        localMacDecisions[runID] = nil
        endpointTargets[runID] = nil
        if status != .interrupted {
            onTaskFinished?(runID, status)
        }
    }

    func cancel(_ runID: UUID) {
        invalidated.insert(runID)
        resumeBackground(runID)
        cancellations[runID]?()
        waiters.removeValue(forKey: runID)?.values.forEach { $0.resume(returning: false) }
    }

    func cancelAll(except preserved: Set<UUID> = []) {
        for id in Array(cancellations.keys) where !preserved.contains(id) { cancel(id) }
    }
}

extension DesktopAgentTasks {
    func waitForHandoff(_ id: UUID) async {
        if handoffs[id] != nil {
            await withCheckedContinuation { handoffs[id, default: []].append($0) }
        }
    }

    func backgroundSession(_ id: UUID) -> UUID? {
        records.first { $0.id == id && $0.background != nil }?.conversationID
    }

    func isCancelled(_ id: UUID) -> Bool { invalidated.contains(id) }

    func reopenBackground(_ id: UUID, cancel: @escaping @MainActor () -> Void) async throws {
        guard !invalidated.contains(id), cancellations[id] == nil else { throw CancellationError() }
        let record = try await journal.change(id) {
            guard let work = $0.background, !work.paused, $0.status == .interrupted else { throw CancellationError() }
            $0.status = .running
            $0.error = nil
        }
        guard !invalidated.contains(id), !Task.isCancelled else { throw CancellationError() }
        cancellations[id] = cancel
        independentRuns.insert(id)
        publish(record)
    }

    @discardableResult
    func updateBackground(_ id: UUID, _ edit: @Sendable @escaping (inout DesktopBackgroundWork) throws -> Void) async -> Bool {
        do {
            let record = try await journal.change(id) {
                guard var work = $0.background else { throw CancellationError() }
                try edit(&work)
                $0.background = work
            }
            publish(record)
            return true
        } catch { errorMessage = "后台检查点保存失败，未确认接管。"; return false }
    }

    func checkpointBackground(_ id: UUID, turns: [DesktopMessage]) async -> Bool {
        let ids = Set(turns.map(\.id))
        let txByID = Dictionary(
            (records.first(where: { $0.id == id })?.transactions ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let newSideEffectReceipts: [(prefix: String, line: String)] = turns
            .flatMap(\.tools)
            .compactMap { tool in
                guard tool.status == .complete || tool.status == .denied else { return nil }
                guard let tx = txByID[tool.id],
                      !["pure", "networkRead"].contains(tx.effect),
                      tx.name != DesktopTaskWatchTool.name else { return nil }
                let prefix = "[\(tool.id)] "
                let snippet = DesktopBackgroundWork.excerpt(tool.output, limit: 240)
                let line = "\(prefix)\(DesktopBackgroundWork.redact(tool.name)) (args:\(tx.argsDigest.prefix(12))) · \(tool.status.rawValue)\(snippet.isEmpty ? "" : " · \(snippet)")"
                return (prefix, line)
            }
        let summary = turns.suffix(10).map { turn in
            ([DesktopBackgroundWork.redact(turn.text)] + turn.tools.map {
                "\(DesktopBackgroundWork.redact($0.name)) · \($0.status.rawValue) · \(DesktopBackgroundWork.excerpt($0.output, limit: 512))"
            })
                .joined(separator: "\n")
        }.joined(separator: "\n")
        let excerpt = String(summary.suffix(8000))
        let calls = Set(turns.flatMap(\.tools).filter { $0.status == .complete || $0.status == .denied }.map(\.id))
        let saved = await updateBackground(id) {
            $0.savedCallIDs.formUnion(calls)
            $0.notes.removeAll { ids.contains($0.id) }
            $0.checkpoint = excerpt
            if !newSideEffectReceipts.isEmpty {
                var receipts = $0.sideEffectReceipts ?? []
                for item in newSideEffectReceipts where !receipts.contains(where: { $0.hasPrefix(item.prefix) }) {
                    receipts.append(item.line)
                }
                $0.sideEffectReceipts = receipts
            }
        }
        if saved { leasedNotes.subtract(ids) }
        return saved
    }

    func backgroundNotes(_ id: UUID) -> [DesktopMessage] {
        guard let state = records.first(where: { $0.id == id })?.background, !state.paused else { return [] }
        return state.notes.filter { leasedNotes.insert($0.id).inserted }
    }

    func resumeBackground(_ id: UUID) {
        for waiter in backgroundWaiters.removeValue(forKey: id) ?? [] { waiter.resume() }
    }

    func backgroundBoundary(_ id: UUID, model: Bool = false) async throws {
        await waitForHandoff(id)
        guard backgroundSession(id) != nil else { return }
        while let record = records.first(where: { $0.id == id }), let work = record.background {
            guard !Task.isCancelled, !invalidated.contains(id), work.deadline > Date(),
                  !model || (record.requestDigests?.count ?? 0) < work.maxRounds else { throw CancellationError() }
            if !work.paused { return }
            await withTaskCancellationHandler {
                await withCheckedContinuation { backgroundWaiters[id, default: []].append($0) }
            } onCancel: { Task { @MainActor [weak self] in self?.resumeBackground(id) } }
        }
        throw CancellationError()
    }
}

import Foundation
import Observation
import CryptoKit
#if !AMBER_MAC_PREVIEW && canImport(Shared)
@preconcurrency import Shared
#endif

struct AutonomyBudget: Codable, Equatable, Sendable {
    var runTokens = 64_000
    var dailyTokens = 512_000
    var seconds = 600
    var dailyRuns = 16
    var rounds = 12
    var reads = 16
    var toolCalls = 24
    var characters = 4_000
    var outputTokens = 512
    var cooldownMinutes = 15

    var intentCount = 32
    var summaryCharacters = 500
    var activeNotes = 100
    var retentionDays = 30
    var reviews = 12
    var clueItems = 32
    var clueCharacters = 8_000
    var continuationPerTurn = 2
    var continuationPerNote = 5
    var webReads = 4

    static var fields: [(key: String, title: String, path: WritableKeyPath<Self, Int>)] { [
        ("runTokens","单次 Token",\.runTokens), ("dailyTokens","每日 Token",\.dailyTokens),
        ("seconds","运行秒数",\.seconds), ("dailyRuns","每日机会",\.dailyRuns),
        ("rounds","轮数",\.rounds), ("reads","读取次数",\.reads),
        ("toolCalls","工具总次数",\.toolCalls), ("summaryCharacters","意图摘要字数",\.summaryCharacters),
        ("activeNotes","活跃笔记",\.activeNotes), ("characters","读取字数",\.characters), ("outputTokens","每轮输出 Token",\.outputTokens),
        ("cooldownMinutes","冷却分钟",\.cooldownMinutes), ("intentCount","关注数量",\.intentCount),
        ("retentionDays","关注天数",\.retentionDays), ("reviews","复评次数",\.reviews),
        ("clueItems","线索条数",\.clueItems), ("clueCharacters","线索字数",\.clueCharacters),
        ("continuationPerTurn","每轮接续条数",\.continuationPerTurn), ("continuationPerNote","单条接续回合",\.continuationPerNote),
        ("webReads","网页读取次数",\.webReads)
    ] }
    var values: [String:Int] { Dictionary(uniqueKeysWithValues: Self.fields.map { ($0.key, self[keyPath: $0.path]) }) }

    init() {}
    init(from decoder: Decoder) throws {
        self = try Self().changing([String:Int](from: decoder))
    }
    func changing(_ patch: [String:Int]) throws -> Self {
        var next = self
        guard !patch.isEmpty else { throw CocoaError(.coderInvalidValue) }
        for (name, value) in patch {
            guard let field = Self.fields.first(where: { $0.key == name }),
                  (0...Int(Int32.max)).contains(value) else { throw CocoaError(.coderInvalidValue) }
            next[keyPath: field.path] = value
        }
        return next
    }
}

struct AutonomousSource: Codable, Hashable, Sendable {
    let kind: String
    let id: String
    let conversation: UUID
    let version: String
    let role: String
    let category: String
    var device: String?

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct AutonomousIntent: Codable, Equatable, Sendable {
    enum Status: String, Codable { case pending, deferred, completed, abandoned, expired }
    var intentId = UUID().uuidString
    let identityId: String
    var origin = "self_generated"
    var scope = "local"
    var summary: String
    var sourceRefs: [AutonomousSource]
    var createdAt: Int64
    var updatedAt: Int64
    var revisitAfter: Int64?
    var scheduledRevisitAfter: Int64?
    var expiresAt: Int64
    var status: Status = .pending
    var revision: Int64 = 1
    var reviewCount = 0
    var needsReview = false
    var frozen = false
    var webTainted: Bool? = nil

    var pending: Bool { status == .pending || status == .deferred }
    mutating func close(_ newStatus: Status, now: Int64) {
        status = newStatus
        summary = ""
        sourceRefs = []
        revisitAfter = nil
        scheduledRevisitAfter = nil
        needsReview = false
        updatedAt = now
        revision += 1
    }
}

struct AutonomyBinding: Codable, Equatable {
    let identityId: String
    let owner: UUID
    let destination: String
}

enum AutonomyGrant: String, Codable, CaseIterable {
    case continuation, contact, delegation, drafts, webRead

    var title: String {
        switch self {
        case .continuation: "允许主聊自然接续工作笔记"
        case .contact: "允许在本机动态给我留言"
        case .delegation: "允许申请跨端协作（逐次确认）"
        case .drafts: "允许在本机存开发需求草稿"
        case .webRead: "允许自主运行搜索和阅读公开网页（只读）"
        }
    }
}

struct AutonomyState: Codable {
    struct Audit: Codable {
        let identityId: String
        let runId: String
        let time: Int64
        let policyVersion: Int64
        let before, after: AutonomyBudget
        var reason: String?
        var habit: Habit?
    }

    struct Habit: Codable {
        enum Action: String, Codable { case trial, correction, revert, withdraw }
        let owner: UUID
        var scene: String
        var suggestion: String
        let sources: [AutonomousSource]
        let action: Action
        var replaces: String?
        var searchYield: Double?
    }

    struct Round: Codable {
        let index: Int
        let digest: String
        let day: Int64
        var tokens: Int
        var sent = false
        var settled = false
        var reasoningUnknown = false
    }
    struct Receipt: Codable {
        let run: AutonomousRun
        let started: Int64
        var finished: Int64?
        var waitingSince: Int64?
        var waitMillis: Int64?
        var extraTools: Int?
        var webReads: Int?
        var searches: Int?
        var matchedSearches: Int?
        var searchYield: Double? {
            guard let searches, searches > 0 else { return nil }
            return Double(matchedSearches ?? 0) / Double(searches)
        }
        var reads: Int { calls.values.filter { $0 != "prepared" }.count }
        var tools: Int { reads + (extraTools ?? 0) }

        func waited(at now: Int64) -> Int64 {
            (waitMillis ?? 0) + (waitingSince.map { max(0, (finished ?? now) - $0) } ?? 0)
        }
        func runningMillis(at now: Int64) -> Int64 { max(0, (finished ?? now) - started - waited(at: now)) }
        mutating func resume(at now: Int64) {
            waitMillis = waited(at: now)
            waitingSince = nil
        }
        var result: RunResult = .blocked
        var guidance: AutonomyBudget?
        var explanation: String?
        var route: String?
        var characters: Int?
        var dailyTokens: Int?
        var dailyRuns: Int?
        var reason: String?
        var rounds = [Round]()
        var calls = [String: String]()
        var tokens: Int { rounds.reduce(0) { $0 + $1.tokens } }
    }

    var schemaVersion = 1
    var serial: Int64 = 0
    var enabled = false
    var binding: AutonomyBinding?
    var policyVersion: Int64 = 0
    var budget = AutonomyBudget()
    // Locks are written exclusively by the local settings UI. Missing keys
    // are suggestions, including for state files created by the first pilot.
    var locks: [String:Int]?
    var contactLedger: DesktopAutonomyContactGate.Ledger?
    // These optional locks concern delivered or unconfirmed messages only.
    // They never become fields in the Agent's adjustable runtime budget.
    static let contactLockLabels = ["contactCooldownMinutes": "留言最短间隔（分钟）", "dailyContacts": "每日留言上限"]
    static let suggestedContactMinutes = 30
    var contactLimits: DesktopAutonomyContactGate.Frequency {
        .init(cooldown: Double(locks?["contactCooldownMinutes"] ?? 0) * 60, dailyLimit: locks?["dailyContacts"])
    }
    var suggestedContactFrequency: DesktopAutonomyContactGate.Frequency {
        .init(cooldown: Double(Self.suggestedContactMinutes) * 60)
    }
    func validLock(_ key: String, _ value: Int) -> Bool {
        (budget.values[key] != nil || Self.contactLockLabels[key] != nil) && (0...Int(Int32.max)).contains(value)
    }
    var grants: Set<AutonomyGrant>?
    /// Opt-in unattended「代我审批」for autonomous cross-device delegation (default off).
    var delegatedApproval: Bool?
    // Separate local-inference confirmation for local-only work notes.
    var confirmedLocalChat: AutonomyBinding?
    var sharedIdentity: String?
    var seenClueDigests: [String]?
    var refused: Set<String>?
    struct PendingWork: Codable, Equatable {
        let id: UUID
        let binding: AutonomyBinding
        let device: String
        let gateway: String
        var runId: String?
        var stopRequested: Bool?
    }
    var pendingWork: PendingWork?
    var windowID: UUID?
    enum WindowReason: String, Codable { case suggested, warmup, cadence, backoff }
    var nextWindow: Int64?
    var windowReason: WindowReason?
    var warmupRemaining: Int?
    var lastUserID: String?
    var conversationWindow: Int64?
    var backoff: Int?
    var backoffLevel: Int { max(0, (backoff ?? 0) - 1) }
    var lastDispatch: Int64?
    var audit = [Audit]()
    var day: Int64 = 0
    var runs = 0
    var tokens = 0
    var opportunity: Int64 = 0
    var consumed: Int64 = 0
    var contextVersion = ""
    var activeRun: Receipt?
    var last: Receipt?
    var intents = [AutonomousIntent]()

    var lastBudget: Audit? { audit.last { $0.identityId == binding?.identityId && $0.habit == nil } }
    var habitHistory: [Audit] {
        audit.filter { $0.identityId == binding?.identityId && $0.habit?.owner == binding?.owner && $0.habit != nil }
    }
    var activeHabits: [Audit] {
        let records = habitHistory
        let removed = Set(records.compactMap { $0.habit?.replaces })
        var seen = Set<String>()
        return records.reversed().filter {
            guard let habit = $0.habit, habit.replaces == nil, !removed.contains($0.runId) else { return false }
            return seen.insert(habit.scene).inserted
        }
    }

    mutating func logHabit(_ habit: Habit, id: String, now: Int64, reason: String,
                           before: AutonomyBudget, after: AutonomyBudget) {
        guard let binding else { return }
        policyVersion += 1
        audit.append(.init(identityId: binding.identityId, runId: id, time: now, policyVersion: policyVersion,
                           before: before, after: after, reason: reason, habit: habit))
    }

    mutating func undoHabit(_ item: Audit, now: Int64, reason: String, result: String? = nil,
                            evidence: AutonomousSource? = nil) {
        guard let habit = item.habit, habit.replaces == nil,
              !habitHistory.contains(where: { $0.habit?.replaces == item.runId }) else { return }
        let entry = Habit(owner: habit.owner, scene: habit.scene, suggestion: "",
                          sources: evidence.map { [$0] } ?? [], action: result == nil ? .withdraw : .revert,
                          replaces: item.runId)
        logHabit(entry, id: result ?? UUID().uuidString, now: now, reason: reason,
                 before: item.after, after: item.before)
    }

    func topicID(_ topic: String) -> String {
        let normalized = topic.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        return AutonomousSource.digest((binding?.identityId ?? "") + ":" + normalized)
    }
    func limit(_ key: String) -> Int { locks?[key] ?? .max }
    func deadline(_ item: AutonomousIntent) -> Int64? {
        let locked = locks?["retentionDays"].map { item.createdAt + Int64($0) * 86_400_000 }
        return item.frozen ? min(item.expiresAt, locked ?? .max) : locked
    }
    func canReview(_ item: AutonomousIntent, now: Int64) -> Bool {
        item.pending && !item.frozen && item.identityId == binding?.identityId &&
            item.reviewCount < limit("reviews") && (deadline(item) ?? .max) > now
    }
    func permits(_ patch: [String:Int]) -> Bool {
        !patch.keys.contains { locks?[$0] != nil }
    }

    mutating func changeBudget(_ new: AutonomyBudget, id: String, now: Int64, reason: String? = nil) throws {
        guard let binding, (locks ?? [:]).allSatisfy({ new.values[$0.key] == budget.values[$0.key] }) else {
            throw CocoaError(.coderInvalidValue)
        }
        policyVersion += 1
        audit.append(.init(identityId: binding.identityId, runId: id, time: now,
                           policyVersion: policyVersion, before: budget, after: new, reason: reason))
        budget = new
    }

    static let dayMillis: Int64 = 86_400_000
    var cooldownMillis: Int64 { Int64(max(1, budget.cooldownMinutes)) * 60_000 }

    // Keep the model's plan separate from the trailing edge of a chat burst.
    // A user lock is applied to the actual claim, regardless of either plan.
    mutating func planWindow(now: Int64, progress: Bool, suggested: Int64? = nil) {
        guard enabled else { nextWindow = nil; return }
        windowID = UUID()
        let warming = (warmupRemaining ?? 0) > 0 && last?.run.intentId == nil
        if warming { warmupRemaining = (warmupRemaining ?? 0) - 1 }
        if let suggested, suggested > now {
            if progress {
                backoff = 0
                nextWindow = min(now + Self.dayMillis, max(now + 60_000, suggested))
            } else {
                let prior = backoff ?? 0
                let nextBackoff = min(10, prior + 1)
                backoff = nextBackoff
                let floor = prior == 0 ? (now + 60_000) : (now + min(Self.dayMillis, Int64(60_000) << (nextBackoff - 1)))
                nextWindow = min(now + Self.dayMillis, max(floor, suggested))
            }
            windowReason = .suggested
            return
        }
        let cadence = max(60_000, Self.dayMillis / Int64(max(1, budget.dailyRuns)))
        if warming && last?.result == .idle && !hasOpenIntents {
            nextWindow = now + min(cooldownMillis, cadence)
            windowReason = .warmup
            backoff = 0
            return
        }
        backoff = progress || warming || conversationWindow != nil ? 0 : min(10, (backoff ?? 0) + 1)
        nextWindow = now + min(Self.dayMillis, cadence << backoffLevel)
        windowReason = backoffLevel == 0 ? .cadence : .backoff
    }

    var hasOpenIntents: Bool {
        intents.contains { $0.pending && !$0.frozen && $0.identityId == binding?.identityId }
    }

    mutating func retire(_ reason: String?, now: Int64, result: RunResult = .blocked) {
        guard var receipt = activeRun else { return }
        // Only a request which crossed the dispatch boundary can have an unknown cost.
        if let round = receipt.rounds.last, !round.sent {
            tokens -= round.tokens
            receipt.rounds.removeLast()
            if receipt.rounds.isEmpty {
                runs -= 1
                if let i = intents.firstIndex(where: { $0.intentId == receipt.run.intentId }) {
                    intents[i].reviewCount -= 1
                }
            }
        }
        receipt.resume(at: now)
        receipt.guidance = budget
        receipt.dailyRuns = runs
        receipt.dailyTokens = tokens
        receipt.reason = reason
        receipt.finished = now
        receipt.result = result
        last = receipt
        activeRun = nil
        if result == .blocked {
            if let i = intents.firstIndex(where: { $0.intentId == receipt.run.intentId }) {
                // Keep free-wakeup cadence & backoff independent from an interrupted intent review.
                if canReview(intents[i], now: now), intents[i].revision == receipt.run.expectedRevision {
                    intents[i].revision += 1
                    intents[i].needsReview = true
                    intents[i].revisitAfter = now + cooldownMillis
                }
                if nextWindow == nil { planWindow(now: now, progress: false) }
            } else {
                planWindow(now: now, progress: false)
            }
        }
    }

    func valid(_ run: AutonomousRun, now: Int64) -> Bool {
        guard enabled, activeRun?.run == run, binding?.identityId == run.identityId,
              policyVersion == run.policyVersion, contextVersion == run.contextVersion else { return false }
        if let seconds = locks?["seconds"], let activeRun, activeRun.runningMillis(at: now) >= Int64(seconds) * 1000 { return false }
        guard let intentId = run.intentId else { return run.expectedRevision == nil }
        return intents.contains { $0.identityId == run.identityId && $0.intentId == intentId &&
            $0.revision == run.expectedRevision && $0.pending && !$0.frozen && (deadline($0) ?? .max) > now }
    }
}

extension Date {
    var autonomyMillis: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
    init(autonomyMillis: Int64) { self.init(timeIntervalSince1970: Double(autonomyMillis) / 1000) }
}

/// A single small, atomic state transaction covers both the claim and its costs.
/// Neither task snapshots nor conversation journals participate.
@MainActor @Observable final class DesktopAutonomyStore {
    private(set) var state = AutonomyState()
    private(set) var error: String?
    private let file: URL
    static let dayLength = AutonomyState.dayMillis
    @ObservationIgnored var write: (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }

    init(directory: URL, now: Int64) {
        file = directory.appendingPathComponent("autonomy/state-v1.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let value = try JSONDecoder().decode(AutonomyState.self, from: Data(contentsOf: file))
            guard value.schemaVersion == 1, value.runs >= 0, value.tokens >= 0,
                  !value.enabled || value.binding != nil,
                  (value.locks ?? [:]).allSatisfy({ value.validLock($0.key, $0.value) }),
                  value.day >= 0, value.day <= 9_007_199_254_740_991 / Self.dayLength,
                  value.serial >= 0, value.serial < Int64.max, value.policyVersion >= 0,
                  value.policyVersion < Int64.max, value.opportunity < Int64.max,
                  value.intents.allSatisfy({ $0.revision > 0 && $0.revision < Int64.max && $0.reviewCount >= 0 && $0.reviewCount < Int.max }) else { throw CocoaError(.coderInvalidValue) }
            state = value
            if value.activeRun != nil { try update { $0.retire("unknown", now: now) } }
            if state.enabled, state.nextWindow == nil, state.opportunity == state.consumed {
                try update { $0.planWindow(now: now, progress: false) }
            }
            expire(now)
        } catch { self.error = "无法读取自主运行记录，已停用并保留原文件。" }
    }

    func update(_ body: (inout AutonomyState) throws -> Void) throws {
        guard error == nil else { throw CocoaError(.fileWriteUnknown) }
        var next = state
        try body(&next)
        next.serial += 1
        do {
            let directory = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let descriptor = open(directory.path, O_RDONLY)
            guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
            defer { close(descriptor) }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileWriteUnknown) }
            if FileManager.default.fileExists(atPath: file.path) {
                let disk = try JSONDecoder().decode(AutonomyState.self, from: Data(contentsOf: file))
                guard disk.schemaVersion == 1, disk.serial == state.serial else { throw CocoaError(.fileWriteUnknown) }
            } else if state.serial != 0 { throw CocoaError(.fileWriteUnknown) }
            try write(JSONEncoder().encode(next), file)
            state = next
        } catch {
            self.error = "保存失败，本次已停用。重启后可能仍会运行，请检查存储。"
            throw error
        }
    }

    func enable(_ binding: AutonomyBinding, context: String, now: Int64, lastUserID: String = "",
                sharedIdentity: String? = nil) throws {
        try update { s in
            guard !s.enabled, s.activeRun == nil else { throw CancellationError() }
            if s.binding?.identityId != binding.identityId { s.budget = AutonomyBudget(); s.locks = nil; s.seenClueDigests = nil }
            s.nextWindow = nil
            s.windowID = UUID()
            s.windowReason = nil
            s.conversationWindow = nil
            s.lastUserID = lastUserID
            s.warmupRemaining = 2
            s.backoff = 0
            s.grants = []
            s.delegatedApproval = false
            s.confirmedLocalChat = nil
            s.sharedIdentity = sharedIdentity
            s.binding = binding
            s.policyVersion += 1
            s.enabled = true
            s.opportunity += 1
            s.contextVersion = context
        }
    }

    enum Control { case stop, disable, clear }
    func control(_ action: Control, now: Int64) throws {
        try update { s in
            let current = s.activeRun?.run.intentId
            s.consumed = s.opportunity
            s.conversationWindow = nil
            if action != .stop { s.policyVersion += 1 }
            if action != .stop || s.activeRun == nil || s.pendingWork?.runId == s.activeRun?.run.runId {
                s.pendingWork?.stopRequested = true
            }
            if action == .disable { s.enabled = false; s.grants = []; s.delegatedApproval = false; s.confirmedLocalChat = nil }
            if action == .clear { s.last = nil; s.seenClueDigests = nil; s.intents.removeAll { $0.identityId == s.binding?.identityId } }
            for i in s.intents.indices where s.intents[i].pending && !s.intents[i].frozen {
                if action == .disable {
                    s.intents[i].frozen = true
                    s.intents[i].revisitAfter = nil
                    s.intents[i].revision += 1
                } else if current == s.intents[i].intentId {
                    s.intents[i].close(.abandoned, now: now)
                }
            }
            s.retire("cancelled", now: now)
            if action == .disable { s.nextWindow = nil }
            else if s.nextWindow == nil { s.planWindow(now: now, progress: false) }
        }
    }

    func expire(_ now: Int64) {
        guard state.intents.contains(where: { $0.pending && (state.deadline($0) ?? .max) <= now }) else { return }
        try? update { s in
            for i in s.intents.indices where s.intents[i].pending && (s.deadline(s.intents[i]) ?? .max) <= now {
                s.intents[i].close(.expired, now: now)
            }
        }
    }

    func input(_ version: String, now: Int64, lastUserID: String, newConversation: Bool,
               relevantIntentIDs: Set<String> = []) throws {
        guard state.enabled, state.contextVersion != version || state.lastUserID != lastUserID || !relevantIntentIDs.isEmpty else { return }
        try update { s in
            let changed = s.contextVersion != version
            s.contextVersion = version
            if s.lastUserID != lastUserID { s.conversationWindow = nil }
            s.lastUserID = lastUserID
            guard changed || !relevantIntentIDs.isEmpty else { return }
            if changed, newConversation {
                s.backoff = 0
                if !s.hasOpenIntents {
                    s.conversationWindow = now + s.cooldownMillis
                }
            }
            for i in s.intents.indices where relevantIntentIDs.contains(s.intents[i].intentId) && s.canReview(s.intents[i], now: now) {
                if s.intents[i].scheduledRevisitAfter == nil, let existing = s.intents[i].revisitAfter, existing > now {
                    s.intents[i].scheduledRevisitAfter = existing
                }
                s.intents[i].revision += 1
                s.intents[i].needsReview = true
                s.intents[i].revisitAfter = now
            }
        }
    }

    func plan(now: Int64) -> (date: Int64?, reason: String) {
        let s = state
        guard error == nil else { return (nil, "storage_error") }
        guard s.enabled else { return (nil, "disabled") }
        guard s.activeRun == nil else { return (nil, "running") }
        for key in ["seconds", "rounds", "runTokens", "outputTokens", "dailyRuns", "dailyTokens"] where s.limit(key) == 0 {
            return (nil, "locked_" + key)
        }
        var date = s.nextWindow
        var reason = s.windowReason?.rawValue ?? "scheduled"
        if s.opportunity > s.consumed { date = now; reason = "enabled" }
        if let chat = s.conversationWindow, chat < (date ?? .max) { date = chat; reason = "conversation" }
        if let review = s.intents.filter({ s.canReview($0, now: now) }).compactMap(\.revisitAfter).min(),
           review <= (date ?? .max) { date = review; reason = "review" }
        guard var due = date else { return (nil, "unscheduled") }
        if let last = s.lastDispatch, let minutes = s.locks?["cooldownMinutes"] {
            let floor = last + Int64(minutes) * 60_000
            if floor > max(due, now) { due = floor; reason = "cooldown_lock" }
        }
        if s.runs >= s.limit("dailyRuns") || s.tokens >= s.limit("dailyTokens") {
            let tomorrow = (s.day + 1) * Self.dayLength
            if tomorrow > max(due, now) { due = tomorrow; reason = "daily_limit" }
        }
        return (max(now, due), reason)
    }

    func next(now: Int64, calendar: Calendar) -> Int64? { plan(now: now).date }

    func claim(now: Int64, calendar: Calendar) throws -> AutonomousRun? {
        guard next(now: now, calendar: calendar) == now, let binding = state.binding else { return nil }
        let item = state.intents.filter { state.canReview($0, now: now) && ($0.revisitAfter ?? .max) <= now }
            .min { ($0.revisitAfter ?? .max) < ($1.revisitAfter ?? .max) }
        let serial = state.opportunity == state.consumed ? state.opportunity + 1 : state.opportunity
        let event = item.map { "\($0.intentId):\($0.revision)" } ?? (state.windowID ?? UUID()).uuidString
        let run = AutonomousRun(identityId: binding.identityId, runId: UUID().uuidString, eventId: event,
            intentId: item?.intentId, expectedRevision: item?.revision, policyVersion: state.policyVersion,
            contextVersion: state.contextVersion)
        try update { s in
            // The transport reads the daily balance before the first reservation.
            if now / Self.dayLength > s.day {
                s.day = now / Self.dayLength
                s.tokens = 0
                s.runs = 0
            }
            if let i = s.intents.firstIndex(where: { $0.intentId == item?.intentId }) {
                s.intents[i].revisitAfter = nil
            } else {
                // Only consume the free wakeup window when actually claiming a free wakeup.
                s.opportunity = serial
                s.consumed = serial
                s.nextWindow = nil
                s.windowReason = nil
                s.conversationWindow = nil
                s.windowID = nil
            }
            s.activeRun = .init(run: run, started: now)
        }
        return run
    }

    func reserve(_ run: AutonomousRun, index: Int, digest: String, now: Int64) throws {
        try update { s in
            guard s.valid(run, now: now), let receipt = s.activeRun,
                  index == receipt.rounds.count + 1, index <= s.limit("rounds"),
                  receipt.rounds.last?.sent != false, !digest.isEmpty else { throw CancellationError() }
            if receipt.rounds.isEmpty {
                if now / Self.dayLength > s.day {
                    s.day = now / Self.dayLength
                    s.runs = 0
                    s.tokens = 0
                }
                guard s.runs < s.limit("dailyRuns") else { throw CancellationError() }
                s.runs += 1
                if let i = s.intents.firstIndex(where: { $0.intentId == run.intentId }) {
                    s.intents[i].reviewCount += 1
                }
            }
            // The snapshot contains digests only. Reconcile this provisional
            // hold with the final wire estimate atomically before dispatch.
            let amount = min(max(1, s.budget.runTokens), s.limit("runTokens") - receipt.tokens,
                             s.limit("dailyTokens") - s.tokens)
            guard amount > 0 else { throw CancellationError() }
            s.activeRun?.rounds.append(.init(index: index, digest: digest, day: s.day, tokens: amount))
            s.tokens += amount
        }
    }

    func dispatch(_ run: AutonomousRun, digest: String, upperBound: Int, now: Int64) throws {
        try update { s in
            guard s.valid(run, now: now), var round = s.activeRun?.rounds.last,
                  !round.sent, round.digest == digest, upperBound > 0,
                  (s.activeRun?.tokens ?? 0) - round.tokens + upperBound <= s.limit("runTokens"),
                  s.tokens - round.tokens + upperBound <= s.limit("dailyTokens") else { throw CancellationError() }
            s.tokens -= round.tokens - upperBound
            round.tokens = upperBound
            round.sent = true
            s.activeRun?.rounds[round.index - 1] = round
            s.lastDispatch = now
        }
    }

    func settle(_ run: AutonomousRun, index: Int, usage: Int?, reasoning: Bool) throws {
        guard let usage, usage > 0, index > 0 else { return }
        let active = state.activeRun?.run == run
        guard var receipt = active ? state.activeRun : state.last, receipt.run == run,
              receipt.rounds.count >= index else { return }
        let round = receipt.rounds[index - 1]
        guard round.sent, !round.settled else { return }
        receipt.rounds[index - 1].settled = true
        receipt.rounds[index - 1].reasoningUnknown = reasoning
        receipt.rounds[index - 1].tokens = usage
        try update { s in
            if s.day == round.day { s.tokens += usage - round.tokens }
            if active { s.activeRun = receipt } else { s.last = receipt }
        }
    }

    func finish(_ run: AutonomousRun, decision: AutonomousDecision, refs: [AutonomousSource], now: Int64,
                feedback: [AutonomousSource] = [], seenClues: [String] = [], ignoreBudgetChange: Bool = false,
                activeClueDigests: Set<String>? = nil, webTainted: Bool = false) throws {
        try update { s in
            guard s.valid(run, now: now), (decision.revisitAfter ?? .max) > now, s.activeRun?.rounds.last?.sent == true,
                  (s.activeRun?.tokens ?? 0) <= s.limit("runTokens"), s.tokens <= s.limit("dailyTokens") else { throw CancellationError() }
            if decision.operation == "defer" || decision.operation == "create" {
                guard (decision.summary?.count ?? 0) <= s.limit("summaryCharacters") else { throw CancellationError() }
            }
            var progress = false
            if let i = s.intents.firstIndex(where: { $0.intentId == run.intentId }) {
                progress = !Set(refs).subtracting(s.intents[i].sourceRefs).isEmpty
                switch decision.operation {
                case "complete": s.intents[i].close(.completed, now: now)
                case "abandon": s.intents[i].close(.abandoned, now: now)
                case "defer", "device_status", "video.watch", nil:
                    guard decision.result != .blocked else { break }
                    if decision.operation == "defer" {
                        s.intents[i].status = .deferred
                        if let summary = decision.summary { s.intents[i].summary = summary }
                        s.intents[i].sourceRefs = refs
                        s.intents[i].revisitAfter = decision.revisitAfter
                        s.intents[i].scheduledRevisitAfter = decision.revisitAfter
                        if progress, s.locks?["retentionDays"] == nil {
                            s.intents[i].expiresAt = now + Int64(s.budget.retentionDays) * Self.dayLength
                        }
                    } else if decision.result == .idle, let scheduled = s.intents[i].scheduledRevisitAfter, scheduled > now {
                        // Early review returned idle: restore original scheduled review date.
                        s.intents[i].revisitAfter = scheduled
                    }
                    if webTainted { s.intents[i].webTainted = true }
                    s.intents[i].revision += 1
                    s.intents[i].updatedAt = now
                    s.intents[i].needsReview = false
                default: break
                }
            } else if decision.operation == "create", let summary = decision.summary {
                s.intents.removeAll { !$0.pending && $0.identityId == run.identityId }
                let topic = summary.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if let i = s.intents.firstIndex(where: { !$0.frozen && $0.identityId == run.identityId &&
                    $0.summary.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == topic && Set($0.sourceRefs) == Set(refs) }) {
                    if webTainted { s.intents[i].webTainted = true }
                    s.intents[i].revision += 1
                    s.intents[i].updatedAt = now
                    s.intents[i].revisitAfter = decision.revisitAfter
                    s.intents[i].scheduledRevisitAfter = decision.revisitAfter
                } else {
                    progress = true
                    guard s.intents.filter({ $0.identityId == run.identityId }).count < s.limit("intentCount"),
                          s.limit("retentionDays") > 0 else { throw CocoaError(.coderInvalidValue) }
                    s.intents.append(.init(identityId: run.identityId, summary: summary, sourceRefs: refs,
                        createdAt: now, updatedAt: now, revisitAfter: decision.revisitAfter,
                        scheduledRevisitAfter: decision.revisitAfter, expiresAt: now + Int64(s.budget.retentionDays) * Self.dayLength,
                        webTainted: webTainted ? true : nil))
                }
            }
            if decision.result != .contact, let key = decision.topic ?? decision.summary, s.refused?.contains(s.topicID(key)) == true {
                throw CancellationError()
            }
            s.activeRun?.explanation = decision.reason ?? "模型未给出理由。"
            if let trial = decision.trial {
                guard let owner = s.binding?.owner, feedback.count == trial.sourceRefs.count,
                      Set(feedback.map(\.id)).count == feedback.count,
                      feedback.allSatisfy({ $0.conversation == owner && $0.device == nil && $0.role == "user" && $0.kind == "history" }),
                      !s.activeHabits.contains(where: { $0.habit?.scene == trial.scene && $0.habit?.action == .correction }),
                      !s.habitHistory.contains(where: { record in
                          record.habit?.scene == trial.scene && record.habit?.sources.contains(where: feedback.contains) == true
                      }), s.permits(trial.resources ?? [:]) else { throw CancellationError() }
                let advice = try trial.resources.map { try s.budget.changing($0) } ?? s.budget
                let habit = AutonomyState.Habit(owner: owner, scene: trial.scene, suggestion: trial.suggestion,
                    sources: feedback, action: .trial,
                    searchYield: trial.measureSearch == true ? s.activeRun?.searchYield : nil)
                s.logHabit(habit, id: run.runId, now: now, reason: "依据本人反馈按场景试用。", before: s.budget, after: advice)
            } else if let id = decision.appliedTrial,
                      let trial = s.activeHabits.first(where: { $0.runId == id }),
                      let previous = trial.habit?.searchYield, let actual = s.activeRun?.searchYield, actual <= previous {
                s.undoHabit(trial, now: now, reason: "同场景实际检索命中率未改善，已恢复原建议。", result: run.runId)
            }
            s.retire(decision.result == .blocked ? "model" : nil, now: now, result: decision.result)
            if !ignoreBudgetChange, let patch = decision.budgetChange {
                guard s.permits(patch) else { throw CocoaError(.coderInvalidValue) }
                try s.changeBudget(s.budget.changing(patch), id: run.runId, now: now, reason: decision.reason)
            }
            if decision.result != .blocked {
                if !seenClues.isEmpty || activeClueDigests != nil {
                    var seen = s.seenClueDigests ?? []
                    for digest in seenClues where !digest.isEmpty && !seen.contains(digest) {
                        seen.append(digest)
                    }
                    if let active = activeClueDigests {
                        // Prune only digests no longer present in the eligible snapshot, preventing static-history wrap-around.
                        seen.removeAll { !active.contains($0) }
                    } else if seen.count > 4096 {
                        seen.removeFirst(seen.count - 4096)
                    }
                    s.seenClueDigests = seen
                }
                let advanced = progress || [.note, .later, .contact, .proposal, .delegate].contains(decision.result)
                    || decision.operation == "complete" || decision.operation == "abandon"
                // Free wakeup cadence (1m–24h) is planned independently: an intent review does not overwrite
                // an existing free wakeup window or backoff unless the model explicitly schedules nextOpportunityAt.
                if run.intentId == nil || decision.nextOpportunityAt != nil || s.nextWindow == nil {
                    s.planWindow(now: now, progress: advanced, suggested: decision.nextOpportunityAt)
                }
            }
        }
    }
}

#if !AMBER_MAC_PREVIEW && canImport(Shared)
@MainActor final class DesktopAutonomyLedger: IOSAgentRunLedgering {
    let session: DesktopAutonomySession
    let model: String
    let provider: UUID
    private(set) var snapshot: IOSRunRequestSnapshot?

    init(_ session: DesktopAutonomySession, model: String, provider: UUID) {
        self.session = session
        self.model = model
        self.provider = provider
    }

    func recordRequestSnapshot(runId: String, snapshot: IOSRunRequestSnapshot) async -> Bool {
        guard runId == session.run.runId, UUID(uuidString: snapshot.providerId) == provider, snapshot.modelId == model,
              !snapshot.requestDigest.isEmpty, Set(snapshot.toolNames) == session.exposedNames,
              snapshot.roundIndex + session.offset == session.round + 1 else { return false }
        do {
            try await session.check()
            try session.store.reserve(session.run, index: session.round + 1, digest: snapshot.requestDigest, now: session.now)
            self.snapshot = snapshot
            session.round += 1
            return true
        } catch { return false }
    }

    private func record(_ runID: String, _ id: String, _ name: String?, from: String?, to: String) -> Bool {
        guard session.current, session.run.runId == runID, !id.isEmpty,
              name.map(session.names.contains) ?? true else { return false }
        let key = AutonomousSource.digest(id)
        do {
            try session.store.update { state in
                guard state.activeRun?.calls[key] == from else { throw CancellationError() }
                state.activeRun?.calls[key] = to
            }
            return true
        } catch { return false }
    }

    func recordToolCallPrepared(runId: String, toolCallId: String, toolName: String, argsDigest: String,
                                effectClass: IOSToolEffectClass) async -> IOSToolTransactionPreparation {
        record(runId, toolCallId, toolName, from: nil, to: "prepared") ? .ready : .blocked(reason: "blocked")
    }

    func recordToolCallStarted(runId: String, toolCallId: String, toolName: String, argsDigest: String,
                               effectClass: IOSToolEffectClass) async -> Bool {
        record(runId, toolCallId, toolName, from: "prepared", to: "started")
    }

    func recordToolCallFinished(runId: String, toolCallId: String, outcome: String) async -> Bool {
        record(runId, toolCallId, nil, from: "started", to: "finished")
    }

    func recordToolCallFinished(runId: String, toolCallId: String, outcome: String, artifactId: String?,
        artifactVersion: String?, outcomeKind: String?, errorCode: String?, sourceRef: String?) async -> Bool {
        await recordToolCallFinished(runId: runId, toolCallId: toolCallId, outcome: outcome)
    }

    func recordApprovalDenied(runId: String, toolCallId: String, toolName: String, reason: String, capabilityId: String?) async {
        session.denied = true
    }
}
#endif

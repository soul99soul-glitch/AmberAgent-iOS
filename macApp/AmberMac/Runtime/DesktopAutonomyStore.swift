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

    static var fields: [(key: String, title: String, path: WritableKeyPath<Self, Int>)] { [
        ("runTokens","单次 Token",\.runTokens), ("dailyTokens","每日 Token",\.dailyTokens),
        ("seconds","运行秒数",\.seconds), ("dailyRuns","每日机会",\.dailyRuns),
        ("rounds","轮数",\.rounds), ("reads","读取次数",\.reads),
        ("toolCalls","工具总次数",\.toolCalls), ("summaryCharacters","意图摘要字数",\.summaryCharacters),
        ("activeNotes","活跃笔记",\.activeNotes), ("characters","读取字数",\.characters), ("outputTokens","每轮输出 Token",\.outputTokens),
        ("cooldownMinutes","冷却分钟",\.cooldownMinutes), ("intentCount","关注数量",\.intentCount),
        ("retentionDays","关注天数",\.retentionDays), ("reviews","复评次数",\.reviews)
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
    let createdAt: Int64
    var updatedAt: Int64
    var revisitAfter: Int64?
    var expiresAt: Int64
    var status: Status = .pending
    var revision: Int64 = 1
    var reviewCount = 0
    var needsReview = false
    var frozen = false

    var pending: Bool { status == .pending || status == .deferred }
    mutating func close(_ newStatus: Status, now: Int64) {
        status = newStatus
        summary = ""
        sourceRefs = []
        revisitAfter = nil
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
    case continuation, contact, delegation, drafts

    var title: String {
        switch self {
        case .continuation: "确认主聊仅在本机推理，允许接续待聊笔记"
        case .contact: "允许在本机动态给我留言"
        case .delegation: "允许申请跨端协作（逐次确认）"
        case .drafts: "允许在本机存开发需求草稿"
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
    // A legacy grant to share a summary did not confirm local inference.
    var confirmedLocalChat: AutonomyBinding?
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
    var nextWindow: Int64?
    var backoff: Int?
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

    // Persist one jittered date, never a timer per missed slot. A suggested
    // earlier date is honoured until repeated empty decisions warrant backoff.
    mutating func planWindow(now: Int64, progress: Bool, suggested: Int64? = nil) {
        guard enabled else { nextWindow = nil; return }
        backoff = progress ? 0 : min(10, (backoff ?? 0) + 1)
        let level = max(0, (backoff ?? 0) - 1)
        let base = max(1, Double(budget.cooldownMinutes)) * 8
        let interval = min(1440, base * pow(2, Double(level))) * Double.random(in: 0.9...1.1)
        let target = now + Int64(interval * 60_000)
        windowID = UUID()
        nextWindow = suggested.map { level == 0 ? $0 : max($0, target) } ?? target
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
            planWindow(now: now, progress: false)
            // Only keep the original question after interruption. Never replay
            // a partial reply, a provider request or a downstream operation.
            if let i = intents.firstIndex(where: { $0.intentId == receipt.run.intentId }),
               canReview(intents[i], now: now), intents[i].revision == receipt.run.expectedRevision {
                intents[i].revision += 1
                intents[i].needsReview = true
                intents[i].revisitAfter = nextWindow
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
    private static let dayLength: Int64 = 86_400_000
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

    func enable(_ binding: AutonomyBinding, context: String, now: Int64) throws {
        try update { s in
            guard !s.enabled, s.activeRun == nil else { throw CancellationError() }
            if s.binding?.identityId != binding.identityId { s.budget = AutonomyBudget(); s.locks = nil }
            s.nextWindow = nil
            s.windowID = UUID()
            s.backoff = 0
            s.grants = []
            s.confirmedLocalChat = nil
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
            if action != .stop { s.policyVersion += 1 }
            if action != .stop || s.activeRun == nil || s.pendingWork?.runId == s.activeRun?.run.runId {
                s.pendingWork?.stopRequested = true
            }
            if action == .disable { s.enabled = false; s.grants = []; s.confirmedLocalChat = nil }
            if action == .clear { s.last = nil; s.intents.removeAll { $0.identityId == s.binding?.identityId } }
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

    func input(_ version: String, now: Int64) throws {
        guard state.enabled, state.contextVersion != version else { return }
        try update { s in
            s.contextVersion = version
            for i in s.intents.indices where s.canReview(s.intents[i], now: now) {
                s.intents[i].revision += 1
                s.intents[i].needsReview = true
                s.intents[i].revisitAfter = now
            }
        }
    }

    func next(now: Int64, calendar: Calendar) -> Int64? {
        let s = state
        guard error == nil, s.enabled, s.activeRun == nil else { return nil }
        guard s.limit("seconds") > 0, s.limit("rounds") > 0, s.limit("runTokens") > 0,
              s.limit("outputTokens") > 0, s.limit("dailyRuns") > 0, s.limit("dailyTokens") > 0 else { return nil }
        let review = s.intents.filter { s.canReview($0, now: now) }.compactMap(\.revisitAfter).min()
        let window = s.opportunity > s.consumed ? now : s.nextWindow
        guard let due = [review, window].compactMap({ $0 }).min() else { return nil }
        var date = max(now, due)
        if let last = s.lastDispatch, let minutes = s.locks?["cooldownMinutes"] {
            date = max(date, last + Int64(minutes) * 60_000)
        }
        if s.runs >= s.limit("dailyRuns") || s.tokens >= s.limit("dailyTokens") {
            date = max(date, (s.day + 1) * Self.dayLength)
        }
        return date
    }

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
            }
            s.opportunity = serial
            s.consumed = serial
            s.nextWindow = nil
            s.windowID = nil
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

    func finish(_ run: AutonomousRun, decision: AutonomousDecision, refs: [AutonomousSource], now: Int64, feedback: [AutonomousSource] = []) throws {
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
                        if progress, s.locks?["retentionDays"] == nil {
                            s.intents[i].expiresAt = now + Int64(s.budget.retentionDays) * Self.dayLength
                        }
                    }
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
                    s.intents[i].revision += 1
                    s.intents[i].updatedAt = now
                    s.intents[i].revisitAfter = decision.revisitAfter
                } else {
                    progress = true
                    guard s.intents.filter({ $0.identityId == run.identityId }).count < s.limit("intentCount"),
                          s.limit("retentionDays") > 0 else { throw CocoaError(.coderInvalidValue) }
                    s.intents.append(.init(identityId: run.identityId, summary: summary, sourceRefs: refs,
                        createdAt: now, updatedAt: now, revisitAfter: decision.revisitAfter, expiresAt: now + Int64(s.budget.retentionDays) * Self.dayLength))
                }
            }
            if decision.result != .contact, let key = decision.topic ?? decision.summary, s.refused?.contains(s.topicID(key)) == true {
                throw CancellationError()
            }
            s.activeRun?.explanation = decision.reason ?? (progress ? "核对新材料后保留关注。" : "根据当前情况重新判断。")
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
            if let patch = decision.budgetChange {
                guard s.permits(patch) else { throw CocoaError(.coderInvalidValue) }
                try s.changeBudget(s.budget.changing(patch), id: run.runId, now: now, reason: decision.reason)
            }
            if decision.result != .blocked {
                s.planWindow(now: now, progress: progress, suggested: decision.nextOpportunityAt)
                if decision.operation == "defer", !progress, (s.backoff ?? 0) > 1,
                   let i = s.intents.firstIndex(where: { $0.intentId == run.intentId }),
                   let proposed = s.intents[i].revisitAfter, let retry = s.nextWindow {
                    s.intents[i].revisitAfter = max(proposed, retry)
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
              !snapshot.requestDigest.isEmpty, Set(snapshot.toolNames) == (session.mayRead ? session.names : []),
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

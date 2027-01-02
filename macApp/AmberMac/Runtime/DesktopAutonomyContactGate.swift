import CryptoKit
import Foundation

/// A receipt is the committed local message ID, never a read acknowledgement.
@MainActor protocol DesktopAutonomyContactChannel {
    func send(id: String, owner: UUID, body: String) throws -> String?
}

@MainActor struct DesktopAutonomyContactNotes: DesktopAutonomyContactChannel {
    let workspace: DesktopWorkspace

    func send(id: String, owner: UUID, body: String) throws -> String? {
        guard workspace.resolvedMainConversationID == owner, !workspace.isLoading,
              !workspace.isManagingBackup, !workspace.isStorageReadOnlyLegacyFallback,
              workspace.specialistBots.loadFailure == nil else { return nil }
        let notes = workspace.agentNotes
        let item = try notes.add(title: "", body: body, authorName: workspace.agentSoul.displayName,
                                 conversationId: owner.uuidString.lowercased(), id: id)
        guard item.isMainPersona, item.authorBotId == nil, !item.archived,
              item.conversationId == owner.uuidString.lowercased(),
              item.body == DesktopAgentNotesStore.sanitizeMultiLine(body, maxLength: DesktopAgentNotesStore.maxBodyLength),
              notes.findById(id) == item else { return nil }
        return item.id
    }
}

enum DesktopAutonomyContactGate {
    static let localReceipt = "已写入本机动态"

    struct Scope: Equatable {
        let identityId: String
        let owner: UUID
        let policyVersion: Int64
        let contextVersion: String
    }

    /// Supply stable host source IDs, never temporary model handles or run IDs.
    struct Candidate {
        let scope: Scope
        let topic: String
        let sourceIDs: Set<String>
        let body: String
    }

    enum Outcome: Equatable { case forLater, suppressed, sent, alreadySent, unknown }

    /// This run's choice never edits preferences. Reasons are short, non-sensitive host-reviewed text.
    enum Decision { case forLater, send(reason: String? = nil) }
    enum Feedback { case declined, resolved }

    struct Frequency: Equatable {
        var cooldown: TimeInterval = 0
        var dailyLimit: Int?

        func allows(elapsed: TimeInterval, today: Int) -> Bool {
            cooldown >= 0 && elapsed >= cooldown && today < (dailyLimit ?? .max)
        }
    }

    /// Embed in the host's atomic state. Never store the topic, source IDs or message body.
    struct Ledger: Codable {
        struct Attempt: Codable {
            let time: Date
            let exceptionReason: String?
            var confirmed: Bool
            // Older attempts remain valid for deduplication. Only new receipts
            // can be associated with a topic in the local note detail view.
            var topicDigest: String?
            var sourceDigests: Set<String>?
        }
        fileprivate(set) var attempts: [String: Attempt] = [:]
        fileprivate var mutedTopics: Set<String> = []

        fileprivate var resolvedTopics: Set<String>?

        mutating func mute(identityId: String, topic: String) throws {
            mutedTopics.insert(try topicKey(identityId, topic))
        }

        mutating func mute(topicDigest: String) {
            mutedTopics.insert(topicDigest)
        }

        func feedback(identityId: String, topic: String) throws -> Feedback? {
            feedback(for: try topicKey(identityId, topic))
        }

        func feedback(for key: String) -> Feedback? {
            if mutedTopics.contains(key) { return .declined }
            return resolvedTopics?.contains(key) == true ? .resolved : nil
        }

        func acceptsFeedback(for id: String) -> Bool {
            guard let key = attempts[id]?.topicDigest else { return false }
            return feedback(for: key) == nil
        }

        mutating func record(_ value: Feedback, for id: String) throws {
            guard let key = attempts[id]?.topicDigest else { throw CocoaError(.coderInvalidValue) }
            switch value {
            case .declined: mutedTopics.insert(key)
            case .resolved:
                if resolvedTopics == nil { resolvedTopics = [] }
                resolvedTopics?.insert(key)
            }
        }
    }

    /// Rebuild from current host state after checking the sources. Missing facts fail closed.
    struct Review {
        let scope: Scope
        let ledger: Ledger
        var allowContact = false
        let privacyAndApprovalSatisfied: Bool
        let hasNewEvidence: Bool
        let declined: Bool
        let resolved: Bool
        // The host checks the user's configured time zone before reserving.
        var quietHours: DesktopPluginQuietHours?
        let userLimits: Frequency
        let suggestedFrequency: Frequency
        let decision: Decision
    }

    private static func digest(_ values: [String]) throws -> String {
        SHA256.hash(data: try JSONEncoder().encode(values)).map { String(format: "%02x", $0) }.joined()
    }

    static func topicKey(_ identity: String, _ topic: String) throws -> String {
        let normalized = topic.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        guard !identity.isEmpty, !normalized.isEmpty else { throw CocoaError(.coderInvalidValue) }
        return try digest([identity, normalized])
    }

    /// No suspension between the final host check, durable reservation and local delivery.
    /// A failed reservation throws before any send. Once reserved, even a crash consumes the slot.
    @MainActor static func attempt(
        _ candidate: Candidate, now: Date, calendar: Calendar,
        channel: any DesktopAutonomyContactChannel,
        recheck: () throws -> Review?, save: (Ledger) throws -> Void
    ) throws -> Outcome {
        guard !Task.isCancelled, let review = try recheck(), review.allowContact else { return .forLater }
        guard review.privacyAndApprovalSatisfied, review.scope == candidate.scope, !review.scope.contextVersion.isEmpty,
              !candidate.sourceIDs.isEmpty,
              candidate.sourceIDs.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              !candidate.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .suppressed }

        var ledger = review.ledger
        let topic = try topicKey(candidate.scope.identityId, candidate.topic)
        if review.declined, ledger.mutedTopics.insert(topic).inserted {
            try save(ledger)
        }
        guard !ledger.mutedTopics.contains(topic), ledger.resolvedTopics?.contains(topic) != true,
              !review.resolved, review.hasNewEvidence else {
            return .suppressed
        }
        let id = "autonomy:" + (try digest([topic] + candidate.sourceIDs.sorted()))
        if let prior = ledger.attempts[id] { return prior.confirmed ? .alreadySent : .unknown }

        // Shrinking or recombining earlier citations is not new evidence.
        // A reservation without a receipt counts too. Never persist raw IDs.
        let sources = try Set(candidate.sourceIDs.filter { !$0.hasPrefix("idea:") }.map { try digest([topic, $0]) })
        let previous = ledger.attempts.values.filter { $0.topicDigest == topic }
        if !previous.isEmpty && sources.isSubset(of: Set(previous.flatMap { $0.sourceDigests ?? [] })) {
            return .suppressed
        }

        guard case .send(let reason) = review.decision,
              review.quietHours?.contains(now, calendar: calendar) != true else { return .forLater }
        let attempts = ledger.attempts.values
        let elapsed = attempts.lazy.map(\.time).max().map { now.timeIntervalSince($0) } ?? .infinity
        let today = attempts.filter { calendar.isDate($0.time, inSameDayAs: now) }.count
        guard review.userLimits.allows(elapsed: elapsed, today: today) else { return .forLater }

        var exceptionReason: String?
        if !review.suggestedFrequency.allows(elapsed: elapsed, today: today) {
            guard let line = reason?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !line.isEmpty, !line.contains(where: \.isNewline) else { return .forLater }
            exceptionReason = String(line.prefix(160))
        }
        ledger.attempts[id] = .init(time: now, exceptionReason: exceptionReason, confirmed: false, topicDigest: topic, sourceDigests: sources)
        try save(ledger)
        guard !Task.isCancelled,
              (try? channel.send(id: id, owner: candidate.scope.owner, body: candidate.body)) == id
        else { return .unknown }
        ledger.attempts[id]?.confirmed = true
        try save(ledger)
        return .sent
    }
}

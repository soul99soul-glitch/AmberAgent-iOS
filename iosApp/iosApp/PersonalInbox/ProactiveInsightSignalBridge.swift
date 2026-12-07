import Foundation
import os

extension Notification.Name {
    /// Posted when a single-timeline Episode is sealed so the proactive insight bridge
    /// can upload read-only `ProactiveFollowupCandidate` signals without coupling to Episode storage.
    static let amberEpisodeSealedForProactive = Notification.Name("app.amber.ios.proactive.episodeSealed")

    /// Posted by `PersonalTodoStore` when an open to-do with `dueAtMs` or `remindAtMs` is saved.
    static let amberPersonalTodoTimedItemSaved = Notification.Name("app.amber.ios.personalTodo.timedItemSaved")
}

enum ProactiveFollowupKind: String, Codable, Equatable, CaseIterable, Sendable {
    case careCheckin = "care_checkin"
    case commitment = "commitment"
    case openQuestion = "open_question"
}

/// Read-only wire DTO shared between client signal producers (PersonalTodo / Episode sealing)
/// and `POST /v2/proactive/followups`.
struct ProactiveFollowupCandidate: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let kind: ProactiveFollowupKind
    let subject: String
    let contextHint: String
    let windowStartMs: Int64
    let windowEndMs: Int64
    let needsWebCheck: Bool
    let sourceEpisodeId: String?

    init(
        id: String,
        kind: ProactiveFollowupKind,
        subject: String,
        contextHint: String,
        windowStartMs: Int64,
        windowEndMs: Int64,
        needsWebCheck: Bool = false,
        sourceEpisodeId: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.subject = subject
        self.contextHint = contextHint
        self.windowStartMs = windowStartMs
        self.windowEndMs = windowEndMs
        self.needsWebCheck = needsWebCheck
        self.sourceEpisodeId = sourceEpisodeId
    }
}

struct ProactiveFollowupUploadRequest: Codable, Equatable, Sendable {
    let candidates: [ProactiveFollowupCandidate]
}

struct ProactiveFollowupUploadResponse: Codable, Equatable, Sendable {
    let accepted: Int
    let skipped: Int

    init(accepted: Int = 0, skipped: Int = 0) {
        self.accepted = accepted
        self.skipped = skipped
    }

    private enum CodingKeys: String, CodingKey {
        case accepted, skipped
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accepted = try container.decodeIfPresent(Int.self, forKey: .accepted) ?? 0
        skipped = try container.decodeIfPresent(Int.self, forKey: .skipped) ?? 0
    }
}

/// Zero-conflict read-only signal bridge forwarding `ProactiveFollowupCandidate` items
/// from timed `PersonalTodoStore` writes and future Episode sealing notifications to
/// `POST /v2/proactive/followups`.
@MainActor
final class ProactiveInsightSignalBridge {
    static let shared = ProactiveInsightSignalBridge()

    static let candidatesUserInfoKey = "candidates"
    static let todoItemUserInfoKey = "todoItem"
    nonisolated static let maxBatchSize = 10
    nonisolated static let maxSubjectLength = 120
    nonisolated static let maxContextHintLength = 300
    nonisolated static let defaultPreDueLeadMs: Int64 = 2 * 3_600_000
    nonisolated static let defaultRemindWindowMs: Int64 = 2 * 3_600_000

    private static let logger = Logger(subsystem: "app.amber.ios", category: "ProactiveInsightBridge")

    private let notificationCenter: NotificationCenter
    private let nowMs: () -> Int64
    private let uploader: @MainActor ([ProactiveFollowupCandidate]) async throws -> ProactiveFollowupUploadResponse
    private var episodeObserver: NSObjectProtocol?
    private var todoObserver: NSObjectProtocol?
    private var recentlyUploadedFingerprints: Set<String> = []
    private var orderedFingerprints: [String] = []
    private var pendingEpisodeCandidates: [String: ProactiveFollowupCandidate] = [:]

    private enum UploadError: Error {
        case cloudUnavailable
    }
    private let maxRememberedFingerprints = 128

    init(
        notificationCenter: NotificationCenter = .default,
        nowMs: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1_000).rounded()) },
        uploader: (@MainActor ([ProactiveFollowupCandidate]) async throws -> ProactiveFollowupUploadResponse)? = nil
    ) {
        self.notificationCenter = notificationCenter
        self.nowMs = nowMs
        self.uploader = uploader ?? { candidates in
            guard let client = MacGatewayStore.shared.slot(for: .cloud).client else {
                throw UploadError.cloudUnavailable
            }
            return try await client.uploadProactiveFollowups(candidates)
        }
    }

    func startObserving() {
        if episodeObserver == nil {
            episodeObserver = notificationCenter.addObserver(
                forName: .amberEpisodeSealedForProactive,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let candidates = notification.userInfo?[Self.candidatesUserInfoKey] as? [ProactiveFollowupCandidate],
                      !candidates.isEmpty else {
                    return
                }
                Task { @MainActor [weak self] in
                    _ = await self?.report(candidates: candidates, retryOnFailure: true)
                }
            }
        }
        if todoObserver == nil {
            todoObserver = notificationCenter.addObserver(
                forName: .amberPersonalTodoTimedItemSaved,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let item = notification.userInfo?[Self.todoItemUserInfoKey] as? PersonalTodoItem else {
                    return
                }
                Task { @MainActor [weak self] in
                    guard let self,
                          let candidate = Self.candidate(from: item, nowMs: self.nowMs()) else {
                        return
                    }
                    _ = await self.report(candidates: [candidate])
                }
            }
        }
    }

    func stopObserving() {
        if let episodeObserver {
            notificationCenter.removeObserver(episodeObserver)
            self.episodeObserver = nil
        }
        if let todoObserver {
            notificationCenter.removeObserver(todoObserver)
            self.todoObserver = nil
        }
    }

    func retryPendingEpisodeCandidates() async {
        let now = nowMs()
        let pending = pendingEpisodeCandidates.values
            .filter { $0.windowEndMs >= now }
            .sorted { $0.windowEndMs < $1.windowEndMs }
        pendingEpisodeCandidates.removeAll()
        _ = await report(candidates: pending, retryOnFailure: true)
    }

    @discardableResult
    func report(candidates: [ProactiveFollowupCandidate], retryOnFailure: Bool = false) async -> Int {
        let sanitized = Self.sanitizedCandidates(candidates)
        guard !sanitized.isEmpty else { return 0 }

        let fresh = sanitized.filter { !recentlyUploadedFingerprints.contains(Self.fingerprint(for: $0)) }
        guard !fresh.isEmpty else { return 0 }

        let freshKeys = fresh.map(Self.fingerprint(for:))
        remember(fingerprints: freshKeys)

        do {
            let response = try await uploader(fresh)
            if retryOnFailure {
                for candidate in fresh { pendingEpisodeCandidates.removeValue(forKey: candidate.id) }
            }
            return response.accepted
        } catch {
            for key in freshKeys {
                recentlyUploadedFingerprints.remove(key)
            }
            orderedFingerprints.removeAll { freshKeys.contains($0) }
            if retryOnFailure {
                let now = nowMs()
                pendingEpisodeCandidates = pendingEpisodeCandidates.filter { $0.value.windowEndMs >= now }
                for candidate in fresh where candidate.windowEndMs >= now {
                    if pendingEpisodeCandidates.count < Self.maxBatchSize || pendingEpisodeCandidates[candidate.id] != nil {
                        pendingEpisodeCandidates[candidate.id] = candidate
                    }
                }
            }
            Self.logger.warning("Failed to upload proactive followups: \(error.localizedDescription, privacy: .public)")
            return 0
        }
    }

    nonisolated static func candidate(
        from todo: PersonalTodoItem,
        nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
    ) -> ProactiveFollowupCandidate? {
        guard !todo.isDoneBucket else { return nil }
        guard todo.dueAtMs != nil || todo.remindAtMs != nil else { return nil }

        let windowStartMs: Int64
        let windowEndMs: Int64
        if let remindAtMs = todo.remindAtMs {
            windowStartMs = remindAtMs
            let fallbackEnd = remindAtMs + defaultRemindWindowMs
            windowEndMs = max(fallbackEnd, todo.dueAtMs ?? fallbackEnd)
        } else if let dueAtMs = todo.dueAtMs {
            guard dueAtMs >= nowMs else { return nil }
            windowStartMs = max(1, dueAtMs - defaultPreDueLeadMs)
            windowEndMs = dueAtMs
        } else {
            return nil
        }

        guard windowEndMs >= nowMs else { return nil }

        let safeTodoId = sanitizeIdSegment(todo.id)
        guard !safeTodoId.isEmpty else { return nil }
        let cleanSubject = sanitizeText(todo.title, maxLength: maxSubjectLength)
        guard !cleanSubject.isEmpty else { return nil }
        let rawHint = todo.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? todo.title : todo.note
        let cleanHint = sanitizeText(rawHint, maxLength: maxContextHintLength)

        return ProactiveFollowupCandidate(
            id: String("fu_todo_\(safeTodoId)".prefix(64)),
            kind: .commitment,
            subject: cleanSubject,
            contextHint: cleanHint,
            windowStartMs: windowStartMs,
            windowEndMs: windowEndMs,
            needsWebCheck: false,
            sourceEpisodeId: todo.conversationId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
        )
    }

    nonisolated static func sanitizedCandidates(_ raw: [ProactiveFollowupCandidate]) -> [ProactiveFollowupCandidate] {
        var seenIds = Set<String>()
        var result: [ProactiveFollowupCandidate] = []
        result.reserveCapacity(min(raw.count, maxBatchSize))

        for item in raw {
            let cleanId = sanitizeIdSegment(item.id)
            let cleanSubject = sanitizeText(item.subject, maxLength: maxSubjectLength)
            guard !cleanId.isEmpty,
                  !cleanSubject.isEmpty,
                  item.windowStartMs > 0,
                  item.windowEndMs >= item.windowStartMs,
                  seenIds.insert(cleanId).inserted else {
                continue
            }
            let cleanHint = sanitizeText(item.contextHint, maxLength: maxContextHintLength)
            let cleanEpisode = item.sourceEpisodeId?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfBlank
                .map { String($0.prefix(128)) }
            result.append(
                ProactiveFollowupCandidate(
                    id: String(cleanId.prefix(64)),
                    kind: item.kind,
                    subject: cleanSubject,
                    contextHint: cleanHint.isEmpty ? cleanSubject : cleanHint,
                    windowStartMs: item.windowStartMs,
                    windowEndMs: item.windowEndMs,
                    needsWebCheck: item.needsWebCheck,
                    sourceEpisodeId: cleanEpisode
                )
            )
            if result.count >= maxBatchSize {
                break
            }
        }
        return result
    }

    private func remember(fingerprints: [String]) {
        for key in fingerprints where recentlyUploadedFingerprints.insert(key).inserted {
            orderedFingerprints.append(key)
        }
        if orderedFingerprints.count > maxRememberedFingerprints {
            let overflow = orderedFingerprints.count - maxRememberedFingerprints
            let evicted = orderedFingerprints.prefix(overflow)
            for key in evicted {
                recentlyUploadedFingerprints.remove(key)
            }
            orderedFingerprints.removeFirst(overflow)
        }
    }

    private nonisolated static func fingerprint(for candidate: ProactiveFollowupCandidate) -> String {
        "\(candidate.id)|\(candidate.kind.rawValue)|\(candidate.windowStartMs)|\(candidate.windowEndMs)|\(candidate.subject)|\(candidate.contextHint)"
    }

    private nonisolated static func sanitizeIdSegment(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = trimmed.unicodeScalars.filter { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || scalar.value == 0x5F
                || scalar.value == 0x2D
        }
        return String(String.UnicodeScalarView(allowed))
    }

    private nonisolated static func sanitizeText(_ raw: String, maxLength: Int) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let redacted = IOSContextCompactionFidelity.redactCredentials(singleLine)
        return String(redacted.prefix(maxLength))
    }
}

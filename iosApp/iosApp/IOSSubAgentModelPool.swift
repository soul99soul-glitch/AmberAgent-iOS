import Foundation
@preconcurrency import Shared

/// Main-actor model-pool selector used by spawn/followup bootstrap. It keeps
/// reservations separate from the durable run registry so two concurrent
/// spawns cannot choose the same apparently-idle model before either run is
/// visible to the background coordinator.
@MainActor
final class IOSSubAgentModelPool {
    final class Reservation {
        fileprivate let modelId: String
        fileprivate let providerId: String
        fileprivate var released = false

        fileprivate init(modelId: String, providerId: String) {
            self.modelId = modelId
            self.providerId = providerId
        }
    }

    struct Candidate {
        let model: Model
        let provider: ProviderSetting
        let configuredReasoning: ReasoningLevel?
        let supportedReasoning: [ReasoningLevel]

        var modelId: String { model.id.toHexDashString() }
        var providerId: String { provider.id.toHexDashString() }

        var selectionKey: SelectionKey {
            SelectionKey(modelId: modelId, providerId: providerId)
        }
    }

    struct SelectionKey: Equatable, Sendable {
        let modelId: String
        let providerId: String
    }

    enum PoolFallbackReason: String, Equatable, Sendable {
        case contentModeration422 = "http_422_moderation"
        case rateLimited429 = "http_429_rate_limit"
    }

    /// Immutable selector inputs captured before the real pool choice. A shadow
    /// result may arrive after reservations and the rotation cursor have moved;
    /// evaluating against this snapshot keeps its counterfactual tied to the
    /// actual bootstrap decision point.
    struct SelectionSnapshot: Sendable {
        let roundRobinCursor: Int
        let activeModelCounts: [String: Int]
        let activeProviderCounts: [String: Int]
        let reservedModelCounts: [String: Int]
        let reservedProviderCounts: [String: Int]
        /// Oldest-to-newest provider IDs recently picked by this pool. Providers
        /// absent from this list receive rank 0 so concurrent/burst dispatches
        /// naturally fan out across distinct providers first.
        let recentProviderOrder: [String]

        init(
            roundRobinCursor: Int,
            activeModelCounts: [String: Int],
            activeProviderCounts: [String: Int],
            reservedModelCounts: [String: Int],
            reservedProviderCounts: [String: Int],
            recentProviderOrder: [String] = []
        ) {
            self.roundRobinCursor = roundRobinCursor
            self.activeModelCounts = activeModelCounts
            self.activeProviderCounts = activeProviderCounts
            self.reservedModelCounts = reservedModelCounts
            self.reservedProviderCounts = reservedProviderCounts
            self.recentProviderOrder = recentProviderOrder
        }

        func selectedModelId(from candidates: [SelectionKey]) -> String? {
            guard !candidates.isEmpty else { return nil }
            let start = roundRobinCursor % candidates.count
            guard let best = candidates.enumerated().min(by: { lhs, rhs in
                score(lhs.element, originalIndex: lhs.offset, start: start, candidateCount: candidates.count)
                    < score(rhs.element, originalIndex: rhs.offset, start: start, candidateCount: candidates.count)
            }) else { return nil }
            return best.element.modelId
        }

        private func score(
            _ candidate: SelectionKey,
            originalIndex: Int,
            start: Int,
            candidateCount: Int
        ) -> (Int, Int, Int, Int) {
            let providerLoad = activeProviderCounts[candidate.providerId, default: 0]
                + reservedProviderCounts[candidate.providerId, default: 0]
            let recentProviderRank = recentProviderOrder.firstIndex(of: candidate.providerId).map { $0 + 1 } ?? 0
            let modelLoad = activeModelCounts[candidate.modelId, default: 0]
                + reservedModelCounts[candidate.modelId, default: 0]
            let rotation = (originalIndex - start + candidateCount) % candidateCount
            return (providerLoad, recentProviderRank, modelLoad, rotation)
        }
    }

    private var reservedModelCounts: [String: Int] = [:]
    private var reservedProviderCounts: [String: Int] = [:]
    private var recentProviderOrder: [String] = []
    private var roundRobinCursor = 0

    func candidates(
        settings: Settings,
        sharedSettings: IOSSharedSettingsStore
    ) -> [Candidate] {
        settings.agentRuntime.subAgent.modelPool.compactMap { entry in
            guard let model = settings.findModelById(uuid: entry.modelId),
                  let provider = ChatProviderConfiguration.provider(
                    for: model,
                    providers: settings.providers
                  ),
                  provider.enabled,
                  ChatProviderConfiguration.issue(for: model, provider: provider) == nil else {
                return nil
            }
            return Candidate(
                model: model,
                provider: provider,
                configuredReasoning: entry.reasoningLevel,
                supportedReasoning: sharedSettings.subAgentReasoningLevels(
                    modelId: model.id.toHexDashString()
                )
            )
        }
    }

    func reserve(_ candidate: Candidate) -> Reservation {
        let reservation = Reservation(modelId: candidate.modelId, providerId: candidate.providerId)
        reservedModelCounts[candidate.modelId, default: 0] += 1
        reservedProviderCounts[candidate.providerId, default: 0] += 1
        return reservation
    }

    func defaultReasoning(for candidate: Candidate) -> ReasoningLevel {
        Self.preferredReasoning(in: candidate.supportedReasoning)
    }

    static func preferredReasoning(in supported: [ReasoningLevel], fallback: ReasoningLevel = .off) -> ReasoningLevel {
        if fallback != .off && (supported.isEmpty || supported.contains(fallback)) {
            return fallback
        }
        for preferred in [ReasoningLevel.high, .xhigh, .medium, .auto_] {
            if supported.contains(preferred) { return preferred }
        }
        return supported.first ?? fallback
    }

    func candidate(
        for modelId: String,
        from candidates: [Candidate]
    ) -> Candidate? {
        candidates.first { $0.modelId.caseInsensitiveCompare(modelId) == .orderedSame }
    }

    func release(_ reservation: Reservation?) {
        guard let reservation, !reservation.released else { return }
        reservation.released = true
        decrement(&reservedModelCounts, key: reservation.modelId)
        decrement(&reservedProviderCounts, key: reservation.providerId)
    }

    func select(
        from candidates: [Candidate],
        activeModelCounts: [String: Int],
        activeProviderCounts: [String: Int]
    ) -> Candidate? {
        guard !candidates.isEmpty else { return nil }
        let snapshot = selectionSnapshot(
            activeModelCounts: activeModelCounts,
            activeProviderCounts: activeProviderCounts
        )
        let selectedId = snapshot.selectedModelId(from: candidates.map(\.selectionKey))
        roundRobinCursor = (roundRobinCursor + 1) % candidates.count
        guard let chosen = candidates.first(where: { $0.modelId == selectedId }) else {
            return nil
        }
        recordProviderSelection(chosen.providerId)
        return chosen
    }

    /// Selects a fallback candidate after an upstream 422/429 failure. Strongly
    /// prefers a different provider first to avoid hitting the same vendor's
    /// moderation or rate-limit bucket, falling back to a different model on
    /// the same provider only when the pool has a single provider.
    func selectFallbackCandidate(
        from candidates: [Candidate],
        excludingModelId failedModelId: String,
        excludingApiModelId failedApiModelId: String? = nil,
        preferringDifferentProviderFrom failedProviderId: String,
        activeModelCounts: [String: Int],
        activeProviderCounts: [String: Int]
    ) -> Candidate? {
        let remaining = candidates.filter { candidate in
            if candidate.modelId.caseInsensitiveCompare(failedModelId) == .orderedSame {
                return false
            }
            if let failedApiModelId,
               !failedApiModelId.isEmpty,
               candidate.providerId.caseInsensitiveCompare(failedProviderId) == .orderedSame,
               candidate.model.modelId.caseInsensitiveCompare(failedApiModelId) == .orderedSame {
                return false
            }
            return true
        }
        guard !remaining.isEmpty else { return nil }

        let crossProvider = remaining.filter {
            $0.providerId.caseInsensitiveCompare(failedProviderId) != .orderedSame
        }
        let targetPool = crossProvider.isEmpty ? remaining : crossProvider
        let snapshot = selectionSnapshot(
            activeModelCounts: activeModelCounts,
            activeProviderCounts: activeProviderCounts
        )
        guard let selectedId = snapshot.selectedModelId(from: targetPool.map(\.selectionKey)),
              let chosen = targetPool.first(where: { $0.modelId == selectedId }) else {
            return nil
        }
        roundRobinCursor = (roundRobinCursor + 1) % max(1, candidates.count)
        recordProviderSelection(chosen.providerId)
        return chosen
    }

    nonisolated static func fallbackReason(forProviderFailure message: String?) -> PoolFallbackReason? {
        guard let raw = message?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        if lower.contains("nsurlerrordomain") { return nil }
        if let status = providerHTTPStatus(in: lower) {
            switch status {
            case 422: return .contentModeration422
            case 429: return .rateLimited429
            default: return nil
            }
        }
        if lower.contains("new_sensitive")
            || lower.contains("content_filter")
            || lower.contains("content moderation")
            || lower.contains("inappropriate content")
            || (containsStatusToken("1027", in: lower) && (lower.contains("sensitive") || lower.contains("error") || lower.contains("code") || lower.contains("output"))) {
            return .contentModeration422
        }
        if lower.contains("rate limit")
            || lower.contains("rate_limit")
            || lower.contains("too many requests")
            || lower.contains("resource_exhausted")
            || lower.contains("quota exceeded") {
            return .rateLimited429
        }
        return nil
    }

    nonisolated static func providerHTTPStatus(in message: String) -> Int? {
        // Match the transport status, not numbers inside the upstream JSON body.
        guard let match = message.firstMatch(of: /(?:^|\bhttp\s+|\brequest failed:\s+|\binvalid:\s+|\bstatus(?: code)?:?\s+)([45][0-9]{2})(?:\b|$)/) else {
            return nil
        }
        return Int(match.1)
    }

    private nonisolated static func containsStatusToken(_ code: String, in lowercasedText: String) -> Bool {
        var searchStart = lowercasedText.startIndex
        while let range = lowercasedText.range(of: code, range: searchStart..<lowercasedText.endIndex) {
            let beforeOK: Bool = {
                guard range.lowerBound > lowercasedText.startIndex else { return true }
                let prev = lowercasedText[lowercasedText.index(before: range.lowerBound)]
                return !prev.isNumber
            }()
            let afterOK: Bool = {
                guard range.upperBound < lowercasedText.endIndex else { return true }
                let next = lowercasedText[range.upperBound]
                return !next.isNumber
            }()
            if beforeOK && afterOK {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    func selectionSnapshot(
        activeModelCounts: [String: Int],
        activeProviderCounts: [String: Int]
    ) -> SelectionSnapshot {
        SelectionSnapshot(
            roundRobinCursor: roundRobinCursor,
            activeModelCounts: activeModelCounts,
            activeProviderCounts: activeProviderCounts,
            reservedModelCounts: reservedModelCounts,
            reservedProviderCounts: reservedProviderCounts,
            recentProviderOrder: recentProviderOrder
        )
    }

    /// 只读反事实：同一预留/负载/轮转状态下，本地池当前会选择谁。
    func previewSelection(
        from candidates: [Candidate],
        activeModelCounts: [String: Int],
        activeProviderCounts: [String: Int]
    ) -> Candidate? {
        guard !candidates.isEmpty else { return nil }
        let selectedId = selectionSnapshot(
            activeModelCounts: activeModelCounts,
            activeProviderCounts: activeProviderCounts
        ).selectedModelId(from: candidates.map(\.selectionKey))
        return candidates.first { $0.modelId == selectedId }
    }

    private func recordProviderSelection(_ providerId: String) {
        recentProviderOrder.removeAll { $0 == providerId }
        recentProviderOrder.append(providerId)
    }

    private func decrement(_ values: inout [String: Int], key: String) {
        guard let count = values[key] else { return }
        if count <= 1 {
            values.removeValue(forKey: key)
        } else {
            values[key] = count - 1
        }
    }
}

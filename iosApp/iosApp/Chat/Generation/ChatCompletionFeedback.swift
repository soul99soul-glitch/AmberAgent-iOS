import Observation
import SwiftUI

/// The provider owns terminal work; this owner only waits for the visible reply's reveal.
@MainActor @Observable
final class ChatCompletionFeedback: Equatable {
    nonisolated static func == (lhs: ChatCompletionFeedback, rhs: ChatCompletionFeedback) -> Bool {
        lhs === rhs
    }
    private(set) var runID: String?
    private(set) var hasActiveOrDrainingRun = false
    @ObservationIgnored private(set) var isForegroundVisible = false
    @ObservationIgnored private var runs: [String: RunState] = [:]
    @ObservationIgnored private var messageRunIDs: [String: String] = [:]
    @ObservationIgnored private var drainWatchdogTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let drainTimeoutSeconds: TimeInterval
    @ObservationIgnored private let trigger: () -> Void
    @ObservationIgnored var onDidBecomeIdle: (() -> Void)?

    private struct Part: Hashable {
        let messageID: String
        let index: Int
    }

    private struct Pending {
        let messageID: String
        let textParts: [Int: String]
    }

    private struct RunState {
        var terminalReceived = false
        var pending: Pending?
        var drainedParts: [Part: String] = [:]
    }

    init(
        trigger: @escaping () -> Void = { AmberHaptics.triggerCompletion(.rigidImpact) },
        drainTimeoutSeconds: TimeInterval = 15.0
    ) {
        self.trigger = trigger
        self.drainTimeoutSeconds = drainTimeoutSeconds
    }

    deinit {
        for task in drainWatchdogTasks.values {
            task.cancel()
        }
    }

    private func syncActiveOrDrainingState() {
        let wasActive = hasActiveOrDrainingRun
        let next = runs.values.contains { !$0.terminalReceived || $0.pending != nil }
        if hasActiveOrDrainingRun != next {
            hasActiveOrDrainingRun = next
            if wasActive && !next {
                onDidBecomeIdle?()
            }
        }
    }

    /// Reads the latest `runID` without registering an `@Observable` access on the calling SwiftUI view,
    /// preventing `begin(runID:)` from invalidating settled historical reveal pacers.
    func untrackedCurrentRunID() -> String? {
        _runID
    }

    var drainingMessageIDs: Set<String> {
        Set(runs.values.compactMap { $0.pending?.messageID })
    }

    func runID(forMessageID messageID: String?) -> String? {
        guard let messageID,
              let mappedRunID = messageRunIDs[messageID],
              runs[mappedRunID]?.pending != nil else {
            return nil
        }
        return mappedRunID
    }

    func begin(runID: String) {
        guard self.runID != runID else { return }
        self.runID = runID
        runs[runID] = RunState()
        syncActiveOrDrainingState()
    }

    func setForegroundVisible(_ visible: Bool) {
        isForegroundVisible = visible
        if !visible {
            for task in drainWatchdogTasks.values {
                task.cancel()
            }
            drainWatchdogTasks.removeAll()
            for key in runs.keys {
                runs[key]?.pending = nil
            }
            syncActiveOrDrainingState()
        }
    }

    func complete(runID: String, messageID: String, textParts: [Int: String]) {
        guard var state = runs[runID], !state.terminalReceived else { return }
        state.terminalReceived = true
        messageRunIDs[messageID] = runID
        guard isForegroundVisible, !textParts.isEmpty else {
            runs[runID] = state
            cancelDrainWatchdog(for: runID)
            syncActiveOrDrainingState()
            return
        }
        state.pending = Pending(messageID: messageID, textParts: textParts)
        runs[runID] = state
        deliverIfDrained(for: runID)
        if runs[runID]?.pending != nil {
            scheduleDrainWatchdog(for: runID)
        }
        syncActiveOrDrainingState()
    }

    func finishWithoutFeedback(runID: String) {
        cancelDrainWatchdog(for: runID)
        guard var state = runs[runID] else { return }
        state.terminalReceived = true
        state.pending = nil
        runs[runID] = state
        syncActiveOrDrainingState()
    }

    func didDrain(runID: String, messageID: String, partIndex: Int, text: String) {
        guard var state = runs[runID] else { return }
        let part = Part(messageID: messageID, index: partIndex)
        state.drainedParts[part] = text
        runs[runID] = state
        deliverIfDrained(for: runID)
    }

    private func deliverIfDrained(for runID: String) {
        guard isForegroundVisible,
              var state = runs[runID],
              let pending = state.pending,
              pending.textParts.allSatisfy({ index, text in
                  state.drainedParts[Part(messageID: pending.messageID, index: index)] == text
              }) else { return }
        state.pending = nil
        runs[runID] = state
        cancelDrainWatchdog(for: runID)
        syncActiveOrDrainingState()
        // Read the preference at delivery, including changes made while the tail drained.
        trigger()
    }

    private func scheduleDrainWatchdog(for runID: String) {
        cancelDrainWatchdog(for: runID)
        guard drainTimeoutSeconds > 0 else { return }
        let timeoutNanos = UInt64(max(0.01, drainTimeoutSeconds) * 1_000_000_000)
        drainWatchdogTasks[runID] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNanos)
            guard !Task.isCancelled, let self else { return }
            self.drainWatchdogTasks.removeValue(forKey: runID)
            guard var state = self.runs[runID], state.pending != nil else { return }
            state.pending = nil
            self.runs[runID] = state
            self.syncActiveOrDrainingState()
        }
    }

    private func cancelDrainWatchdog(for runID: String) {
        drainWatchdogTasks.removeValue(forKey: runID)?.cancel()
    }
}

private struct ChatCompletionFeedbackKey: EnvironmentKey {
    static let defaultValue: ChatCompletionFeedback? = nil
}

extension EnvironmentValues {
    var chatCompletionFeedback: ChatCompletionFeedback? {
        get { self[ChatCompletionFeedbackKey.self] }
        set { self[ChatCompletionFeedbackKey.self] = newValue }
    }
}

struct ChatCompletionFeedbackVisibility: ViewModifier {
    let owner: ChatCompletionFeedback
    let isVisible: Bool

    func body(content: Content) -> some View {
        content
            .onAppear { owner.setForegroundVisible(isVisible) }
            .onChange(of: isVisible) { _, visible in owner.setForegroundVisible(visible) }
            .onDisappear { owner.setForegroundVisible(false) }
    }
}

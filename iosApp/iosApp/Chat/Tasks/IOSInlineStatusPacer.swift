import Foundation
import Observation

/// Minimum dwell duration for each single-line inline status message before transitioning
/// to a newly arrived status (aligned 1:1 with Android's 3.0s inline status pacing).
let IOS_INLINE_STATUS_MIN_UPDATE_INTERVAL_SECONDS: TimeInterval = 3.0
let IOS_INLINE_STATUS_MIN_UPDATE_INTERVAL_MS: Int64 = 3_000

/// Shared by the Apple clients. Only elapsed time selects the copy, never buffered prose.
enum InlineReplyStatus {
    private static let phrases = ["还在写呢…", "在理后面的思路…", "接着往下写…", "在斟酌怎么说…"]
    private static let thinkingPhrases = ["还在想呢…", "在理思路…", "再琢磨一下…"]

    static func writing(elapsed: TimeInterval, silence: TimeInterval = 0, thinking: Bool = false) -> String {
        if silence >= 30 { return "等待响应" }
        let choices = thinking ? thinkingPhrases : phrases
        let index = Int(max(0, elapsed) / (2 * IOS_INLINE_STATUS_MIN_UPDATE_INTERVAL_SECONDS))
        return choices[index % choices.count]
    }
}

/// Pure leading+trailing throttle state machine for single-line inline working status labels:
/// - First status of an active turn displays immediately (0ms delay).
/// - Rapid updates arriving within `minIntervalMs` coalesce to the latest incoming status
///   without resetting the deadline, then commit once the dwell window expires.
/// - Oscillating back to the currently displayed status cancels any stale pending update.
/// - Mid-turn nil/blank status holds the currently displayed status and cancels stale pending text.
/// - Ending or stopping a turn (`active = false`) clears displayed/pending state and dwell clock
///   immediately so terminal/error/approval transitions exit without delay and the next turn starts immediately.
struct IOSInlineStatusPacerState: Equatable, Sendable {
    var isActive: Bool = false
    var displayedText: String? = nil
    var lastDisplayedAtMs: Int64? = nil
    var pendingText: String? = nil

    func reduceInput(
        active: Bool,
        rawStatus: String?,
        fallbackStatus: String? = nil,
        nowMs: Int64,
        minIntervalMs: Int64 = IOS_INLINE_STATUS_MIN_UPDATE_INTERVAL_MS
    ) -> IOSInlineStatusPacerState {
        let normalizedRaw = Self.trimmedNonEmpty(rawStatus)
        let normalizedFallback = Self.trimmedNonEmpty(fallbackStatus)
        let clampedMinIntervalMs = max(0, minIntervalMs)

        if !active {
            if !isActive && displayedText == nil && lastDisplayedAtMs == nil && pendingText == nil {
                return self
            }
            return IOSInlineStatusPacerState(
                isActive: false,
                displayedText: nil,
                lastDisplayedAtMs: nil,
                pendingText: nil
            )
        }

        if !isActive || displayedText == nil {
            guard let initial = normalizedRaw ?? normalizedFallback else {
                return IOSInlineStatusPacerState(
                    isActive: true,
                    displayedText: nil,
                    lastDisplayedAtMs: nil,
                    pendingText: nil
                )
            }
            return IOSInlineStatusPacerState(
                isActive: true,
                displayedText: initial,
                lastDisplayedAtMs: nowMs,
                pendingText: nil
            )
        }

        // Mid-turn nil/blank status: hold the currently displayed status and cancel any stale pending update.
        guard let target = normalizedRaw else {
            return pendingText == nil ? self : IOSInlineStatusPacerState(
                isActive: isActive,
                displayedText: displayedText,
                lastDisplayedAtMs: lastDisplayedAtMs,
                pendingText: nil
            )
        }

        if target == displayedText {
            return pendingText == nil ? self : IOSInlineStatusPacerState(
                isActive: isActive,
                displayedText: displayedText,
                lastDisplayedAtMs: lastDisplayedAtMs,
                pendingText: nil
            )
        }

        let elapsedMs: Int64
        if let lastAt = lastDisplayedAtMs {
            elapsedMs = max(0, nowMs - lastAt)
        } else {
            elapsedMs = clampedMinIntervalMs
        }

        if elapsedMs >= clampedMinIntervalMs {
            return IOSInlineStatusPacerState(
                isActive: true,
                displayedText: target,
                lastDisplayedAtMs: nowMs,
                pendingText: nil
            )
        } else {
            if pendingText == target { return self }
            return IOSInlineStatusPacerState(
                isActive: true,
                displayedText: displayedText,
                lastDisplayedAtMs: lastDisplayedAtMs,
                pendingText: target
            )
        }
    }

    func nextUpdateDelayMs(
        nowMs: Int64,
        minIntervalMs: Int64 = IOS_INLINE_STATUS_MIN_UPDATE_INTERVAL_MS
    ) -> Int64? {
        guard isActive, let pending = pendingText, pending != displayedText else { return nil }
        let clampedMinIntervalMs = max(0, minIntervalMs)
        guard let lastAt = lastDisplayedAtMs else { return 0 }
        let elapsedMs = max(0, nowMs - lastAt)
        return max(0, clampedMinIntervalMs - elapsedMs)
    }

    func reduceTimerElapsed(
        nowMs: Int64,
        minIntervalMs: Int64 = IOS_INLINE_STATUS_MIN_UPDATE_INTERVAL_MS
    ) -> IOSInlineStatusPacerState {
        guard isActive else {
            return IOSInlineStatusPacerState(
                isActive: false,
                displayedText: nil,
                lastDisplayedAtMs: nil,
                pendingText: nil
            )
        }
        guard let pending = pendingText else { return self }
        if pending == displayedText {
            return IOSInlineStatusPacerState(
                isActive: true,
                displayedText: displayedText,
                lastDisplayedAtMs: lastDisplayedAtMs,
                pendingText: nil
            )
        }
        guard let remainingMs = nextUpdateDelayMs(nowMs: nowMs, minIntervalMs: minIntervalMs) else {
            return IOSInlineStatusPacerState(
                isActive: true,
                displayedText: displayedText,
                lastDisplayedAtMs: lastDisplayedAtMs,
                pendingText: nil
            )
        }
        if remainingMs > 0 { return self }
        return IOSInlineStatusPacerState(
            isActive: true,
            displayedText: pending,
            lastDisplayedAtMs: nowMs,
            pendingText: nil
        )
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Main-actor observable timer driver wrapping `IOSInlineStatusPacerState`.
@MainActor
@Observable
final class IOSInlineStatusPacer {
    private(set) var state: IOSInlineStatusPacerState
    @ObservationIgnored private let minIntervalMs: Int64
    @ObservationIgnored private let clockMs: @MainActor () -> Int64
    @ObservationIgnored private var timerTask: Task<Void, Never>?

    var displayedText: String? { state.isActive ? state.displayedText : nil }

    init(
        initialActive: Bool = false,
        initialRawStatus: String? = nil,
        initialFallbackStatus: String? = nil,
        minIntervalMs: Int64 = IOS_INLINE_STATUS_MIN_UPDATE_INTERVAL_MS,
        clockMs: @escaping @MainActor () -> Int64 = { Int64(ProcessInfo.processInfo.systemUptime * 1_000) }
    ) {
        let clampedInterval = max(0, minIntervalMs)
        self.minIntervalMs = clampedInterval
        self.clockMs = clockMs
        if initialActive {
            self.state = IOSInlineStatusPacerState().reduceInput(
                active: true,
                rawStatus: initialRawStatus,
                fallbackStatus: initialFallbackStatus,
                nowMs: clockMs(),
                minIntervalMs: clampedInterval
            )
        } else {
            self.state = IOSInlineStatusPacerState()
        }
    }

    func update(active: Bool, rawStatus: String?, fallbackStatus: String? = nil) {
        let now = clockMs()
        let next = state.reduceInput(
            active: active,
            rawStatus: rawStatus,
            fallbackStatus: fallbackStatus,
            nowMs: now,
            minIntervalMs: minIntervalMs
        )
        if next != state {
            state = next
        }
        rescheduleTimer(nowMs: now)
    }

    func reset() {
        timerTask?.cancel()
        timerTask = nil
        let cleared = IOSInlineStatusPacerState()
        if state != cleared {
            state = cleared
        }
    }

    private func rescheduleTimer(nowMs: Int64) {
        timerTask?.cancel()
        timerTask = nil
        guard let delayMs = state.nextUpdateDelayMs(nowMs: nowMs, minIntervalMs: minIntervalMs) else {
            return
        }
        timerTask = Task { [weak self] in
            if delayMs > 0 {
                do {
                    try await Task.sleep(for: .milliseconds(delayMs))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            let elapsedNow = self.clockMs()
            let next = self.state.reduceTimerElapsed(nowMs: elapsedNow, minIntervalMs: self.minIntervalMs)
            if next != self.state {
                self.state = next
            }
            self.rescheduleTimer(nowMs: elapsedNow)
        }
    }
}

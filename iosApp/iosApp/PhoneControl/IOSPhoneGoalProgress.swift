import AmberPhoneControl
import Foundation

/// Only the current run owns these counters and fingerprints. No UI data is logged.
@MainActor
final class IOSPhoneGoalProgress {
    private var goal: String?
    private var watchdog: DeterministicLoopWatchdog?
    private var pendingCorrection = false
    private(set) var metrics = GUILoopMetrics()

    struct Screen {
        let fingerprint: String
        let text: Set<String>
        let loading: Bool

        init(_ observation: PhoneObservation) {
            var hasher = Hasher()
            var visible = Set<String>()
            var loading = false
            var ignoredDepth: Int?
            for node in observation.nodes {
                if let depth = ignoredDepth, node.depth > depth { continue }
                ignoredDepth = nil
                if node.covered || node.type.hasSuffix("StatusBar") || node.type.hasSuffix("ScrollIndicator") {
                    ignoredDepth = node.depth
                    continue
                }
                guard let bounds = observation.screenBounds, IOSPhoneGoalVerification.hasVisibleFrame(node, within: bounds) else { continue }
                if node.type.hasSuffix("ActivityIndicator") { loading = true; continue }
                if node.type.hasSuffix("Other"), node.value?.hasSuffix("%") == true,
                   node.label?.lowercased().contains("scroll bar") == true || node.label?.contains("滚动条") == true { continue }
                let label = node.label ?? ""
                if label == "加载中" || label == "Loading…" { loading = true }
                if label.contains(":"), label.range(of: #"^\d{1,2}:\d\d(:\d\d)?$"#, options: .regularExpression) != nil { continue }
                if !label.isEmpty { visible.insert(label) }
                hasher.combine(node.type)
                hasher.combine(node.identifier)
                hasher.combine(label)
                hasher.combine(node.enabled)
                if !node.type.contains("Secure") { hasher.combine(node.value) }
            }
            self.fingerprint = String(hasher.finalize())
            self.loading = loading
            self.text = visible
        }
    }

    func begin(_ request: IOSPhoneGoalRequest, screen: Screen) -> Bool {
        let key = request.bundleID + "\n" + request.goal
        if goal != key || !pendingCorrection {
            watchdog = DeterministicLoopWatchdog(screenFingerprint: screen.fingerprint)
            goal = key
        } else if watchdog?.beginCorrection() == .correctionLimit {
            return false
        }
        pendingCorrection = false
        return true
    }

    func exclude(_ candidate: IOSPhoneGoalLoop.Candidate, on screen: Screen) -> Bool {
        watchdog?.isIneffective(screenFingerprint: screen.fingerprint, actionKey: candidate.fingerprint) == true
    }

    func record(before: Screen, after: Screen, candidate: IOSPhoneGoalLoop.Candidate,
                decision: SharedGUIDecisionLoopCore.Decision?) -> GUIHandbackReason? {
        let kind: DeterministicLoopWatchdog.ActionKind
        switch candidate.action {
        case .swipe: kind = .scroll
        case .type: kind = .type
        default: kind = .click
        }
        let ratio = after.text.isEmpty ? nil : Double(after.text.subtracting(before.text).count) / Double(after.text.count)
        return watchdog?.record(screenFingerprint: after.fingerprint, actionKey: candidate.fingerprint,
                                kind: kind, newVisibleTextRatio: ratio, isLoading: after.loading,
                                progress: decision?.progress, progressConfidence: decision?.progressConfidence)
    }

    func recordSingleAction() { metrics.actCalls += 1 }

    func finish(_ result: IOSPhoneGoalLoop.Result) {
        let m = result.metrics
        let count = result.steps.count - (result.status == .unknown ? 1 : 0)
        var sample = GUILoopMetrics()
        sample.runCalls = 1
        sample.observeMs = Int(m.observeMs)
        sample.actMs = Int(m.actMs)
        sample.settleMs = Int(m.settleMs)
        sample.decideMs = Int(m.chooseMs + m.adviseMs)
        sample.decisionRequests = m.selectionCalls + m.reviewCalls
        sample.totalSteps = max(0, count)
        sample.localDeterministicSteps = m.localActions
        sample.decisionAppliedSteps = max(0, count - m.localActions)
        if result.status == .handback {
            sample.handbackReasonCodes = [result.guiReason ?? .handback]
        }
        switch result.reasonCode {
        case .oscillation, .loopDetected, .waitBudgetExhausted, .screenUnchanged, .correctionLimit:
            pendingCorrection = true
        default:
            pendingCorrection = false
        }
        metrics.merge(sample)
    }
}

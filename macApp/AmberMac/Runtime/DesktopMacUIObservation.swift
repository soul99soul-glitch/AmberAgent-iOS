import AppKit
import ApplicationServices
import Carbon

extension ContinuousClock.Instant {
    var elapsedMs: Int {
        let parts = duration(to: .now).components
        return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
    }
}

// Registered before dispatch. The callback and disposal both run on the main loop.
@MainActor private final class MacUISettle {
    private var observer: AXObserver?
    private var lastEvent: ContinuousClock.Instant?

    init(pid: pid_t?) {
        guard let pid, AXIsProcessTrusted() else { return }
        var value: AXObserver?
        guard AXObserverCreate(pid, { _, _, _, context in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<MacUISettle>.fromOpaque(context).takeUnretainedValue().lastEvent = .now
            }
        }, &value) == .success, let value else { return }
        observer = value
        let app = AXUIElementCreateApplication(pid)
        for event in [kAXValueChangedNotification, kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification,
                      kAXSelectedChildrenChangedNotification, kAXWindowCreatedNotification, kAXLayoutChangedNotification] {
            AXObserverAddNotification(value, app, event as CFString, Unmanaged.passUnretained(self).toOpaque())
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(value), .commonModes)
    }

    func close() {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil
    }

    func wait(service: DesktopMacUIService, previous: MacUIFrame?) async throws {
        let start = ContinuousClock.now
        var pixels: [UInt8]?
        while start.elapsedMs < 1500 {
            try service.checkStep()
            if let lastEvent {
                if start.elapsedMs >= 120 && lastEvent.elapsedMs >= 120 { return }
            } else if let previous, previous.display == nil, previous.maskCoverage == "complete",
                      CGPreflightScreenCaptureAccess(), let current = try? await service.thumbnail(previous) {
                if let pixels, zip(current, pixels).reduce(0, { $0 + abs(Int($1.0) - Int($1.1)) }) < current.count * 2,
                   start.elapsedMs >= 120, self.lastEvent == nil { return }
                pixels = current
            } else if start.elapsedMs >= 120 { return }
            try await Task.sleep(for: .milliseconds(min(60, max(1, 1500 - start.elapsedMs))))
        }
    }
}

struct MacUILiveOutput: Sendable {
    let id: String
    let envelope: String
    let lines: String
    let image: String?
}

extension MacUIFrame {
    // A single action has no goal predicate. Verify only an observed change
    // to the same named display, never a focus shift or a newly appearing row.
    func hasDisplayChange(since prior: MacUIFrame) -> Bool {
        guard let window, window == prior.window, root == prior.root,
              maskCoverage == "complete", prior.maskCoverage == "complete",
              !tree.trimmed, !prior.tree.trimmed else { return false }
        return tree.rows.contains { row in
            guard let value = row.node.displayValue, !value.contains(DesktopHistoryRedaction.mask),
                  !row.node.showsClock,
                  let old = prior.tree.rows.first(where: { $0.element == row.element })?.node,
                  let before = old.displayValue, !old.showsClock, !before.contains(DesktopHistoryRedaction.mask) else { return false }
            return old.role == row.node.role && old.label == row.node.label && before != value
        }
    }
}

extension DesktopMacUIService {
    fileprivate func thumbnail(_ previous: MacUIFrame) async throws -> [UInt8] {
        guard isCurrent(previous) else { throw MacUIError.target_changed }
        let (image, _) = try await capture(previous, maxEdge: 80)
        var bytes = [UInt8](repeating: 0, count: 48 * 32)
        try bytes.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(data: buffer.baseAddress, width: 48, height: 32, bitsPerComponent: 8,
                                      bytesPerRow: 48, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            else { throw MacUIError.capture_failed }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 48, height: 32))
        }
        return bytes
    }

    func receipt(_ status: String, error: MacUIError? = nil, fresh: Bool = true, verified: Bool = false) throws -> String {
        // A rejected request never observed a new frame. Keep the prior observation attached
        // to its original tool result, separately from the rejection's own diagnostics.
        let retained = !fresh && error == .invalid_args && !call.schemaValid && call.dispatched == 0 && frame != nil
        var fields: [String: Any] = ["ok":error == nil, "status":status, "via":lastVia,
            "verification":verified ? "verified" : "unverified",
            "fresh_observation_available":(fresh || retained) && frame != nil]
        if verified, let window = frame?.window { recordProgress(in: window) }
        if let trace = call.arguments {
            fields["raw_arguments_present"] = trace.present
            fields["argument_types"] = trace.fields
            fields["parsed_steps_count"] = trace.steps
            fields["schema_valid"] = call.schemaValid
            fields["normalized_steps_count"] = call.schemaValid ? call.stepCount : 0
        }
        fields["llm_ms"] = llmMs
        fields["duration_ms"] = call.started.elapsedMs
        fields["mode"] = call.mode.rawValue
        fields["steps_count"] = call.stepCount
        fields["dispatched_steps"] = call.dispatched
        fields["effect"] = call.effect ?? (lastVia.isEmpty ? "none" : "dispatched")
        fields["code"] = error?.rawValue
        if call.strategyExhausted { fields["strategy_exhausted"] = true }
        if error != nil {
            fields["stage"] = call.stage.rawValue
            fields["reason"] = call.reason
            fields["failed_predicate"] = call.reason
            fields["field"] = call.field
            fields["failed_step_index"] = call.index
            fields["message"] = call.hint
            if error == .user_yielded || error == .cancelled { fields["cancelled"] = true }
        }
        fields["same_process"] = call.sameProcess
        fields["same_window"] = call.sameWindow
        fields["same_frame"] = call.sameFrame
        fields["frontmost"] = call.frontmost
        fields["candidate_count"] = call.candidates
        fields["decision_route"] = call.route
        fields["confidence_band"] = call.confidence
        fields["image_sent"] = call.imageSent
        if fresh, let frame {
            fields["ax_count"] = frame.tree.rows.count
            fields["traversal_incomplete"] = frame.tree.truncated || frame.root == nil
            fields["output_trimmed"] = frame.tree.trimmed
            fields["mask_coverage"] = frame.maskCoverage
            fields["masked"] = !frame.tree.masks.isEmpty
            fields["image_attached"] = frame.image != nil
        }
        if fresh || retained { fields["snapshot_id"] = frame?.id }
        var counters = try DesktopMacUITools.object(String(decoding: JSONEncoder().encode(metrics), as: UTF8.self))
        counters["run_share"] = metrics.runShare
        counters["decision_step_share"] = metrics.decisionStepShare
        counters["decision_acceptance"] = Double(metrics.decisionAppliedSteps) / Double(max(1, metrics.decisionRequests))
        fields["metrics"] = counters
        lastReceipt = try DesktopMacUITools.json(fields)
        if !retained { observationReceipt = lastReceipt }
        return lastReceipt
    }

    func liveOutput() throws -> MacUILiveOutput? {
        guard var frame, let receipt = try? DesktopMacUITools.object(observationReceipt),
              receipt["snapshot_id"] as? String == frame.id else { return nil }
        frame.includeWindows = lastDeliveredWindows != frame.windows
        let nodes = frame.tree.rows.map(\.node)
        frame.changed = frame.tree.rows.enumerated().compactMap { index, row in
            lastDeliveredWindow == frame.window?.id && lastDeliveredNodes.indices.contains(index) && lastDeliveredNodes[index] == row.node ? nil : row.ref
        }
        let (text, image) = try frame.output(front: frame.windows.first(where: { $0.pid == frame.frontPID })?.bundle, warnings: frame.warnings)
        var envelope = try DesktopMacUITools.object(text)
        envelope.merge(receipt) { _, new in new }
        if let selector = call.selector, call.stage == .locate, call.reason != nil {
            let hints = frame.nearbyControls(for: selector)
            if !hints.isEmpty { envelope["nearby_controls"] = hints }
        }
        lastDeliveredWindow = frame.window?.id
        lastDeliveredWindows = frame.windows
        lastDeliveredNodes = nodes
        return try MacUILiveOutput(id: frame.id, envelope: DesktopMacUITools.json(envelope), lines: frame.lines, image: image)
    }

    func performStep(_ prepared: DesktopMacUITools.Prepared, approved: Bool, automatic: Bool, decisionGeneration: Int? = nil) async throws {
        call.stage = .pre_write
        switch prepared {
        case .window(let plan): call.expected = plan.window
        case .launch(_, let bundle): call.expected = nil; call.bundle = bundle
        }
        let previous = frame
        let observer = call.expected.map { MacUISettle(pid: $0.pid) }
        defer { observer?.close() }
        if automatic {
            writeAllowed = { [weak self] in
                guard let self, canPerform(prepared.level) else { return false }
                if case .window(let plan) = prepared, plan.finalCommit && !canPerform(.l3) { return false }
                return decisionGeneration == nil || decision?.generation == decisionGeneration
            }
        }
        defer { writeAllowed = nil }
        try checkStep()
        let start = ContinuousClock.now
        // A single open_app releases its write lease before the first stable AX frame.
        if case .launch = prepared { input.keepMonitor(true) }
        defer { if case .launch = prepared { input.keepMonitor(false) } }
        let result = try await act(prepared, approved: approved)
        recordDispatch(result.via, elapsed: start.elapsedMs)
        writeAllowed = nil
        let settle = ContinuousClock.now
        let window: MacUIWindow
        var prior: MacUIFrame?
        do {
            defer { metrics.settleMs += settle.elapsedMs }
            switch prepared {
            case .window(let plan):
                window = plan.window
                prior = previous?.window == window ? previous : nil
                try await observer?.wait(service: self, previous: prior)
            case .launch:
                guard let identity = result.launch else { throw MacUIError.target_changed }
                window = try await waitForLaunch(identity)
            }
        }
        try checkStep()
        call.expected = window
        let scope = try DesktopMacUITools.Observation(DesktopMacUITools.json(["window_id": window.id]))
        try await snapshot(scope, allowEmpty: true, expectedWindow: window, after: prior)
        call.awaitingVerification = false
        if let prior, let current = frame, current.maskCoverage == "complete", !current.tree.trimmed,
           current.fingerprint != prior.fingerprint { recordProgress(in: window) }
    }
}

// Carry the failed check across the AX queue without copying screen evidence.
enum MacUITargetFailure: String, Error {
    case window_binding_missing, window_not_visible, window_id_changed, window_ambiguous
    case bundle_id_mismatch, window_id_mismatch
    case process_changed, frontmost_changed, window_frame_changed, display_layout_changed
    case point_obscured, ax_window_mismatch, focus_root_changed, input_focus_changed
    case target_ref_stale, pixel_changed, launch_timeout
}

// One invocation, scoped to its original target. Never persist identities or screen evidence.
struct MacUICall {
    enum Stage: String { case parse, window_select, locate, pre_write, post_verify, decision }
    enum Mode: String { case snapshot, act, steps, goal, run }
    struct Key: Hashable {
        let bundle: String
        let window: String?
        let stage: Stage
        let reason: String
        let strategy: String?
    }
    let started = ContinuousClock.now
    var mode: Mode = .snapshot
    var stage: Stage = .window_select
    var reason: String?
    var arguments: DesktopMacUITools.ArgumentTrace?
    var schemaValid = false
    var hint: String?
    var field: String?
    var expected: MacUIWindow?
    var bundle = ""
    var windowID: String?
    var stepCount = 0
    var index: Int?
    var dispatched = 0
    var awaitingVerification = false
    var effect: String?
    var sameProcess: Bool?
    var sameWindow: Bool?
    var sameFrame: Bool?
    var frontmost: Bool?
    var candidates: Int?
    var route: String?
    var confidence: String?
    var imageSent = false
    var reviewed = false
    var menuRequested = false
    var strategyExhausted = false
    var selector: MacUICondition?
    var strategy: String?

    mutating func bind(_ flow: DesktopMacUIFlow) {
        schemaValid = true
        mode = flow.steps.isEmpty ? .goal : .steps
        stepCount = flow.steps.count
        bundle = flow.bundle
        windowID = flow.windowID
    }

    mutating func beginImageReview(frame: MacUIFrame, allowed: Bool) -> Bool {
        guard allowed, !reviewed, !imageSent, frame.maskCoverage == "complete" else { return false }
        reviewed = true
        return true
    }

    mutating func beginReview(_ decision: SharedGUIDecisionLoopCore.Decision, frame: MacUIFrame) -> Bool {
        guard !reviewed, decision.action == .handback(.lowConfidence), frame.root != nil else { return false }
        reviewed = true
        return true
    }

    mutating func compare(_ target: MacUIWindow, _ actual: MacUIWindow?, front: pid_t?) {
        sameProcess = actual?.pid == target.pid && actual?.launched == target.launched && actual?.bundle == target.bundle
        sameWindow = sameProcess == true && actual?.id == target.id && actual?.layer == target.layer
        sameFrame = actual?.frame == target.frame
        frontmost = front == target.pid
    }
}

enum MacUILocationFailure: String, Error {
    case missing, ambiguous, tree_incomplete, disabled, child_sheet_opened

    var hint: String {
        switch self {
        case .child_sheet_opened: "出现子窗口或表单，已停止操作，未读取其内容。"
        case .missing: "未找到目标。核对当前帧的准确名称或菜单路径。"
        case .ambiguous: "有多个匹配。用角色或可唯一识别的控件区分。"
        case .tree_incomplete: "控件树不完整。缩小范围或改用已知菜单，不能据此判定目标不存在。"
        case .disabled: "目标不可用。先核实前置条件或等待启用。"
        }
    }

    static func check(count: Int, incomplete: Bool, enabled: Bool) throws {
        guard !incomplete else { throw Self.tree_incomplete }
        guard count > 0 else { throw Self.missing }
        guard count == 1 else { throw Self.ambiguous }
        guard enabled else { throw Self.disabled }
    }
}

extension DesktopMacUIService {
    func recordDispatch(_ via: String, elapsed: Int) {
        lastVia = via
        metrics.actMs += elapsed
        metrics.totalSteps += 1
        call.dispatched += 1
        call.stage = .post_verify
        call.awaitingVerification = true
    }

    func beginCall(_ name: String) {
        lastVia = ""
        lastReceipt = ""
        call = MacUICall()
        if name == DesktopMacUITools.act {
            metrics.actCalls += 1
            call.mode = .act
            call.index = 0
            call.stepCount = 1
            call.stage = .pre_write
            call.expected = frame?.window ?? lastTarget
        } else if name == DesktopMacUITools.run {
            call.mode = .run
            metrics.runCalls += 1
        }
    }

    func beginRejectedAction(_ raw: String) {
        beginCall(DesktopMacUITools.act)
        call.arguments = .init(raw, name: DesktopMacUITools.act, active: false)
        call.schemaValid = (try? DesktopMacUITools.Request(raw)) != nil
    }

    func recordProgress(in window: MacUIWindow) {
        noProgress = 0
        failures = failures.filter { $0.key.bundle != window.bundle || ($0.key.window != nil && $0.key.window != window.id) }
        exhausted = exhausted.filter { failures[$0.key] != nil }
    }

    func didDrainSteer() {
        // A user correction supersedes a strategy stop, never a safety stop.
        if stopReason == .stalled { stopReason = nil }
        noProgress = 0
        failures.removeAll()
        exhausted.removeAll()
        corrections.removeAll()
    }

    func checkStrategy(_ plan: Plan, frame: MacUIFrame) throws {
        let action = call.mode.rawValue + "|" + plan.semanticKey + "|" + plan.request.menuPath.joined(separator: "/")
        call.strategy = action
        if exhausted.contains(where: { key, value in
            key.bundle == plan.window.bundle && key.window == plan.window.id &&
                value.action == action && value.screen == frame.fingerprint
        }) {
            call.strategyExhausted = true
            throw GUIHandbackReason.correctionLimit
        }
    }

    func recordFailure(_ error: Error, code: MacUIError, previous: String?, partial: Bool) async {
        let location = error as? MacUILocationFailure
        let handback = error as? GUIHandbackReason
        if call.menuRequested, location != nil, !call.awaitingVerification { call.stage = .locate }
        let drift = location == nil && (code == .target_changed || code == .stale_snapshot)
        let predicate = (error as? MacUITargetFailure) ?? (error as? DesktopMacUIInput.DispatchFailure)?.predicate
        let reason: String
        if code == .invalid_args, call.arguments?.missing == true { reason = "arguments_missing" }
        else if code == .stale_snapshot { reason = "snapshot_expired" }
        else if code == .target_changed, let predicate { reason = predicate.rawValue }
        else if drift, call.frontmost == false { reason = MacUITargetFailure.frontmost_changed.rawValue }
        else { reason = location?.rawValue ?? handback?.rawValue ?? code.rawValue }
        call.reason = reason
        call.hint = location?.hint ?? code.message
        if code == .invalid_args, let issue = error as? DesktopMacUITools.InvalidArgument {
            call.field = issue.field
            call.hint = "\(issue.field)\(issue.hint)，未执行。"
        } else if code == .target_changed, predicate == .bundle_id_mismatch || predicate == .window_id_mismatch {
            call.field = predicate == .bundle_id_mismatch ? "bundle_id" : "window_id"
            call.hint = "指定的应用或窗口与快照不一致，请重新观察目标窗口。"
        } else if code == .stale_snapshot {
            call.field = "snapshot_id"
        } else if reason == "arguments_missing" {
            call.hint = "缺少必填参数，未执行。请按工具定义补齐。"
        } else if predicate == .point_obscured {
            call.hint = "无法确认点击点命中目标，请检查遮挡并重新观察。"
        } else if call.stage == .window_select && (location == .missing || predicate == .window_not_visible) {
            call.hint = "没有匹配窗口。核对应用和窗口，尚未启动时单独使用 open_app。"
        } else if handback == .lowConfidence {
            call.hint = "决策证据不足。仅继续当前帧能唯一定位的确定步骤，禁止重放已派发动作。"
        }
        if code == .consent_revoked || code == .cancelled {
            stopReason = .revokedOrCancelled
            discardFrame()
        }
        if partial || code == .outcome_unknown {
            call.effect = code == .outcome_unknown ? "unknown" : "partial"
            discardFrame()
            return
        }
        if code == .user_yielded {
            failures.removeAll()
            discardFrame()
            return
        }
        if call.awaitingVerification || location == .child_sheet_opened {
            discardFrame()
            if call.awaitingVerification {
                call.stage = .post_verify
                call.effect = "dispatched"
            }
            call.hint = (call.hint ?? "") + " 切窗后请重新用 mac_ui_snapshot 绑定，禁止重放已派发步骤。"
        }
        if guardStopped { return }
        if [.secure_input, .ax_denied, .screen_denied, .post_denied, .unsupported_action].contains(code)
            || drift || (location != nil && !call.menuRequested && (call.mode == .act || call.stage == .pre_write)) {
            discardFrame()
        }
        guard call.mode != .snapshot || location == .child_sheet_opened,
              ![.steered, .approval_required, .busy, .invalid_args].contains(code) else { return }
        let key = MacUICall.Key(bundle: call.expected?.bundle ?? call.bundle,
            window: call.expected?.id ?? call.windowID, stage: call.stage, reason: reason, strategy: call.strategy)
        // A fresh observation from this attempt already spends the observation budget.
        // Never probe an unbound, stale or switched window just to obtain a second sample.
        if call.menuRequested, location != nil, let current = frame,
           let window = call.expected, current.window == window, current.root != nil {
            do {
                try checkStep()
                guard isCurrent(current) else { throw MacUIError.target_changed }
                if current.id == previous {
                    let request = try DesktopMacUITools.json(["window_id": window.id, "image": false, "menu_shortcuts": true])
                    try await snapshot(.init(request), allowEmpty: true, expectedWindow: window)
                } else if current.menu.isEmpty {
                    let lines = try await MacAX.perform { MacAX.application(window.pid).shortcuts() }
                    try checkStep()
                    guard isCurrent(current) else { throw MacUIError.target_changed }
                    attachMenu(lines)
                }
            } catch {
                discardFrame()
                if let failure = error as? MacUIError, failure == .cancelled || failure == .consent_revoked {
                    stopReason = .revokedOrCancelled
                    call.reason = failure.rawValue
                    call.hint = failure.message
                    return
                }
            }
        }
        noProgress += 1
        let count = (failures[key] ?? 0) + 1
        failures[key] = count
        if count >= 3 || noProgress >= 4 || call.strategyExhausted {
            call.strategyExhausted = true
            stopReason = .stalled
            call.hint = "连续操作无进展，停止重试，说明阻碍和已派发步骤。"
        } else if count == 2 {
            call.strategyExhausted = true
            if let action = call.strategy, let frame, frame.window == call.expected {
                exhausted[key] = (action, frame.fingerprint)
            }
            call.hint = "当前策略已连续失败。请改用其他控件、单步菜单或快捷键、业务工具，禁止重放已派发动作。"
                + (call.awaitingVerification ? " 切窗后重新用 mac_ui_snapshot 绑定。" : "")
        }
    }
}

struct MacUILaunch {
    static let budgetMs = 3500
    let pid: pid_t
    let bundle: String
    let launched: Date?
    let initialFront: pid_t?
    let launcher: NSRunningApplication?
    private var bound: MacUIWindow?
    private var stableRoot: MacAX?
    private var stableSince = 0
    private var activated = false

    init(pid: pid_t, bundle: String, launched: Date?, initialFront: pid_t?, launcher: NSRunningApplication? = nil) {
        self.pid = pid
        self.bundle = bundle
        self.launched = launched
        self.initialFront = initialFront
        self.launcher = launcher
    }

    // The first observed window pins the instance, even while AX is still starting.
    mutating func candidate(_ windows: [MacUIWindow], front: pid_t?, launcherExited: Bool) throws -> MacUIWindow? {
        guard !MacUIWindow.protectedBundle(bundle) else { throw MacUIError.target_changed }
        let targets = windows.filter { $0.layer == 0 && $0.bundle == bundle }
        if bound == nil, !activated, front == initialFront, front != pid,
           !launcherExited || !targets.contains(where: { $0.pid == front }) { return nil }
        guard let front, front == pid || launcherExited else { throw MacUITargetFailure.frontmost_changed }
        if front != pid, targets.contains(where: { $0.pid != front }) {
            throw MacUITargetFailure.window_ambiguous
        }
        let candidate = MacUIWindow.foremost(targets, pid: front)
        if let bound {
            guard front == bound.pid else { throw MacUITargetFailure.frontmost_changed }
            let current = try bound.requireIdentity(candidate)
            if current.frame != bound.frame { stableRoot = nil; self.bound = current }
            return current
        }
        activated = true
        guard let first = candidate else { return nil }
        guard first.launched != nil, !first.frame.isEmpty,
              front != pid || first.launched == launched else { throw MacUITargetFailure.process_changed }
        bound = first
        return first
    }

    mutating func ready(root: MacAX?, elapsed: Int) throws -> MacUIWindow? {
        guard elapsed < Self.budgetMs else { throw MacUITargetFailure.launch_timeout }
        guard let root else { stableRoot = nil; return nil }
        if root != stableRoot {
            stableRoot = root
            stableSince = elapsed
            return nil
        }
        return elapsed - stableSince >= 120 ? bound : nil
    }
}

extension DesktopMacUIService {
    func waitForLaunch(_ identity: MacUILaunch) async throws -> MacUIWindow {
        var launch = identity
        let start = ContinuousClock.now
        while start.elapsedMs < MacUILaunch.budgetMs {
            try checkStep()
            guard !IsSecureEventInputEnabled() else { throw MacUIError.secure_input }
            let front = NSWorkspace.shared.frontmostApplication
            let exited = launch.launcher?.isTerminated == true
            if exited, front?.processIdentifier != launch.initialFront, front?.bundleIdentifier != launch.bundle {
                throw MacUIError.target_changed
            }
            if let target = try launch.candidate(MacUIWindow.visible(), front: front?.processIdentifier, launcherExited: exited) {
                guard AXIsProcessTrusted() else { throw MacUIError.ax_denied }
                let root = try await MacAX.perform { () -> MacAX? in
                    let app = MacAX.application(target.pid)
                    guard let root = MacAX.window(target), app.element(kAXFocusedWindowAttribute) == root else { return nil }
                    try root.checkSensitiveDialog(in: target)
                    _ = try app.checkedFocus()
                    return root
                }
                if let ready = try launch.ready(root: root, elapsed: start.elapsedMs) { return ready }
            }
            try await Task.sleep(for: .milliseconds(min(60, max(1, MacUILaunch.budgetMs - start.elapsedMs))))
        }
        throw MacUITargetFailure.launch_timeout
    }
}

extension MacUIFrame {
    func nearbyControls(for selector: MacUICondition) -> [[String: String]] {
        let eligible = tree.rows.filter {
            !$0.node.secure && !$0.node.hidden && !$0.node.editable && !$0.node.label.isEmpty &&
                ($0.node.actions.contains(kAXPressAction) || ["AXButton", "AXTab", "AXLink", "AXRow"].contains($0.node.role))
        }
        func similar(_ row: MacUITree<MacAX>.Row) -> Bool {
            row.node.label.localizedCaseInsensitiveContains(selector.label) ||
                selector.label.localizedCaseInsensitiveContains(row.node.label)
        }
        return (eligible.filter(similar) + eligible.filter { !similar($0) }).prefix(5).map {
            ["ref":$0.ref, "role":$0.node.role, "label":String(DesktopHistoryRedaction.redact($0.node.label).prefix(48))]
        }
    }
}

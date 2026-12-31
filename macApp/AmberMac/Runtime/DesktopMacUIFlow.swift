import AppKit
import Carbon

struct MacUICondition: Sendable {
    enum Kind: String { case visible, enabled, selected, absent, value_equals, goal_reached }
    let kind: Kind
    let label: String
    let role: String?
    let value: String?

    init(_ raw: Any?, semantic: Bool) throws {
        guard let object = raw as? [String:String], let kind = Kind(rawValue: object["kind"] ?? ""),
              Set(object.keys).isSubset(of: ["kind","role","label","value","description"]),
              kind != .goal_reached || semantic, kind != .value_equals || object["value"] != nil,
              let label = object[kind == .goal_reached ? "description" : "label"], !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw MacUIError.invalid_args }
        self.kind = kind
        self.label = label
        role = object["role"]
        value = object["value"]
    }

    func matches(_ node: MacUINode) -> Bool {
        node.label == label && (role == nil || node.role == role || node.role.lowercased() == "ax" + (role ?? "").lowercased())
    }

    func met(_ frame: MacUIFrame) async throws -> Bool {
        guard kind != .goal_reached else { return false }
        let rows = frame.tree.rows.filter { matches($0.node) }
        if kind == .absent {
            return frame.root != nil && !frame.tree.truncated && !frame.tree.trimmed && rows.isEmpty
        }
        guard rows.count == 1, let row = rows.first else { return false }
        switch kind {
        case .visible: return true
        case .enabled: return row.node.enabled
        case .selected: return row.node.selected
        case .value_equals:
            return try await MacAX.perform {
                guard !IsSecureEventInputEnabled(), !row.element.secure, row.element.inspect() == row.node,
                      let current = row.element.value(kAXValueAttribute) as? String else { return false }
                return current == value
            }
        default: return false
        }
    }
}

struct DesktopMacUIFlow {
    struct GoalKey: Hashable {
        let bundle: String
        let goal: String
    }

    struct Progress {
        var watchdog: DeterministicLoopWatchdog
        var recentSteps: [String] = []

        mutating func record(_ key: String, changed: Bool) {
            recentSteps = Array(recentSteps.suffix(3)) + [String(key.prefix(120)) + (changed ? " changed" : " unchanged")]
        }
    }

    typealias Tools = DesktopMacUITools
    struct Step {
        var arguments: Tools.Object
        let selector: MacUICondition?

        init(_ raw: Tools.Object) throws {
            var arguments = raw
            guard arguments["snapshot_id"] == nil, arguments["to"] == nil,
                  arguments["bundle_id"] == nil, arguments["window_id"] == nil else { throw MacUIError.invalid_args }
            if let target = arguments.removeValue(forKey: "target") {
                guard var object = target as? [String:String], Set(object.keys).isSubset(of: ["role","label"]) else { throw MacUIError.invalid_args }
                object["kind"] = "visible"
                selector = try MacUICondition(object, semantic: false)
            } else { selector = nil }
            self.arguments = arguments
            let request = try Tools.Request(bind(snapshot: "validate", ref: selector == nil ? nil : "e1"))
            guard ![.open_app,.focus_app,.drag].contains(request.action),
                  request.action != .type || selector != nil else { throw MacUIError.invalid_args }
        }

        func bind(snapshot: String, ref: String?) throws -> String {
            var object = arguments
            object["snapshot_id"] = snapshot
            if let ref { object["target"] = ["ref":ref] }
            return try Tools.json(object)
        }

        func resolve(_ frame: MacUIFrame) throws -> String {
            guard let selector else { return try bind(snapshot: frame.id, ref: nil) }
            let rows = frame.tree.rows.filter { selector.matches($0.node) }
            try MacUILocationFailure.check(count: rows.count, incomplete: rows.isEmpty && (frame.root == nil || frame.tree.truncated || frame.tree.trimmed),
                                           enabled: rows.first?.node.enabled == true)
            return try bind(snapshot: frame.id, ref: rows[0].ref)
        }
    }

    let bundle: String
    let windowID: String?
    let goal: String
    let completion: MacUICondition
    let steps: [Step]
    let slots: [MacUITextSlot]

    init(_ raw: String, active: Bool) throws {
        let args = try Tools.object(raw)
        guard Set(args.keys).isSubset(of: ["goal","bundle_id","window_id","completion","steps","text_slots"]),
              let goal = args["goal"] as? String, !goal.isEmpty,
              let bundle = args["bundle_id"] as? String, !MacUIWindow.protectedBundle(bundle),
              let prefix = (args["steps"] ?? []) as? [Tools.Object], prefix.count <= 12,
              !prefix.isEmpty || (active && args["steps"] == nil),
              let slots = (args["text_slots"] ?? []) as? [[String:String]], slots.count <= 4, active || slots.isEmpty
        else { throw MacUIError.invalid_args }
        self.goal = goal
        self.bundle = bundle
        windowID = try args["window_id"].map(Tools.windowID)
        completion = try MacUICondition(args["completion"], semantic: active)
        steps = try prefix.map(Step.init)
        self.slots = try slots.map(MacUITextSlot.init)
        guard Set(self.slots.map(\.id)).count == slots.count else { throw MacUIError.invalid_args }
    }
}

extension DesktopMacUIService {
    func beginGoal(_ key: DesktopMacUIFlow.GoalKey, screen: String) throws -> DesktopMacUIFlow.Progress {
        guard var progress = corrections[key] else {
            return .init(watchdog: .init(screenFingerprint: screen))
        }
        if let stop = progress.watchdog.beginCorrection() { throw stop }
        corrections[key] = nil
        return progress
    }

    func waitUntil(_ condition: MacUICondition, window: MacUIWindow) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < end {
            try checkStep()
            try await snapshot(.init(DesktopMacUITools.json(["window_id":window.id,"image":false])), expectedWindow: window)
            guard let frame, frame.window == window else { throw MacUIError.target_changed }
            if try await condition.met(frame) { return }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw MacUIError.wait_timeout
    }

    func canRestore(_ window: MacUIWindow, windows: [MacUIWindow], front: pid_t?) -> Bool {
        verifyPeer == nil && front == getpid() && canPerform(.l2) && window.launched != nil && !window.protected &&
            MacUIWindow.select(windows, id: call.windowID, front: nil, bundle: window.bundle) == window
    }

    private func restoreFromAmber(_ window: MacUIWindow) async throws {
        try await verifyAccess()
        let lease = try input.arm()
        defer { input.finish(lease) }
        try await input.installMonitor(lease)
        try checkStep()
        guard !IsSecureEventInputEnabled() else { throw MacUIError.secure_input }
        let windows = MacUIWindow.visible()
        guard canRestore(window, windows: windows, front: NSWorkspace.shared.frontmostApplication?.processIdentifier),
              let app = NSRunningApplication(processIdentifier: window.pid), app.launchDate == window.launched,
              app.bundleIdentifier == window.bundle else { throw MacUIError.target_changed }
        let needsRaise = MacUIWindow.foremost(windows, pid: window.pid) != window
        if needsRaise && !AXIsProcessTrusted() { throw MacUIError.ax_denied }
        discardFrame()
        try input.commit(lease) {}
        guard app.activate(options: []) else { throw MacUIError.outcome_unknown }
        if needsRaise { try await raiseWindow(window) }
        for _ in 0..<16 {
            try checkStep()
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if front == window.pid,
               MacUIWindow.foremost(MacUIWindow.visible(), pid: window.pid) == window { return }
            guard front == getpid() || front == window.pid else { throw MacUITargetFailure.frontmost_changed }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw MacUIError.target_changed
    }

    func flowWindow(_ flow: DesktopMacUIFlow, windows: [MacUIWindow]) throws -> MacUIWindow {
        let selected = MacUIWindow.select(windows, id: flow.windowID, front: nil, bundle: flow.bundle)
        // A new observation may rebind. An implicit continuation cannot follow a switch or relaunch.
        if let prior = lastTarget, prior.bundle == flow.bundle, flow.windowID == nil || flow.windowID == prior.id {
            call.expected = prior
            try prior.requireIdentity(selected)
        }
        guard let selected else { throw MacUITargetFailure.window_not_visible }
        return selected
    }

    func runFlow(_ raw: String) async throws -> String {
        let active = decisionActive
        let generation = decision?.generation
        call.arguments = .init(raw, name: DesktopMacUITools.run, active: active)
        call.stage = .parse
        let flow = try DesktopMacUIFlow(raw, active: active)
        call.bind(flow)
        call.stage = .window_select
        let start = ContinuousClock.now
        try checkStep()
        let window = try flowWindow(flow, windows: MacUIWindow.visible())
        call.expected = window
        if verifyPeer == nil, NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() {
            try await restoreFromAmber(window)
        }
        let scope = try DesktopMacUITools.Observation(DesktopMacUITools.json(["window_id":window.id]))
        try await snapshot(scope, allowEmpty: true, expectedWindow: window)
        if let frame, try await flow.completion.met(frame) {
            corrections[.init(bundle: flow.bundle, goal: flow.goal)] = nil
            return try receipt("completed", verified: true)
        }
        input.keepMonitor(true)
        defer { input.keepMonitor(false) }
        let lease = try input.arm()
        do { try await input.installMonitor(lease) }
        catch { input.finish(lease); throw error }
        input.finish(lease)
        try checkStep()
        if canPerform(.l2), try await enableAccessibilityIfNeeded(window) {
            try await snapshot(scope, allowEmpty: true, expectedWindow: window)
            if let frame, try await flow.completion.met(frame) {
                corrections[.init(bundle: flow.bundle, goal: flow.goal)] = nil
                return try receipt("completed", verified: true)
            }
        }
        return try await runSteps(flow, initialWindow: window, scope: scope, active: active, generation: generation, start: start) { plan, version in
            try await performStep(.window(plan), approved: false, automatic: true, decisionGeneration: version)
        }
    }

    func runSteps(_ flow: DesktopMacUIFlow, initialWindow: MacUIWindow, scope: DesktopMacUITools.Observation,
                  active: Bool, generation: Int?, start: ContinuousClock.Instant,
                  dispatch: (Plan, Int?) async throws -> Void) async throws -> String {
        var window = initialWindow
        var index = 0
        var goal = DesktopMacUIGoal(slots: flow.slots)
        let key = DesktopMacUIFlow.GoalKey(bundle: flow.bundle, goal: flow.goal)
        var progress = try beginGoal(key, screen: frame?.fingerprint ?? "")
        var completed = false
        defer { corrections[key] = completed ? nil : progress }
        for stepIndex in 0..<20 {
            call.index = stepIndex
            call.menuRequested = false
            call.selector = nil
            call.strategy = nil
            call.stage = .locate
            try checkStep()
            guard start.elapsedMs < 180_000 else { throw MacUIError.step_limit }
            guard var before = frame, before.window == window else { throw MacUITargetFailure.window_binding_missing }
            let dynamic = index >= flow.steps.count
            var answer: SharedGUIDecisionLoopCore.Decision?
            var request: String?
            if !dynamic {
                let step = flow.steps[index]
                call.selector = step.selector
                request = try step.resolve(before)
                if decision?.mode == .shadow, decision?.reason == nil {
                    _ = try? await goal.next(service: self, frame: before, flow: flow, progress: progress)
                    try checkStep()
                }
                index += 1
            } else {
                call.stage = .decision
                guard active else { throw MacUIError.completion_unmet }
                guard decision?.generation == generation, decision?.active == true else { throw MacUIError.decision_unavailable }
                var choice = try await goal.next(service: self, frame: before, flow: flow, progress: progress)
                let needsImage = choice.answer.action == .needsImage
                let review = needsImage
                    ? call.beginImageReview(frame: before, allowed: decision?.screenshots == true &&
                        decision?.provider.supportsImages == true && CGPreflightScreenCaptureAccess())
                    : call.beginReview(choice.answer, frame: before)
                if review {
                    // Rebuild the mask and references on this same root after the model round trip.
                    let refresh = try DesktopMacUITools.Observation(DesktopMacUITools.json(["window_id":window.id, "image":false]))
                    try await snapshot(refresh, allowEmpty: true, expectedWindow: window)
                    guard let next = frame, next.root == before.root, generation == decision?.generation else {
                        throw MacUIError.target_changed
                    }
                    if try await flow.completion.met(next) {
                        completed = true
                        return try receipt("completed", verified: true)
                    }
                    if needsImage {
                        guard next.maskCoverage == "complete" else { throw GUIHandbackReason.handback }
                    } else {
                        guard next.hasNewEvidence(comparedTo: before),
                              try !goal.candidates(next, watchdog: progress.watchdog).isEmpty else { throw GUIHandbackReason.lowConfidence }
                    }
                    before = next
                    choice = try await goal.next(service: self, frame: next, flow: flow, progress: progress, requireImage: needsImage)
                }
                answer = choice.answer
                switch choice.answer.action {
                case .verifyDone: completed = true; return try receipt("verify_goal")
                case .wait: break
                case .select: request = choice.request
                case .handback(let reason):
                    throw reason
                case .needsText, .needsImage: throw GUIHandbackReason.handback
                }
            }
            try checkStep()
            var kind = DeterministicLoopWatchdog.ActionKind.wait
            var actionKey = "wait"
            if let request {
                call.stage = .pre_write
                guard case .window(let plan) = try prepare(request, fromDecision: dynamic), plan.window == window else { throw MacUITargetFailure.window_binding_missing }
                let action = plan.request.action
                kind = action == .scroll ? .scroll : action == .click ? .click : action == .type || action == .set_value ? .type : .other
                actionKey = plan.semanticKey
                if progress.watchdog.isIneffective(screenFingerprint: before.fingerprint, actionKey: actionKey) {
                    throw GUIHandbackReason.screenUnchanged
                }
                if let condition = plan.request.condition {
                    try await waitUntil(condition, window: window)
                } else {
                    guard canPerform(plan.level), !plan.finalCommit || canPerform(.l3) else { throw MacUIError.approval_required }
                    try checkStrategy(plan, frame: before)
                    try await dispatch(plan, dynamic ? generation : nil)
                    if dynamic { metrics.decisionAppliedSteps += 1 } else { metrics.localDeterministicSteps += 1 }
                }
            } else {
                try await Task.sleep(for: .milliseconds(600))
                try await snapshot(scope, expectedWindow: window)
            }
            try checkStep()
            guard let current = frame, let refreshed = current.window, window.sameIdentity(as: refreshed) else { throw MacUIError.target_changed }
            window = refreshed
            if try await flow.completion.met(current) {
                completed = true
                return try receipt("completed", verified: true)
            }
            let visible = current.visibleLabels
            let ratio = Double(visible.subtracting(before.visibleLabels).count) / Double(max(1,visible.count))
            progress.record(actionKey, changed: current.fingerprint != before.fingerprint)
            // A finite prefix may intentionally return to its starting screen (e.g. clear, then re-enter).
            // Keep unchanged-screen, ineffective-action and budget stops for both paths.
            if let stop = progress.watchdog.record(screenFingerprint: current.fingerprint, actionKey: actionKey, kind: kind,
                newVisibleTextRatio: ratio, isLoading: kind == .wait, progress: answer?.progress, progressConfidence: answer?.progressConfidence),
               dynamic || stop != .oscillation {
                throw stop
            }
            if !active && index == flow.steps.count {
                call.stage = .post_verify
                throw MacUIError.completion_unmet
            }
        }
        throw MacUIError.step_limit
    }
}

extension GUIHandbackReason: Error {}

extension DesktopMacUITools.Plan {
    var semanticKey: String {
        if request.action == .click { return Self.clickKey(node: node, point: point) }
        let key = (request.modifiers.sorted() + [request.key]).joined(separator: "+")
        return [request.action.rawValue, node?.role ?? "", node?.label ?? "", key, String(request.dy.signum()),
         String(request.dx.signum())].joined(separator: "|")
    }
    static func clickKey(node: MacUINode?, point: CGPoint?) -> String {
        if let node { return "click|\(node.role)|\(node.label)" }
        guard let point else { return "click" }
        return "click|\(Int(point.x))|\(Int(point.y))"
    }

    var finalCommit: Bool {
        if request.action == .hotkey { return ["return","delete"].contains(request.key) }
        guard [.click,.double_click,.invoke_menu].contains(request.action) else { return false }
        let label = request.menuPath.last ?? node?.label ?? ""
        return ["发送","提交","付款","支付","删除","发布","登录","授权","购买","确认","send","submit","pay","delete","publish","login","buy","confirm"]
            .contains { label.localizedCaseInsensitiveContains($0) }
    }
}

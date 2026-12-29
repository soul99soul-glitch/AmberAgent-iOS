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
            guard arguments["snapshot_id"] == nil, arguments["to"] == nil else { throw MacUIError.invalid_args }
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
            guard rows.count == 1, !frame.tree.truncated, !frame.tree.trimmed else { throw MacUIError.target_changed }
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
              args["window_id"] == nil || args["window_id"] is String,
              let prefix = (args["steps"] ?? []) as? [Tools.Object], prefix.count <= 12,
              !prefix.isEmpty || (active && args["steps"] == nil),
              let slots = (args["text_slots"] ?? []) as? [[String:String]], slots.count <= 4, active || slots.isEmpty
        else { throw MacUIError.invalid_args }
        self.goal = goal
        self.bundle = bundle
        windowID = args["window_id"] as? String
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

    func runFlow(_ raw: String) async throws -> String {
        lastVia = ""
        metrics.runCalls += 1
        let active = decisionActive
        let generation = decision?.generation
        let flow = try DesktopMacUIFlow(raw, active: active)
        let start = ContinuousClock.now
        try checkStep()
        let windows = MacUIWindow.visible()
        guard let window = MacUIWindow.select(windows, id: flow.windowID, front: nil, bundle: flow.bundle) else { throw MacUIError.target_changed }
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
        var index = 0
        var goal = DesktopMacUIGoal(slots: flow.slots)
        let key = DesktopMacUIFlow.GoalKey(bundle: flow.bundle, goal: flow.goal)
        var progress = try beginGoal(key, screen: frame?.fingerprint ?? "")
        for _ in 0..<20 {
            try checkStep()
            guard start.elapsedMs < 180_000 else { throw MacUIError.step_limit }
            guard let before = frame, before.window == window else { throw MacUIError.target_changed }
            let dynamic = index >= flow.steps.count
            var answer: SharedGUIDecisionLoopCore.Decision?
            var request: String?
            if !dynamic {
                request = try flow.steps[index].resolve(before)
                if decision?.mode == .shadow, decision?.reason == nil {
                    _ = try? await goal.next(service: self, frame: before, flow: flow, progress: progress)
                    try checkStep()
                }
                index += 1
            } else {
                guard active else { throw MacUIError.completion_unmet }
                guard decision?.generation == generation, decision?.active == true else { throw MacUIError.decision_unavailable }
                let choice = try await goal.next(service: self, frame: before, flow: flow, progress: progress)
                answer = choice.answer
                switch choice.answer.action {
                case .verifyDone: return try receipt("verify_goal")
                case .wait: break
                case .select: request = choice.request
                case .handback(let reason):
                    corrections[key] = progress
                    throw reason
                case .needsText, .needsImage: throw GUIHandbackReason.handback
                }
            }
            try checkStep()
            var kind = DeterministicLoopWatchdog.ActionKind.wait
            var actionKey = "wait"
            if let request {
                guard case .window(let plan) = try prepare(request, fromDecision: dynamic), plan.window == window else { throw MacUIError.target_changed }
                let action = plan.request.action
                kind = action == .scroll ? .scroll : action == .click ? .click : action == .type || action == .set_value ? .type : .other
                actionKey = plan.semanticKey
                if progress.watchdog.isIneffective(screenFingerprint: before.fingerprint, actionKey: actionKey) {
                    corrections[key] = progress
                    throw GUIHandbackReason.screenUnchanged
                }
                if let condition = plan.request.condition {
                    try await waitUntil(condition, window: window)
                } else {
                    guard canPerform(plan.level), !plan.finalCommit || canPerform(.l3) else { throw MacUIError.approval_required }
                    try await performStep(.window(plan), approved: false, automatic: true,
                                          decisionGeneration: dynamic ? generation : nil)
                    if dynamic { metrics.decisionAppliedSteps += 1 } else { metrics.localDeterministicSteps += 1 }
                }
            } else {
                try await Task.sleep(for: .milliseconds(600))
                try await snapshot(scope, expectedWindow: window)
            }
            try checkStep()
            guard let current = frame, current.window == window else { throw MacUIError.target_changed }
            if try await flow.completion.met(current) { return try receipt("completed", verified: true) }
            let visible = current.visibleLabels
            let ratio = Double(visible.subtracting(before.visibleLabels).count) / Double(max(1,visible.count))
            progress.record(actionKey, changed: current.fingerprint != before.fingerprint)
            if let stop = progress.watchdog.record(screenFingerprint: current.fingerprint, actionKey: actionKey, kind: kind,
                newVisibleTextRatio: ratio, isLoading: kind == .wait, progress: answer?.progress, progressConfidence: answer?.progressConfidence) {
                corrections[key] = progress
                throw stop
            }
            if !active && index == flow.steps.count {
                corrections[key] = progress
                throw MacUIError.completion_unmet
            }
        }
        corrections[key] = progress
        throw MacUIError.step_limit
    }
}

extension GUIHandbackReason: Error {}

extension DesktopMacUITools.Plan {
    var semanticKey: String {
        if request.action == .click { return Self.clickKey(node: node, point: point) }
        return [request.action.rawValue, node?.role ?? "", node?.label ?? "", request.key, String(request.dy.signum()),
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

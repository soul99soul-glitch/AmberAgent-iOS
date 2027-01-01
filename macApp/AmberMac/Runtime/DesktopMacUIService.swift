import AppKit
import ApplicationServices
import Carbon
import ScreenCaptureKit

typealias MacUIError = DesktopMacUITools.Failure

struct MacUIAccess: Sendable {
    var verifyPeer: (@MainActor @Sendable () async -> Bool)?
    var hasPending: @MainActor @Sendable () -> Bool = { false }
    let allowed: @MainActor @Sendable () -> Bool
}

struct MacUIWindow: Equatable, Sendable {
    let id: String
    let pid: pid_t
    let launched: Date?
    let bundle: String
    let app: String
    let frame: CGRect
    var layer: Int = 0

    func sameIdentity(as other: Self) -> Bool {
        (try? requireIdentity(other)) != nil
    }

    static func protectedBundle(_ identifier: String) -> Bool {
        let bundle = identifier.lowercased()
        return bundle.isEmpty || ["app.amber.macos", "com.apple.securityagent", "com.apple.loginwindow",
            "com.apple.usernotificationcenter", "com.apple.localauthentication.uiagent", "com.apple.coreservicesuiagent",
            "com.apple.appkit.xpc.openandsavepanelservice", "com.apple.security.agent", "com.apple.tccd", "com.apple.authorizationhost"].contains(bundle)
    }

    var protected: Bool { pid == getpid() || Self.protectedBundle(bundle) }
    var settings: Bool { bundle == "com.apple.systempreferences" }

    // CGWindowList is front-to-back. Keep that order even for multiple windows in one app.
    static func select(_ windows: [Self], id: String?, front: pid_t?, bundle: String? = nil) -> Self? {
        if id == nil, let front, front != getpid(), bundle == nil {
            guard let window = foremost(windows, pid: front), !window.protected else { return nil }
            return window
        }
        return windows.first { window in
            guard window.layer == 0, !window.protected else { return false }
            if let bundle, window.bundle != bundle { return false }
            if let id { return window.id == id }
            return bundle != nil || front == getpid() || window.pid == front
        }
    }

    static func foremost(_ windows: [Self], pid: pid_t) -> Self? {
        windows.first { $0.pid == pid && $0.layer == 0 }
    }

    @discardableResult
    func requireIdentity(_ actual: Self?) throws -> Self {
        guard let actual else { throw MacUITargetFailure.window_not_visible }
        guard pid == actual.pid, bundle == actual.bundle, launched != nil, launched == actual.launched else {
            throw MacUITargetFailure.process_changed
        }
        guard id == actual.id, layer == actual.layer else { throw MacUITargetFailure.window_id_changed }
        guard app == actual.app else { throw MacUITargetFailure.process_changed }
        return actual
    }

    func unobscuredAfterResize(in windows: [Self]) -> Bool {
        windows.first { ($0.layer == 0 || $0.pid == pid) && $0.frame.intersects(frame) } == self
    }

    static func visible() -> [Self] {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return visible(info)
    }

    static func visible(_ info: [[String:Any]]) -> [Self] {
        info.compactMap { item in
            guard item[kCGWindowIsOnscreen as String] as? Bool != false,
                  let pid = item[kCGWindowOwnerPID as String] as? pid_t,
                  let id = item[kCGWindowNumber as String] as? UInt32,
                  let bounds = item[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), !rect.isEmpty,
                  (item[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return nil }
            // Keep overlays (including processes without a bundle) for hit testing only.
            let app = NSRunningApplication(processIdentifier: pid)
            return Self(id: String(id), pid: pid, launched: app?.launchDate, bundle: app?.bundleIdentifier ?? "",
                        app: app?.localizedName ?? "", frame: rect, layer: item[kCGWindowLayer as String] as? Int ?? 0)
        }
    }
}

struct MacUINode: Sendable, Equatable {
    var role: String
    var label: String = ""
    var bounds: CGRect?
    var enabled = true
    var focused = false
    var hidden = false
    var secure = false
    var editable = false
    var actions: [String] = []
    var actionsKnown = true
    var selected = false
    var incomplete = false
    var displayValue: String?

    var showsClock: Bool {
        (displayValue ?? label).range(of: #"^\d{1,2}:\d\d(:\d\d)?$"#, options: .regularExpression) != nil
    }

    var labelAttributes: [String] {
        guard !hidden, !secure, role != kAXWindowRole else { return [] }
        var attributes = [kAXTitleAttribute, kAXDescriptionAttribute]
        if !editable && ["AXStaticText", "AXHeading", "AXMenuItem", "AXLink"].contains(role) {
            attributes.append(kAXValueAttribute)
        }
        return attributes
    }

    mutating func readLabel(_ read: (String) -> String?) {
        for attribute in labelAttributes {
            if !label.isEmpty {
                guard attribute == kAXValueAttribute, role == kAXStaticTextRole || role == "AXHeading",
                      MacUITextSlot.safe(label) else { continue }
            }
            guard let text = read(attribute)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
            let safe = String(DesktopHistoryRedaction.redact(text).prefix(120))
            if label.isEmpty { label = safe }
            else if safe != label { displayValue = safe }
        }
    }

    var meaningful: Bool { editable || !label.isEmpty || !actions.isEmpty || focused }
}

struct MacUITree<Element: Hashable & Sendable>: Sendable {
    struct Row: Sendable {
        let ref: String
        let parent: String?
        let node: MacUINode
        let element: Element
    }
    var rows: [Row] = []
    var masks: [CGRect] = []
    var truncated = false
    var trimmed = false
    var blockImage = false

    static func read(root: Element, region: CGRect, inspect: (Element) -> MacUINode,
                     children: (Element) -> [Element], expired: () -> Bool = { false }) -> Self {
        var result = Self()
        var seen = Set<Element>()
        var controls = 0, texts = 0
        func visit(_ element: Element, parent: String?, depth: Int) {
            guard depth <= 16, seen.count < 800, !expired() else { result.truncated = true; return }
            guard seen.insert(element).inserted else { return }
            let node = inspect(element)
            guard !node.hidden else { return }
            if node.secure {
                if let rect = node.bounds { result.masks.append(rect) } else { result.blockImage = true }
                if node.focused { result.blockImage = true }
                return
            }
            // Missing AX evidence prevents capture, but does not prove a secret was found.
            if node.incomplete { result.truncated = true; return }
            if ["AXList","AXOutline","AXTable","AXRow","AXScrollArea"].contains(node.role),
               let bounds = node.bounds, !region.intersects(bounds) { return }
            var ancestor = parent
            if depth > 0, node.meaningful, node.bounds.map(region.intersects) ?? true {
                let control = node.editable || node.focused || !node.actions.isEmpty || ["AXRow","AXButton","AXTab","AXScrollArea"].contains(node.role)
                if control ? controls < 100 : texts < 50 {
                    if control { controls += 1 } else { texts += 1 }
                    let ref = "e\(result.rows.count + 1)"
                    result.rows.append(.init(ref: ref, parent: parent, node: node, element: element))
                    ancestor = ref
                } else { result.trimmed = true }
            }
            let transparent = depth > 0 && node.role == "AXGroup" && !node.meaningful
            for child in children(element) {
                visit(child, parent: ancestor, depth: depth + (transparent ? 0 : 1))
                if seen.count >= 800 || expired() { result.truncated = true; break }
            }
        }
        visit(root, parent: nil, depth: 0)
        return result
    }
}

// AX objects are immutable handles. All blocking messaging is confined to this queue.
struct MacAX: @unchecked Sendable, Hashable {
    let raw: AXUIElement
    static func == (a: Self, b: Self) -> Bool { CFEqual(a.raw, b.raw) }
    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(raw)) }
    private static let queue = DispatchQueue(label: "app.amber.mac-ui.ax", qos: .userInitiated)

    static func perform<T: Sendable>(_ work: @Sendable @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }

    func value(_ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(raw, name as CFString, &v) == .success else { return nil }
        return v
    }
    func element(_ name: String) -> Self? {
        guard let v = value(name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return Self(raw: v as! AXUIElement)
    }
    func children(incomplete: inout Bool) -> [Self] {
        var values: CFArray?
        let status = AXUIElementCopyAttributeValues(raw, kAXChildrenAttribute as CFString, 0, 801, &values)
        switch status {
        case .success:
            guard let children = values as? [AXUIElement] else { incomplete = true; return [] }
            return children.map(Self.init)
        case .noValue, .attributeUnsupported: return []
        case .illegalArgument:
            // On an empty AXChildren array, even index zero can be out of range.
            var count = 0
            if AXUIElementGetAttributeValueCount(raw, kAXChildrenAttribute as CFString, &count) != .success || count != 0 {
                incomplete = true
            }
            return []
        default: incomplete = true; return []
        }
    }
    func list(_ name: String) -> [Self] {
        var values: CFArray?
        guard AXUIElementCopyAttributeValues(raw, name as CFString, 0, 801, &values) == .success else { return [] }
        return (values as? [AXUIElement] ?? []).map(Self.init)
    }
    var frame: CGRect? {
        var p = CGPoint.zero, s = CGSize.zero
        guard let a = value(kAXPositionAttribute), let b = value(kAXSizeAttribute),
              CFGetTypeID(a) == AXValueGetTypeID(), CFGetTypeID(b) == AXValueGetTypeID(),
              AXValueGetValue(a as! AXValue, .cgPoint, &p), AXValueGetValue(b as! AXValue, .cgSize, &s),
              p.x.isFinite, p.y.isFinite, s.width.isFinite, s.height.isFinite, s.width > 0, s.height > 0 else { return nil }
        return CGRect(origin: p, size: s)
    }
    static func application(_ pid: pid_t) -> Self {
        let app = Self(raw: AXUIElementCreateApplication(pid))
        AXUIElementSetMessagingTimeout(app.raw, 0.25)
        return app
    }
    static func window(_ target: MacUIWindow, retaining previous: Self? = nil) -> Self? {
        let roots = application(target.pid).list(kAXWindowsAttribute)
        if let previous {
            guard roots.contains(previous), target.frame.matchesAX(previous.frame) else { return nil }
            return previous
        }
        let matches = roots.filter { target.frame.matchesAX($0.frame) }
        return matches.count == 1 ? matches[0] : nil
    }
    func checkedFocus() throws -> Self? {
        guard let fields = attributes([kAXFocusedUIElementAttribute]) else { throw MacUIError.ax_unavailable }
        guard let raw = fields[kAXFocusedUIElementAttribute], CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let focus: Self? = Self(raw: raw as! AXUIElement)
        guard focus?.secure != true else { throw MacUIError.secure_input }
        return focus
    }

    func checkSensitiveDialog(in window: MacUIWindow) throws {
        guard let fields = attributes(["AXSheets", kAXRoleAttribute, kAXModalAttribute, kAXSubroleAttribute])
        else { throw MacUIError.ax_unavailable }
        if !(fields["AXSheets"] as? [AXUIElement] ?? []).isEmpty || fields[kAXRoleAttribute] as? String == kAXSheetRole {
            throw MacUILocationFailure.child_sheet_opened
        }
        if fields[kAXModalAttribute] as? Bool == true || fields[kAXSubroleAttribute] as? String == kAXDialogSubrole {
            throw MacUIError.unsupported_action
        }
    }

    func recheckBeforeWrite(in window: MacUIWindow, expectedRoot: MacAX?, node: MacUINode) throws {
        guard AXIsProcessTrusted() else { throw MacUIError.ax_denied }
        guard !IsSecureEventInputEnabled(), !secure else { throw MacUIError.secure_input }
        let system = Self(raw: AXUIElementCreateSystemWide())
        AXUIElementSetMessagingTimeout(system.raw, 0.2)
        guard let active = system.element(kAXFocusedApplicationAttribute), active == Self.application(window.pid)
        else { throw MacUITargetFailure.frontmost_changed }
        guard let root = element(kAXWindowAttribute), root == expectedRoot, window.frame.matchesAX(root.frame)
        else { throw MacUITargetFailure.ax_window_mismatch }
        guard root == active.element(kAXFocusedWindowAttribute) else { throw MacUITargetFailure.focus_root_changed }
        guard inspect().stillMatches(node, at: nil) else { throw MacUITargetFailure.target_ref_stale }
        try root.checkSensitiveDialog(in: window)
    }

    var secure: Bool {
        guard let fields = attributes([kAXRoleAttribute,kAXSubroleAttribute,"AXProtectedContent"]),
              let role = fields[kAXRoleAttribute] as? String else { return true }
        return role == kAXSecureTextFieldSubrole || fields[kAXSubroleAttribute] as? String == kAXSecureTextFieldSubrole ||
            fields["AXProtectedContent"] as? Bool == true
    }

}

struct MacUIFrame: @unchecked Sendable {
    let id = UUID().uuidString
    let run: UUID
    let scope: DesktopMacUITools.Observation
    let windows: [MacUIWindow]
    let window: MacUIWindow?
    let display: CGDirectDisplayID?
    let layout: [CGDirectDisplayID: CGRect]
    let region: CGRect
    let tree: MacUITree<MacAX>
    let root: MacAX?
    let focus: MacAX?
    var frontPID: pid_t?
    var bound = false
    var image: CGImage?
    var hitTestImage: CGImage?
    var scale: CGFloat = 1
    var menu: [String] = []
    var warnings: [String] = []
    var changed: [String] = []
    var includeWindows = true
    var maskCoverage: String {
        if tree.blockImage { return "blocked" }
        return root == nil || display != nil || tree.truncated ? "partial" : "complete"
    }

    var lines: String { lines(prioritizing: []) }

    func lines(prioritizing refs: Set<String>) -> String {
        let rows = refs.isEmpty ? tree.rows :
            tree.rows.filter { refs.contains($0.ref) } + tree.rows.filter { !refs.contains($0.ref) }
        return (rows.map { row in
            let n = row.node
            var text = (n.focused ? "*" : "") + (changed.contains(row.ref) ? "+" : "") + row.ref
            text += " " + n.role.dropFirst(n.role.hasPrefix("AX") ? 2 : 0).lowercased()
            if !n.label.isEmpty { text += " " + String(reflecting: n.label) }
            if let value = n.displayValue { text += " value=" + String(reflecting: value) }
            if let r = n.bounds?.intersection(region), !r.isEmpty {
                let values = [r.minX - region.minX, r.minY - region.minY, r.width, r.height]
                text += " @(" + values.map { String(format: "%.0f", $0) }.joined(separator: ",") + ")"
            }
            for action in n.actions { text += " " + action.dropFirst(2).lowercased() }
            if n.editable { text += " editable" }
            if n.selected { text += " selected" }
            if !n.enabled { text += " disabled" }
            return text
        } + menu).joined(separator: "\n")
    }

    func validate(runID: UUID, snapshot: String) throws {
        guard run == runID, id == snapshot else { throw MacUIError.stale_snapshot }
    }
    // A foreign overlay's bounds do not prove it receives input. Only a direct AXPress can
    // resolve that conflict, and only by hit-testing the exact element again before commit.
    @discardableResult
    func validateTarget(_ current: [MacUIWindow], layout: [CGDirectDisplayID: CGRect], point: CGPoint? = nil,
                        directPress: Bool = false) throws -> Bool {
        guard layout == self.layout else { throw MacUITargetFailure.display_layout_changed }
        guard let window else { throw MacUITargetFailure.window_binding_missing }
        let actual = MacUIWindow.foremost(current, pid: window.pid)
        try window.requireIdentity(actual)
        guard actual == window else { throw MacUITargetFailure.window_frame_changed }
        guard let point else { return false }
        guard region.contains(point), window.frame.contains(point) else { throw MacUIError.out_of_bounds }
        var needsHit = false
        for cover in current.prefix(while: { $0 != window }) where cover.frame.contains(point) {
            guard directPress, cover.layer > 0, cover.pid != window.pid, !cover.protected
            else { throw MacUITargetFailure.point_obscured }
            needsHit = true
        }
        return needsHit
    }

    func output(front: String?, warnings: [String]) throws -> (String, String?) {
        func rect(_ r: CGRect) -> [CGFloat] { [r.minX, r.minY, r.width, r.height] }
        var out: [String: Any] = ["ok":true, "scope":display != nil ? "display" : "window", "snapshot_id":id,
            "front_app":front as Any, "frame_pt":rect(region), "warnings":warnings, "fresh_observation_available":true,
            "traversal_incomplete":tree.truncated || root == nil, "output_trimmed":tree.trimmed || windows.count > 100,
            "mask_coverage":maskCoverage, "changed_refs":changed]
        out["focus_ref"] = tree.rows.first(where: { $0.node.focused })?.ref
        if includeWindows {
            out["windows"] = windows.prefix(100).map { ["window_id":$0.id, "bundle_id":$0.bundle, "app":$0.app, "bounds_pt":rect($0.frame)] as [String: Any] }
        }
        if let display { out["display_id"] = String(display) } else { out["window_id"] = window?.id }
        var url: String?
        if let image {
            guard let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor:0.78]) else {
                throw MacUIError.capture_failed
            }
            out["image"] = ["width_px":image.width,"height_px":image.height,"scale":scale,"mime":"image/jpeg"]
            url = "data:image/jpeg;base64," + data.base64EncodedString()
        }
        return (try DesktopMacUITools.json(out), url)
    }
}

@MainActor final class DesktopMacUIService {
    let run: UUID
    let authorized: @MainActor @Sendable () -> Bool
    let verifyPeer: (@MainActor @Sendable () async -> Bool)?
    private(set) var frame: MacUIFrame?
    func retainForHitTest(_ image: CGImage, scale: CGFloat, snapshot: String) throws {
        guard frame?.id == snapshot else { throw MacUIError.stale_snapshot }
        frame?.hitTestImage = image
        frame?.scale = scale
    }
    let input = DesktopMacUIInput()
    var hasPending: @MainActor @Sendable () -> Bool = { false }
    var markObservation: @MainActor () -> Void = {}
    var canPerform: @MainActor (DesktopToolRiskLevel) -> Bool = { _ in false }
    var decision: DesktopMacUIDecision?
    var metrics = GUILoopMetrics()
    var corrections: [DesktopMacUIFlow.GoalKey: DesktopMacUIFlow.Progress] = [:]
    var decisionActive: Bool { verifyPeer == nil && decision?.active == true }
    var lastDeliveredWindows: [MacUIWindow]?
    var lastDeliveredNodes: [MacUINode] = []
    var lastDeliveredWindow: String?
    var lastReceipt = ""
    var observationReceipt = ""
    var lastVia = ""
    var call = MacUICall()
    var failures: [MacUICall.Key: Int] = [:]
    var exhausted: [MacUICall.Key: (action: String, screen: String)] = [:]
    var noProgress = 0
    enum StopReason { case stalled, revokedOrCancelled }
    var stopReason: StopReason?
    var guardStopped: Bool { stopReason != nil }
    var shouldStopAfterReplan: Bool { guardStopped && !hasPending() }
    var lastTarget: MacUIWindow?
    private var requestStart: ContinuousClock.Instant?
    private(set) var llmMs = 0

    func beginMainRequest() {
        metrics.llmTurns += 1
        requestStart = .now
    }

    func finishMainRequest() {
        guard let requestStart else { return }
        llmMs += requestStart.elapsedMs
        self.requestStart = nil
    }

    func discardFrame() {
        frame = nil
        clicked = nil
    }

    func attachMenu(_ lines: [String]) { frame?.menu = lines }

    func isCurrent(_ value: MacUIFrame) -> Bool {
        guard let window = value.window else { return false }
        return frame?.id == value.id && window.pid == NSWorkspace.shared.frontmostApplication?.processIdentifier &&
            !IsSecureEventInputEnabled() && (value.root == nil || AXIsProcessTrusted()) &&
            (try? value.validateTarget(MacUIWindow.visible(), layout: Self.layout())) != nil
    }
    var writeAllowed: (() -> Bool)?
    func checkStep() throws {
        try input.check()
        try Self.checkAccess(authorized())
        if hasPending() { throw MacUIError.steered }
        if writeAllowed?() == false { throw MacUIError.approval_required }
    }
    private var observing = false
    private var writing = false
    private var clicked: (window: MacUIWindow, point: CGPoint)?
    private(set) var deliveryFailure: MacUIError?
    let supportsImages: Bool
    init(run: UUID, supportsImages: Bool, verifyPeer: (@MainActor @Sendable () async -> Bool)? = nil,
         authorized: @escaping @MainActor @Sendable () -> Bool) {
        self.run = run
        self.verifyPeer = verifyPeer
        self.supportsImages = supportsImages
        self.authorized = authorized
    }

    static func layout() -> [CGDirectDisplayID: CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(32, &ids, &count) == .success else { return [:] }
        return Dictionary(uniqueKeysWithValues: ids.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) })
    }

    static func checkAccess(_ authorized: Bool) throws {
        guard !Task.isCancelled else { throw MacUIError.cancelled }
        guard authorized else { throw MacUIError.consent_revoked }
    }

    func verifyAccess() async throws {
        try input.check()
        try Self.checkAccess(authorized())
        if let verifyPeer {
            let verified = await verifyPeer()
            try Self.checkAccess(verified && authorized())
        }
        if let frame {
            if IsSecureEventInputEnabled() { throw MacUIError.secure_input }
            if (frame.image != nil || frame.hitTestImage != nil) && !CGPreflightScreenCaptureAccess() { throw MacUIError.screen_denied }
            if frame.root != nil && !AXIsProcessTrusted() { throw MacUIError.ax_denied }
        }
    }

    private var closingTurnSent = false

    func checkClosingTurn() throws {
        guard input.yielded else { return }
        frame = nil
        guard !closingTurnSent else { throw CancellationError() }
        closingTurnSent = true
    }

    func checkModelDelivery() async throws {
        do {
            try await verifyAccess()
            if let frame, frame.bound, !isCurrent(frame) {
                discardFrame()
            }
        } catch let reason as MacUIError {
            deliveryFailure = reason
            frame = nil
            throw CancellationError()
        }
    }

    func snapshot(_ request: DesktopMacUITools.Observation, allowEmpty: Bool = false,
                  expectedWindow: MacUIWindow? = nil, after prior: MacUIFrame? = nil,
                  visibleWindows: () -> [MacUIWindow] = MacUIWindow.visible) async throws {
        let started = ContinuousClock.now
        defer { metrics.observeMs += started.elapsedMs }
        try Self.checkAccess(authorized())
        try input.check()
        guard !observing, !writing else { throw MacUIError.busy }
        observing = true
        defer { observing = false }
        let previous = prior ?? frame
        frame = nil
        try await verifyAccess()
        let visible = visibleWindows()
        let front = NSWorkspace.shared.frontmostApplication
        let pid = front?.processIdentifier
        var expected = expectedWindow
        if let original = expectedWindow {
            let actual = MacUIWindow.foremost(visible, pid: original.pid)
            call.compare(original, actual, front: pid)
            guard pid == original.pid else { throw MacUIError.target_changed }
            let boundWindow = try original.requireIdentity(actual)
            if boundWindow.frame != original.frame {
                clicked = nil
                guard let prior, prior.window == original, prior.root != nil else { throw MacUITargetFailure.window_frame_changed }
                expected = boundWindow
            }
        }
        if let id = request.id, !request.display, visible.contains(where: { $0.id == id && $0.protected }) {
            throw MacUIError.unsupported_action
        }
        guard !IsSecureEventInputEnabled() else { throw MacUIError.secure_input }
        let windows = visible.filter { $0.layer == 0 && !$0.protected }
        let layout = Self.layout()
        if let prior, prior.layout != layout { throw MacUITargetFailure.display_layout_changed }
        let selected = MacUIWindow.select(windows, id: request.display ? nil : request.id, front: pid)
        let fallback = !request.display && request.id == nil && pid == getpid() && selected == nil
        var warnings = fallback ? ["no_window_using_main_display"] : []
        let display: CGDirectDisplayID?
        let target: MacUIWindow?
        let region: CGRect
        if request.display || fallback {
            guard let id = UInt32(request.id ?? String(CGMainDisplayID())), let bounds = layout[id] else { throw MacUIError.target_changed }
            display = id
            region = bounds
            target = selected.flatMap { bounds.intersects($0.frame) ? $0 : nil }
        } else {
            guard let selected else { throw MacUITargetFailure.window_not_visible }
            target = selected
            display = nil
            region = selected.frame
        }
        func checkTarget(_ current: [MacUIWindow]) throws {
            if let expected {
                guard target == expected else { throw MacUITargetFailure.window_binding_missing }
                let actual = MacUIWindow.foremost(current, pid: expected.pid)
                let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                call.compare(expected, actual, front: front)
                guard front == expected.pid else { throw MacUITargetFailure.frontmost_changed }
                try expected.requireIdentity(actual)
                guard actual == expected else { throw MacUITargetFailure.window_frame_changed }
            }
        }
        try checkTarget(visible)
        if call.mode == .snapshot { call.expected = target }
        let ax = AXIsProcessTrusted()
        let bound = expected != nil
        let sameWindow = previous?.window == expectedWindow && expectedWindow != nil
        let previousRoot = sameWindow ? previous?.root : nil
        if previousRoot != nil && !ax { throw MacUIError.ax_denied }
        let (root, focus, tree) = try await MacAX.perform { () -> (MacAX?, MacAX?, MacUITree<MacAX>) in
            guard let target else { return (nil, nil, .init()) }
            let app = MacAX.application(target.pid)
            let focus = ax ? try app.checkedFocus() : nil
            guard ax, let root = MacAX.window(target, retaining: previousRoot) else {
                if previousRoot != nil || target.settings || bound && ax { throw MacUITargetFailure.ax_window_mismatch }
                return (nil, focus, .init())
            }
            if bound {
                guard app.element(kAXFocusedWindowAttribute) == root,
                      previousRoot == nil || previousRoot == root else { throw MacUITargetFailure.focus_root_changed }
            }
            try root.checkSensitiveDialog(in: target)
            let deadline = ContinuousClock.now + .seconds(3)
            var incomplete = false
            var unexpectedDialog = false
            var tree = MacUITree.read(root: root, region: region, inspect: { element in
                let node = element.inspect()
                if node.role == kAXSheetRole || (element != root && node.role == kAXWindowRole) {
                    unexpectedDialog = true
                    return MacUINode(role: "", hidden: true)
                }
                return node
            }, children: { $0.children(incomplete: &incomplete) }, expired: { ContinuousClock.now >= deadline })
            guard !unexpectedDialog else { throw MacUILocationFailure.child_sheet_opened }
            tree.truncated = tree.truncated || incomplete
            if bound {
                guard try app.checkedFocus() == focus else { throw MacUITargetFailure.input_focus_changed }
                guard app.element(kAXFocusedWindowAttribute) == root else { throw MacUITargetFailure.focus_root_changed }
                try root.checkSensitiveDialog(in: target)
            }
            return (root, focus, tree)
        }
        if expected != expectedWindow {
            guard root != nil, root == previousRoot, !tree.blockImage,
                  let target, target.unobscuredAfterResize(in: visibleWindows())
            else { throw MacUIError.target_changed }
        }
        try checkTarget(visibleWindows())
        if tree.rows.isEmpty { warnings.append(ax ? "ax_unavailable" : "ax_denied") }
        if !tree.masks.isEmpty || tree.blockImage { warnings.append("redacted") }
        var value = MacUIFrame(run: run, scope: request, windows: windows, window: target,
            display: display, layout: layout, region: region, tree: tree, root: root,
            focus: focus, frontPID: pid, bound: bound)
        try Self.checkAccess(authorized())
        if request.wantsImage(empty: tree.rows.isEmpty, supported: supportsImages) {
            if !supportsImages { warnings.append("image_unavailable") }
            else if !CGPreflightScreenCaptureAccess() { warnings.append("screen_denied") }
            else if tree.blockImage || tree.truncated { warnings.append("image_unavailable") }
            else if IsSecureEventInputEnabled() { throw MacUIError.secure_input }
            else {
                do { (value.image, value.scale) = try await capture(value) }
                catch { warnings.append("capture_failed") }
            }
        }
        guard !tree.rows.isEmpty || value.image != nil || fallback || allowEmpty else {
            throw warnings.compactMap(MacUIError.init(rawValue:)).last ?? MacUIError.ax_unavailable
        }
        // Check local consent here; the remote pairing is revalidated at model delivery.
        try input.check()
        try Self.checkAccess(authorized())
        guard layout == Self.layout() else { throw MacUITargetFailure.display_layout_changed }
        if let target, !visibleWindows().contains(target) { throw MacUITargetFailure.window_not_visible }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { throw MacUITargetFailure.frontmost_changed }
        if IsSecureEventInputEnabled() { throw MacUIError.secure_input }
        if value.image != nil && !CGPreflightScreenCaptureAccess() { throw MacUIError.screen_denied }
        if value.root != nil && !AXIsProcessTrusted() { throw MacUIError.ax_denied }
        if request.menuShortcuts, let target, ax {
            value.menu = try await MacAX.perform { MacAX.application(target.pid).shortcuts() }
        }
        if bound { try checkTarget(visibleWindows()) }
        value.warnings = warnings
        try publish(value, after: prior)
    }

    func publish(_ value: MacUIFrame, after prior: MacUIFrame?) throws {
        guard value.run == run else { throw MacUIError.stale_snapshot }
        if let prior {
            guard let old = prior.window, let window = value.window, old.sameIdentity(as: window),
                  prior.layout == value.layout, value.frontPID == window.pid,
                  prior.root == nil || value.root == prior.root,
                  old == window || prior.root != nil else { throw MacUIError.target_changed }
            if old.frame != window.frame { clicked = nil }
        }
        frame = value
        lastTarget = value.window
        markObservation()
    }

    func capture(_ frame: MacUIFrame, maxEdge: CGFloat = 1600) async throws -> (CGImage, CGFloat) {
        guard CGPreflightScreenCaptureAccess(), !IsSecureEventInputEnabled() else { throw MacUIError.screen_denied }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let filter: SCContentFilter
        if let display = frame.display, let d = content.displays.first(where: { $0.displayID == display }) {
            // Exclude Amber, authentication UI and Settings sheets even when another app is in front.
            let excluded = content.applications.filter {
                $0.processID == getpid() || MacUIWindow.protectedBundle($0.bundleIdentifier) ||
                $0.bundleIdentifier == "com.apple.systempreferences"
            }
            filter = SCContentFilter(display: d, excludingApplications: excluded, exceptingWindows: [])
        } else if frame.display == nil, let window = frame.window,
                  let w = content.windows.first(where: { String($0.windowID) == window.id && $0.owningApplication?.processID == window.pid }),
                  w.frame == frame.region {
            filter = SCContentFilter(desktopIndependentWindow: w)
        } else { throw MacUIError.target_changed }
        let size = filter.contentRect.size, scale = CGFloat(filter.pointPixelScale)
        guard size == frame.region.size, scale > 0 else { throw MacUIError.image_unavailable }
        let ratio = min(scale, maxEdge / max(size.width, size.height))
        let config = SCStreamConfiguration()
        config.width = max(1, Int((ratio * size.width).rounded()))
        config.height = max(1, Int((ratio * size.height).rounded()))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.includeChildWindows = false
        try Self.checkAccess(authorized())
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard image.width == config.width, image.height == config.height else { throw MacUIError.capture_failed }
        if frame.tree.masks.isEmpty { return (image, scale) }
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw MacUIError.capture_failed }
        ctx.draw(image, in: CGRect(x:0, y:0, width:image.width, height:image.height))
        ctx.scaleBy(x: CGFloat(image.width) / size.width, y: CGFloat(image.height) / size.height)
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        for rect in frame.tree.masks {
            ctx.fill(CGRect(x: rect.minX - frame.region.minX, y: frame.region.maxY - rect.maxY,
                            width: rect.width, height: rect.height).insetBy(dx: -2, dy: -2))
        }
        guard let redacted = ctx.makeImage() else { throw MacUIError.capture_failed }
        return (redacted, scale)
    }
}

extension DesktopMacUIService {
    typealias Plan = DesktopMacUITools.Plan

    func cancel() {
        input.cancel(.cancelled)
        frame = nil
    }

    static func appKey(_ name: String) -> String {
        let lower = name.lowercased().filter { !$0.isWhitespace }
        return lower.hasSuffix(".app") ? String(lower.dropLast(4)) : lower
    }

    static func matchesApplication(_ url: URL, key: String, localizedName: String? = nil) -> Bool {
        guard url.pathExtension.lowercased() == "app" else { return false }
        if localizedName.map(appKey) == key || appKey(url.lastPathComponent) == key ||
            appKey(FileManager.default.displayName(atPath: url.path)) == key { return true }
        guard let bundle = Bundle(url: url) else { return false }
        if let displayName = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
           appKey(displayName) == key { return true }
        // The process language can differ from the user's query (e.g. Miwork Pro / 小米办公Pro).
        let languages = key.contains(where: { !$0.isASCII }) ? ["zh-Hans", "zh_CN"] : ["en"]
        for language in languages {
            guard let strings = bundle.url(forResource: "InfoPlist", withExtension: "strings", subdirectory: nil, localization: language),
                  let data = try? Data(contentsOf: strings),
                  let names = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { continue }
            if ["CFBundleDisplayName", "CFBundleName"].contains(where: { (names[$0] as? String).map(appKey) == key }) { return true }
        }
        return false
    }

    private static func installedApp(_ request: DesktopMacUITools.Request) throws -> DesktopMacUITools.Prepared {
        let workspace = NSWorkspace.shared
        let url: URL
        if let name = request.appName {
            // Managed apps may use an opaque file name and a localized display name.
            let key = appKey(name)
            guard !key.isEmpty else { throw MacUIError.invalid_args }
            let fm = FileManager.default
            let roots = fm.urls(for: .applicationDirectory, in: [.userDomainMask, .localDomainMask, .systemDomainMask])
            let urls = (roots + roots.map { $0.appendingPathComponent("Utilities") }).flatMap {
                (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
            }
            var matches = Set(urls.filter { matchesApplication($0, key: key) }.map { $0.resolvingSymlinksInPath() })
            for app in workspace.runningApplications {
                guard let path = app.bundleURL, matchesApplication(path, key: key, localizedName: app.localizedName) else { continue }
                matches.insert(path.resolvingSymlinksInPath())
            }
            guard matches.count == 1, let match = matches.first else { throw MacUIError.app_not_found }
            url = match
        } else {
            guard !MacUIWindow.protectedBundle(request.bundle) else { throw MacUIError.unsupported_action }
            guard let match = workspace.urlForApplication(withBundleIdentifier: request.bundle) else { throw MacUIError.app_not_found }
            url = match
        }
        guard url.isFileURL, url.pathExtension.lowercased() == "app",
              let values = try? url.resourceValues(forKeys: [.isApplicationKey, .volumeIsLocalKey]),
              values.isApplication == true, values.volumeIsLocal == true,
              let identifier = Bundle(url: url)?.bundleIdentifier,
              request.bundle.isEmpty || request.bundle == identifier else { throw MacUIError.app_not_found }
        guard !MacUIWindow.protectedBundle(identifier) else { throw MacUIError.unsupported_action }
        return .launch(url, bundle: identifier)
    }

    func prepare(_ raw: String, fromDecision: Bool = false) throws -> DesktopMacUITools.Prepared {
        try input.check()
        try Self.checkAccess(authorized())
        let request = try DesktopMacUITools.Request(raw)
        if request.action == .open_app { return try Self.installedApp(request) }
        guard let frame else { throw MacUIError.stale_snapshot }
        try frame.validate(runID: run, snapshot: request.snapshotID)
        let window: MacUIWindow
        if request.action == .focus_app {
            guard let selected = MacUIWindow.select(frame.windows, id: request.window, front: nil, bundle: request.bundle)
            else { throw MacUITargetFailure.window_not_visible }
            window = selected
        } else {
            guard let w = frame.window else { throw MacUITargetFailure.window_binding_missing }
            guard request.bundle.isEmpty || request.bundle == w.bundle else { throw MacUITargetFailure.bundle_id_mismatch }
            if let id = request.window, id != w.id { throw MacUITargetFailure.window_id_mismatch }
            window = w
        }
        guard !window.protected, window.launched != nil else { throw MacUIError.unsupported_action }
        func resolve(_ target: DesktopMacUITools.Target?) throws -> (MacUINode?, CGPoint?) {
            switch target {
            case .ref(let ref):
                guard let row = frame.tree.rows.first(where: { $0.ref == ref }) else { throw MacUITargetFailure.target_ref_stale }
                guard row.node.enabled else { throw MacUILocationFailure.disabled }
                guard let box = row.node.bounds else { throw MacUILocationFailure.tree_incomplete }
                guard row.node.actionsKnown else { throw MacUIError.ax_unavailable }
                let point = CGPoint(x: box.midX, y: box.midY)
                guard frame.region.contains(point) else { throw MacUIError.out_of_bounds }
                return (row.node, point)
            case .point:
                guard frame.image != nil || (fromDecision && frame.hitTestImage != nil) else { throw MacUIError.image_unavailable }
                return (nil, try target?.point(in: frame.region))
            case nil:
                return (frame.tree.rows.first(where: { $0.element == frame.focus })?.node, nil)
            }
        }
        let (node, point) = try resolve(request.target)
        if request.action == .type || request.action == .set_value {
            if node?.editable == false { throw MacUIError.unsupported_action }
            if frame.root == nil || node == nil {
                guard let clicked, clicked.window == window, frame.image != nil,
                      point.map({ hypot($0.x - clicked.point.x, $0.y - clicked.point.y) <= 4 }) ?? true
                else { throw MacUITargetFailure.input_focus_changed }
            }
        }
        return .window(Plan(request: request, window: window, node: node, point: point, end: try resolve(request.to).1))
    }

    // AX can block while the user queues a correction. Sample the live queue after the last AX read.
    nonisolated func checkAXWrite() throws {
        try DispatchQueue.main.sync {
            try MainActor.assumeIsolated { try checkStep() }
        }
        guard !IsSecureEventInputEnabled() else { throw MacUIError.secure_input }
    }

    @discardableResult
    private func checkWindow(_ f: MacUIFrame, _ p: Plan, point: CGPoint? = nil,
                             directPress: Bool = false) throws -> Bool {
        try checkStep()
        guard !IsSecureEventInputEnabled() else { throw MacUIError.secure_input }
        let windows = MacUIWindow.visible()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        call.compare(p.window, MacUIWindow.foremost(windows, pid: p.window.pid), front: front)
        if p.request.action == .focus_app {
            guard windows.contains(p.window) else { throw MacUITargetFailure.window_not_visible }
            guard f.layout == Self.layout() else { throw MacUITargetFailure.display_layout_changed }
            return false
        }
        guard front == p.window.pid else { throw MacUITargetFailure.frontmost_changed }
        if let point, f.tree.masks.contains(where: { $0.contains(point) }) { throw MacUIError.secure_input }
        return try f.validateTarget(windows, layout: Self.layout(), point: point, directPress: directPress)
    }

    private func validateReference(_ target: DesktopMacUITools.Target?, frame f: MacUIFrame, plan p: Plan) async throws -> MacAX? {
        let typing = p.request.action == .type || p.request.action == .hotkey
        let row = f.tree.rows.first { row in
            if case .ref(let ref) = target { return row.ref == ref }
            return p.request.action == .type && row.element == f.focus
        }
        guard AXIsProcessTrusted() else {
            if f.root != nil || f.focus != nil || p.window.settings { throw MacUIError.ax_denied }
            guard !typing || f.image != nil else { throw MacUIError.ax_unavailable }
            return nil
        }
        return try await MacAX.perform {
            let app = MacAX.application(p.window.pid)
            let focus = try app.checkedFocus()
            if case .point = target, let point = try target?.point(in: f.region) {
                var hit: AXUIElement?
                if AXUIElementCopyElementAtPosition(app.raw, Float(point.x), Float(point.y), &hit) == .success,
                   let hit, MacAX(raw: hit).secure { throw MacUIError.secure_input }
            }
            guard let root = f.root else {
                guard !p.window.settings, !typing || f.image != nil else { throw MacUIError.ax_unavailable }
                return nil
            }
            guard MacAX.window(p.window, retaining: root) == root else { throw MacUITargetFailure.ax_window_mismatch }
            guard app.element(kAXFocusedWindowAttribute) == root else { throw MacUITargetFailure.focus_root_changed }
            try root.checkSensitiveDialog(in: p.window)
            let editable = p.request.action == .hotkey && (p.node?.editable == true || focus?.inspect().editable == true)
            if p.request.needsStableFocus(editable: editable) {
                guard focus == f.focus else { throw MacUITargetFailure.input_focus_changed }
                if p.request.action == .type, case .point = target {
                    guard let point = p.point, focus?.frame?.contains(point) == true else { throw MacUITargetFailure.input_focus_changed }
                }
                if p.request.action == .type, row == nil, f.image == nil { throw MacUIError.ax_unavailable }
            }
            guard let row else { return nil }
            let now = row.element.inspect()
            guard !now.secure else { throw MacUIError.secure_input }
            guard now.actionsKnown else { throw MacUIError.ax_unavailable }
            guard now.enabled else { throw MacUILocationFailure.disabled }
            guard now.stillMatches(row.node, at: target == p.request.to ? p.end : p.point)
            else { throw MacUITargetFailure.target_ref_stale }
            guard row.element.element(kAXWindowAttribute) == root else { throw MacUITargetFailure.ax_window_mismatch }
            return row.element
        }
    }

    private func verifyPixels(_ f: MacUIFrame, plan: Plan, restored: Bool) async throws {
        var points = [CGPoint]()
        if case .point = plan.request.target, let point = plan.point { points.append(point) }
        if case .point = plan.request.to, let point = plan.end { points.append(point) }
        if f.root == nil, points.isEmpty, plan.request.action != .focus_app {
            points.append(clicked?.point ?? CGPoint(x: plan.window.frame.midX, y: plan.window.frame.midY))
        }
        guard !points.isEmpty else { return }
        guard let previous = f.image ?? f.hitTestImage else { throw MacUIError.image_unavailable }
        let (current, scale) = try await capture(f)
        guard previous.width == current.width, previous.height == current.height, f.scale == scale else { throw MacUITargetFailure.pixel_changed }
        func patch(_ image: CGImage, _ rect: CGRect) throws -> [UInt8] {
            var pixels = [UInt8](repeating: 0, count: 16 * 16)
            guard let crop = image.cropping(to: rect) else { throw MacUITargetFailure.pixel_changed }
            try pixels.withUnsafeMutableBytes { bytes in
                guard let ctx = CGContext(data: bytes.baseAddress, width:16, height:16, bitsPerComponent:8, bytesPerRow:16,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { throw MacUIError.capture_failed }
                ctx.draw(crop, in: CGRect(x:0,y:0,width:16,height:16))
            }
            return pixels
        }
        for point in points {
            let x = (point.x - f.region.minX) * CGFloat(current.width) / f.region.width
            let y = (point.y - f.region.minY) * CGFloat(current.height) / f.region.height
            let rect = CGRect(x:x-16,y:y-16,width:32,height:32).intersection(CGRect(x:0,y:0,width:current.width,height:current.height))
            let pair = try zip(patch(previous, rect), patch(current, rect))
            guard pair.reduce(0, { $0 + abs(Int($1.0) - Int($1.1)) }) <= 256 * (restored ? 32 : 20) else { throw MacUITargetFailure.pixel_changed }
        }
    }

    func raiseWindow(_ window: MacUIWindow) async throws {
        try await MacAX.perform {
            guard let root = MacAX.window(window) else { throw MacUITargetFailure.ax_window_mismatch }
            try root.checkSensitiveDialog(in: window)
            try self.checkAXWrite()
            guard AXUIElementPerformAction(root.raw, kAXRaiseAction as CFString) == .success else { throw MacUIError.outcome_unknown }
        }
    }

    func act(_ prepared: DesktopMacUITools.Prepared, approved: Bool) async throws -> (via: String, launch: MacUILaunch?) {
        try input.check()
        if case .launch(let url, let bundle) = prepared {
            try await verifyAccess()
            guard !observing, !writing else { throw MacUIError.busy }
            guard !IsSecureEventInputEnabled() else { throw MacUIError.secure_input }
            guard !MacUIWindow.protectedBundle(bundle), Bundle(url: url)?.bundleIdentifier == bundle else {
                throw MacUIError.unsupported_action
            }
            let id = try input.arm()
            writing = true
            defer { writing = false; input.finish(id) }
            try await input.installMonitor(id)
            try checkStep()
            frame = nil
            clicked = nil
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.promptsUserIfNeeded = false
            try input.commit(id) {}
            let initialFront = NSWorkspace.shared.frontmostApplication?.processIdentifier
            do {
                let app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                return ("workspace", MacUILaunch(pid: app.processIdentifier, bundle: bundle,
                                                  launched: app.launchDate, initialFront: initialFront, launcher: app))
            } catch { throw MacUIError.outcome_unknown }
        }
        guard case .window(let plan) = prepared, !plan.window.protected else { throw MacUIError.unsupported_action }
        guard let f = frame else { throw MacUIError.stale_snapshot }
        try f.validate(runID: run, snapshot: plan.request.snapshotID)
        try await verifyAccess()
        guard frame?.id == f.id, !observing else { throw MacUIError.stale_snapshot }
        let id = try input.arm()
        writing = true
        var completed = false
        defer {
            input.finish(id)
            writing = false
            if input.partial || input.yielded {
                frame = nil
                clicked = nil
                if completed, plan.request.action == .click, let point = plan.point { clicked = (plan.window, point) }
            }
        }
        let workspace = NSWorkspace.shared
        let front = workspace.frontmostApplication?.processIdentifier
        let focusing = plan.request.action == .focus_app
        let restoring = !focusing && front == getpid() && (approved || f.frontPID == getpid() || verifyPeer == nil)
        guard focusing || restoring || front == plan.window.pid else { throw MacUITargetFailure.frontmost_changed }
        if focusing, front != f.frontPID, front != getpid(), front != plan.window.pid { throw MacUITargetFailure.frontmost_changed }
        guard !IsSecureEventInputEnabled() else { throw MacUIError.secure_input }
        try Self.checkAccess(authorized())
        let observer = workspace.notificationCenter.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil, queue: nil) { [input] _ in input.cancel(.cancelled) }
        defer { workspace.notificationCenter.removeObserver(observer) }
        let lockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: nil
        ) { [input] _ in input.cancel(.cancelled) }
        defer { DistributedNotificationCenter.default().removeObserver(lockObserver) }
        let via = try await input.dispatch {
            try await input.installMonitor(id)
            try checkStep()
            if focusing || restoring {
                let windows = MacUIWindow.visible()
                guard windows.contains(plan.window) else { throw MacUITargetFailure.window_not_visible }
                guard Self.layout() == f.layout else { throw MacUITargetFailure.display_layout_changed }
                guard let app = NSRunningApplication(processIdentifier: plan.window.pid), app.launchDate == plan.window.launched
                else { throw MacUITargetFailure.process_changed }
                guard workspace.frontmostApplication?.processIdentifier == front else { throw MacUITargetFailure.frontmost_changed }
                let needsRaise = MacUIWindow.foremost(windows, pid: plan.window.pid) != plan.window
                if restoring, needsRaise, MacUIWindow.foremost(f.windows, pid: plan.window.pid) == plan.window {
                    throw MacUITargetFailure.window_id_changed
                }
                if needsRaise && !AXIsProcessTrusted() { throw MacUIError.ax_denied }
                try Self.checkAccess(authorized())
                if plan.window.settings {
                    try await MacAX.perform {
                        guard let root = MacAX.window(plan.window) else { throw MacUIError.unsupported_action }
                        try root.checkSensitiveDialog(in: plan.window)
                    }
                }
                try checkStep()
                if focusing { try input.commit(id) {} }
                guard app.activate(options: []) else { throw MacUIError.outcome_unknown }
                if needsRaise { try await raiseWindow(plan.window) }
                for attempt in 0...16 {
                    try input.check()
                    if workspace.frontmostApplication?.processIdentifier == plan.window.pid,
                       MacUIWindow.foremost(MacUIWindow.visible(), pid: plan.window.pid) == plan.window {
                        if focusing { return "workspace" }
                        break
                    }
                    guard attempt < 16 else { throw focusing ? MacUIError.outcome_unknown : .target_changed }
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            let directPress = plan.request.action == .click && plan.node?.actions.contains(kAXPressAction) == true
            let initialConflict = try checkWindow(f, plan, point: plan.point, directPress: directPress)
            if let end = plan.end { try checkWindow(f, plan, point: end) }
            try await verifyPixels(f, plan: plan, restored: restoring)
            if let end = plan.request.to { _ = try await validateReference(end, frame: f, plan: plan) }
            let element = try await validateReference(plan.request.target, frame: f, plan: plan)
            let conflict = try checkWindow(f, plan, point: plan.point, directPress: directPress)
            let requireHit = initialConflict || conflict
            if requireHit && element == nil { throw MacUITargetFailure.point_obscured }
            if plan.request.action == .invoke_menu {
                call.menuRequested = true
                let item = try await MacAX.perform { try MacAX.application(plan.window.pid).menuItem(plan.request.menuPath) }
                try checkWindow(f, plan)
                try await MacAX.perform { [input] in
                    let app = MacAX.application(plan.window.pid)
                    guard !IsSecureEventInputEnabled(), !item.secure else { throw MacUIError.secure_input }
                    guard let root = f.root, app.element(kAXFocusedWindowAttribute) == root else { throw MacUITargetFailure.focus_root_changed }
                    guard app.value(kAXFrontmostAttribute) as? Bool == true else { throw MacUITargetFailure.frontmost_changed }
                    _ = try app.checkedFocus()
                    try root.checkSensitiveDialog(in: plan.window)
                    try self.checkAXWrite()
                    try input.commit(id) {}
                    guard AXUIElementPerformAction(item.raw, kAXPressAction as CFString) == .success else { throw MacUIError.outcome_unknown }
                }
                return "menu"
            }
            if let element, let node = plan.node {
                let action: String? = switch plan.request.action {
                case .click: kAXPressAction
                case .right_click: kAXShowMenuAction
                default: nil
                }
                if let action, node.actions.contains(action) {
                    try await MacAX.perform { [input] in
                        try element.recheckBeforeWrite(in: plan.window, expectedRoot: f.root, node: node)
                        if requireHit { try element.requireDirectHit(at: plan.point) }
                        try self.checkAXWrite()
                        try input.commit(id) {}
                        guard AXUIElementPerformAction(element.raw, action as CFString) == .success else { throw MacUIError.outcome_unknown }
                    }
                    try input.check()
                    return "ax"
                }
                if plan.request.action == .type || plan.request.action == .set_value {
                    let inserted = try await MacAX.perform { [input] in
                        var writable = DarwinBoolean(false)
                        let key = (plan.request.action == .set_value ? kAXValueAttribute : kAXSelectedTextAttribute) as CFString
                        let status = AXUIElementIsAttributeSettable(element.raw, key, &writable)
                        guard status == .success || status == .attributeUnsupported || status == .notImplemented else {
                            throw MacUIError.ax_unavailable
                        }
                        guard writable.boolValue else { return false }
                        try element.recheckBeforeWrite(in: plan.window, expectedRoot: f.root, node: node)
                        try self.checkAXWrite()
                        try input.commit(id) {}
                        guard AXUIElementSetAttributeValue(element.raw, key, plan.request.text as CFString) == .success else {
                            throw MacUIError.outcome_unknown
                        }
                        return true
                    }
                    try input.check()
                    if inserted { return "ax" }
                    guard plan.request.action != .set_value, node.focused else { throw MacUITargetFailure.input_focus_changed }
                }
            }
            try await dispatch(plan, in: f, id: id)
            try input.check()
            return "cg"
        }
        completed = true
        return (via, nil)
    }

    private func dispatch(_ p: Plan, in f: MacUIFrame, id: Int64) async throws {
        func validate(_ point: CGPoint?) throws {
            try checkWindow(f, p, point: point)
            guard CGPreflightPostEventAccess() else { throw MacUIError.post_denied }
        }
        try validate(p.point)
        switch p.request.action {
        case .click, .double_click, .right_click:
            guard let point = p.point else { throw MacUIError.invalid_args }
            for n in 1...(p.request.action == .double_click ? 2 : 1) {
                if n > 1 { try await Task.sleep(for: .milliseconds(60)); try validate(point) }
                let right = p.request.action == .right_click
                try input.mouse(id, at: point, right: right, count: Int64(n), down: true)
                try input.mouse(id, at: point, right: right, count: Int64(n), down: false)
            }
        case .drag:
            guard let start = p.point, let end = p.end else { throw MacUIError.invalid_args }
            try validate(end)
            try input.mouse(id, at: start, right: false, count: 1, down: true)
            for n in 1...20 {
                try await Task.sleep(for: .milliseconds(12))
                let t = CGFloat(n) / 20
                let point = CGPoint(x: start.x + t * (end.x - start.x), y: start.y + t * (end.y - start.y))
                try validate(point)
                try input.drag(id, point: point)
            }
            try input.mouse(id, at: end, right: false, count: 1, down: false)
        case .scroll:
            guard let point = p.point else { throw MacUIError.invalid_args }
            try input.scroll(id, at: point, dx: p.request.dx, dy: p.request.dy)
        case .type:
            var units = [UInt16]()
            for scalar in p.request.text.unicodeScalars {
                if units.count + scalar.utf16.count > 20 {
                    try validate(p.point)
                    try input.key(id, code: 0, flags: [], text: units)
                    units.removeAll(keepingCapacity: true)
                    await Task.yield()
                }
                units.append(contentsOf: scalar.utf16)
            }
            try validate(p.point)
            try input.key(id, code: 0, flags: [], text: units)
        case .hotkey:
            var flags: CGEventFlags = []
            if p.request.modifiers.contains("cmd") { flags.insert(.maskCommand) }
            if p.request.modifiers.contains("ctrl") { flags.insert(.maskControl) }
            if p.request.modifiers.contains("shift") { flags.insert(.maskShift) }
            if p.request.modifiers.contains("option") { flags.insert(.maskAlternate) }
            try input.key(id, code: DesktopMacUIInput.keyCode(p.request.key), flags: flags)
        case .open_app, .focus_app, .set_value, .invoke_menu, .wait_until: throw MacUIError.unsupported_action
        }
    }
}

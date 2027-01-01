import AppKit
import ApplicationServices
import Carbon

extension MacAX {
    func requireDirectHit(at point: CGPoint?, hitTest: (CGPoint) -> MacAX? = MacAX.systemHit) throws {
        guard let point, hitTest(point) == self else { throw MacUITargetFailure.point_obscured }
    }

    private static func systemHit(_ point: CGPoint) -> MacAX? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.2)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
              let hit else { return nil }
        return MacAX(raw: hit)
    }

    // nil means the query failed. Unsupported attributes are simply absent.
    func attributes(_ names: [String], inspecting: Bool = false) -> [String: AnyObject]? {
        guard !names.isEmpty else { return [:] }
        var array: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(raw, names as CFArray, [], &array)
        var result: [String: AnyObject] = [:]
        func isAbsent(_ key: String, _ error: AXError) -> Bool {
            if [.attributeUnsupported, .noValue, .notImplemented].contains(error) { return true }
            // Calculator toolbar buttons return AXError.failure for AXSubrole. Only
            // tolerate that optional field on a known button during observation.
            return inspecting && error == .failure && key == kAXSubroleAttribute &&
                result[kAXRoleAttribute] as? String == kAXButtonRole
        }
        if status == .notImplemented || status == .attributeUnsupported {
            for key in names {
                var v: CFTypeRef?
                switch AXUIElementCopyAttributeValue(raw, key as CFString, &v) {
                case .success: result[key] = v
                case let error: if !isAbsent(key, error) { return nil }
                }
            }
            return result
        }
        guard status == .success, let values = array as? [AnyObject], values.count == names.count else { return nil }
        for (key, value) in zip(names, values) where !(value is NSNull) {
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError {
                var error = AXError.success
                guard AXValueGetValue(value as! AXValue, .axError, &error),
                      isAbsent(key, error) else { return nil }
            } else { result[key] = value }
        }
        return result
    }

    func inspect(promotionDepth: Int = 3) -> MacUINode {
        AXUIElementSetMessagingTimeout(raw, 0.2)
        let fields = [kAXRoleAttribute, kAXSubroleAttribute, "AXProtectedContent", "AXHidden",
                      kAXPositionAttribute, kAXSizeAttribute, kAXFocusedAttribute, kAXEnabledAttribute,
                      "AXEditable", kAXSelectedAttribute]
        guard let values = attributes(fields, inspecting: true), let role = values[kAXRoleAttribute] as? String else {
            return MacUINode(role: "", actionsKnown: false, incomplete: true)
        }
        var node = MacUINode(role: role)
        node.hidden = values["AXHidden"] as? Bool == true
        if node.hidden { return node }
        node.focused = values[kAXFocusedAttribute] as? Bool == true
        node.selected = values[kAXSelectedAttribute] as? Bool == true
        node.secure = role == kAXSecureTextFieldSubrole || values[kAXSubroleAttribute] as? String == kAXSecureTextFieldSubrole ||
            values["AXProtectedContent"] as? Bool == true
        var p = CGPoint.zero, s = CGSize.zero
        if let a = values[kAXPositionAttribute], let b = values[kAXSizeAttribute],
           CFGetTypeID(a) == AXValueGetTypeID(), CFGetTypeID(b) == AXValueGetTypeID(),
           AXValueGetValue(a as! AXValue, .cgPoint, &p), AXValueGetValue(b as! AXValue, .cgSize, &s),
           p.x.isFinite, p.y.isFinite, s.width.isFinite, s.height.isFinite, s.width > 0, s.height > 0 {
            node.bounds = CGRect(origin: p, size: s)
        }
        if node.secure { return node }
        node.enabled = values[kAXEnabledAttribute] as? Bool ?? true
        node.editable = values["AXEditable"] as? Bool == true || ["AXTextArea","AXTextField","AXSearchField"].contains(role)
        if !node.editable && !["AXStaticText","AXHeading","AXButton","AXWindow"].contains(role) {
            var writable = DarwinBoolean(false)
            AXUIElementIsAttributeSettable(raw, kAXSelectedTextAttribute as CFString, &writable)
            node.editable = writable.boolValue
        }
        if let text = attributes(node.labelAttributes) { node.readLabel { text[$0] as? String } }
        else { node.incomplete = true }
        if role == "AXButton", node.label.isEmpty, promotionDepth > 0 {
            node.label = descendantTitle(depth: promotionDepth) ?? ""
        }
        var actions: CFArray?
        let status = AXUIElementCopyActionNames(raw, &actions)
        node.actionsKnown = status == .success || status == .actionUnsupported || status == .notImplemented
        if status == .success {
            node.actions = (actions as? [String] ?? []).filter { [kAXPressAction,kAXShowMenuAction,kAXRaiseAction].contains($0) }
        }
        return node
    }

    private func descendantTitle(depth: Int) -> String? {
        guard depth > 0 else { return nil }
        for child in list(kAXChildrenAttribute).prefix(8) {
            let childNode = child.inspect(promotionDepth: 0)
            guard !childNode.secure, !childNode.hidden, !childNode.incomplete, !childNode.editable else { continue }
            if !childNode.label.isEmpty { return childNode.label }
            if let title = child.descendantTitle(depth: depth - 1) { return title }
        }
        return nil
    }

    private func menuChildren() throws -> [MacAX] {
        var incomplete = false
        func read(_ parent: Self) -> [Self] {
            let children = parent.children(incomplete: &incomplete)
            if children.count >= 801 { incomplete = true }
            return children
        }
        let items = read(self).flatMap { child in
            child.value(kAXRoleAttribute) as? String == kAXMenuRole ? read(child) : [child]
        }
        if incomplete { throw MacUILocationFailure.tree_incomplete }
        return items
    }

    func menuItem(_ path: [String]) throws -> MacAX {
        guard var current = element(kAXMenuBarAttribute) else { throw MacUIError.ax_unavailable }
        for title in path {
            let matches = try current.menuChildren().filter { !$0.secure && $0.value(kAXTitleAttribute) as? String == title }
            try MacUILocationFailure.check(count: matches.count, incomplete: false,
                                           enabled: matches.first?.value(kAXEnabledAttribute) as? Bool != false)
            current = matches[0]
        }
        guard current.value(kAXRoleAttribute) as? String == kAXMenuItemRole else { throw MacUIError.unsupported_action }
        return current
    }

    func shortcuts() -> [String] {
        var lines = [String]()
        let end = ContinuousClock.now + .milliseconds(400)
        for menu in (try? element(kAXMenuBarAttribute)?.menuChildren()) ?? [] {
            guard ContinuousClock.now < end, let title = menu.value(kAXTitleAttribute) as? String else { break }
            for item in (try? menu.menuChildren()) ?? [] {
                guard ContinuousClock.now < end, lines.count < 60 else { return lines }
                guard !item.secure, item.value(kAXEnabledAttribute) as? Bool != false, let fields = item.attributes([kAXTitleAttribute, kAXMenuItemCmdCharAttribute, kAXMenuItemCmdModifiersAttribute]),
                      let label = fields[kAXTitleAttribute] as? String, let key = fields[kAXMenuItemCmdCharAttribute] as? String, !key.isEmpty else { continue }
                let flags = fields[kAXMenuItemCmdModifiersAttribute] as? Int ?? 0
                let prefix = (flags & 8 == 0 ? "⌘" : "") + (flags & 1 != 0 ? "⇧" : "") +
                    (flags & 2 != 0 ? "⌥" : "") + (flags & 4 != 0 ? "⌃" : "")
                lines.append(DesktopHistoryRedaction.redact("\(title) › \(label) \(prefix)\(key)"))
            }
        }
        return lines
    }
}

extension DesktopMacUIService {
    private static var enhanced = [pid_t:Date]()

    // Only a write-authorized run can opt in. Never toggle the attribute while Chromium is warming up.
    func enableAccessibilityIfNeeded(_ window: MacUIWindow) async throws -> Bool {
        guard let launch = window.launched, Self.enhanced[window.pid] != launch, frame?.needsMarks == true,
              let app = NSRunningApplication(processIdentifier: window.pid), app.launchDate == launch,
              let url = app.bundleURL, AXIsProcessTrusted() else { return false }
        let electron = FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path)
        let chromium = ["com.google.Chrome","com.microsoft.edgemac","com.brave.Browser","org.chromium.Chromium"].contains(window.bundle)
        guard electron || chromium else { return false }
        try await verifyAccess()
        try checkStep()
        guard canPerform(.l2), !IsSecureEventInputEnabled() else { return false }
        let lease = try input.arm()
        defer { input.finish(lease) }
        try await input.installMonitor(lease)
        Self.enhanced[window.pid] = launch
        let attribute = electron ? "AXManualAccessibility" : "AXEnhancedUserInterface"
        let changed = try await MacAX.perform { [input] in
            let target = MacAX.application(window.pid)
            if target.value(attribute) as? Bool == true { return false }
            try self.checkAXWrite()
            try input.commit(lease) {}
            return AXUIElementSetAttributeValue(target.raw, attribute as CFString, kCFBooleanTrue) == .success
        }
        if changed { try await Task.sleep(for: .seconds(2)) }
        return changed
    }
}

// AX uses points and can round its origin and size differently from WindowServer.
// Never apply this tolerance to CG identity, layout or a pixel hit test.
extension CGRect {
    func matchesAX(_ other: CGRect?) -> Bool {
        guard let other else { return false }
        return abs(minX - other.minX) <= 2 && abs(minY - other.minY) <= 2 &&
            abs(width - other.width) <= 2 && abs(height - other.height) <= 2
    }
}

extension MacUINode {
    func stillMatches(_ original: Self, at point: CGPoint?) -> Bool {
        guard !secure, !hidden, !incomplete, enabled, actionsKnown,
              role == original.role, label == original.label, editable == original.editable,
              let bounds, bounds.matchesAX(original.bounds) else { return false }
        return point.map(bounds.contains) ?? true
    }
}

extension DesktopMacUITools.Request {
    func needsStableFocus(editable: Bool) -> Bool {
        if action == .type { return true }
        guard action == .hotkey, editable else { return false }
        if ["return", "delete", "space"].contains(key) { return true }
        if modifiers.contains("cmd") { return ["v", "x"].contains(key) }
        return key.count == 1 && !modifiers.contains("ctrl")
    }
}

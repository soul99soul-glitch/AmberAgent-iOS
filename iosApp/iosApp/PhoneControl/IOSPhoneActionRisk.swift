import AmberPhoneControl
import Foundation

@MainActor
enum IOSPhoneActionRisk: Equatable {
    case reuse, observeAgain, confirm(String)

    static func assess(_ action: PhoneAction, on screen: PhoneObservation?) -> Self {
        let decision = classify(action, on: screen)
        if screen?.truncated == true, case .confirm = decision { return .observeAgain }
        return decision
    }

    static func requiresUser(_ action: PhoneAction, on screen: PhoneObservation) -> Bool {
        switch action {
        case .tap, .tapAlert, .tapPoint, .longPress, .longPressPoint, .type, .clear:
            if screen.alerts.contains(where: IOSPhoneGoalLoop.isPermissionPrompt) { return true }
            let secure = screen.nodes.filter { !$0.covered && $0.type.contains("SecureTextField") }
            switch action {
            case .tap(let ref), .longPress(let ref, _), .clear(let ref), .type(let ref, _):
                if case .type = action, let field = screen.nodes.first(where: { $0.ref == ref }),
                   IOSPhoneTextSlot.sensitive((field.label ?? "") + " " + (field.identifier ?? "")) {
                    return true
                }
                return secure.contains { $0.ref == ref }
            case .tapPoint(_, let x, let y), .longPressPoint(_, let x, let y, _):
                guard let bounds = screen.screenBounds else { return true }
                return secure.contains {
                    $0.rect.x <= x * bounds.width && x * bounds.width <= $0.rect.x + $0.rect.width
                        && $0.rect.y <= y * bounds.height && y * bounds.height <= $0.rect.y + $0.rect.height
                }
            default: return false
            }
        default: return false
        }
    }

    static func rebindCommit(_ action: PhoneAction, from old: PhoneObservation, to full: PhoneObservation) -> PhoneAction? {
        guard !full.truncated, old.bundleID == full.bundleID, old.processID == full.processID,
              old.backend == full.backend, old.screenBounds == full.screenBounds else { return nil }
        func rebound(_ ref: String) -> String? {
            guard let node = old.nodes.first(where: { $0.ref == ref && !$0.covered }) else { return nil }
            let matches = full.nodes.filter {
                !$0.covered && $0.enabled && $0.type == node.type && $0.identifier == node.identifier &&
                $0.label == node.label && $0.value == node.value && $0.rect == node.rect && $0.focused == node.focused
            }
            return matches.count == 1 ? matches[0].ref : nil
        }
        func samePoint(_ x: Double, _ y: Double) -> Bool {
            guard let bounds = old.screenBounds else { return false }
            return old.nodes.contains { node in
                guard let ref = node.ref, isFinalTarget(node, on: old) else { return false }
                return node.rect.x <= x * bounds.width && x * bounds.width <= node.rect.x + node.rect.width &&
                    node.rect.y <= y * bounds.height && y * bounds.height <= node.rect.y + node.rect.height && rebound(ref) != nil
            }
        }
        switch action {
        case .tap(let ref): return rebound(ref).map { .tap(ref: $0) }
        case .tapAlert(let ref): return rebound(ref).map { .tapAlert(ref: $0) }
        case .longPress(let ref, let duration): return rebound(ref).map { .longPress(ref: $0, durationMs: duration) }
        case .type(let ref, let text): return rebound(ref).map { .type(ref: $0, text: text) }
        case .tapPoint(let id, let x, let y) where id == old.observationID && samePoint(x, y):
            return .tapPoint(observationID: full.observationID, x: x, y: y)
        case .longPressPoint(let id, let x, let y, let duration) where id == old.observationID && samePoint(x, y):
            return .longPressPoint(observationID: full.observationID, x: x, y: y, durationMs: duration)
        default: return nil
        }
    }

    private static func isFinalTarget(_ node: PhoneObservationNode, on screen: PhoneObservation) -> Bool {
        if case .confirm = risk(node, screen) { return true }
        return false
    }

    static func classify(_ action: PhoneAction, on screen: PhoneObservation?) -> Self {
        switch action {
        case .type(let ref, let text) where text.contains("\u{E007}") || text.contains("\u{E006}"):
            if screen?.nodes.contains(where: { $0.ref == ref && $0.type == "XCUIElementTypeSearchField" }) == true {
                return .reuse
            }
            return .confirm("输入并发送")
        case .tap(let ref), .longPress(let ref, _), .tapAlert(let ref):
            guard let screen else { return .observeAgain }
            if let alert = alertRisk(ref, screen) { return alert }
            guard let node = screen.nodes.first(where: { $0.ref == ref && !$0.covered }) else { return .observeAgain }
            if case .tapAlert = action { return .observeAgain }
            guard !IOSPhoneGoalLoop.hasAlert(screen) else { return .observeAgain }
            return risk(node, screen)
        case .tapPoint(let id, let x, let y), .longPressPoint(let id, let x, let y, _):
            guard let screen, screen.observationID == id, let bounds = screen.screenBounds else { return .observeAgain }
            let hit = screen.nodes.filter {
                !$0.covered && $0.rect.x <= x * bounds.width && x * bounds.width <= $0.rect.x + $0.rect.width
                    && $0.rect.y <= y * bounds.height && y * bounds.height <= $0.rect.y + $0.rect.height
            }
            for node in hit {
                if let ref = node.ref, let alert = alertRisk(ref, screen) { return alert }
                if case .confirm(let name) = risk(node, screen) { return .confirm(name) }
            }
            // A screenshot target can be a canvas or a cell with no accessible button.
            // The client still validates screenshot identity, process and geometry.
            return .reuse
        default: return .reuse
        }
    }

    private static let transactionLabels: Set<String> = [
        "立即支付", "确认付款", "提交订单", "转账", "确认转账", "立即转账", "汇款", "确认汇款", "确认购买", "删除"
    ]

    private static func alertRisk(_ ref: String, _ screen: PhoneObservation) -> Self? {
        for alert in screen.alerts {
            guard let button = alert.buttons.first(where: { $0.ref == ref }) else { continue }
            if IOSPhoneGoalLoop.isDismissal(button.name) { return .reuse }
            let commits = transactionLabels.contains(button.name) || IOSPhoneGoalLoop.isFinalCommit(button.name)
                || IOSPhoneGoalLoop.describesFinalCommit(alert.text)
                || ["转账", "汇款", "下单"].contains(where: alert.text.contains)
            return commits ? .confirm(button.name) : .reuse
        }
        return nil
    }

    private static func risk(_ node: PhoneObservationNode, _ screen: PhoneObservation) -> Self {
        let name = node.label ?? node.identifier ?? ""
        if IOSPhoneGoalLoop.isFinalCommit(node, screen: screen.screenBounds)
            || transactionLabels.contains(name) {
            return .confirm(name)
        }
        return .reuse
    }
}

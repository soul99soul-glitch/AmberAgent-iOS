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

    private static func classify(_ action: PhoneAction, on screen: PhoneObservation?) -> Self {
        switch action {
        case .type(_, let text) where text.contains("\u{E007}") || text.contains("\u{E006}") || text.contains(where: \.isNewline):
            return .confirm("输入并发送")
        case .tap(let ref), .longPress(let ref, _), .tapAlert(let ref):
            guard let screen else { return .observeAgain }
            for alert in screen.alerts {
                if let button = alert.buttons.first(where: { $0.ref == ref }) {
                    if IOSPhoneGoalLoop.isDismissal(button.name) { return .reuse }
                    return .confirm(button.name)
                }
            }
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
                if case .confirm(let name) = risk(node, screen) { return .confirm(name) }
            }
            guard screen.alerts.isEmpty, !screen.truncated, hit.contains(where: {
                $0.type == "XCUIElementTypeButton" && $0.label?.isEmpty == false
            }) else { return .confirm("点击屏幕上的位置") }
            return .reuse
        default: return .reuse
        }
    }

    private static func risk(_ node: PhoneObservationNode, _ screen: PhoneObservation) -> Self {
        let name = node.label ?? node.identifier ?? ""
        let confirmsTransaction = ["确认", "确定", "确认提交", "Confirm", "OK"].contains(name)
            && screen.nodes.contains {
                !$0.covered && IOSPhoneGoalLoop.describesFinalCommit($0.label ?? "")
            }
        if confirmsTransaction || IOSPhoneGoalLoop.isFinalCommit(node, screen: screen.screenBounds)
            || ["转账", "汇款", "支付", "付款", "下单", "删除", "确认购买"].contains(where: name.contains) {
            return .confirm(name)
        }
        return .reuse
    }
}

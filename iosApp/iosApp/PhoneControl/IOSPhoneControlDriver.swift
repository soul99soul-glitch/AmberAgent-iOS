import Foundation

enum IOSPhoneControlDriver: String, CaseIterable, Sendable {
    case mainLLM = "main_llm"
    case decisionFirst = "decision_first"

    var title: String {
        switch self {
        case .mainLLM: "主 LLM 为主"
        case .decisionFirst: "决策模型为主"
        }
    }
}

/// Resolving a preference never grants phone access or changes the model configuration.
struct IOSPhoneDriverRoute: Sendable {
    let preferred: IOSPhoneControlDriver
    let fallbackReason: String?
    var effective: IOSPhoneControlDriver { fallbackReason == nil ? preferred : .mainLLM }

    var status: [String: Any] {
        ["preferred": preferred.rawValue, "effective": effective.rawValue,
         "fallback_reason": fallbackReason as Any? ?? NSNull()]
    }

    static func resolve(preferred: IOSPhoneControlDriver, settings: IOSJevSettings, cachedOnly: Bool) -> Self {
        func configured() -> Bool? {
            let key = IOSCredentialSideTable.jevApiKey(for: settings.apiStyle)
            func valid(_ value: String) -> Bool { !IOSJevClient.sanitizedAPIKey(value).isEmpty }
            if cachedOnly { return IOSCredentialSideTable.cachedPresence(key: key, validating: valid) }
            return valid(IOSCredentialSideTable.load(key: key) ?? "")
        }
        return Self(preferred: preferred, settings: settings, keyConfigured: configured(),
                    coordinator: IOSJevDecisionCoordinator.shared.status)
    }

    init(preferred: IOSPhoneControlDriver, settings: IOSJevSettings, keyConfigured: @autoclosure () -> Bool?,
         coordinator: (cooldownRemaining: TimeInterval?, pausedForAuth: Bool)) {
        self.preferred = preferred
        if preferred == .mainLLM {
            fallbackReason = nil
        } else if settings.mode(for: .phoneActions) != .active {
            fallbackReason = "phone_actions_inactive"
        } else if settings.effectiveMode(for: .phoneActions) != .active {
            fallbackReason = "model_unconfigured"
        } else if !settings.canSend(useCase: .phoneActions, required: IOSJevUseCase.phoneActions.defaultDataScopes) {
            fallbackReason = "missing_scopes"
        } else if coordinator.pausedForAuth {
            fallbackReason = "auth_paused"
        } else if coordinator.cooldownRemaining != nil {
            fallbackReason = "cooldown"
        } else {
            switch keyConfigured() {
            case nil: fallbackReason = "credential_unchecked"
            case false: fallbackReason = "missing_key"
            case true: fallbackReason = nil
            }
        }
    }

    var settingsHint: String? {
        switch fallbackReason {
        case nil: nil
        case "missing_scopes": "缺权限"
        case "auth_paused": "认证暂停"
        case "cooldown": "冷却中"
        case "phone_actions_inactive": "未启用"
        default: "去配置"
        }
    }
}

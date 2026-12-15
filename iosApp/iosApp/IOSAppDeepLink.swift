import Foundation

/// Top-level bottom bar destinations exposed to deep links and Shortcuts.
enum IOSAmberTabDestination: String, CaseIterable, Equatable, Sendable {
    case chat
    case tasks
    case notes

    var duetTab: AmberDuetModeTab {
        switch self {
        case .chat: .chat
        case .tasks: .tasks
        case .notes: .hubs
        }
    }
}

/// Single parsing boundary for every app-owned URL. System surfaces may only
/// hand the shell a typed destination produced here; no view parses URL text.
enum IOSAppDeepLink {
    enum Destination: Equatable {
        case newConversation
        case latestConversation
        case conversation(id: String)
        case agentPrompt(handoffID: String)
        /// One-tap voice call in the active main persona conversation (`amber://voice-call`).
        case voiceCall
        /// Switch directly to a top-level Duet tab (`amber://tab/<chat|tasks|notes>`).
        case tab(IOSAmberTabDestination)
        case activeTask
        case healthSummary
        case weather
        case appleIntegrations
        case phoneControl
        case wakeTasks
        case wakeDueTasks
        case wakeTask(id: String)
        case agentActivity(AgentActivityDeepLink.Target)
        /// `amber://gateway/pair?p=<base64url>` from the `amber-gateway pair` QR code.
        case gatewayPair(payload: String)
        /// Task board of the paired Mac: `amber://tasks`. Mac Gateway pushes still carry the older
        /// `amber://settings/mac-gateway`, which lands here too.
        case macTasks
        case gatewayTasks(MacGatewayEndpointRole)
        /// Paired Cloud schedule or native task detail (`amber://cloud-task/<workItemId>`).
        case cloudTask(workItemId: String)
        /// Cloud proactive signal card detail (`amber://proactive/<signalId>`).
        case proactiveSignal(id: String)
        /// Phase 2 §2.3: Cross-device approval deep link (`amber://approval/<approvalId>`).
        case crossDeviceApproval(id: String)
        /// Phase 2 §2.3: Cross-device handoff deep link (`amber://handoff/<handoffId>`).
        case crossDeviceHandoff(id: String)
        /// Phase 2 §2.3: Cross-device relay item deep link (`amber://relay/<relayId>`).
        case crossDeviceRelay(id: String)
        /// Phase 2 §2.3: Cloud main dialogue deep link (`amber://cloud-dialogue`).
        case cloudDialogue
        /// iOS Share Sheet prefill handoff (`amber://share/<handoffID>`).
        case shareInbox(handoffID: String)
        /// Apple Shortcuts x-callback-url return (`amber://shortcut-callback/<token>/<success|error|cancel>`).
        case shortcutCallback(IOSShortcutCallbackPayload)
    }

    static func parse(
        _ url: URL,
        expectedScheme: String = AgentActivityDeepLink.scheme
    ) -> Destination? {
        if let activity = AgentActivityDeepLink.parse(url) {
            return .agentActivity(activity)
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.caseInsensitiveCompare(expectedScheme) == .orderedSame,
              components.fragment == nil,
              let host = components.host?.lowercased() else { return nil }

        let path = components.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let queryItems = components.queryItems ?? []
        switch (host, path) {
        case ("conversation", ["new"]) where queryItems.isEmpty:
            return .newConversation
        case ("conversation", ["latest"]) where queryItems.isEmpty:
            return .latestConversation
        case ("conversation", let parts) where parts.count == 1 && queryItems.isEmpty:
            let id = parts[0]
            guard isSafeIdentifier(id, maxLength: 64) else { return nil }
            return .conversation(id: id)
        case ("agent", let parts) where parts.count == 2 && parts[0] == "ask":
            guard queryItems.isEmpty,
                  isSafeIdentifier(parts[1], maxLength: 64) else { return nil }
            return .agentPrompt(handoffID: parts[1])
        case ("voice-call", []) where queryItems.isEmpty:
            return .voiceCall
        case ("tab", let parts) where parts.count == 1 && queryItems.isEmpty:
            guard let tab = IOSAmberTabDestination(rawValue: parts[0].lowercased()) else { return nil }
            return .tab(tab)
        case ("task", ["active"]) where queryItems.isEmpty:
            return .activeTask
        case ("wake", []) where queryItems.isEmpty:
            return .wakeTasks
        case ("wake", ["due"]) where queryItems.isEmpty:
            return .wakeDueTasks
        case ("wake", let parts) where parts.count == 1 && queryItems.isEmpty:
            guard UUID(uuidString: parts[0]) != nil else { return nil }
            return .wakeTask(id: parts[0])
        case ("settings", ["health"]) where queryItems.isEmpty:
            return .healthSummary
        case ("settings", ["weather"]) where queryItems.isEmpty:
            return .weather
        case ("settings", ["apple-integrations"]) where queryItems.isEmpty:
            return .appleIntegrations
        case ("settings", ["phone-control"]) where queryItems.isEmpty:
            return .phoneControl
        case ("settings", ["mac-gateway"]) where queryItems.isEmpty:
            return .macTasks
        case ("tasks", let parts) where parts.count == 1 && queryItems.isEmpty:
            guard let role = MacGatewayEndpointRole(rawValue: parts[0]) else { return nil }
            return .gatewayTasks(role)
        case ("tasks", []) where queryItems.isEmpty:
            return .macTasks
        case ("cloud-task", let parts) where parts.count == 1 && queryItems.isEmpty:
            guard isSafeWorkItemIdentifier(parts[0]) else { return nil }
            return .cloudTask(workItemId: parts[0])
        case ("proactive", let parts) where parts.count == 1 && queryItems.isEmpty:
            let id = parts[0]
            guard components.path == "/\(id)",
                  isSafeProactiveSignalID(id) else { return nil }
            return .proactiveSignal(id: id)
        case ("approval", let parts) where parts.count == 1 && queryItems.isEmpty:
            guard isSafeWorkItemIdentifier(parts[0]) else { return nil }
            return .crossDeviceApproval(id: parts[0])
        case ("handoff", let parts) where parts.count == 1 && queryItems.isEmpty:
            guard isSafeWorkItemIdentifier(parts[0]) else { return nil }
            return .crossDeviceHandoff(id: parts[0])
        case ("relay", let parts) where parts.count == 1 && queryItems.isEmpty:
            guard isSafeWorkItemIdentifier(parts[0]) else { return nil }
            return .crossDeviceRelay(id: parts[0])
        case ("cloud-dialogue", []) where queryItems.isEmpty:
            return .cloudDialogue
        case ("share", let parts) where parts.count == 1 && queryItems.isEmpty:
            guard isSafeIdentifier(parts[0], maxLength: 64) else { return nil }
            return .shareInbox(handoffID: parts[0])
        case ("shortcut-callback", let parts) where parts.count == 2:
            guard isSafeIdentifier(parts[0], maxLength: 64),
                  let outcome = IOSShortcutCallbackPayload.Outcome(rawValue: parts[1].lowercased()) else {
                return nil
            }
            let result = queryItems.first(where: { $0.name == "result" })?.value
            let errorMessage = queryItems.first(where: { $0.name == "errorMessage" })?.value
            let errorCode = queryItems.first(where: { $0.name == "errorCode" })?.value
            return .shortcutCallback(IOSShortcutCallbackPayload(
                token: parts[0],
                outcome: outcome,
                result: result,
                errorMessage: errorMessage,
                errorCode: errorCode
            ))
        case ("gateway", ["pair"]):
            guard queryItems.count == 1, queryItems[0].name == "p",
                  let payload = queryItems[0].value,
                  isSafeIdentifier(payload, maxLength: MacGatewayPairingPayload.maximumLinkLength) else { return nil }
            return .gatewayPair(payload: payload)
        default:
            return nil
        }
    }

    static func url(
        for destination: Destination,
        scheme: String = AgentActivityDeepLink.scheme
    ) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        switch destination {
        case .newConversation:
            components.host = "conversation"
            components.path = "/new"
        case .latestConversation:
            components.host = "conversation"
            components.path = "/latest"
        case .conversation(let id):
            guard isSafeIdentifier(id, maxLength: 64) else { return nil }
            components.host = "conversation"
            components.path = "/\(id)"
        case .agentPrompt(let handoffID):
            guard isSafeIdentifier(handoffID, maxLength: 64) else { return nil }
            components.host = "agent"
            components.path = "/ask/\(handoffID)"
        case .voiceCall:
            components.host = "voice-call"
        case .tab(let tab):
            components.host = "tab"
            components.path = "/\(tab.rawValue)"
        case .activeTask:
            components.host = "task"
            components.path = "/active"
        case .healthSummary:
            components.host = "settings"
            components.path = "/health"
        case .weather:
            components.host = "settings"
            components.path = "/weather"
        case .appleIntegrations:
            components.host = "settings"
            components.path = "/apple-integrations"
        case .phoneControl:
            components.host = "settings"
            components.path = "/phone-control"
        case .wakeTasks:
            components.host = "wake"
        case .wakeDueTasks:
            components.host = "wake"
            components.path = "/due"
        case .wakeTask(let id):
            guard UUID(uuidString: id) != nil else { return nil }
            components.host = "wake"
            components.path = "/\(id)"
        case .gatewayTasks(let role):
            components.host = "tasks"
            components.path = "/\(role.rawValue)"
        case .macTasks:
            components.host = "tasks"
        case .cloudTask(let workItemId):
            guard isSafeWorkItemIdentifier(workItemId) else { return nil }
            components.host = "cloud-task"
            components.path = "/\(workItemId)"
        case .proactiveSignal(let id):
            guard isSafeProactiveSignalID(id) else { return nil }
            components.host = "proactive"
            components.path = "/\(id)"
        case .crossDeviceApproval(let id):
            guard isSafeWorkItemIdentifier(id) else { return nil }
            components.host = "approval"
            components.path = "/\(id)"
        case .crossDeviceHandoff(let id):
            guard isSafeWorkItemIdentifier(id) else { return nil }
            components.host = "handoff"
            components.path = "/\(id)"
        case .crossDeviceRelay(let id):
            guard isSafeWorkItemIdentifier(id) else { return nil }
            components.host = "relay"
            components.path = "/\(id)"
        case .cloudDialogue:
            components.host = "cloud-dialogue"
        case .shareInbox(let handoffID):
            guard isSafeIdentifier(handoffID, maxLength: 64) else { return nil }
            components.host = "share"
            components.path = "/\(handoffID)"
        case .shortcutCallback(let payload):
            guard isSafeIdentifier(payload.token, maxLength: 64) else { return nil }
            components.host = "shortcut-callback"
            components.path = "/\(payload.token)/\(payload.outcome.rawValue)"
            var items: [URLQueryItem] = []
            if let result = payload.result {
                items.append(URLQueryItem(name: "result", value: result))
            }
            if let errorMessage = payload.errorMessage {
                items.append(URLQueryItem(name: "errorMessage", value: errorMessage))
            }
            if let errorCode = payload.errorCode {
                items.append(URLQueryItem(name: "errorCode", value: errorCode))
            }
            if !items.isEmpty {
                components.queryItems = items
            }
        case .gatewayPair(let payload):
            guard isSafeIdentifier(payload, maxLength: MacGatewayPairingPayload.maximumLinkLength) else { return nil }
            components.host = "gateway"
            components.path = "/pair"
            components.queryItems = [URLQueryItem(name: "p", value: payload)]
        case .agentActivity(let target):
            return AgentActivityDeepLink.makeURL(
                runId: target.runId,
                conversationId: target.conversationId,
                focus: target.focus
            )
        }
        return components.url
    }

    static func isSafeProactiveSignalID(_ value: String) -> Bool {
        isSafeIdentifier(value, maxLength: 48)
    }

    private static func isSafeIdentifier(_ value: String, maxLength: Int) -> Bool {
        guard !value.isEmpty, value.count <= maxLength else { return false }
        let allowed = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"
        )
        return value.unicodeScalars.allSatisfy(allowed.contains)
    }

    private static func isSafeWorkItemIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 128 else { return false }
        let allowed = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_:"
        )
        return value.unicodeScalars.allSatisfy(allowed.contains)
    }

    static let maximumPromptLength = 2_000

    static func normalizedPrompt(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maximumPromptLength else { return nil }
        return trimmed
    }
}

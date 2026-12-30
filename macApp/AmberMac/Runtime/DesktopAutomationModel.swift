#if !AMBER_MAC_PREVIEW && canImport(Shared)
import Foundation
@preconcurrency import Shared

extension DesktopWorkspace {
    func automationRuntimeStatus(chat: DesktopProviderConfiguration? = nil) throws -> String {
        let route = automationRoute(macUI: nil, chat: chat)
        let status: [String: Any] = [
            "model_id": settings.auxiliaryModelIDs["automation"]?.uuidString ?? "",
            "follows_chat": route == nil || settings.configuredAuxiliaryModel(for: .automation) == nil,
            "reasoning": route?.params.reasoningLevel.name.lowercased() ?? "chat"
        ]
        return try DesktopMacUITools.json(["mac_ui": settings.macDecision.status, "automation": status])
    }

    func automationRoute(macUI: DesktopMacUIService?, messages: [UIMessage] = [],
                         chat: DesktopProviderConfiguration? = nil) -> AutomationModelRoute? {
        try? prepareAutomationRoute(macUI: macUI, messages: messages, chat: chat)
    }

    private func prepareAutomationRoute(macUI: DesktopMacUIService?, messages: [UIMessage],
                                        chat: DesktopProviderConfiguration?) throws -> AutomationModelRoute? {
        let auxiliary = settings.configuredAuxiliaryModel(for: .automation)
        if auxiliary == nil {
            guard settings.requestedAuxiliaryLevel(for: .automation) != nil,
                  !settings.thinkingLevels(for: .automation, auxiliary: nil, fallback: chat ?? settings.selectedProvider).isEmpty
            else { return nil }
        }
        guard let candidate = settings.configuration(for: .automation, chat: chat) else { return nil }
        let (config, key) = try validatedRequest(candidate)
        guard let model = config.selectedModel, model.supportsToolCall != false else { return nil }
        let bridge = DesktopProviderBridge.shared
        let params = try bridge.paramsFromJSON(json: DesktopJSON.encode(model))
        guard AutomationModelRoute.accepts(messages, model: params.model) else { return nil }
        let id = config.id.uuidString.lowercased()
        switch config.authMode {
        case .codexOAuth: guard settings.loadCodexTokens(id) != nil else { return nil }
        case .chatgptSiwc: guard settings.loadSIWCCredentials(id)?.hasDirectTokenSharingScope == true else { return nil }
        case .grokOAuth: guard IOSGrokOAuthAuthStore.load(providerId: id) != nil else { return nil }
        case .antigravityOAuth: guard IOSAntigravityAuthStore.load(providerId: id) != nil else { return nil }
        default: if config.authMode.isPlan && key.isEmpty { return nil }
        }
        let provider = try bridge.configurationWithAuth(kind: config.kind.rawValue, id: config.id.uuidString,
            name: config.name, baseUrl: config.authMode == .grokOAuth ? IOSGrokOAuthConstants.cliProxyBaseUrl : config.baseURL,
            apiKey: key, authMode: config.authMode.rawValue)
        var transport = DesktopEngineTransport()
        transport.magpie = config.usesMagpie ? try DesktopMagpieRoutes(config, key: key) : nil
        transport.promptCaching = DesktopEnginePromptCaching.appliesCaching(configuration: config)
        transport.macUI = macUI
        return AutomationModelRoute(provider: provider, params: params, transport: transport)
    }
}
#endif

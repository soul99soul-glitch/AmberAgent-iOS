#if !AMBER_MAC_PREVIEW && canImport(Shared)
import Foundation
@preconcurrency import Shared

extension DesktopWorkspace {
    func automationRuntimeStatus() throws -> String {
        try DesktopMacUITools.json(["mac_ui": settings.macDecision.status, "automation": automationStatus])
    }

    private var automationStatus: [String: Any] {
        let usable = automationRoute(macUI: nil) != nil
        return ["model_id": settings.auxiliaryModelIDs["automation"]?.uuidString ?? "",
                "follows_chat": !usable,
                "reasoning": usable ? settings.configuration(for: .automation)?.selectedModel?.reasoning.rawValue ?? "chat" : "chat"]
    }

    func automationRoute(macUI: DesktopMacUIService?, messages: [UIMessage] = []) -> AutomationModelRoute? {
        try? prepareAutomationRoute(macUI: macUI, messages: messages)
    }

    private func prepareAutomationRoute(macUI: DesktopMacUIService?, messages: [UIMessage]) throws -> AutomationModelRoute? {
        guard settings.configuredAuxiliaryModel(for: .automation) != nil,
              let model = settings.configuration(for: .automation)?.selectedModel,
              model.supportsToolCall != false else { return nil }
        let bridge = DesktopProviderBridge.shared
        let params = try bridge.paramsFromJSON(json: DesktopJSON.encode(model))
        guard AutomationModelRoute.accepts(messages, model: params.model) else { return nil }
        let (config, key) = try requestConfiguration(.automation)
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

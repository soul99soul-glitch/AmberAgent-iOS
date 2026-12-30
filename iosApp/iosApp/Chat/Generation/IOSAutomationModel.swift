import Foundation
@preconcurrency import Shared

@MainActor
enum IOSAutomationModel {
    static func target(in settings: Settings, selectedID: String) -> VoiceChatTarget? {
        guard !selectedID.isEmpty,
              let target = VoiceChatTarget.resolve(in: settings, selectedID: selectedID),
              target.model.id.toHexDashString() == selectedID.lowercased(),
              target.model.supportsToolCalls else { return nil }
        return target
    }

    static func target(in settings: Settings, defaults: UserDefaults) -> VoiceChatTarget? {
        target(in: settings, selectedID: defaults.string(forKey: TaskModelSlot.automationModelKey) ?? "")
    }
}

@MainActor
extension IOSSharedSettingsStore {
    var automationStatus: [String: Any] {
        let route = automationRoute()
        return ["model_id": defaults.string(forKey: TaskModelSlot.automationModelKey) ?? "",
                "follows_chat": route == nil,
                "reasoning": route.map { ComposerReasoningOption(reasoningLevel: $0.params.reasoningLevel).rawValue } ?? TaskModelSlot.follow]
    }

    func automationRoute() -> AutomationModelRoute? {
        guard let target = IOSAutomationModel.target(in: snapshot, defaults: defaults) else { return nil }
        let model = target.model.withoutBuiltInTools
        let level = TaskModelSlot.automation.level(settings: snapshot, model: model, provider: target.provider, defaults: defaults)
        let params = TextGenerationParams(
            model: model, temperature: nil, topP: nil, maxTokens: nil, tools: [], reasoningLevel: level,
            customHeaders: ChatProviderConfiguration.requestHeaders(for: target.provider, model: model.customHeaders),
            customBody: model.customBodies
        )
        return AutomationModelRoute(provider: target.provider, params: params, transport: OpenAIKmpProviderAdapter(), settings: snapshot)
    }
}

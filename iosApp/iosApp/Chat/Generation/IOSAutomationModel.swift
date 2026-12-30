import Foundation
@preconcurrency import Shared

@MainActor
enum IOSAutomationModel {
    static func target(in settings: Settings, selectedID: String) -> VoiceChatTarget? {
        guard let target = VoiceChatTarget.resolve(in: settings, selectedID: selectedID),
              selectedID.isEmpty || target.model.id.toHexDashString() == selectedID.lowercased(),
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
                "follows_chat": route?.followsChat ?? true,
                "reasoning": route.map { ComposerReasoningOption(reasoningLevel: $0.params.reasoningLevel).rawValue } ?? TaskModelSlot.follow]
    }

    func automationRoute() -> AutomationModelRoute? {
        let selectedID = defaults.string(forKey: TaskModelSlot.automationModelKey) ?? ""
        let slot = TaskModelSlot.automation
        let saved = defaults.string(forKey: slot.key) ?? slot.initial
        guard !selectedID.isEmpty || saved != TaskModelSlot.follow,
              let target = IOSAutomationModel.target(in: snapshot, selectedID: selectedID) else { return nil }
        let model = target.model.withoutBuiltInTools
        let level: ReasoningLevel
        if selectedID.isEmpty {
            let options = TaskModelSlot.options(model, target.provider)
            guard let explicit = options.first(where: { $0.rawValue == saved }) else { return nil }
            level = explicit.reasoningLevel
        } else {
            level = slot.level(settings: snapshot, model: model, provider: target.provider, defaults: defaults)
        }
        let params = TextGenerationParams(
            model: model, temperature: nil, topP: nil, maxTokens: nil, tools: [], reasoningLevel: level,
            customHeaders: ChatProviderConfiguration.requestHeaders(for: target.provider, model: model.customHeaders),
            customBody: model.customBodies
        )
        return AutomationModelRoute(provider: target.provider, params: params,
                                    transport: OpenAIKmpProviderAdapter(), settings: snapshot,
                                    followsChat: selectedID.isEmpty)
    }
}

import Foundation
@preconcurrency import Shared

/// A fetched catalog contains no selection. Only the explicit add action merges new rows.
struct ProviderModelCatalog {
    let models: [Model]
    let existing: [Model]
    private let added: Set<ProviderModelLookupKey>

    init(models: [Model], existing: [Model]) {
        self.models = models
        self.existing = existing
        added = Set(existing.map(ProviderModelListSupport.lookupKey))
    }

    func isAdded(_ model: Model) -> Bool {
        added.contains(ProviderModelListSupport.lookupKey(for: model))
    }

    func additions(_ selection: Set<ProviderModelLookupKey>) -> [Model] {
        var remaining = selection.subtracting(added)
        return models.filter { remaining.remove(ProviderModelListSupport.lookupKey(for: $0)) != nil }
    }

    var offline: [Model] {
        guard !models.isEmpty else { return [] }
        let fetched = Set(models.map(\.modelId))
        return existing.filter { $0.type == .chat && !fetched.contains($0.modelId) }
    }
}

extension IOSSharedSettingsStore {
    func addCandidates(_ models: [Model], providerId: String, magpie: Bool) -> Bool {
        guard !models.isEmpty else { return false }
        if magpie { return syncMagpieModels(providerId: providerId, models: models) }
        var proposed = snapshot
        for model in models {
            proposed = IosSettingsMutations.shared.upsertProviderChatModel(
                settings: proposed, providerId: providerId, modelUuid: nil,
                modelId: model.modelId, displayName: model.displayName, contextWindowTokens: model.contextWindowTokens,
                modelType: model.type, inputModalities: model.inputModalities,
                headerPairs: model.customHeaders.map { KotlinPair(first: $0.name as NSString, second: $0.value as NSString) },
                manualAbilities: nil
            )
        }
        return restoreSnapshot(proposed)
    }

    func removeModels(_ models: [Model], providerId: String) -> Bool {
        guard let provider = snapshot.providers.first(where: { $0.id.description() == providerId }) else { return false }
        let removed = Set(models.map { $0.id.description() })
        let mutations = IosSettingsMutations.shared
        var proposed = snapshot
        // Catalog replacement also clears assistant and auxiliary chat references.
        if models.contains(where: { $0.type == .chat }) {
            let retained = provider.models.filter { $0.type == .chat && !removed.contains($0.id.description()) }
            proposed = mutations.updateProviderChatModels(
                settings: proposed, providerId: providerId,
                modelIds: retained.map { KotlinPair(first: $0.modelId as NSString, second: $0.displayName as NSString) }
            )
        }
        for model in models where model.type != .chat {
            proposed = mutations.removeProviderChatModel(
                settings: proposed, providerId: providerId, modelUuid: model.id.description()
            )
            if model.id == proposed.imageGenerationModelId {
                proposed = mutations.setImageGenerationModelId(settings: proposed, modelId: "")
            }
        }
        guard let result = proposed.providers.first(where: { $0.id == provider.id }),
              Set(result.models.map { $0.id.description() }) == Set(provider.models.map { $0.id.description() }).subtracting(removed)
        else { return false }
        return restoreSnapshot(proposed)
    }
}

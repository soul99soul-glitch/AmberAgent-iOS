import Foundation
@preconcurrency import Shared

enum MagpieGatewayModels {
    static func fetch(id: String, key: String, config: MagpieGatewayRouteConfig,
                      router: IOSMagpieGatewayRouter = .shared) async throws
        -> (models: [Model], route: String) {
        let hit = try await router.select(
            id: id, config: config,
            key: key.trimmingCharacters(in: .whitespacesAndNewlines), fetchModels: true
        )
        return (try parse(hit.models ?? Data()), hit.node.title)
    }

    static func parse(_ data: Data) throws -> [Model] {
        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = body["data"] as? [Any] else { throw IOSMagpieGatewayRouter.Failure.invalidModels }
        var seen = Set<String>()
        var buckets = [[Model](), [Model](), [Model]()]
        for case let row as [String: Any] in rows {
            func text(_ value: Any?) -> String? {
                guard let s = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !s.isEmpty else { return nil }
                return s
            }
            guard let id = text(row["id"]), seen.insert(id).inserted else { continue }
            func tokens(_ field: String) -> KotlinInt? {
                guard let value = row[field] as? Int ?? text(row[field]).flatMap(Int.init),
                      value > 0, let number = Int32(exactly: value) else { return nil }
                return KotlinInt(value: number)
            }
            let inputs = (row["modalities"] as? [String: Any])?["input"] as? [String]
                ?? row["input_modalities"] as? [String] ?? []
            let modalities = inputs.map { $0.lowercased() }
            var input: [Modality] = [.text]
            let image = IOSImageGenerationRequest.isQwenImage(id) || IOSImageGenerationRequest.isGeminiImage(id)
            if image || modalities.contains("image") { input.append(.image) }
            if modalities.contains("video") { input.append(.video) }
            if modalities.contains("audio") { input.append(.audio) }
            var levels = [String]()
            for field in ["reasoning_levels", "supported_reasoning_levels"] {
                for entry in row[field] as? [Any] ?? [] {
                    if let value = (text(entry) ?? text((entry as? [String: Any])?["effort"]))?.lowercased(),
                       !levels.contains(value) { levels.append(value) }
                }
            }
            var abilities = [ModelAbility]()
            if row["tool_call"] as? Bool == true { abilities.append(.tool) }
            if row["reasoning"] as? Bool == true || !levels.isEmpty { abilities.append(.reasoning) }
            let label = text(row["magpie_label"])
            let model = Model(
                modelId: id, displayName: text(row["display_name"]) ?? label ?? id, id: KotlinUuid.companion.random(),
                type: image ? .image : .chat, customHeaders: [], customBodies: [], inputModalities: input, outputModalities: image ? [.image] : [.text],
                abilities: abilities, tools: [], contextWindowTokens: tokens("context_length") ?? tokens("context_window"),
                maxOutputTokens: tokens("max_output_tokens"), metadataLabel: label,
                supportedReasoningLevels: levels.isEmpty ? nil : levels, providerOverwrite: nil, abilitiesExplicit: false
            )
            buckets[id.hasPrefix("group/") ? 0 : id.hasPrefix("auto/") ? 1 : 2].append(model)
        }
        return buckets.flatMap { $0 }
    }
}

extension IOSSharedSettingsStore {
    // KMP owns stable UUIDs, references and user edits. Enrich only the new
    // snapshot's copied provider before persisting it, never the live object.
    @discardableResult
    func syncMagpieModels(providerId: String, models: [Model], replace: Bool = false) -> Bool {
        let pairs = models.filter { $0.type == .chat }.map { KotlinPair(first: $0.modelId as NSString, second: $0.displayName as NSString) }
        let mutations = IosSettingsMutations.shared
        var proposed = replace
            ? mutations.updateProviderChatModels(settings: snapshot, providerId: providerId, modelIds: pairs)
            : mutations.mergeProviderChatModels(settings: snapshot, providerId: providerId, modelIds: pairs)
        for image in models where image.type == .image {
            proposed = mutations.upsertProviderImageModel(settings: proposed, providerId: providerId,
                modelId: image.modelId, displayName: image.displayName)
        }
        guard let target = proposed.providers.first(where: { $0.id.description() == providerId }) as? ProviderSetting.OpenAI,
              let previous = snapshot.providers.first(where: { $0.id.description() == providerId }),
              target !== previous else { return false }
        let fetched = Dictionary(models.map { ($0.modelId, $0) }, uniquingKeysWith: { first, _ in first })
        let existing = Set(previous.models.map(\.modelId))
        target.models = target.models.map { current in
            guard current.type == .chat, let fresh = fetched[current.modelId] else { return current }
            return Model(
                modelId: current.modelId, displayName: current.displayName, id: current.id, type: current.type,
                customHeaders: current.customHeaders, customBodies: current.customBodies,
                inputModalities: existing.contains(current.modelId) ? current.inputModalities : fresh.inputModalities,
                outputModalities: current.outputModalities,
                abilities: current.abilitiesExplicit ? current.abilities : fresh.abilities, tools: current.tools,
                contextWindowTokens: current.contextWindowTokens ?? fresh.contextWindowTokens,
                maxOutputTokens: current.maxOutputTokens ?? fresh.maxOutputTokens, metadataLabel: fresh.metadataLabel,
                supportedReasoningLevels: fresh.supportedReasoningLevels, providerOverwrite: current.providerOverwrite,
                abilitiesExplicit: current.abilitiesExplicit
            )
        }
        return restoreSnapshot(proposed)
    }
}

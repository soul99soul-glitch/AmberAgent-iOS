import XCTest
@testable import AmberMac

@MainActor final class DesktopModelSettingsTests: XCTestCase {
    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "amber.models.tests.\(UUID().uuidString)")!
    }

    func testLegacyModelTypeInferenceAndExplicitCatalogOverride() throws {
        for (expected, ids) in [(DesktopModelType.image, ["Qwen-Image-3.5", "google/gemini-3-pro-image-preview",
            "nano-banana", "gpt-image-1", "chatgpt-image", "dall-e-3", "imagen-4", "flux.1", "doubao-seedream-4", "ideogram"]),
            (.embedding, ["text-embedding-3", "vendor/bge-m3", "rerank-v2"]), (.chat, ["custom", "gemini-4-neon"])] {
            for id in ids {
                let data = try JSONEncoder().encode(["modelID": id])
                let model = try JSONDecoder().decode(DesktopModelConfiguration.self, from: data)
                XCTAssertNil(model.modelType)
                XCTAssertNil(model.supportsToolCall)
                XCTAssertEqual(model.effectiveModelType, expected, id)
            }
        }
        let manual = DesktopModelConfiguration(modelID: "qwen-image-3.5", modelType: .chat)
        let restored = try JSONDecoder().decode(DesktopModelConfiguration.self, from: JSONEncoder().encode(manual))
        let merged = DesktopModelCatalogMerge.merge([manual.modelID, "flux.1"].map {
            DesktopCatalogModel(modelID: $0, name: "")
        }, into: [restored])
        XCTAssertEqual(merged.first, manual)
        XCTAssertEqual(merged.map(\.effectiveModelType), [.chat, .image])
    }

    func testLegacyImageSelectionRemainsVisibleButDoesNotBecomeAnImportedChatDefault() throws {
        let settings = DesktopSettings(defaults: defaults(), credentials: DesktopMemoryCredentials())
        var provider = DesktopProviderConfiguration(name: "Legacy", kind: .openAI, baseURL: "https://example.org/v1",
            models: [.init(modelID: "gpt-image-1"), .init(modelID: "chat")])
        provider.selectedModelID = provider.models[0].id
        let legacy = try JSONDecoder().decode(DesktopProviderConfiguration.self, from: JSONEncoder().encode(provider))
        XCTAssertEqual(legacy.selectedModelID, provider.models[0].id)
        let ids = try settings.importProviderCopies([legacy])
        XCTAssertEqual(settings.providers.first { $0.id == ids.first }?.selectedModel?.modelID, "chat")
    }

    func testPickerRolesAndDefaultRepairKeepImageTaskSeparate() throws {
        let settings = DesktopSettings(defaults: defaults(), credentials: DesktopMemoryCredentials())
        let image = DesktopModelConfiguration(modelID: "qwen-image-3.5")
        let vector = DesktopModelConfiguration(modelID: "bge-m3")
        let chat = DesktopModelConfiguration(modelID: "chat", supportsToolCall: false)
        let alternate = DesktopModelConfiguration(modelID: "chat-2")
        var provider = DesktopProviderConfiguration(name: "Mixed", kind: .openAI, baseURL: "https://example.org/v1",
            models: [image, vector, chat, alternate])
        XCTAssertEqual(provider.selectedModelID, chat.id)
        try settings.saveProvider(provider, apiKey: "")
        settings.selectModel(vector.id)
        XCTAssertEqual(settings.selectedModelID, chat.id)
        XCTAssertEqual(settings.modelSelections.map(\.id), [chat.id, alternate.id])
        XCTAssertEqual(settings.modelSelections(including: nil, requiringTools: true).map(\.id), [alternate.id])
        XCTAssertEqual(settings.modelSelections(including: nil, type: .image).map(\.id), [image.id])
        XCTAssertEqual(settings.modelSelections(including: chat.id, type: .image).map(\.id), [image.id, chat.id])
        XCTAssertEqual(settings.modelSelections(including: image.id).map(\.id), [image.id, chat.id, alternate.id])
        settings.setAuxiliaryModel(image.id, for: .imageGeneration)
        provider.models[2].modelType = .image
        try settings.saveProvider(provider, apiKey: "")
        XCTAssertEqual(settings.selectedModelID, alternate.id)
        provider.models[3].enabled = false
        try settings.saveProvider(provider, apiKey: "")
        XCTAssertNil(settings.providers.first { $0.id == provider.id }?.selectedModelID)
        XCTAssertNil(settings.selectedModelID)
        XCTAssertEqual(settings.configuredAuxiliaryModel(for: .imageGeneration)?.modelID, image.modelID)
    }

    func testModelGroupsSortPreserveOrderAndSearchBothNameAndID() throws {
        let models = ["zeta/a", "auto/fast", "group/my", "alpha/b", "alpha/a", "plain"].map {
            DesktopModelConfiguration(modelID: $0, name: $0 == "alpha/b" ? "常用" : "")
        }
        let groups = DesktopModelGroup.groups(for: models)
        XCTAssertEqual(groups.map(\.title), ["路由组", "智能路由", "alpha", "zeta", "其他模型"])
        XCTAssertEqual(groups.filter(\.initiallyExpanded).map(\.id), ["group"])
        let alpha = try XCTUnwrap(groups.first { $0.id == "alpha" })
        XCTAssertEqual(alpha.matches("ALPHA").map(\.modelID), ["alpha/b", "alpha/a"])
        XCTAssertEqual(alpha.matches("常用").map(\.modelID), ["alpha/b"])
        XCTAssertEqual(alpha.matches("HA/A").map(\.modelID), ["alpha/a"])
        XCTAssertTrue(alpha.matches("missing").isEmpty)
        let plain = (1...9).map { DesktopModelConfiguration(modelID: "plain-\($0)") }
        XCTAssertTrue(try XCTUnwrap(DesktopModelGroup.groups(for: Array(plain.prefix(8))).first).isFlat)
        XCTAssertFalse(try XCTUnwrap(DesktopModelGroup.groups(for: plain).first).isFlat)
    }

    func testMagpiePreselectsOnlyNewCustomGroupsAndMergeKeepsHiddenModel() throws {
        var provider = try XCTUnwrap(DesktopProviderPreset.all.first { $0.id == "magpie" }).configuration(plan: false)
        let saved = DesktopModelConfiguration(modelID: "group/existing", name: "保留", isHidden: true, temperature: 0.4)
        provider.models = [saved]
        let ids = ["group/existing", "auto/fast", "group/new"] + (1...96).map { "vendor/\($0)" }
        let catalog = ids.map { DesktopCatalogModel(modelID: $0, name: "") }
        let selected = DesktopCatalogModel.initialSelection(catalog, for: provider)
        XCTAssertEqual(selected, ["group/new"])
        XCTAssertTrue(DesktopCatalogModel.initialSelection(Array(catalog.dropFirst(3)), for: provider).isEmpty)
        let merged = DesktopModelCatalogMerge.merge(catalog.filter { selected.contains($0.id) }, into: provider.models)
        XCTAssertEqual(merged.map(\.modelID), ["group/existing", "group/new"])
        XCTAssertEqual(merged.first, saved)
    }

    func testRemovedOrDisabledSelectionDoesNotReviveHiddenModel() {
        let hidden = DesktopModelConfiguration(modelID: "hidden", isHidden: true)
        let visible = DesktopModelConfiguration(modelID: "visible")
        var provider = DesktopProviderConfiguration(name: "Models", kind: .openAI, baseURL: "https://example.com/v1",
            models: [hidden, visible])
        XCTAssertEqual(provider.selectedModelID, visible.id)
        provider.models[1].enabled = false
        XCTAssertNil(provider.selectedModel)
        provider.models.removeLast()
        XCTAssertNil(provider.selectedModel)
        provider.selectedModelID = hidden.id
        XCTAssertEqual(provider.selectedModel, hidden)
    }

    func testHiddenModelsKeepCurrentPickerAndExplicitAssignmentsUntilSwitched() throws {
        let defaults = defaults(), credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        let chat = try DesktopJSON.decode(DesktopModelConfiguration.self, from: #"{"modelID":"group/chat"}"#)
        XCTAssertEqual(chat.isHidden, false)
        XCTAssertFalse(chat.hidden)
        let title = DesktopModelConfiguration(modelID: "vendor/title")
        let other = DesktopModelConfiguration(modelID: "vendor/other")
        let disabled = DesktopModelConfiguration(modelID: "disabled", enabled: false)
        var provider = DesktopProviderConfiguration(name: "Models", kind: .openAI, baseURL: "https://example.com/v1",
            models: [chat, title, other, disabled])
        try settings.saveProvider(provider, apiKey: "fixture")
        settings.setAuxiliaryModel(title.id, for: .title)
        provider.models[0].isHidden = true
        provider.models[1].isHidden = true
        try settings.saveProvider(provider, apiKey: "fixture")

        let restored = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertEqual(restored.selectedModelID, chat.id)
        XCTAssertTrue(try XCTUnwrap(restored.selectedProvider?.selectedModel).hidden)
        XCTAssertEqual(restored.modelSelections(including: restored.selectedModelID).map(\.id), [chat.id, other.id])
        XCTAssertEqual(restored.modelSelections(including: disabled.id).map(\.id), [other.id])
        XCTAssertEqual(restored.modelSelections.map(\.id), [other.id])
        XCTAssertEqual(restored.configuredAuxiliaryModel(for: .title)?.selectedModel?.id, title.id)
        XCTAssertEqual(restored.modelSelections(including: restored.auxiliaryModelIDs["title"]).map(\.id), [title.id, other.id])
        restored.selectModel(other.id)
        XCTAssertEqual(restored.modelSelections(including: restored.selectedModelID).map(\.id), [other.id])
    }

    func testUnconfiguredInitialTemplateIsNotOfferedAsCallableModel() throws {
        let settings = DesktopSettings(defaults: defaults(), credentials: DesktopMemoryCredentials())
        XCTAssertNotNil(settings.selectedProvider)
        XCTAssertTrue(settings.modelSelections.isEmpty)
        XCTAssertNil(settings.selectedModelID)
        let configured = DesktopProviderConfiguration(name: "First configured", kind: .openAI,
            baseURL: "https://example.com/v1", modelID: "configured")
        try settings.saveProvider(configured, apiKey: "key")
        XCTAssertEqual(settings.modelSelections.count, 1)
        XCTAssertEqual(settings.selectedProviderID, configured.id)
        XCTAssertEqual(settings.selectedModelID, configured.selectedModel?.id)
    }

    func testLegacySingleModelMigrationCommitsStableIndependentUUID() throws {
        let defaults = defaults()
        let providerID = UUID()
        let record: [String: Any] = ["providers": [["id": providerID.uuidString, "name": "Legacy",
            "kind": "openai", "baseURL": "https://example.com/v1", "modelID": "legacy-model"]],
            "selectedProviderID": providerID.uuidString, "systemPrompt": "", "appearance": "system"]
        defaults.set(try JSONSerialization.data(withJSONObject: record), forKey: "desktop.settings.v1")
        let first = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let modelID = try XCTUnwrap(first.selectedModelID)
        XCTAssertNotEqual(modelID, providerID)
        let restored = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        XCTAssertEqual(restored.selectedModelID, modelID)
        XCTAssertEqual(restored.selectedProvider?.modelID, "legacy-model")
        let committed = try JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: "desktop.settings.v1"))) as? [String: Any]
        let providers = try XCTUnwrap(committed?["providers"] as? [[String: Any]])
        XCTAssertNotNil(providers[0]["models"])
    }

    func testMultipleModelsKeepStableParametersAndGlobalSelection() throws {
        let defaults = defaults(), credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        let first = DesktopModelConfiguration(modelID: "fast", name: "快", contextWindowTokens: 32_000, temperature: 0.6, maxOutputTokens: 2_000, reasoning: .low)
        let second = DesktopModelConfiguration(modelID: "deep", name: "深", contextWindowTokens: 128_000, temperature: 1.2, maxOutputTokens: 8_000, reasoning: .high)
        let provider = DesktopProviderConfiguration(name: "Models", kind: .responses, baseURL: "https://example.com/v1", models: [first, second])
        try settings.saveProvider(provider, apiKey: "test")
        settings.selectModel(second.id)
        let restored = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertEqual(restored.selectedProviderID, provider.id)
        XCTAssertEqual(restored.selectedModelID, second.id)
        XCTAssertEqual(restored.selectedProvider?.selectedModel, second)
        XCTAssertEqual(restored.configuration(forModelID: first.id)?.selectedModel, first)
        XCTAssertEqual(restored.modelSelections.filter { $0.providerID == provider.id }.map(\.id), [first.id, second.id])
    }

    func testOrdinaryEditorSaveKeepsComposerSwitchAndExplicitModelSelectionWins() throws {
        let defaults = defaults(), credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        let a = DesktopModelConfiguration(modelID: "a"), b = DesktopModelConfiguration(modelID: "b")
        let provider = DesktopProviderConfiguration(name: "Models", kind: .openAI,
            baseURL: "https://models.invalid/v1", models: [a, b])
        try settings.saveProvider(provider, apiKey: "test")
        settings.selectModel(a.id)
        let original = try XCTUnwrap(settings.selectedProvider)
        var draft = original
        draft.name = "Renamed"
        settings.selectModel(b.id)
        try settings.saveProvider(draft, apiKey: "test", editing: original)
        let reopened = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertEqual(reopened.selectedProvider?.name, draft.name)
        XCTAssertEqual(reopened.selectedModelID, b.id)

        // An explicit selection may even be the stale draft's original model.
        try settings.saveProvider(draft, apiKey: "test")
        XCTAssertEqual(settings.selectedModelID, a.id)
        draft.selectedModelID = b.id
        try settings.saveProvider(draft, apiKey: "test", editing: original)
        XCTAssertEqual(settings.selectedModelID, b.id)
    }

    func testEditorDoesNotRestoreAComposerModelRemovedFromTheDraft() throws {
        let settings = DesktopSettings(defaults: defaults(), credentials: DesktopMemoryCredentials())
        let a = DesktopModelConfiguration(modelID: "a"), b = DesktopModelConfiguration(modelID: "b")
        let original = DesktopProviderConfiguration(name: "Models", kind: .openAI,
            baseURL: "https://models.invalid/v1", models: [a, b])
        try settings.saveProvider(original, apiKey: "test")
        settings.selectModel(b.id)
        var draft = original
        draft.models = [a]
        try settings.saveProvider(draft, apiKey: "test", editing: original)
        XCTAssertEqual(settings.selectedModelID, a.id)
    }

    func testDisabledAndDeletedModelRepairSelectionAndAuxiliaryMapping() throws {
        let defaults = defaults(), credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        let first = DesktopModelConfiguration(modelID: "first"), second = DesktopModelConfiguration(modelID: "second")
        var provider = DesktopProviderConfiguration(name: "Models", kind: .openAI, baseURL: "https://example.com/v1", models: [first, second])
        try settings.saveProvider(provider, apiKey: "test")
        settings.selectModel(second.id)
        settings.setAuxiliaryModel(second.id, for: .recap)
        settings.setAuxiliaryModel(second.id, for: .automation)
        settings.setAuxiliaryLevel(.high, for: .automation)
        XCTAssertEqual(settings.configuration(for: .recap)?.selectedModel?.id, second.id)
        provider.selectedModelID = second.id
        provider.models[1].enabled = false
        try settings.saveProvider(provider, apiKey: "test")
        XCTAssertEqual(settings.selectedModelID, first.id)
        XCTAssertNil(settings.auxiliaryModelIDs[DesktopAuxiliaryModelTask.recap.rawValue])
        XCTAssertNil(settings.auxiliaryModelIDs[DesktopAuxiliaryModelTask.automation.rawValue])
        XCTAssertNil(settings.auxiliaryLevel(for: .automation))
        XCTAssertNil(DesktopSettings(defaults: defaults, credentials: credentials).auxiliaryLevel(for: .automation))
        XCTAssertEqual(settings.configuration(for: .recap)?.selectedModel?.id, first.id)
        settings.setAuxiliaryModel(first.id, for: .suggestions)
        try settings.deleteProvider(provider.id)
        XCTAssertNil(settings.auxiliaryModelIDs[DesktopAuxiliaryModelTask.suggestions.rawValue])
        XCTAssertNil(settings.configuration(forModelID: first.id))
    }

    func testInvalidModelAndAuthDoNotOverwriteCredentials() throws {
        let settings = DesktopSettings(defaults: defaults(), credentials: DesktopMemoryCredentials())
        var provider = DesktopProviderConfiguration(name: "Models", kind: .claude, baseURL: "https://example.com/v1", models: [DesktopModelConfiguration(modelID: "model")])
        try settings.saveProvider(provider, apiKey: "existing")
        provider.models[0].temperature = 1.1
        XCTAssertThrowsError(try settings.saveProvider(provider, apiKey: "replacement"))
        provider.models[0].temperature = 0.5
        provider.models[0].maxOutputTokens = 0
        XCTAssertThrowsError(try settings.saveProvider(provider, apiKey: "replacement"))
        provider.models[0].maxOutputTokens = 1024
        provider.models.append(provider.models[0])
        XCTAssertThrowsError(try settings.saveProvider(provider, apiKey: "replacement"))
        provider.models.removeLast()
        provider.authMode = .codexOAuth
        XCTAssertThrowsError(try settings.saveProvider(provider, apiKey: "replacement"))
        XCTAssertEqual(try settings.apiKey(for: provider.id), "existing")
        XCTAssertEqual(settings.providers.first(where: { $0.id == provider.id })?.models[0].temperature, nil)
    }

    func testOAuthCanBeSavedBeforeFetchingModelsAndPreservesEndpoint() throws {
        let defaults = defaults(), credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        let provider = DesktopProviderConfiguration(name: "Codex", kind: .responses, baseURL: "https://chatgpt.com/backend-api/codex", models: [], authMode: .codexOAuth)
        try settings.saveProvider(provider, apiKey: "")
        let restored = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertEqual(restored.providers.first(where: { $0.id == provider.id }), provider)
    }

    func testCatalogMergeKeepsExistingUUIDAliasAndParameters() {
        let old = DesktopModelConfiguration(modelID: "one", name: "我的别名", enabled: false, contextWindowTokens: 64_000, temperature: 0.7, maxOutputTokens: 4_000, reasoning: .high)
        let result = DesktopModelCatalogMerge.merge([
            DesktopCatalogModel(modelID: "one", name: "Remote one", contextWindowTokens: 1_000),
            DesktopCatalogModel(modelID: "two", name: "Remote two", contextWindowTokens: 128_000),
            DesktopCatalogModel(modelID: "two", name: "Duplicate")], into: [old])
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result[0], old)
        XCTAssertEqual(result[1].modelID, "two")
        XCTAssertEqual(result[1].contextWindowTokens, 128_000)
        XCTAssertNotEqual(result[1].id, old.id)
    }

    func testBackupProviderCopiesUseNewIDsPreserveSelectionAndNeverTouchCredentials() throws {
        final class Credentials: DesktopCredentialStore {
            var writes = 0
            func load(id: UUID) throws -> String { "existing" }
            func save(_ value: String, id: UUID) throws { writes += 1 }
            func delete(id: UUID) throws { writes += 1 }
        }
        let credentials = Credentials(), defaults = defaults()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        let models = [DesktopModelConfiguration(modelID: "first"), DesktopModelConfiguration(modelID: "second", temperature: 0.4)]
        let original = DesktopProviderConfiguration(name: "Imported", kind: .responses, baseURL: "https://example.com/v1", models: models, selectedModelID: models[1].id)
        let before = settings.providers
        let ids = try settings.importProviderCopies([original])
        let copy = try XCTUnwrap(settings.providers.first(where: { $0.id == ids[0] }))
        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertTrue(Set(copy.models.map(\.id)).isDisjoint(with: models.map(\.id)))
        XCTAssertEqual(copy.selectedModel?.modelID, "second")
        XCTAssertEqual(copy.selectedModel?.temperature, 0.4)
        XCTAssertEqual(credentials.writes, 0)
        var invalid = original
        invalid.baseURL = "https://secret@example.com/v1"
        XCTAssertThrowsError(try settings.importProviderCopies([original, invalid]))
        XCTAssertEqual(settings.providers.count, before.count + 1)
        settings.removeImportedProviders(ids)
        XCTAssertEqual(settings.providers, before)
        XCTAssertEqual(credentials.writes, 0)
    }

    func testDisplayPreferencesPersistAndRestoreActualValues() {
        let defaults = defaults(), credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        settings.messageFontFamily = .serif
        settings.messageFontSize = 19
        settings.assistantName = "工作助手"
        settings.userNickname = "Amber用户"
        settings.reasoningExpandedByDefault = true
        settings.automaticallyFollowGeneration = false
        XCTAssertFalse(settings.hidesToolCalls)
        settings.hidesToolCalls = true
        let restored = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertEqual(restored.messageFontFamily, .serif)
        XCTAssertEqual(restored.messageFontSize, 19)
        XCTAssertEqual(restored.assistantDisplayName, "工作助手")
        XCTAssertEqual(restored.userDisplayName, "Amber用户")
        XCTAssertTrue(restored.reasoningExpandedByDefault)
        XCTAssertFalse(restored.automaticallyFollowGeneration)
        XCTAssertTrue(restored.hidesToolCalls)
    }

    func testDisplaySizeBoundsAndEmptyNamesHaveExplicitDefaults() {
        let defaults = defaults(), credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertEqual(settings.messageFontFamily, .system)
        XCTAssertEqual(settings.messageFontSize, 14)
        XCTAssertFalse(settings.reasoningExpandedByDefault)
        XCTAssertTrue(settings.automaticallyFollowGeneration)
        settings.messageFontSize = 100
        XCTAssertEqual(settings.messageFontSize, 22)
        settings.messageFontSize = 3
        XCTAssertEqual(settings.messageFontSize, 12)
        settings.assistantName = "  "
        settings.userNickname = "\n"
        let restored = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertEqual(restored.messageFontSize, 12)
        XCTAssertEqual(restored.assistantDisplayName, "Amber")
        XCTAssertEqual(restored.userDisplayName, "你")
    }

    func testExistingModelRecordWithoutNewFieldsSurvivesSettingsReopen() throws {
        let defaults = defaults(), credentials = DesktopMemoryCredentials()
        let providerID = UUID(), modelID = UUID()
        let record: [String: Any] = ["providers": [["id": providerID.uuidString, "name": "Existing", "kind": "openai",
            "baseURL": "https://example.com/v1", "models": [["id": modelID.uuidString, "modelID": "previous", "name": "Old", "enabled": true,
            "reasoning": "low"]], "selectedModelID": modelID.uuidString]], "selectedProviderID": providerID.uuidString,
            "systemPrompt": "saved prompt", "appearance": "dark"]
        defaults.set(try JSONSerialization.data(withJSONObject: record), forKey: "desktop.settings.v1")
        let restored = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertEqual(restored.selectedProviderID, providerID)
        XCTAssertEqual(restored.selectedModelID, modelID)
        XCTAssertEqual(restored.selectedProvider?.selectedModel?.customHeaders, [:])
        XCTAssertNil(restored.selectedProvider?.selectedModel?.customBody)
        XCTAssertNil(restored.selectedProvider?.selectedModel?.supportsVision)
        XCTAssertEqual(restored.systemPrompt, "saved prompt")
    }

    func testModelOverridesValidateAndPersistWithoutReplacingCredentialsOnInvalidJSON() throws {
        let defaults = defaults(), credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        var model = DesktopModelConfiguration(modelID: "custom", customHeaders: ["X-Feature": "enabled"],
            customBody: " {\"top_p\":0.8,\"metadata\":{\"source\":\"desktop\"}} ", supportsVision: false)
        var provider = DesktopProviderConfiguration(name: "Custom", kind: .openAI, baseURL: "https://example.com/v1", models: [model])
        try settings.saveProvider(provider, apiKey: "original")
        let reopened = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertEqual(reopened.configuration(forModelID: model.id)?.selectedModel?.customHeaders, ["X-Feature": "enabled"])
        XCTAssertEqual(reopened.configuration(forModelID: model.id)?.selectedModel?.supportsVision, false)
        XCTAssertEqual(reopened.configuration(forModelID: model.id)?.selectedModel?.customBody?.first, "{")
        for invalidBody in ["[]", "true", "{bad"] {
            model.customBody = invalidBody; provider.models = [model]
            XCTAssertThrowsError(try settings.saveProvider(provider, apiKey: "replacement"))
        }
        model.customBody = "{}"
        for headers in [["Bad Header": "value"], ["X-Value": "line\r\ninjected"], ["": "value"]] {
            model.customHeaders = headers; provider.models = [model]
            XCTAssertThrowsError(try settings.saveProvider(provider, apiKey: "replacement"))
        }
        XCTAssertEqual(try settings.apiKey(for: provider.id), "original")
    }

    func testExplicitVisionTitleAndImageRolesPersistWithoutImplicitImageFallback() throws {
        let defaults = defaults(), credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        let model = DesktopModelConfiguration(modelID: "special")
        let provider = DesktopProviderConfiguration(name: "Aux", kind: .openAI, baseURL: "https://example.com/v1", models: [model])
        try settings.saveProvider(provider, apiKey: "key")
        XCTAssertNil(settings.configuredAuxiliaryModel(for: .imageGeneration))
        XCTAssertNotNil(settings.configuration(for: .recap))
        for role: DesktopAuxiliaryModelTask in [.vision, .title, .imageGeneration] { settings.setAuxiliaryModel(model.id, for: role) }
        let reopened = DesktopSettings(defaults: defaults, credentials: credentials)
        for role: DesktopAuxiliaryModelTask in [.vision, .title, .imageGeneration] {
            XCTAssertEqual(reopened.configuredAuxiliaryModel(for: role)?.selectedModel?.id, model.id)
        }
    }
}

@MainActor final class DesktopCatalogRequestTests: XCTestCase {
    private final class Catalog: DesktopModelCatalog {
        var requests: [(DesktopProviderConfiguration, String)] = []
        var continuations: [CheckedContinuation<[DesktopCatalogModel], any Error>] = []
        var testCount = 0
        var holdsConnection = false
        var connection: CheckedContinuation<Void, any Error>?
        func models(for configuration: DesktopProviderConfiguration, apiKey: String) async throws -> [DesktopCatalogModel] {
            requests.append((configuration, apiKey))
            return try await withCheckedThrowingContinuation { continuations.append($0) }
        }
        func testConnection(for configuration: DesktopProviderConfiguration, apiKey: String) async throws {
            testCount += 1
            if holdsConnection { try await withCheckedThrowingContinuation { connection = $0 } }
        }
    }
    private func config(_ name: String) -> DesktopProviderConfiguration {
        DesktopProviderConfiguration(name: name, kind: .openAI, baseURL: "https://example.com/v1", modelID: "model")
    }
    func testLateCatalogResponseCannotOverwriteNewDraftRequest() async {
        let catalog = Catalog(), request = DesktopCatalogRequest()
        request.fetch(configuration: config("old"), apiKey: "old-key", catalog: catalog)
        await Task.yield()
        request.fetch(configuration: config("new"), apiKey: "new-key", catalog: catalog)
        await Task.yield()
        XCTAssertEqual(catalog.requests.map { $0.1 }, ["old-key", "new-key"])
        catalog.continuations[1].resume(returning: [DesktopCatalogModel(modelID: "new", name: "New")])
        await request.waitUntilIdle()
        catalog.continuations[0].resume(returning: [DesktopCatalogModel(modelID: "old", name: "Old")])
        await Task.yield()
        XCTAssertEqual(request.models.map(\.modelID), ["new"])
        XCTAssertFalse(request.isLoading)
    }
    func testFailureHidesRemoteBodyAndGenerateTestUsesSeparateConsumer() async {
        let catalog = Catalog(), request = DesktopCatalogRequest()
        request.fetch(configuration: config("test"), apiKey: "secret", catalog: catalog)
        await Task.yield()
        catalog.continuations[0].resume(throwing: DesktopRuntimeError.message("remote body containing secret"))
        await request.waitUntilIdle()
        XCTAssertTrue(request.failed)
        XCTAssertFalse(request.status?.contains("secret") ?? true)
        request.fetch(configuration: config("test"), apiKey: "secret", catalog: catalog, testOnly: true)
        await request.waitUntilIdle()
        XCTAssertEqual(catalog.testCount, 1)
        XCTAssertEqual(catalog.requests.count, 1)
        XCTAssertFalse(request.failed)
        XCTAssertTrue(request.models.isEmpty)
    }
    func testChangedModelCanInvalidateCapturedConnectionTestWithoutAcceptingLateSuccess() async {
        let catalog = Catalog(), request = DesktopCatalogRequest()
        catalog.holdsConnection = true
        request.fetch(configuration: config("A"), apiKey: "key", catalog: catalog, testOnly: true)
        await Task.yield()
        XCTAssertTrue(request.isTestingConnection)
        request.cancel()
        catalog.connection?.resume()
        await Task.yield()
        XCTAssertFalse(request.isTestingConnection)
        XCTAssertNil(request.status)
        XCTAssertFalse(request.isLoading)
    }

    func testCatalogShowsSIWCUsageRecovery() async {
        let catalog = Catalog(), request = DesktopCatalogRequest()
        var provider = config("SIWC")
        provider.authMode = .chatgptSiwc
        request.fetch(configuration: provider, apiKey: "", catalog: catalog)
        while catalog.continuations.isEmpty { await Task.yield() }
        catalog.continuations[0].resume(throwing: DesktopSIWCError.usageLimitExceeded)
        await request.waitUntilIdle()
        XCTAssertEqual(request.status, DesktopSIWCError.usageLimitExceeded.localizedDescription)
    }
}

@MainActor final class DesktopOAuthTests: XCTestCase {
    private final class Authorizer: DesktopCodexAuthorizer {
        var cached: [UUID: DesktopOAuthAccount] = [:]
        var polls: [UUID: CheckedContinuation<DesktopOAuthAccount, any Error>] = [:]
        var logouts: [UUID] = []
        var failPolling = false
        func account(providerID: UUID) -> DesktopOAuthAccount? { cached[providerID] }
        func requestCode(providerID: UUID) async throws -> DesktopDeviceAuthorization {
            DesktopDeviceAuthorization(verificationURL: URL(string: "https://example.com/device")!, userCode: "CODE", deviceAuthID: "device", intervalSeconds: 1)
        }
        func poll(providerID: UUID, code: DesktopDeviceAuthorization) async throws -> DesktopOAuthAccount {
            if failPolling { throw DesktopRuntimeError.message("secret raw failure") }
            let result = try await withCheckedThrowingContinuation { polls[providerID] = $0 }
            cached[providerID] = result
            return result
        }
        func logout(providerID: UUID) async throws { logouts.append(providerID); cached[providerID] = nil }
    }
    func testProviderSwitchDiscardsOldLoginPresentation() async {
        let auth = Authorizer(), login = DesktopCodexLogin(authorizer: auth)
        let first = UUID(), second = UUID()
        login.login(first)
        await Task.yield()
        XCTAssertNotNil(login.authorization)
        login.selectProvider(second)
        let old = DesktopOAuthAccount(email: "old@example.com", plan: "plus")
        auth.polls[first]?.resume(returning: old)
        await Task.yield()
        XCTAssertEqual(login.providerID, second)
        XCTAssertNil(login.account)
        XCTAssertNil(login.authorization)
        XCTAssertNil(login.status)
    }
    func testLogoutAwaitsEvenPreviouslyCancelledPollingBeforeRemovingTokens() async {
        let auth = Authorizer(), login = DesktopCodexLogin(authorizer: auth)
        let id = UUID()
        login.login(id)
        await Task.yield()
        login.cancel()
        login.logout(id)
        await Task.yield()
        XCTAssertTrue(auth.logouts.isEmpty)
        auth.polls[id]?.resume(returning: DesktopOAuthAccount(email: "a@example.com", plan: nil))
        await login.waitUntilIdle()
        XCTAssertEqual(auth.logouts, [id])
        XCTAssertNil(auth.cached[id])
        XCTAssertNil(login.account)
        XCTAssertFalse(login.isBusy)
        XCTAssertFalse(login.failed)
    }
    func testPollingOrCredentialFailureCannotPresentLoggedInSuccess() async {
        let auth = Authorizer(), login = DesktopCodexLogin(authorizer: auth)
        auth.failPolling = true
        login.login(UUID())
        await login.waitUntilIdle()
        XCTAssertTrue(login.failed)
        XCTAssertNil(login.account)
        XCTAssertFalse(login.status?.contains("secret") ?? true)
        XCTAssertNil(login.authorization)
    }
    func testCredentialRemovalWaitsForPollEvenIfViewCancelsPresentation() async throws {
        let auth = Authorizer(), login = DesktopCodexLogin(authorizer: auth)
        let id = UUID()
        login.login(id)
        await Task.yield()
        let removal = Task { try await login.removeCredentials(id) }
        await Task.yield()
        login.cancel()
        XCTAssertTrue(auth.logouts.isEmpty)
        auth.polls[id]?.resume(returning: DesktopOAuthAccount(email: "a@example.com", plan: nil))
        try await removal.value
        XCTAssertNil(auth.cached[id])
        XCTAssertEqual(auth.logouts, [id])
    }
}

@MainActor final class DesktopProviderPresetTests: XCTestCase {
    private func settings() -> DesktopSettings {
        DesktopSettings(defaults: UserDefaults(suiteName: "amber.presets.\(UUID().uuidString)")!, credentials: DesktopMemoryCredentials())
    }

    func testCodingPlanPresetPinsPlanEndpointAndSurvivesSave() throws {
        let zhipu = try XCTUnwrap(DesktopProviderPreset.all.first { $0.id == "zhipu" })
        var plan = zhipu.configuration(plan: true)
        XCTAssertEqual(plan.authMode, .zhipuCodingPlan)
        XCTAssertEqual(plan.baseURL, "https://open.bigmodel.cn/api/coding/paas/v4")
        plan.modelID = "glm-4.6"
        plan.baseURL = "https://tampered.example.com/v1"
        let store = settings()
        try store.saveProvider(plan, apiKey: "plan-key")
        let saved = try XCTUnwrap(store.providers.first { $0.id == plan.id })
        XCTAssertEqual(saved.baseURL, "https://open.bigmodel.cn/api/coding/paas/v4", "plan endpoint is fixed by the vendor")
        XCTAssertEqual(DesktopProviderPreset.matching(saved)?.id, "zhipu")
        let api = zhipu.configuration(plan: false)
        XCTAssertEqual(api.authMode, .apiKey)
        XCTAssertEqual(api.baseURL, "https://open.bigmodel.cn/api/paas/v4")
    }

    func testPlanRequiresOpenAICompatibleProtocol() throws {
        var plan = try XCTUnwrap(DesktopProviderPreset.all.first { $0.id == "kimi" }).configuration(plan: true)
        plan.modelID = "kimi-for-coding"
        plan.kind = .claude
        XCTAssertThrowsError(try settings().saveProvider(plan, apiKey: "k"))
    }

    func testEveryPresetMatchesItself() {
        for preset in DesktopProviderPreset.all where preset.id != "custom" {
            XCTAssertEqual(DesktopProviderPreset.matching(preset.configuration(plan: false))?.id, preset.id, preset.id)
            if preset.plan != nil {
                XCTAssertEqual(DesktopProviderPreset.matching(preset.configuration(plan: true))?.id, preset.id, preset.id)
            }
        }
    }

    func testMagpiePresetSupportsLoopbackKeylessAndLANEndpoints() throws {
        let magpie = try XCTUnwrap(DesktopProviderPreset.all.first { $0.id == "magpie" })
        XCTAssertEqual(magpie.group, .local)
        XCTAssertEqual(magpie.kind, .openAI)
        XCTAssertEqual(magpie.baseURL, "http://127.0.0.1:3425/v1")
        XCTAssertFalse(magpie.needsKey)
        XCTAssertTrue(magpie.allowsOptionalKey)

        XCTAssertNoThrow(try DesktopSettings.validateEndpoint("http://127.0.0.1:3425/v1"))
        XCTAssertNoThrow(try DesktopSettings.validateEndpoint("http://localhost:3425/v1"))
        XCTAssertNoThrow(try DesktopSettings.validateEndpoint("http://192.168.1.50:3425/v1"))
        XCTAssertNoThrow(try DesktopSettings.validateEndpoint("http://my-mac.local:3425/v1"))
        XCTAssertThrowsError(try DesktopSettings.validateEndpoint("http://example.com:3425/v1"))

        var lanConfig = magpie.configuration(plan: false)
        lanConfig.baseURL = "http://192.168.1.50:3425/v1"
        XCTAssertTrue(DesktopProviderPreset.isMagpie(lanConfig))
        XCTAssertFalse(DesktopSettings.isLoopbackEndpoint(lanConfig.baseURL))
        XCTAssertTrue(DesktopSettings.isLoopbackEndpoint(magpie.baseURL))
    }

    func testMagpieCatalogSortingMetadataMergeAndDeclaredReasoningLevels() throws {
        let raw = [
            DesktopCatalogModel(
                modelID: "codex/gpt-6.2-sol",
                name: "GPT-6.2 Sol",
                contextWindowTokens: 500_000,
                maxOutputTokens: 128_000,
                supportsVision: true,
                metadataLabel: "GPT-6.2 Sol · ChatGPT",
                supportedReasoningLevels: ["low", "medium", "high", "xhigh"]
            ),
            DesktopCatalogModel(
                modelID: "auto/deepseek-v4.1-flash",
                name: "DeepSeek V4.1 Flash",
                contextWindowTokens: 1_000_000,
                maxOutputTokens: 384_000,
                supportsVision: true,
                metadataLabel: "DeepSeek V4.1 Flash · routing group",
                supportedReasoningLevels: ["low", "high", "max"]
            ),
            DesktopCatalogModel(
                modelID: "group/never-stuck",
                name: "锵锵锵锵",
                contextWindowTokens: 500_000,
                maxOutputTokens: 128_000,
                supportsVision: true,
                metadataLabel: "锵锵锵锵 · routing group",
                supportedReasoningLevels: ["xhigh"]
            ),
        ]

        let sorted = DesktopCatalogModel.sortedForDisplay(raw)
        XCTAssertEqual(sorted.map(\.modelID), ["group/never-stuck", "auto/deepseek-v4.1-flash", "codex/gpt-6.2-sol"])
        XCTAssertTrue(sorted[0].isCustomRoutingGroup)
        XCTAssertTrue(sorted[0].isRoutingGroup)
        XCTAssertTrue(sorted[1].isRoutingGroup)
        XCTAssertFalse(sorted[2].isRoutingGroup)
        XCTAssertEqual(sorted[0].metadataBadgeSummary, "自定义路由组 · 500K 上下文 · 128K 输出 · 图片")

        let merged = DesktopModelCatalogMerge.merge(sorted, into: [])
        XCTAssertEqual(merged[0].maxOutputTokens, 128_000)
        XCTAssertEqual(merged[0].supportsVision, true)
        XCTAssertEqual(merged[0].supportedReasoningLevels, [.off, .xhigh])

        let store = settings()
        var provider = try XCTUnwrap(DesktopProviderPreset.all.first { $0.id == "magpie" }).configuration(plan: false)
        provider.models = [merged[2], merged[1], merged[0]]
        try store.saveProvider(provider, apiKey: "")
        let selections = store.modelSelections.filter { $0.providerID == provider.id }
        XCTAssertEqual(selections.map(\.modelID), ["group/never-stuck", "auto/deepseek-v4.1-flash", "codex/gpt-6.2-sol"])
        XCTAssertEqual(selections.map(\.isRoutingGroup), [true, true, false])

        store.selectModel(merged[0].id)
        XCTAssertEqual(store.selectedModelSupportedReasoningLevels, [.off, .xhigh])
    }
}

extension DesktopModelSettingsTests {
    func testAppConfigBackgroundAndLoginItemReadback() async throws {
        let defaults = defaults()
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let tasks = DesktopAgentTasks(defaults: defaults)
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(),
            provider: DesktopKMPProvider(), initialConversations: [], agentTasks: tasks)
        let mode = DesktopBackgroundMode(defaults: defaults, arguments: [], environment: [:]) { true }
        let reporter = DesktopGatewayReporter(isEnabled: { false }, process: nil)
        workspace.gatewayControl = DesktopGatewayControl(tasks: tasks, reporter: reporter, scheduler: nil)
        workspace.gatewayControl?.backgroundMode = mode
        let login = try await workspace.manageAppConfig(domain: "settings", action: "get", arguments: ["key": "launchAtLogin"])
        XCTAssertEqual(login["value"] as? Bool, mode.launchAtLogin)
        let invalid = try await workspace.manageAppConfig(domain: "settings", action: "set",
            arguments: ["values": ["launchAtLogin": "yes", "silentLaunch": true]])
        XCTAssertEqual(invalid["status"] as? String, "invalid_value")
        XCTAssertFalse(mode.silentLaunch)

        let close = try await workspace.manageAppConfig(domain: "settings", action: "set",
            arguments: ["key": "keepRunningOnClose", "value": false])
        XCTAssertEqual((close["before"] as? [String: Bool])?["keepRunningOnClose"], true)
        XCTAssertEqual((close["after"] as? [String: Bool])?["keepRunningOnClose"], false)
        XCTAssertFalse(mode.keepRunningOnClose)
        let silent = try await workspace.manageAppConfig(domain: "settings", action: "set",
            arguments: ["key": "silentLaunch", "value": true])
        XCTAssertEqual(silent["effective"] as? String, "next_launch")
        XCTAssertTrue(mode.silentLaunch)
        XCTAssertFalse(mode.startsInBackground)
        let relaunched = DesktopBackgroundMode(defaults: defaults, arguments: [], environment: [:]) { true }
        XCTAssertTrue(relaunched.startsInBackground)
        XCTAssertFalse(relaunched.keepRunningOnClose)
    }

    func testAppConfigRealtimeVoicePatchesValidateBeforePersisting() async throws {
        let defaults = defaults(), credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(),
            provider: DesktopKMPProvider(), initialConversations: [], agentTasks: DesktopAgentTasks(defaults: defaults))
        let dash = ["workspaceID": "my-workspace", "model": DashScopeVoiceOptions.liveModel,
                    "voice": "zhixia", "region": "ap-southeast-1", "vad": "server_vad"]
        let patch: [String: Any] = ["geminiLiveModel": GeminiLiveModel.duplex.rawValue, "geminiLiveVoice": "Kore", "dashScopeVoice": dash,
                                    "asrMode": "qwen_audio_4_asr", "mediaAsrMode": "local_first"]
        let result = try await workspace.manageAppConfig(domain: "voice_tts", action: "set", arguments: ["values": patch])
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertEqual(result["effective"] as? String, "next_call")
        let partial = try await workspace.manageAppConfig(domain: "voice_tts", action: "set",
            arguments: ["key": "dashScopeVoice", "value": ["voice": "yunshu"]])
        XCTAssertEqual(partial["ok"] as? Bool, true)
        for invalid in [["api_key": "forbidden"], ["workspaceID": "x.example"], ["vad": "typo"]] {
            let rejected = try await workspace.manageAppConfig(domain: "voice_tts", action: "set",
                arguments: ["values": ["dashScopeVoice": invalid, "geminiLiveVoice": "Fola"]])
            XCTAssertEqual(rejected["ok"] as? Bool, false)
        }
        let loaded = DesktopSettings(defaults: defaults, credentials: credentials).voiceSettings
        let read = try await workspace.manageAppConfig(domain: "voice_tts", action: "get", arguments: ["key": "asrMode"])
        XCTAssertEqual(read["value"] as? String, "qwen_audio_4_asr")
        XCTAssertEqual(loaded.asrMode, .qwenAudio4ASR)
        XCTAssertEqual(loaded.mediaAsrMode, .localFirst)
        let media = try await workspace.manageAppConfig(domain: "voice_tts", action: "get", arguments: ["key": "mediaAsrMode"])
        XCTAssertEqual(media["value"] as? String, "local_first")
        XCTAssertEqual(loaded.geminiLiveModel, .duplex)
        XCTAssertEqual(loaded.geminiLiveVoice, .kore)
        XCTAssertEqual(loaded.dashScopeVoice.vad, .server)
        XCTAssertEqual(loaded.dashScopeVoice.effectiveVoice, "yunshu")
        XCTAssertEqual(DashScopeRealtimeWire.workspaceHost(loaded.dashScopeVoice), "my-workspace.ap-southeast-1.maas.aliyuncs.com")
        XCTAssertTrue(loaded.dashScopeVoice.isLive)
    }

    func testAppConfigDisplayAndCallPreferencesPersist() async throws {
        let defaults = defaults(), credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(),
            provider: DesktopKMPProvider(), initialConversations: [], agentTasks: DesktopAgentTasks(defaults: defaults))
        let display = try await workspace.manageAppConfig(domain: "settings", action: "set",
            arguments: ["values": ["assistantName": "云舒", "userNickname": "小鹿", "thinkingDisplayMode": "hidden"]])
        XCTAssertEqual(display["ok"] as? Bool, true)
        let terms = ["琥珀", "沈砚"]
        let show = !settings.voiceSettings.showLiveTranscriptInCall
        let voice = try await workspace.manageAppConfig(domain: "voice_tts", action: "set",
            arguments: ["values": ["customVocabulary": terms, "showLiveTranscriptInCall": show]])
        XCTAssertEqual(voice["ok"] as? Bool, true)
        XCTAssertEqual(voice["effective"] as? String, "next_call")
        let invalid = try await workspace.manageAppConfig(domain: "voice_tts", action: "set",
            arguments: ["key": "customVocabulary", "value": ["   "]])
        XCTAssertEqual(invalid["status"] as? String, "invalid_value")
        let loaded = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertEqual(loaded.assistantName, "云舒")
        XCTAssertEqual(loaded.userNickname, "小鹿")
        XCTAssertFalse(loaded.showsThinking)
        XCTAssertEqual(loaded.voiceSettings.customVocabulary, terms)
        XCTAssertEqual(loaded.voiceSettings.showLiveTranscriptInCall, show)
    }

    func testAppConfigRoundTripAndRedaction() async throws {
        let defaults = defaults(), credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(),
            provider: DesktopKMPProvider(), initialConversations: [], agentTasks: DesktopAgentTasks(defaults: defaults))
        let previous = settings.appearance
        let changed = try await workspace.manageAppConfig(domain: "settings", action: "set", arguments: [
            "values": ["theme": "dark", "sendShortcut": "commandReturn", "messageFontSize": 18]
        ])
        XCTAssertEqual(changed["ok"] as? Bool, true)
        XCTAssertEqual((changed["before"] as? [String: Any])?["theme"] as? String, previous)
        XCTAssertEqual((changed["after"] as? [String: Any])?["theme"] as? String, "dark")
        let voice = try await workspace.manageAppConfig(domain: "voice_tts", action: "set",
            arguments: ["values": ["autoReadout": true, "speakerPrivacy": false]])
        XCTAssertEqual(voice["ok"] as? Bool, true)
        XCTAssertTrue(settings.automaticSpeech)
        XCTAssertFalse(settings.speakerPrivacy)
        let loaded = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertEqual(loaded.appearance, "dark")
        XCTAssertEqual(loaded.messageFontSize, 18)
        XCTAssertEqual(loaded.sendShortcut, .commandReturn)
        XCTAssertTrue(loaded.automaticSpeech)
        XCTAssertFalse(loaded.speakerPrivacy)
        for patch: [String: Any] in [[:], ["theme": "light", "sendShortcut": "unexpected"],
                                    ["theme": "light", "apiKey": "not-a-real-key"], ["hidesToolCalls": 1]] {
            let result = try await workspace.manageAppConfig(domain: "settings", action: "set", arguments: ["values": patch])
            XCTAssertEqual(result["ok"] as? Bool, false)
            XCTAssertEqual(settings.appearance, "dark")
        }
        let denied = try await workspace.manageAppConfig(domain: "permissions", action: "set",
            arguments: ["key": "calendar", "value": true])
        XCTAssertEqual(denied["status"] as? String, "requires_user_action")
        let timing = try await workspace.manageAppConfig(domain: "voice_tts", action: "set",
            arguments: ["key": "silenceTimeout", "value": 42])
        XCTAssertEqual(timing["status"] as? String, "unsupported")
    }

    func testCatalogExplicitReasoningTakesPriorityOverChatInference() throws {
        let catalog = try DesktopCatalogModel.magpieModels(Data(#"""
        {"data":[{"id":"next-chat","reasoning_levels":[],"reasoning":true},
                 {"id":"gemini-4-neon","reasoning_levels":["low","xhigh"]},
                 {"id":"k3.2-flash","reasoning":true},
                 {"id":"kimi-k3.2-flash","reasoning_levels":[],"reasoning":true},
                 {"id":"moonshot/k3-2-flash","reasoning_levels":["medium","max"]}]}
        """#.utf8))
        let models = DesktopModelCatalogMerge.merge(catalog, into: [])
        let disabled = try XCTUnwrap(models.first { $0.modelID == "next-chat" })
        let neon = try XCTUnwrap(models.first { $0.modelID == "gemini-4-neon" })
        XCTAssertEqual(DesktopThinkingPolicy.supportedLevels(for: disabled, provider: nil), [])
        XCTAssertEqual(DesktopThinkingPolicy.supportedLevels(for: neon, provider: nil), [.low, .xhigh])
        for (id, expected) in [("k3.2-flash", [DesktopReasoningLevel.low, .high, .max]),
                               ("kimi-k3.2-flash", []), ("moonshot/k3-2-flash", [.max])] {
            let model = try XCTUnwrap(models.first { $0.modelID == id })
            XCTAssertEqual(DesktopThinkingPolicy.supportedLevels(for: model, provider: nil), expected, id)
            XCTAssertEqual(DesktopThinkingPolicy.editorLevels(for: model, kind: .openAI), expected, id)
        }
    }

    func testModelPatchValidatesAgainstDestinationBeforeSaving() async throws {
        let defaults = defaults()
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(),
            provider: DesktopKMPProvider(), initialConversations: [], agentTasks: DesktopAgentTasks(defaults: defaults))
        var basic = DesktopProviderConfiguration(name: "basic", kind: .openAI, baseURL: "https://example.org/v1", modelID: "basic")
        var reasoning = DesktopProviderConfiguration(name: "reason", kind: .claude, baseURL: "https://example.org/v1", modelID: "reason")
        basic.models[0].supportedReasoningLevels = []
        reasoning.models[0].supportedReasoningLevels = [.low, .high]
        try settings.saveProvider(basic, apiKey: "")
        try settings.saveProvider(reasoning, apiKey: "")
        let first = basic.models[0].id
        let second = reasoning.models[0].id
        settings.selectModel(first)
        let get = try await workspace.manageAppConfig(domain: "providers", action: "get", arguments: ["id": reasoning.id.uuidString])
        XCTAssertEqual(get["writable"] as? [String], ["name", "promptCaching", "modelType"])
        let read = try await workspace.manageAppConfig(domain: "providers", action: "get", arguments: ["id": basic.id.uuidString, "key": "promptCaching"])
        XCTAssertEqual(read["writable"] as? Bool, false)
        let ok = try await workspace.manageAppConfig(domain: "models", action: "set", arguments: ["values": [
            "default": second.uuidString, "voice": second.uuidString, "defaultThinking": "high", "voiceThinking": "low"]])
        XCTAssertEqual(ok["ok"] as? Bool, true, "\(ok)")
        XCTAssertEqual(settings.selectedModelReasoning, .high)
        XCTAssertEqual(settings.auxiliaryLevel(for: .voice), .low)
        let bad = try await workspace.manageAppConfig(domain: "models", action: "set", arguments: ["values": [
            "default": first.uuidString, "defaultThinking": "high"]])
        XCTAssertEqual(bad["ok"] as? Bool, false)
        XCTAssertEqual(settings.selectedModelID, second)
    }

    func testAppConfigProviderTypeAndTaskSelection() async throws {
        let defaults = defaults()
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(),
            provider: DesktopKMPProvider(), initialConversations: [], agentTasks: DesktopAgentTasks(defaults: defaults))
        let provider = DesktopProviderConfiguration(name: "Models", kind: .openAI, baseURL: "https://example.com/v1",
            models: [.init(modelID: "alias"), .init(modelID: "other")])
        try settings.saveProvider(provider, apiKey: "private-fixture-value")
        let id = provider.id.uuidString, alias = provider.models[0].id.uuidString
        let patch = try await workspace.manageAppConfig(domain: "providers", action: "set",
            arguments: ["id": id, "values": ["modelID": "alias", "modelType": "image"]])
        XCTAssertEqual(patch["ok"] as? Bool, true)
        XCTAssertEqual(settings.selectedModelID, provider.models[1].id)
        let read = try await workspace.manageAppConfig(domain: "providers", action: "get", arguments: ["id": id, "key": "models"])
        XCTAssertEqual((read["value"] as? [[String: String]])?.first?["modelType"], "image")
        let invalid = try await workspace.manageAppConfig(domain: "providers", action: "set",
            arguments: ["id": id, "values": ["modelID": alias, "modelType": "invalid"]])
        XCTAssertEqual(invalid["ok"] as? Bool, false)
        for key in ["default", "voice", "imageGeneration"] {
            let result = try await workspace.manageAppConfig(domain: "models", action: "set",
                arguments: ["key": key, "value": alias])
            XCTAssertEqual(result["ok"] as? Bool, key == "imageGeneration")
        }
        XCTAssertEqual(settings.configuredAuxiliaryModel(for: .imageGeneration)?.modelID, "alias")
        XCTAssertEqual(try settings.apiKey(for: provider.id), "private-fixture-value")
    }

    func testAppConfigModelsSearchAndProviderLifecycle() async throws {
        let defaults = defaults(), credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(),
            provider: DesktopKMPProvider(), initialConversations: [], agentTasks: DesktopAgentTasks(defaults: defaults))
        let initial = DesktopProviderConfiguration(name: "Models", kind: .openAI, baseURL: "https://example.com/v1", modelID: "chat")
        try settings.saveProvider(initial, apiKey: "private-fixture-value")
        let id = try XCTUnwrap(initial.selectedModel?.id)
        let selected = try await workspace.manageAppConfig(domain: "models", action: "set",
            arguments: ["values": ["default": id.uuidString, "voice": id.uuidString]])
        XCTAssertEqual(selected["ok"] as? Bool, true)
        XCTAssertEqual(settings.selectedModelID, id)
        XCTAssertEqual(settings.configuredAuxiliaryModel(for: .voice)?.selectedModel?.id, id)
        let renamed = try await workspace.manageAppConfig(domain: "providers", action: "upsert",
            arguments: ["id": initial.id.uuidString, "key": "name", "value": "新名称"])
        XCTAssertEqual(renamed["ok"] as? Bool, true)
        XCTAssertFalse(String(decoding: try JSONSerialization.data(withJSONObject: renamed), as: UTF8.self).contains("private-fixture-value"))
        XCTAssertEqual(try settings.apiKey(for: initial.id), "private-fixture-value")
        let rejected = try await workspace.manageAppConfig(domain: "providers", action: "set",
            arguments: ["id": initial.id.uuidString, "key": "apiKey", "value": "forbidden"])
        XCTAssertEqual(rejected["status"] as? String, "unsupported")
        XCTAssertEqual(try settings.apiKey(for: initial.id), "private-fixture-value")
        let search = try await workspace.manageAppConfig(domain: "search", action: "set",
            arguments: ["values": ["executionMode": "parallel", "resultCount": 8]])
        XCTAssertEqual(search["ok"] as? Bool, true)
        XCTAssertEqual(workspace.searchSettings.executionMode, .parallel)
        XCTAssertEqual(workspace.searchSettings.resultCount, 8)
        let removed = try await workspace.manageAppConfig(domain: "providers", action: "delete",
            arguments: ["id": initial.id.uuidString])
        XCTAssertEqual(removed["ok"] as? Bool, true)
        XCTAssertNil(settings.providers.first { $0.id == initial.id })
    }
}

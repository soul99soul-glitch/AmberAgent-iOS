import XCTest
import SwiftUI
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSProviderModelManagementTests: XCTestCase {
    private func models(_ ids: [String]) throws -> [Model] {
        try MagpieGatewayModels.parse(JSONSerialization.data(withJSONObject: [
            "data": ids.map { ["id": $0, "display_name": $0 == "codex/a" ? "Aurora" : $0, "tool_call": true] as [String: Any] }
        ]))
    }

    private func fixture() throws -> (UserDefaults, IOSSharedSettingsStore, String) {
        let suite = "ModelVisibility-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = IOSSharedSettingsStore(userDefaults: defaults)
        let provider = IosSettingsMutations.shared.buildBlankOpenAIProvider(
            name: "Magpie", apiKey: "", baseUrl: "http://mini.local:3425/v1"
        )
        let id = store.addProvider(provider).id.description()
        store.magpieRoutes.save(.init(lanPrimaryURL: "http://mini.local:3425"), id: id)
        return (defaults, store, id)
    }

    func testGroupsPrioritySearchAndPlainListThreshold() throws {
        let rows = try models(["zcode/z", "codex/a", "auto/x", "group/y", "codex/b/b", "flat"])
        let groups = ProviderModelGroup.groups(ProviderModelListSupport.availableRowEntries(from: rows))
        XCTAssertEqual(groups.map(\.title), ["路由组", "智能路由", "codex", "zcode", "其他模型"])
        XCTAssertTrue(groups[0].initiallyExpanded)
        XCTAssertFalse(groups[1].initiallyExpanded)
        XCTAssertFalse(groups[2].initiallyExpanded)
        XCTAssertEqual(groups.compactMap { $0.matching("智能") }.map(\.id), ["auto"])
        XCTAssertEqual(groups[2].matching("AURORA")?.entries.map(\.model.modelId), ["codex/a"])
        XCTAssertEqual(groups[2].matching("b/b")?.entries.count, 1)
        XCTAssertEqual(groups[2].matching("codex")?.entries.count, 2)
        let plain = try models((0..<9).map { "model-\($0)" })
        XCTAssertFalse(ProviderModelGroup.needsHeader(ProviderModelGroup.groups(
            ProviderModelListSupport.enabledRowEntries(from: Array(plain.prefix(8)))
        )))
        XCTAssertTrue(ProviderModelGroup.needsHeader(ProviderModelGroup.groups(
            ProviderModelListSupport.enabledRowEntries(from: plain)
        )))
    }

    func testMagpieFetchOnlyOffersCandidatesAndAddCommitsJustTheSelection() async throws {
        let (_, store, id) = try fixture()
        let revision = store.revision
        let ids = ["group/main", "auto/x"] + (0..<95).map { "codex/\($0)" }
        let response = try JSONSerialization.data(withJSONObject: [
            "data": ids.map { ["id": $0, "tool_call": true] as [String: Any] }
        ])
        let router = IOSMagpieGatewayRouter(probe: { request in
            XCTAssertEqual(request.url?.path, "/v1/models")
            return (response, 200)
        })
        let fetched: [Model] = try await MagpieGatewayModels.fetch(
            id: id, key: "fixture", config: .init(lanPrimaryURL: "http://mini.local:3425"), router: router
        ).models
        let catalog = ProviderModelCatalog(models: fetched, existing: [])
        XCTAssertEqual(catalog.models.count, 97)
        XCTAssertTrue(catalog.additions([]).isEmpty)
        XCTAssertEqual(store.revision, revision)
        XCTAssertTrue(try XCTUnwrap(store.snapshot.providers.first { $0.id.description() == id }).models.isEmpty)
        let keys = Set([fetched[0], fetched[96]].map(ProviderModelListSupport.lookupKey))
        XCTAssertTrue(store.addCandidates(catalog.additions(keys), providerId: id, magpie: true))
        let saved = try XCTUnwrap(store.snapshot.providers.first { $0.id.description() == id }).models
        XCTAssertEqual(saved.map(\.modelId), ["group/main", "codex/94"])
        XCTAssertTrue(saved.allSatisfy { $0.abilities.contains(.tool) })
        let refreshed = ProviderModelCatalog(models: Array(fetched.prefix(3)), existing: saved)
        XCTAssertTrue(refreshed.additions(keys).isEmpty)
        XCTAssertEqual(refreshed.offline.map(\.modelId), ["codex/94"])
        XCTAssertTrue(ProviderModelCatalog(models: [], existing: saved).offline.isEmpty)
        XCTAssertTrue(store.removeModels(refreshed.offline, providerId: id))
        XCTAssertEqual(store.snapshot.providers.first { $0.id.description() == id }?.models.map(\.id), [saved[0].id])

        // Guard the original UI entry point as well as the catalog behavior above.
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("iosApp/ProviderDetailView.swift"), encoding: .utf8)
        let fetch = try XCTUnwrap(source.components(separatedBy: "private func fetchModels(").last?
            .components(separatedBy: "private func cancelModelFetch(").first)
        XCTAssertTrue(fetch.contains("MagpieGatewayModels.fetch("))
        XCTAssertTrue(fetch.contains("models = result.models"))
        XCTAssertFalse(fetch.contains("syncMagpieModels("))
        XCTAssertFalse(fetch.contains("addCandidates("))
    }

    func testHiddenModelsPersistPerProviderKeepOnlyCurrentAndPruneOnRemoval() throws {
        let (defaults, store, id) = try fixture()
        let other = store.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Other", apiKey: "", baseUrl: "https://example.test/v1", modelName: "Aurora", modelId: "codex/a"
        ))
        XCTAssertTrue(store.syncMagpieModels(providerId: id, models: try models(["codex/a", "codex/b", "group/y"])))
        let owner = try XCTUnwrap(store.snapshot.providers.first { $0.id.description() == id })
        let current = try XCTUnwrap(owner.models.first { $0.modelId == "codex/a" }).id.description()
        let alternate = try XCTUnwrap(owner.models.first { $0.modelId == "group/y" }).id.description()
        store.selectChatModelAsDefault(current)
        let revision = store.revision
        store.setHidden(true, modelIDs: ["codex/a", "codex/b"], providerId: id)
        store.setHidden(true, modelIDs: ["codex/a"], providerId: id)
        XCTAssertEqual(store.revision, revision + 1)
        let fresh = IOSSharedSettingsStore(userDefaults: defaults)
        XCTAssertEqual(fresh.snapshot.getCurrentChatModel()?.id.description(), current)
        XCTAssertEqual(fresh.pickerModels(in: other, keeping: nil).map(\.modelId), ["codex/a"])
        func options(_ selected: String) -> [String]? {
            ComposerProviderGroup.currentConfiguration(sharedSettings: fresh, currentModel: selected)
                .first { $0.id == id }?.models.map(\.modelId)
        }
        XCTAssertEqual(options(current), ["group/y", "codex/a"])
        fresh.selectChatModelAsDefault(alternate)
        XCTAssertEqual(options(alternate), ["group/y"])
        XCTAssertFalse(fresh.availableChatModels().contains { $0.id == current })
        XCTAssertTrue(fresh.availableChatModels(keeping: [current]).contains { $0.id == current })
        fresh.setHidden(false, modelIDs: ["codex/b"], providerId: id)
        XCTAssertEqual(options(alternate), ["group/y", "codex/b"])
        fresh.setTitleModelId(current)
        XCTAssertEqual(fresh.pickerModels(in: owner, keeping: fresh.snapshot.titleModelId.description()).count, 3)
        XCTAssertEqual(fresh.pickerModels(in: owner, keeping: fresh.snapshot.ocrModelId.description()).count, 2)
        XCTAssertNotNil(fresh.removeProviderChatModel(providerId: id, modelUuid: current))
        XCTAssertNil(fresh.hiddenModelIDs[id])
        fresh.setHidden(true, modelIDs: ["group/y"], providerId: id)
        XCTAssertTrue(fresh.removeProvider(providerId: id))
        XCTAssertNil(IOSSharedSettingsStore(userDefaults: defaults).hiddenModelIDs[id])
    }

    func testBackupRestoresVisibilityUnderReassignedProviderIDAndReadsLegacyArchive() throws {
        let (_, store, id) = try fixture()
        XCTAssertTrue(store.syncMagpieModels(providerId: id, models: try models(["codex/a"])))
        store.setHidden(true, modelIDs: ["codex/a"], providerId: id)
        let old = try IOSSyncBackup.export(settings: store.snapshot, passphrase: nil, routes: store.magpieRoutes)
        XCTAssertNil(try IOSSyncBackup.import(data: old, passphrase: nil).hiddenModels)
        let data = try IOSSyncBackup.export(settings: store.snapshot, passphrase: nil,
                                            routes: store.magpieRoutes, hiddenModels: store.hiddenModelIDs)
        let result = try IOSSyncBackup.import(data: data, passphrase: nil)
        XCTAssertTrue(store.removeProvider(providerId: id))
        XCTAssertTrue(try store.restoreBackupSnapshot(result.settings, routes: result.routes, hiddenModels: result.hiddenModels))
        let restored = try XCTUnwrap(store.snapshot.providers.first { $0.name == "Magpie" })
        XCTAssertNotEqual(restored.id.description(), id)
        XCTAssertEqual(store.hiddenModelIDs, [restored.id.description(): ["codex/a"]])
    }

    func testGroupedScreensFitPhoneWidth() async throws {
        let (defaults, store, id) = try fixture()
        let rows = try models(["group/main", "group/fast", "auto/x", "codex/a", "minimax-cn/text", "kimi-code-cn/y",
                               "opencode-go/a", "qwen-token-plan/b", "zcode/z", "codex/b"])
        XCTAssertTrue(store.syncMagpieModels(providerId: id, models: rows.filter { $0.modelId != "codex/b" }))
        store.setHidden(true, modelIDs: ["group/fast"], providerId: id)
        let legacy = SettingsStore(userDefaults: defaults, storageKey: id)
        let registry = ProviderRegistryStore(settingsStore: legacy, userDefaults: defaults, keychainPrefix: id)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        for (name, view) in [
            ("added", AnyView(ProviderDetailView(settingsStore: legacy, providerRegistry: registry, sharedSettings: store,
                                                providerId: id, initiallyShowsModels: true))),
            ("candidates", AnyView(ProviderModelCandidates(store: store, providerId: id, models: rows + (try models(["group/new"])), magpie: true)))
        ] {
            let controller = UIHostingController(rootView: view)
            let size = CGSize(width: 375, height: 812)
            window.rootViewController = controller
            window.frame = CGRect(origin: .zero, size: size)
            window.makeKeyAndVisible()
            controller.view.frame = window.bounds
            try await Task.sleep(for: .milliseconds(350))
            controller.view.layoutIfNeeded()
            XCTAssertLessThanOrEqual(controller.sizeThatFits(in: size).width, size.width + 1)
            let image = UIGraphicsImageRenderer(size: size).image { _ in
                XCTAssertTrue(controller.view.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}

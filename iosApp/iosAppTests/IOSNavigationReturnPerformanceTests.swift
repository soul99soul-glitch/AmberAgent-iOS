import XCTest
import Observation
import os
import SwiftUI
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSNavigationReturnPerformanceTests: XCTestCase {

    private final class CountingAPIKeyStore: SettingsAPIKeyStore {
        var storedKey: String?
        var allowsWrites = true
        private(set) var saveCallCount = 0

        init(initialKey: String? = nil) {
            self.storedKey = initialKey
        }

        func loadApiKey() -> String? {
            storedKey ?? ""
        }

        @discardableResult
        func saveApiKey(_ key: String) -> Bool {
            saveCallCount += 1
            guard allowsWrites else { return false }
            storedKey = key.isEmpty ? nil : key
            return true
        }
    }

    func testChatAppearReloadDecisionSkipsRedundantReloadOnSameConversationReturn() {
        XCTAssertEqual(
            ChatAppearReloadDecision.resolve(
                storeChanged: false,
                lastSyncedSwitchRevision: nil,
                currentSwitchRevision: 1,
                lastSyncedCurrentRevision: 3,
                currentRevision: 3
            ),
            .fullInitialLoad
        )

        XCTAssertEqual(
            ChatAppearReloadDecision.resolve(
                storeChanged: false,
                lastSyncedSwitchRevision: 1,
                currentSwitchRevision: 1,
                lastSyncedCurrentRevision: 3,
                currentRevision: 3
            ),
            .skipReload
        )

        XCTAssertEqual(
            ChatAppearReloadDecision.resolve(
                storeChanged: false,
                lastSyncedSwitchRevision: 1,
                currentSwitchRevision: 1,
                lastSyncedCurrentRevision: 3,
                currentRevision: 4
            ),
            .incrementalRefresh
        )

        XCTAssertEqual(
            ChatAppearReloadDecision.resolve(
                storeChanged: false,
                lastSyncedSwitchRevision: 1,
                currentSwitchRevision: 2,
                lastSyncedCurrentRevision: 3,
                currentRevision: 4
            ),
            .fullInitialLoad
        )
    }

    func testSettingsReturnAppliesOffscreenStoreWriteAfterChatBecomesIdle() async throws {
        let suite = "IOSNavigationReturn.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let conversationID = try XCTUnwrap(store.currentConversation?.id)
        let settings = SettingsStore(userDefaults: defaults, apiKeyStore: CountingAPIKeyStore())
        let sharedSettings = IOSSharedSettingsStore(userDefaults: defaults)
        let model = ChatViewModel(settingsStore: settings, sharedSettings: sharedSettings, autoGenerateResponses: false)
        let router = RouterPath()
        var appearances = 0
        var coversChat = false
        let root = NavigationStack(path: Binding(get: { router.path }, set: { router.path = $0 })) {
            ChatView(settingsStore: settings, sharedSettings: sharedSettings, viewModel: model)
                .onAppear { appearances += 1 }
                .navigationDestination(for: Route.self) { _ in
                    Text("Settings")
                        .onAppear { coversChat = true }
                        .onDisappear { coversChat = false }
                }
        }
        .environment(store)
        .environment(ConversationActivityCenter(conversationStore: store))
        .environment(router)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: root)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }

        func waitFor(_ description: String, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while !condition() && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try XCTUnwrap(condition() ? true : nil, "\(description), appearances=\(appearances), coversChat=\(coversChat), path=\(router.path)")
        }

        func showSettings(_ shown: Bool) {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { router.path = shown ? [.settings] : [] }
        }

        try await waitFor("initial chat load") { appearances == 1 && model.messageRevision > 0 }
        let initialRevision = model.messageRevision
        showSettings(true)
        try await waitFor("settings pushed") { coversChat }
        showSettings(false)
        try await waitFor("unchanged settings return") { appearances >= 2 && !coversChat }
        XCTAssertEqual(model.messageRevision, initialRevision)

        showSettings(true)
        try await waitFor("settings pushed again") { coversChat }
        let landed = UIMessage.companion.assistant(prompt: "Offscreen mailbox result")
        let didSave = await store.save(messages: [landed], to: conversationID)
        XCTAssertTrue(didSave)
        XCTAssertTrue(store.pendingBackgroundContentConversationIds.isEmpty)
        model.isLoading = true
        showSettings(false)
        try await waitFor("return while busy") { appearances >= 3 && !coversChat }
        XCTAssertTrue(model.messages.isEmpty)

        model.isLoading = false
        try await waitFor("offscreen write appears after loading") { model.messages.first?.id == landed.id }
        XCTAssertEqual(model.messageUpdateSignal.reason, .branchChange)
    }

    func testSettingsStoreSkipsNoOpKeychainWrites() {
        let suiteName = "IOSNavigationReturnPerformanceTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Failed to create isolated UserDefaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keyStore = CountingAPIKeyStore(initialKey: "sk-initial")
        let settings = SettingsStore(userDefaults: defaults, apiKeyStore: keyStore)
        XCTAssertEqual(keyStore.saveCallCount, 0)

        // Assigning the same value must not hit Keychain IPC.
        settings.apiKey = "sk-initial"
        XCTAssertEqual(keyStore.saveCallCount, 0)

        // Assigning a genuinely new value must still persist.
        settings.apiKey = "sk-updated"
        XCTAssertEqual(keyStore.saveCallCount, 1)
        XCTAssertEqual(keyStore.storedKey, "sk-updated")

        // Re-assigning the updated value is again a no-op.
        settings.apiKey = "sk-updated"
        XCTAssertEqual(keyStore.saveCallCount, 1)
    }

    func testLegacySettingsSyncRetriesFailedKeychainClear() throws {
        let suite = "IOSNavigationReturn.Keychain.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keyStore = CountingAPIKeyStore(initialKey: "sk-old")
        let settings = SettingsStore(userDefaults: defaults, apiKeyStore: keyStore)
        let shared = IOSSharedSettingsStore(userDefaults: defaults, loadCredential: { _ in nil },
                                            storeCredential: { _, _ in true }, deleteCredential: { _ in true })
        let provider = shared.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "No key", apiKey: "", baseUrl: "https://example.test/v1", modelName: "chat", modelId: "chat"
        ))
        shared.selectChatModelAsDefault(try XCTUnwrap(provider.models.first).id.toHexDashString())

        keyStore.allowsWrites = false
        shared.syncLegacySettingsStoreForCurrentChat(settings)
        XCTAssertEqual(settings.apiKey, "")
        XCTAssertEqual(keyStore.storedKey, "sk-old")
        XCTAssertEqual(keyStore.saveCallCount, 1)

        keyStore.allowsWrites = true
        shared.syncLegacySettingsStoreForCurrentChat(settings)
        XCTAssertNil(keyStore.storedKey)
        XCTAssertEqual(keyStore.saveCallCount, 2)
        shared.syncLegacySettingsStoreForCurrentChat(settings)
        XCTAssertEqual(keyStore.saveCallCount, 2)
    }

    func testScopedCloudDialogueHistoryMatchesScopeAcrossReturn() throws {
        let suiteName = "IOSNavigationReturnPerformanceTests.Scoped.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Failed to create isolated UserDefaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MacGatewayStore(defaults: defaults)
        defer { store.stopCloudDialoguePolling() }
        let client = MacGatewayClient(
            addrs: ["example.test"],
            port: 443,
            fingerprint: "fp",
            token: "test",
            transport: { _, _ in throw CancellationError() }
        )
        let connection = MacGatewayConnection(
            gatewayId: "gw-1",
            name: "Cloud",
            addrs: ["example.test"],
            port: 443,
            fingerprint: "fp",
            deviceId: "dev-1"
        )
        store.configureForTesting(connection: connection, client: client)

        let history = ScopedCloudDialogueHistory()
        XCTAssertTrue(history.matches(scope: nil))

        let scopeA = try XCTUnwrap(MacGatewayDialogueReadScope(store: store, conversationId: "conv-a"))
        let scopeB = try XCTUnwrap(MacGatewayDialogueReadScope(store: store, conversationId: "conv-b"))

        XCTAssertFalse(history.matches(scope: scopeA))
        history.reset(to: scopeA)
        XCTAssertTrue(history.matches(scope: scopeA))
        XCTAssertFalse(history.matches(scope: scopeB))
        XCTAssertFalse(history.matches(scope: nil))

        let invalidated = OSAllocatedUnfairLock(initialState: false)
        let observedScope = withObservationTracking {
            MacGatewayDialogueReadScope(store: store, conversationId: "conv-a")
        } onChange: {
            invalidated.withLock { $0 = true }
        }
        store.client = MacGatewayClient(addrs: ["example.test"], port: 443, fingerprint: "fp", token: "rotated")
        let renewedScope = try XCTUnwrap(MacGatewayDialogueReadScope(store: store, conversationId: "conv-a"))
        XCTAssertTrue(invalidated.withLock { $0 })
        XCTAssertNotEqual(observedScope, renewedScope)
        XCTAssertFalse(history.matches(scope: renewedScope))
    }

    func testLocalizationBundleCachePreservesDynamicLanguageResults() {
        func title(_ preferred: String) -> String {
            IOSAppLocalization.string("language.title", language: .system, preferredLanguages: [preferred])
        }
        XCTAssertEqual(title("zh-Hans"), "语言")
        XCTAssertEqual(title("en"), "Language")
        XCTAssertEqual(title("zh-Hans"), "语言")
    }
}

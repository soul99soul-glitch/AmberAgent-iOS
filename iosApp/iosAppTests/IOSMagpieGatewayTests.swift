import XCTest
import SwiftUI
import Network
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSMagpieGatewayTests: XCTestCase {
    private let config = MagpieGatewayRouteConfig(
        lanPrimaryURL: "http://mini.local:3425", lanBackupURL: "http://mac.lan:3425/v1",
        publicTunnelURL: "https://gateway.example/v1/"
    )

    private func provider(_ key: String = "fixture") -> ProviderSetting.OpenAI {
        IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Magpie", apiKey: key, baseUrl: "http://mini.local:3425/v1",
            modelName: "Group", modelId: "group/never-stuck"
        )
    }

    func testNormalizationAndAddressPolicy() {
        for host in ["127.0.0.1", "localhost", "[::1]", "[fd12::1]", "[fc00::1]", "[fe80::3]",
                     "10.2.3.4", "172.16.0.1", "172.31.255.255", "192.168.2.1", "169.254.12.3",
                     "100.64.0.1", "100.127.255.255", "mini.local", "mac.lan"] {
            let base = "http://\(host):3425"
            for suffix in ["", "/", "/v1/", "/v1/v1"] {
                XCTAssertEqual(MagpieGatewayRouteConfig.normalize(base + suffix)?.absoluteString, base + "/v1", host)
            }
        }
        for invalid in ["http://a.lan.example", "http://8.8.8.8", "http://172.32.0.1", "http://100.63.255.255",
                        "http://100.128.0.1", "http://[2001:db8::1]", "http://localhost@public.example",
                        "http://127.0.0.1:65536", "https://x:0", "https://user@x", "https://x?q=1",
                        "https://x#token", "https://.bad", "ftp://mini.local", "http://", "https:///v1"] {
            XCTAssertNil(MagpieGatewayRouteConfig.normalize(invalid), invalid)
        }
        XCTAssertEqual(MagpieGatewayRouteConfig.normalize(" https://GATEWAY.example/a/v1/ ")?.absoluteString,
                       "https://gateway.example/a/v1")
        var route = config
        route.lanBackupURL = route.lanPrimaryURL + "/v1"
        XCTAssertEqual(route.candidates().count, 2)
    }

    func testSaveRejectsEachInvalidFieldEvenWhenAnotherAddressIsValid() {
        for field in [\MagpieGatewayRouteConfig.lanPrimaryURL, \.lanBackupURL, \.publicTunnelURL] {
            var draft = config
            draft[keyPath: field] = "http://public.example"
            XCTAssertNil(draft.validatedBaseURL)
            XCTAssertEqual(draft[keyPath: field], "http://public.example")
            draft[keyPath: field] = "  "
            XCTAssertEqual(draft.validatedBaseURL, draft.candidates().first?.url)
        }
        XCTAssertNil(MagpieGatewayRouteConfig().validatedBaseURL)
    }

    func testHealthChecksRequireKeyUnlessAllValidCandidatesAreLoopback() throws {
        let setting = provider("")
        let id = setting.id.description()
        let model = try XCTUnwrap(setting.models.first)
        defer { MagpieGatewayRoutes.shared.save(nil, id: id) }
        var route = MagpieGatewayRouteConfig(lanPrimaryURL: "http://public.example")
        MagpieGatewayRoutes.shared.save(route, id: id)
        XCTAssertEqual(ChatProviderConfiguration.issue(for: model, provider: setting), .invalidBaseURL)
        route.lanBackupURL = "http://[::1]:3425"
        MagpieGatewayRoutes.shared.save(route, id: id)
        XCTAssertNil(ChatProviderConfiguration.issue(for: model, provider: setting))
        route.publicTunnelURL = config.publicTunnelURL
        MagpieGatewayRoutes.shared.save(route, id: id)
        XCTAssertEqual(ChatProviderConfiguration.issue(for: model, provider: setting), .missingAPIKey)
        setting.apiKey = "fixture"
        XCTAssertNil(ChatProviderConfiguration.issue(for: model, provider: setting))
    }

    private final class Probes: @unchecked Sendable {
        private let lock = NSLock()
        private var time = 0.0
        private var captured = [URLRequest]()
        var requests: [URLRequest] { lock.withLock { captured } }
        func advance(_ amount: Double) { lock.withLock { time += amount } }
        func now() -> Double { lock.withLock { time } }
        func record(_ request: URLRequest) -> Int {
            lock.withLock { captured.append(request); return captured.count }
        }
    }

    func testWiFiProbeTimeoutsCacheExpiryAndNetworkChange() async throws {
        let probes = Probes()
        let router = IOSMagpieGatewayRouter(now: probes.now) { request in
            if probes.record(request) == 1 { throw URLError(.timedOut) }
            return (Data(), 200)
        }
        func select() async throws -> String? {
            try await router.select(id: "id", config: config, key: "fixture").node.url.host
        }
        let first = try await select()
        XCTAssertEqual(first, "mac.lan")
        probes.advance(29)
        _ = try await select()
        XCTAssertEqual(probes.requests.count, 2)
        probes.advance(1)
        let restored = try await select()
        XCTAssertEqual(restored, "mini.local")
        await router.invalidate(cellular: true)
        let tunnel = try await select()
        XCTAssertEqual(tunnel, "gateway.example")
        await router.invalidate(cellular: false)
        _ = try await select()
        await router.invalidate()
        _ = try await select()
        XCTAssertEqual(probes.requests.map { $0.url?.host }, [
            "mini.local", "mac.lan", "mini.local", "gateway.example", "mini.local", "mini.local"
        ])
        XCTAssertEqual(probes.requests.map(\.timeoutInterval), [0.6, 0.6, 0.6, 2.5, 0.6, 0.6])
        for request in probes.requests {
            XCTAssertEqual(request.url?.path, "/v1/models")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        }
    }

    func testCellularNeverProbesLANEvenWithNoTunnel() async throws {
        let router = IOSMagpieGatewayRouter(cellular: true, probe: { _ in
            XCTFail("Unexpected LAN probe")
            return (Data(), 200)
        })
        var local = config
        local.publicTunnelURL = ""
        do {
            _ = try await router.select(id: "id", config: local, key: "fixture")
            XCTFail("Missing tunnel")
        } catch IOSMagpieGatewayRouter.Failure.unavailable {}
    }

    func testSingleTunnelCanRecoverImmediatelyOnNewRequest() async throws {
        let probes = Probes()
        let router = IOSMagpieGatewayRouter(cellular: true, now: probes.now) { request in
            _ = probes.record(request)
            return (Data(), 200)
        }
        let source = provider()
        do {
            try await router.perform(source, config: config) { _, progress in
                progress.recordStatus(502)
                throw URLError(.badServerResponse)
            }
            XCTFail("No other cellular route")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badServerResponse)
        }
        let next = try await router.select(id: source.id.description(), config: config, key: "fixture")
        XCTAssertTrue(next.node.isTunnel)
        XCTAssertEqual(probes.requests.count, 2)
    }

    func testManualFetchBypassesCooldownButFailoverSkipsCoolingNodes() async throws {
        let probes = Probes()
        let router = IOSMagpieGatewayRouter(now: probes.now) { request in
            let attempt = probes.record(request)
            return (Data(), attempt <= 2 ? 503 : 200)
        }
        let first = try await router.select(id: "id", config: config, key: "fixture")
        XCTAssertTrue(first.node.isTunnel)
        do {
            _ = try await router.select(id: "id", config: config, key: "fixture", excluding: [first.node.url])
            XCTFail("Both LAN nodes should still be cooling")
        } catch IOSMagpieGatewayRouter.Failure.unavailable {}
        let manual = try await router.select(id: "id", config: config, key: "fixture",
                                             fetchModels: true, excluding: [first.node.url])
        XCTAssertEqual(manual.node.url.host, "mini.local")
        let recovered = try await router.select(id: "id", config: config, key: "fixture")
        XCTAssertEqual(recovered.node, manual.node)
        XCTAssertEqual(probes.requests.count, 4)
    }

    func testBridgeTimesOutBeforeKtorDarwin() {
        XCTAssertEqual(IOSMagpieGatewayRouter.upstreamRequestTimeout, 45)
        XCTAssertLessThan(IOSMagpieGatewayRouter.upstreamRequestTimeout, 60)
    }

    func testPreChunkGatewayAndTransportErrorsSwitchToBackupAndCoolFailedNode() async throws {
        for code in [-1005, -1004, -1001, 502, 503, 504] {
            let router = IOSMagpieGatewayRouter(probe: { _ in (Data(), 200) })
            let source = provider()
            let original = source.baseUrl
            var sent = [String]()
            let result = try await router.perform(source, config: config) { target, progress in
                sent.append(target.absoluteString)
                if sent.count == 1 {
                    if code > 0 { progress.recordStatus(code) }
                    let error = URLError(URLError.Code(rawValue: code))
                    progress.recordFailure(error)
                    throw error
                }
                return "success"
            }
            XCTAssertEqual(result, "success")
            XCTAssertEqual(sent, [original, config.lanBackupURL])
            XCTAssertEqual(source.baseUrl, original)
            let cached = try await router.select(id: source.id.description(), config: config, key: "fixture")
            XCTAssertEqual(cached.node.url.absoluteString, config.lanBackupURL)
        }
    }

    func testNoReplayForPartialResponseBusinessErrorOrCancellation() async {
        for code in [0, 200, 400, 401, 403, 429, 500, -999] {
            let router = IOSMagpieGatewayRouter(probe: { _ in (Data(), 200) })
            var sends = 0
            do {
                try await router.perform(provider(), config: config) { _, progress in
                    sends += 1
                    if code > 0 { progress.recordStatus(code) }
                    if code == 0 { progress.markStarted() }
                    let failure = URLError(code < 0 ? .cancelled : .networkConnectionLost)
                    progress.recordFailure(failure)
                    throw failure
                }
                XCTFail("Should fail")
            } catch {}
            XCTAssertEqual(sends, 1)
        }
    }

    func testThreeNodesAttemptedOnceEachEvenWhenCooldownExpiresDuringRequest() async {
        let clock = Probes()
        let router = IOSMagpieGatewayRouter(now: clock.now) { _ in (Data(), 200) }
        var sent = [URL]()
        do {
            try await router.perform(provider(), config: config) { target, progress in
                sent.append(target)
                guard sent.count <= 3 else { return XCTFail("Fourth POST") }
                clock.advance(45)
                progress.recordFailure(URLError(.networkConnectionLost))
                throw URLError(.networkConnectionLost)
            }
            XCTFail("Should fail")
        } catch {}
        XCTAssertEqual(sent, config.candidates().map(\.url))
    }

    func testChangingOnlyTunnelOnRestoreIsolatesExistingKey() throws {
        let suite = "MagpieRestore-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var keys = [String: String]()
        let store = IOSSharedSettingsStore(
            userDefaults: defaults, loadCredential: { keys[$0] },
            storeCredential: { keys[$0] = $1; return true },
            deleteCredential: { keys[$0] = nil; return true }
        )
        let original = store.addProvider(provider())
        let id = original.id.description()
        store.magpieRoutes.save(config, id: id)
        let archive = try IOSSyncBackup.export(settings: store.snapshot, passphrase: nil, routes: store.magpieRoutes)
        let backup = try IOSSyncBackup.import(data: archive, passphrase: nil)
        var changed = backup.routes
        changed[id]?.publicTunnelURL = "https://new.example/v1"
        XCTAssertTrue(try store.restoreBackupSnapshot(backup.settings, routes: changed))
        let restored = try XCTUnwrap(store.snapshot.providers.first { $0.name == "Magpie" } as? ProviderSetting.OpenAI)
        XCTAssertNotEqual(restored.id, original.id)
        XCTAssertTrue(restored.apiKey.isEmpty)
        XCTAssertEqual(store.magpieRoutes.config(for: restored), changed[id])
        XCTAssertNil(store.magpieRoutes.config(for: original))
    }

    func testGatewayDetailFitsCompactWidth() async throws {
        let suite = "GatewayUI-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = IOSSharedSettingsStore(userDefaults: defaults)
        let setting = store.addProvider(provider(""))
        store.magpieRoutes.save(config, id: setting.id.description())
        let legacy = SettingsStore(userDefaults: defaults, storageKey: suite)
        let registry = ProviderRegistryStore(settingsStore: legacy, userDefaults: defaults, keychainPrefix: suite)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        let view = ProviderDetailView(settingsStore: legacy, providerRegistry: registry,
                                      sharedSettings: store, providerId: setting.id.description())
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
            controller.view.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "MagpieDetail"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testModelCatalogOrderingCapabilitiesAndPersistence() throws {
        let data = Data(#"""
        {"data":[{"id":"b"},{"id":"auto/y","context_window":500},{"id":"group/never-stuck",
        "display_name":"Never stuck","magpie_label":"Smart","context_length":128000,
        "modalities":{"input":["image","video"]},"tool_call":true,"reasoning":true,
        "reasoning_levels":["High","low"],"supported_reasoning_levels":[{"effort":"high"},"xhigh"]},
        {"id":"a"},{"id":"group/a","magpie_label":"Custom"},{"id":"auto/x","supported_reasoning_levels":[{"effort":"medium"}]},
        {"id":"b"},{"id":""}]}
        """#.utf8)
        let models = try MagpieGatewayModels.parse(data)
        XCTAssertEqual(models.map(\.modelId), ["group/never-stuck","group/a","auto/y","auto/x","b","a"])
        XCTAssertEqual(models[1].displayName, "Custom")
        XCTAssertEqual(models[2].contextWindowTokens?.intValue, 500)
        XCTAssertEqual(models[3].supportedReasoningLevels, ["medium"])
        let suite = "Magpie-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = IOSSharedSettingsStore(userDefaults: defaults)
        let setting = IosSettingsMutations.shared.buildBlankOpenAIProvider(
            name: "Magpie", apiKey: "", baseUrl: "http://mini.local:3425/v1"
        )
        let id = store.addProvider(setting).id.description()
        store.magpieRoutes.save(config, id: id)
        XCTAssertTrue(store.syncMagpieModels(providerId: id, models: models))
        let fresh = IOSSharedSettingsStore(userDefaults: defaults)
        let owner = try XCTUnwrap(fresh.snapshot.providers.first { $0.id.description() == id })
        XCTAssertEqual(fresh.magpieRoutes.config(for: owner), config.normalized)
        let group = try XCTUnwrap(owner.models.first)
        XCTAssertEqual(group.displayName, "Never stuck")
        XCTAssertEqual(group.metadataLabel, "Smart")
        XCTAssertEqual(group.supportedReasoningLevels, ["high","low","xhigh"])
        XCTAssertEqual(group.contextWindowTokens?.intValue, 128000)
        XCTAssertTrue(group.abilities.contains(.tool) && group.abilities.contains(.reasoning))
        XCTAssertTrue(group.inputModalities.contains(.image) && group.inputModalities.contains(.video))
        XCTAssertTrue(fresh.syncMagpieModels(providerId: id, models: models))
        XCTAssertEqual(fresh.snapshot.providers.first { $0.id.description() == id }?.models.first?.id, group.id)
        let archive = try IOSSyncBackup.export(settings: fresh.snapshot, passphrase: nil, routes: fresh.magpieRoutes)
        let imported = try IOSSyncBackup.import(data: archive, passphrase: nil)
        XCTAssertEqual(imported.routes[id], config.normalized)
        XCTAssertTrue(fresh.removeProvider(providerId: id))
        XCTAssertNil(MagpieGatewayRoutes(defaults: defaults).config(for: owner))
        XCTAssertTrue(try fresh.restoreBackupSnapshot(imported.settings, routes: imported.routes))
        let restored = try XCTUnwrap(fresh.snapshot.providers.first { $0.name == "Magpie" })
        XCTAssertNotEqual(restored.id.description(), id)
        XCTAssertEqual(fresh.magpieRoutes.config(for: restored), config.normalized)
    }
}

final class IOSMagpieWireTests: XCTestCase, @unchecked Sendable {
    private final class Server: @unchecked Sendable {
        let listener: NWListener
        private let lock = NSLock()
        private var requests = [String]()
        var posts: [String] { lock.withLock { requests } }

        init() throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
        }

        func start(ready: XCTestExpectation) {
            let queue = DispatchQueue(label: "magpie-test")
            listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                connection.start(queue: queue)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                    guard let data else { connection.cancel(); return }
                    let request = String(decoding: data, as: UTF8.self)
                    let path = String(request.split(separator: " ").dropFirst().first ?? "")
                    XCTAssertTrue(request.lowercased().contains("authorization: bearer sk-test"))
                    var status = "200 OK"
                    let body: String
                    var truncated = false
                    if request.hasPrefix("GET ") {
                        body = #"{"data":[{"id":"group/test"}]}"#
                    } else {
                        self.lock.withLock { self.requests.append(path) }
                        if path.hasPrefix("/disconnect/") { connection.cancel(); return }
                        if path.hasPrefix("/headers-only/") {
                            truncated = true
                            body = ""
                        } else if path.hasPrefix("/truncated/") {
                            truncated = true
                            body = "data: {\"choices\":"
                        } else if path.hasPrefix("/unauthorized/") {
                            status = "401 Unauthorized"
                            body = "bad key"
                        } else if path.hasPrefix("/partial/") {
                            truncated = true
                            body = "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"part\"}}]}\n\n"
                        } else if path.hasPrefix("/gateway/") {
                            status = "502 Bad Gateway"
                            body = "bad gateway"
                        } else if path.hasPrefix("/stream/") {
                            body = "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
                        } else {
                            body = #"{"choices":[{"message":{"role":"assistant","content":"ok"},"finish_reason":"stop"}]}"#
                        }
                    }
                    let response = "HTTP/1.1 \(status)\r\nContent-Length: \(body.utf8.count + (truncated ? 20 : 0))\r\nConnection: close\r\n\r\n\(body)"
                    let delay = truncated ? 0.15 : 0
                    connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                        queue.asyncAfter(deadline: .now() + delay) { connection.cancel() }
                    })
                }
            }
            listener.start(queue: queue)
        }
    }

    func testKMPStreamingAndBlockingTransport() async throws {
        let server = try Server()
        defer { server.listener.cancel() }
        let ready = expectation(description: "local fixture")
        server.start(ready: ready)
        await fulfillment(of: [ready], timeout: 5)
        let host = "http://127.0.0.1:\(try XCTUnwrap(server.listener.port).rawValue)"
        let messages = [IOSChatForegroundFixtures.userMessage("fixture")]
        let params = IOSChatForegroundFixtures.makeParams(toolNames: [])
        let adapter = OpenAIKmpProviderAdapter()
        for streaming in [false, true] {
            for path in ["gateway", "disconnect", "headers-only", "partial", "truncated", "unauthorized"] {
                let shouldRetry = path == "gateway" || path == "disconnect"
                let source = IOSChatForegroundFixtures.makeProviderSetting()
                source.baseUrl = "\(host)/\(path)/v1"
                let backup = streaming ? "stream" : "blocking"
                let route = MagpieGatewayRouteConfig(lanPrimaryURL: source.baseUrl, lanBackupURL: "\(host)/\(backup)")
                let id = source.id.description()
                MagpieGatewayRoutes.shared.save(route, id: id)
                defer { MagpieGatewayRoutes.shared.save(nil, id: id) }
                let before = server.posts.count
                do {
                    if streaming {
                        let step = IOSAgentProviderStep(provider: adapter)
                        let request = try await step.prepareStepRequest(providerSetting: source, params: params)
                        _ = try await step.streamStep(request: request, messages: messages, citationTracker: nil,
                                                      onAssistantStage: nil, onAssistantText: nil, onAssistantReasoning: nil,
                                                      onAssistantMessageSnapshot: nil)
                    } else {
                        _ = try await adapter.generateText(providerSetting: source, messages: messages, params: params)
                    }
                    XCTAssertTrue(shouldRetry, "Unexpected success for \(path), streaming=\(streaming)")
                } catch {
                    let cause = (error as? StreamStepFailure)?.underlying ?? error
                    XCTAssertFalse(shouldRetry, "\(path) streaming=\(streaming) \(cause.localizedDescription)")
                }
                var expected = ["/\(path)/v1/chat/completions"]
                if shouldRetry { expected.append("/\(backup)/v1/chat/completions") }
                XCTAssertEqual(Array(server.posts.dropFirst(before)), expected)
            }
        }
    }
}

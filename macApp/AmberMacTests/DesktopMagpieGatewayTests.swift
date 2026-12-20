import Foundation
import XCTest
@testable import AmberMac

@MainActor final class DesktopMagpieGatewayTests: XCTestCase {
    private func preset() throws -> DesktopProviderConfiguration {
        try XCTUnwrap(DesktopProviderPreset.all.first { $0.id == "magpie" }).configuration(plan: false)
    }

    func testLegacyAndRoundTripIncludingTunnelOnlyAndKeychainSeparation() throws {
        let json = #"{"id":"A467C8DE-DBB7-442E-AF0B-C812B31E2321","name":"Legacy","kind":"openai","baseURL":"https://example.org/v1","modelID":"old"}"#
        let legacy = try DesktopJSON.decode(DesktopProviderConfiguration.self, from: json)
        XCTAssertNil(legacy.isMagpieGateway)
        XCTAssertFalse(legacy.usesMagpie)
        XCTAssertEqual(legacy.modelID, "old")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "amber.magpie.tests.\(UUID())"))
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        var config = try preset()
        config.lanPrimaryURL = ""
        config.publicTunnelURL = " https://Gateway.Example.org/amber/v1/ "
        XCTAssertThrowsError(try settings.saveProvider(config, apiKey: ""))
        try settings.saveProvider(config, apiKey: "fixture-secret")
        let restored = DesktopSettings(defaults: defaults, credentials: credentials)
        let copy = try XCTUnwrap(restored.providers.first { $0.id == config.id })
        XCTAssertTrue(copy.usesMagpie)
        XCTAssertNil(copy.lanPrimaryURL)
        XCTAssertEqual(copy.baseURL, "https://gateway.example.org/amber/v1")
        XCTAssertEqual(copy.baseURL, copy.publicTunnelURL)
        XCTAssertEqual(try restored.apiKey(for: copy.id), "fixture-secret")
        XCTAssertFalse(try DesktopJSON.encode(copy).contains("fixture-secret"))
        XCTAssertEqual(try DesktopMagpieRoutes(copy, key: "fixture").nodes.first?.timeout, 2.5)
    }

    func testNormalizationAndKeylessRoutes() throws {
        for host in ["127.0.0.1", "[::1]", "localhost", "192.168.0.1", "10.0.0.2", "172.31.0.1",
                     "169.254.1.1", "100.64.0.1", "100.127.255.255", "[fd00::1]", "[fe80::1]", "mini.local", "mac.lan"] {
            let base = "http://\(host):3425"
            XCTAssertEqual(try DesktopMagpieRoutes.normalize(base), base + "/v1")
            XCTAssertEqual(try DesktopMagpieRoutes.normalize(base + "/v1/v1/"), base + "/v1")
        }
        for bad in ["http://172.32.1.1", "http://100.128.0.1", "http://100.63.1.1", "http://10.0.0.1.example.com",
                    "http://127.0.0.1.evil", "http://example.com", "http://host.local.example", "https://user@host",
                    "https://host:99999", "https://host?key=bad", "https://host/#secret", "ftp://localhost", "http://010.0.0.1", "http://10.1", "https://bad..name"] {
            XCTAssertThrowsError(try DesktopMagpieRoutes.normalize(bad), bad)
        }
        XCTAssertThrowsError(try DesktopMagpieRoutes.normalize("http://mini.local", tunnel: true))
        var config = try preset()
        config.lanPrimaryURL = "http://mini.lan"
        config.lanBackupURL = "http://[::1]:3425"
        config.publicTunnelURL = "https://gateway.example.org"
        XCTAssertEqual(try DesktopMagpieRoutes(config, key: " ").nodes.map(\.base), ["http://[::1]:3425/v1"])
        config.lanBackupURL = "http://mini.lan/v1/"
        XCTAssertThrowsError(try DesktopMagpieRoutes(config, key: ""))
        XCTAssertEqual(try DesktopMagpieRoutes(config, key: "fixture").nodes.count, 2)
        config.lanPrimaryURL = ""
        config.lanBackupURL = ""
        config.publicTunnelURL = ""
        XCTAssertThrowsError(try DesktopMagpieRoutes(config, key: "fixture"))
    }

    func testOrderedProbesStickyCooldownExpiryAndNetworkInvalidation() async throws {
        var config = try preset()
        config.lanPrimaryURL = "http://mini.local"
        config.lanBackupURL = "http://localhost"
        config.publicTunnelURL = "https://gateway.example.org"
        let routes = try DesktopMagpieRoutes(config, key: "fixture")
        var time = 1.0
        var requests: [URLRequest] = []
        var online = false
        let router = DesktopMagpieGatewayRouter(now: { time }) { request in
            requests.append(request)
            if !online && request.url?.host == "mini.local" { throw URLError(.timedOut) }
            return (200, Data())
        }
        let first = try await router.resolve(routes)
        XCTAssertEqual(first.node, routes.nodes[1])
        online = true
        _ = try await router.resolve(routes)
        XCTAssertEqual(requests.count, 2)
        router.failed(first.node.base, id: config.id)
        let next = try await router.resolve(routes)
        XCTAssertEqual(next.node, routes.nodes[2])
        XCTAssertEqual(requests.map(\.timeoutInterval), [0.6, 0.6, 2.5])
        XCTAssertTrue(requests.allSatisfy { $0.url?.path == "/v1/models" && $0.httpMethod == "GET" &&
            $0.value(forHTTPHeaderField: "Authorization") == "Bearer fixture" })
        router.invalidate()
        let reset = try await router.resolve(routes)
        XCTAssertEqual(reset.node, routes.nodes[0])
        router.failed(reset.node.base, id: config.id)
        _ = try await router.resolve(routes)
        time += 31
        let expired = try await router.resolve(routes)
        XCTAssertEqual(expired.node, routes.nodes[0])
    }

    func testAllCoolingRecoversOnNewRequestButNeverDuringFailover() async throws {
        var config = try preset()
        config.lanBackupURL = "http://mini.local"
        config.publicTunnelURL = "https://gateway.example.org"
        let routes = try DesktopMagpieRoutes(config, key: "fixture")
        var probes: [String] = []
        let router = DesktopMagpieGatewayRouter(now: { 1 }) { request in
            probes.append(try XCTUnwrap(request.url?.host))
            return (200, Data())
        }
        var previous: String?
        for node in routes.nodes {
            let result = try await router.resolve(routes, after: previous)
            XCTAssertEqual(result.node, node)
            router.failed(node.base, id: routes.id)
            previous = node.base
        }
        do {
            _ = try await router.resolve(routes, after: routes.nodes[0].base)
            XCTFail("Failover must skip cooling nodes")
        } catch is DesktopRuntimeError {}
        XCTAssertEqual(probes, ["127.0.0.1", "mini.local", "gateway.example.org"])
        let recovered = try await router.resolve(routes)
        XCTAssertEqual(recovered.node, routes.nodes[0])
        XCTAssertEqual(probes.count, 4)
    }

    func testManualRefreshRetestsCoolingPrimaryBeforeStickyBackup() async throws {
        var config = try preset()
        config.lanBackupURL = "http://mini.local"
        let routes = try DesktopMagpieRoutes(config, key: "fixture")
        var probes: [String] = []
        let router = DesktopMagpieGatewayRouter(now: { 1 }) { request in
            probes.append(try XCTUnwrap(request.url?.host))
            return (probes.count == 1 ? 503 : 200, Data())
        }
        let first = try await router.resolve(routes)
        XCTAssertEqual(first.node, routes.nodes[1])
        let refresh = try await router.resolve(routes, fetchModels: true)
        XCTAssertEqual(refresh.node, routes.nodes[0])
        XCTAssertEqual(probes, ["127.0.0.1", "mini.local", "127.0.0.1"])
    }

    func testMetadataStableOrderAndRealModelIDs() throws {
        let models = try DesktopCatalogModel.magpieModels(Data(#"""
        {"data":[{"id":"z"},{"id":"auto/fallback","reasoning":false},
        {"id":"group/b","display_name":"Primary","magpie_label":"B · routing group",
         "context_length":200000,"modalities":{"input":["text","image","video"]},"tool_call":true,
         "reasoning":true,"reasoning_levels":["low","high","xhigh"]},
        {"id":"a","tool_call":false,"reasoning":true},{"id":"group/a","context_window":42000,
         "supported_reasoning_levels":[{"effort":"medium"},"max"]},{"id":"z"}]}
        """#.utf8))
        XCTAssertEqual(models.map(\.modelID), ["group/b", "group/a", "auto/fallback", "z", "a"])
        XCTAssertEqual(models[0].metadataLabel, "B · routing group")
        let saved = DesktopModelCatalogMerge.merge(models, into: [])
        XCTAssertEqual(saved[0].modelID, "group/b")
        XCTAssertEqual(saved[0].name, "Primary")
        XCTAssertEqual(saved[0].contextWindowTokens, 200000)
        XCTAssertEqual(saved[1].contextWindowTokens, 42000)
        XCTAssertTrue(saved[0].supportsImageInput && saved[0].supportsVideoInput)
        XCTAssertEqual(saved[0].supportsToolCall, true)
        XCTAssertEqual(saved[4].supportsToolCall, false)
        XCTAssertEqual(saved[0].supportedReasoningLevels, [.off, .low, .high, .xhigh])
        XCTAssertEqual(saved[1].supportedReasoningLevels, [.off, .medium, .max])
        XCTAssertEqual(saved[2].supportedReasoningLevels, [])
        XCTAssertNil(saved[3].supportedReasoningLevels)
        XCTAssertEqual(saved[4].supportedReasoningLevels, [.off, .auto])
    }
}

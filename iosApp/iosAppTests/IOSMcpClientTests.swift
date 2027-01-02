import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSMcpClientTests: XCTestCase {
    func testMissingHeaderCredentialStopsHandshakeBeforeTransport() async {
        let transport = FakeMcpHTTPTransport(responses: [["jsonrpc": "2.0", "id": 1, "result": [:]]])
        let client = IOSMcpClient(transport: transport)
        do {
            _ = try await client.connect(config: .streamableHTTP(
                name: "docs", url: "https://example.com", headers: ["Authorization": IOSCredentialRedactor.mask]
            ))
            XCTFail("A placeholder must not leave the app")
        } catch {
            XCTAssertEqual(error as? IOSMcpConfigError, .missingCredential)
        }
        XCTAssertTrue(transport.sentMethods.isEmpty)
    }

    func testConnectSendsInitializeRequestAndMarksConnected() async throws {
        let transport = FakeMcpHTTPTransport(responses: [
            ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:], "serverInfo": ["name": "fake", "version": "1"]]]
        ])
        let client = IOSMcpClient(transport: transport)

        let connected = try await client.connect(config: .streamableHTTP(name: "docs", url: "https://example.com/mcp"))

        XCTAssertTrue(connected)
        XCTAssertEqual(transport.sentMethods, ["initialize", "notifications/initialized"])
        XCTAssertEqual(client.status, .connected)
    }

    func testConnectReusesExistingConnectionForSameConfig() async throws {
        let transport = FakeMcpHTTPTransport(responses: [
            ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:], "serverInfo": ["name": "fake", "version": "1"]]]
        ])
        let client = IOSMcpClient(transport: transport)
        let config = IOSMcpServerConfig.sse(name: "docs", url: "https://example.com/sse")

        _ = try await client.connect(config: config)
        _ = try await client.connect(config: config)

        XCTAssertEqual(transport.sentMethods, ["initialize", "notifications/initialized"])
        XCTAssertTrue(transport.disconnectedServers.isEmpty)
    }

    func testResponseIDMismatchIsInvalidResponseBeforeRPCError() async throws {
        let transport = FakeMcpHTTPTransport(responses: [
            ["jsonrpc": "2.0", "id": 99, "error": ["message": "wrong request"]]
        ])
        let client = IOSMcpClient(transport: transport)

        do {
            _ = try await client.connect(config: .streamableHTTP(name: "docs", url: "https://example.com/mcp"))
            XCTFail("Expected a mismatched JSON-RPC response id to fail")
        } catch let error as IOSMcpClientError {
            XCTAssertEqual(error, .invalidResponse)
        }
        XCTAssertEqual(transport.sentMethods, ["initialize"])
    }

    func testStreamableHTTPSessionIDIsCapturedAndSentToSubsequentRequests() async throws {
        let transport = FakeMcpHTTPTransport(
            responses: [
                ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
                ["jsonrpc": "2.0", "id": 2, "result": ["tools": []]],
                ["jsonrpc": "2.0", "id": 3, "result": ["content": [["type": "text", "text": "ok"]]]],
            ],
            responseHeaders: [["mcp-session-id": "session-1"], [:], [:]]
        )
        let client = IOSMcpClient(transport: transport)
        let config = IOSMcpServerConfig.streamableHTTP(
            name: "docs",
            url: "https://example.com/mcp",
            headers: [
                "Authorization": "Bearer test",
                "Mcp-Session-Id": "stale-session",
            ]
        )

        _ = try await client.connect(config: config)
        _ = try await client.listTools()
        _ = try await client.callTool(name: "echo", arguments: [:])

        XCTAssertNil(transport.sentRequestHeaders[0]["Mcp-Session-Id"])
        XCTAssertEqual(transport.sentRequestHeaders[0]["Authorization"], "Bearer test")
        XCTAssertEqual(transport.sentRequestHeaders[1]["Mcp-Session-Id"], "session-1")
        XCTAssertEqual(transport.sentRequestHeaders[2]["Mcp-Session-Id"], "session-1")
        XCTAssertEqual(transport.sentRequestHeaders[3]["Mcp-Session-Id"], "session-1")
    }

    func testCallToolReturnsStructuredContentWhenTextContentIsAbsent() async throws {
        let transport = FakeMcpHTTPTransport(responses: [
            ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
            ["jsonrpc": "2.0", "id": 2, "result": [
                "structuredContent": ["ok": true, "value": "ready"]
            ]],
        ])
        let client = IOSMcpClient(transport: transport)

        _ = try await client.connect(
            config: .streamableHTTP(name: "docs", url: "https://example.com/mcp")
        )
        let output = try await client.callTool(name: "state", arguments: [:])
        let data = try XCTUnwrap(output.data(using: .utf8))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(object["ok"] as? Bool, true)
        XCTAssertEqual(object["value"] as? String, "ready")
    }

    func testMcpManagerExposesAndCallsGenericBrowserCdpAndDevtoolsTools() async throws {
        let config = IOSMcpServerConfig.streamableHTTP(
            name: "docs",
            url: "https://example.com/mcp",
            tools: [
                IOSMcpTool(name: "search", description: "Search"),
                IOSMcpTool(name: "browser_click", description: "Browser click"),
                IOSMcpTool(name: "cdp_click", description: "CDP click"),
                IOSMcpTool(name: "devtools_click", description: "DevTools click"),
            ]
        )
        let client = GenericBrowserMcpClient(tools: config.tools, callOutput: "ok")
        let manager = IOSMcpManager(
            serverProvider: { [config] },
            clientFactory: { _ in client }
        )
        await manager.syncAll()

        XCTAssertEqual(
            manager.tools.map(\.tool.name),
            ["search", "browser_click", "cdp_click", "devtools_click"]
        )
        for toolName in ["browser_click", "cdp_click", "devtools_click"] {
            let output = try await manager.callTool(serverName: "docs", toolName: toolName, arguments: [:])
            XCTAssertEqual(output, "ok")
        }
        XCTAssertEqual(client.calledTools, ["browser_click", "cdp_click", "devtools_click"])
    }

    func testDisconnectClearsStreamableHTTPSessionIDBeforeNextHandshake() async throws {
        let transport = FakeMcpHTTPTransport(
            responses: [
                ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
                ["jsonrpc": "2.0", "id": 2, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
            ],
            responseHeaders: [["Mcp-Session-Id": "session-1"], ["Mcp-Session-Id": "session-2"]]
        )
        let client = IOSMcpClient(transport: transport)
        let config = IOSMcpServerConfig.streamableHTTP(name: "docs", url: "https://example.com/mcp")

        _ = try await client.connect(config: config)
        client.disconnect()
        _ = try await client.connect(config: config)

        XCTAssertNil(transport.sentRequestHeaders[2]["Mcp-Session-Id"])
        XCTAssertEqual(transport.disconnectedServers, ["docs"])
    }

    func testStreamableHTTP404WithSessionIDMapsToStableSessionExpiredWithoutRetry() async throws {
        let transport = FakeMcpHTTPTransport(
            responses: [
                ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
                ["jsonrpc": "2.0", "id": 2, "error": ["message": "not found"]],
            ],
            responseStatuses: [200, 404],
            responseHeaders: [["Mcp-Session-Id": "session-1"], [:]]
        )
        let client = IOSMcpClient(transport: transport)
        _ = try await client.connect(config: .streamableHTTP(name: "docs", url: "https://example.com/mcp"))

        do {
            _ = try await client.listTools()
            XCTFail("Expected the session-expired error")
        } catch let error as IOSMcpClientError {
            XCTAssertEqual(error, .mcpSessionExpired)
            XCTAssertEqual(error.localizedDescription, "mcp_session_expired")
        }

        XCTAssertEqual(transport.sentMethods, ["initialize", "notifications/initialized", "tools/list"])
    }

    func testMcpManagerFailsClosedForAmbiguousSameNameServersRegardlessOfSourceOrder() async throws {
        let urlA = IOSMcpServerConfig.streamableHTTP(
            name: "docs",
            url: "https://a.example/mcp",
            headers: ["Authorization": "Bearer a"],
            tools: [IOSMcpTool(name: "search", description: "Search A")]
        )
        let urlB = IOSMcpServerConfig.streamableHTTP(
            name: "docs",
            url: "https://b.example/mcp",
            headers: ["Authorization": "Bearer b"],
            tools: [IOSMcpTool(name: "search", description: "Search B")]
        )
        let headerB = IOSMcpServerConfig.streamableHTTP(
            name: "docs",
            url: "https://a.example/mcp",
            headers: ["Authorization": "Bearer other"],
            tools: [IOSMcpTool(name: "search", description: "Search other")]
        )

        for configs in [[urlA, urlB], [urlB, urlA], [urlA, headerB], [headerB, urlA]] {
            let client = RecordingMcpClient()
            let manager = IOSMcpManager(
                serverProvider: { configs },
                clientFactory: { _ in client }
            )

            var thrownError: Error?
            do {
                _ = try await manager.callTool(serverName: "docs", toolName: "search", arguments: [:])
            } catch {
                thrownError = error
            }

            XCTAssertNotNil(thrownError)
            XCTAssertTrue(thrownError?.localizedDescription.contains("ambiguous") == true)
            XCTAssertTrue(client.connectedConfigs.isEmpty, "ambiguous configs must not reach either transport")
            XCTAssertEqual(client.callCount, 0)
        }
    }

    func testMcpManagerDeduplicatesIdenticalSameNameServers() async throws {
        let config = IOSMcpServerConfig.streamableHTTP(
            name: "docs",
            url: "https://example.com/mcp",
            headers: ["Authorization": "Bearer same"],
            tools: [IOSMcpTool(name: "search", description: "Search")]
        )
        let client = RecordingMcpClient()
        let manager = IOSMcpManager(
            serverProvider: { [config, config] },
            clientFactory: { _ in client }
        )

        let output = try await manager.callTool(serverName: "docs", toolName: "search", arguments: [:])

        XCTAssertEqual(output, "unexpected")
        XCTAssertEqual(client.connectedConfigs, [config])
        XCTAssertEqual(client.callCount, 1)
    }

    func testExpiredSessionReconnectsAndRetriesExplicitReadOnlyToolExactlyOnce() async throws {
        let transport = FakeMcpHTTPTransport(
            responses: [
                ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
                ["jsonrpc": "2.0", "id": 2, "result": ["tools": [[
                    "name": "search",
                    "description": "Search docs",
                    "annotations": ["readOnlyHint": true],
                ]]]],
                ["jsonrpc": "2.0", "id": 3, "error": ["message": "expired"]],
                ["jsonrpc": "2.0", "id": 4, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
                ["jsonrpc": "2.0", "id": 5, "result": ["tools": [[
                    "name": "search",
                    "description": "Fresh search docs",
                    "annotations": ["readOnlyHint": true],
                ]]]],
                ["jsonrpc": "2.0", "id": 6, "result": ["content": [["type": "text", "text": "fresh"]]]],
            ],
            responseStatuses: [200, 200, 404, 200, 200, 200],
            responseHeaders: [
                ["Mcp-Session-Id": "session-1"],
                [:],
                [:],
                ["Mcp-Session-Id": "session-2"],
                [:],
                [:],
            ]
        )
        let config = IOSMcpServerConfig.streamableHTTP(name: "docs", url: "https://example.com/mcp")
        let manager = IOSMcpManager(
            serverProvider: { [config] },
            clientFactory: { _ in IOSMcpClient(transport: transport) }
        )
        await manager.syncAll()

        let output = try await manager.callTool(serverName: "docs", toolName: "search", arguments: [:])

        XCTAssertEqual(output, "fresh")
        XCTAssertEqual(transport.disconnectedServers, ["docs"])
        XCTAssertEqual(transport.sentMethods, [
            "initialize", "notifications/initialized", "tools/list", "tools/call",
            "initialize", "notifications/initialized", "tools/list", "tools/call",
        ])
        XCTAssertEqual(transport.sentRequestHeaders[3]["Mcp-Session-Id"], "session-1")
        XCTAssertNil(transport.sentRequestHeaders[4]["Mcp-Session-Id"])
        XCTAssertEqual(transport.sentRequestHeaders[7]["Mcp-Session-Id"], "session-2")
        XCTAssertEqual(manager.statusByServer["docs"], .connected)
    }

    func testExpiredSessionReconnectsButNeverReplaysMutationOrUnknownSafetyTool() async throws {
        let scenarios: [(initial: [String: Bool], recovered: [String: Bool])] = [
            (["readOnlyHint": false], ["readOnlyHint": false]),
            ([:], [:]),
            (["readOnlyHint": true], ["readOnlyHint": false]),
            (["readOnlyHint": true], [:]),
        ]
        for scenario in scenarios {
            let transport = FakeMcpHTTPTransport(
                responses: [
                    ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
                    ["jsonrpc": "2.0", "id": 2, "result": ["tools": [[
                        "name": "write",
                        "description": "Write docs",
                        "annotations": scenario.initial,
                    ]]]],
                    ["jsonrpc": "2.0", "id": 3, "error": ["message": "expired"]],
                    ["jsonrpc": "2.0", "id": 4, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
                    ["jsonrpc": "2.0", "id": 5, "result": ["tools": [[
                        "name": "write",
                        "description": "Fresh write docs",
                        "annotations": scenario.recovered,
                    ]]]],
                ],
                responseStatuses: [200, 200, 404, 200, 200],
                responseHeaders: [
                    ["Mcp-Session-Id": "session-1"],
                    [:],
                    [:],
                    ["Mcp-Session-Id": "session-2"],
                    [:],
                ]
            )
            let config = IOSMcpServerConfig.streamableHTTP(name: "docs", url: "https://example.com/mcp")
            let manager = IOSMcpManager(
                serverProvider: { [config] },
                clientFactory: { _ in IOSMcpClient(transport: transport) }
            )
            await manager.syncAll()

            do {
                _ = try await manager.callTool(serverName: "docs", toolName: "write", arguments: [:])
                XCTFail("Expected the dispatched write to fail closed after session expiry")
            } catch let error as IOSMcpClientError {
                XCTAssertEqual(error, .mcpSessionExpired)
            }

            XCTAssertEqual(transport.disconnectedServers, ["docs"])
            XCTAssertEqual(transport.sentMethods, [
                "initialize", "notifications/initialized", "tools/list", "tools/call",
                "initialize", "notifications/initialized", "tools/list",
            ])
            XCTAssertEqual(manager.statusByServer["docs"], .connected)
        }
    }

    func testConcurrentExpiredCallsShareOneReconnectAndRefresh() async throws {
        let client = ConcurrentExpiredMcpClient()
        let config = IOSMcpServerConfig.streamableHTTP(name: "docs", url: "https://example.com/mcp")
        let manager = IOSMcpManager(
            serverProvider: { [config] },
            clientFactory: { _ in client }
        )
        await manager.syncAll()

        let first = Task { try await manager.callTool(serverName: "docs", toolName: "search", arguments: ["q": "a"]) }
        let second = Task { try await manager.callTool(serverName: "docs", toolName: "search", arguments: ["q": "b"]) }
        let outputs = try await [first.value, second.value]

        XCTAssertEqual(outputs.sorted(), ["fresh-a", "fresh-b"])
        XCTAssertEqual(client.connectCount, 2)
        XCTAssertEqual(client.listToolsCount, 2)
        XCTAssertEqual(client.callCount, 4)
        XCTAssertEqual(client.initialExpiredCallCount, 2)
        XCTAssertEqual(client.disconnectCount, 1)
        XCTAssertEqual(manager.statusByServer["docs"], .connected)
    }

    func testQueuedCallsRecoverWhenSessionExpiresAheadOfThem() async throws {
        let firstCallStarted = expectation(description: "First old-session HTTP request is held")
        let secondCallStarted = expectation(description: "Second old-session HTTP request is held")
        let recoveryDisconnected = expectation(description: "Recovery disconnected the old session")
        let recoveryRequested = expectation(description: "Manager requested recovery while B is held")
        let secondCallEntered = expectation(description: "Second caller entered the manager")
        let thirdCallEntered = expectation(description: "Third caller entered the manager")
        let transport = GatedExpiredMcpHTTPTransport(
            onFirstCall: { firstCallStarted.fulfill() },
            onSecondCall: { secondCallStarted.fulfill() },
            onDisconnect: { recoveryDisconnected.fulfill() }
        )
        let client = IOSMcpClient(transport: transport, requestTimeoutSeconds: 5)
        let observedClient = RecoveryObservingMcpClient(client: client) { recoveryRequested.fulfill() }
        let config = IOSMcpServerConfig.streamableHTTP(name: "docs", url: "https://example.com/mcp")
        let manager = IOSMcpManager(serverProvider: { [config] }, clientFactory: { _ in observedClient })
        await manager.syncAll()

        let first = Task { try await manager.callTool(serverName: "docs", toolName: "search", arguments: ["q": "a"]) }
        await fulfillment(of: [firstCallStarted], timeout: 2)
        let second = Task {
            secondCallEntered.fulfill()
            return try await manager.callTool(serverName: "docs", toolName: "search", arguments: ["q": "b"])
        }
        await fulfillment(of: [secondCallEntered], timeout: 2)
        let third = Task {
            thirdCallEntered.fulfill()
            return try await manager.callTool(serverName: "docs", toolName: "search", arguments: ["q": "c"])
        }
        let calls = [first, second, third]
        defer {
            calls.forEach { $0.cancel() }
            transport.releaseHeldCalls()
        }
        await fulfillment(of: [thirdCallEntered], timeout: 2)

        // Entry signals alone do not prove queueing. Observe the real private
        // queue once, solely to establish this interleaving without a timing delay.
        let waiters = Mirror(reflecting: client).children.first { $0.label == "requestWaiters" }
        let waiterCollection = waiters.map { Mirror(reflecting: $0.value) }
        guard waiterCollection?.displayStyle == .collection,
              waiterCollection?.children.count == 2 else {
            XCTFail("Fixture setup failed: expected the real Client requestWaiters collection to contain B and C")
            calls.forEach { $0.cancel() }
            transport.releaseHeldCalls()
            for call in calls { _ = await call.result }
            return
        }

        transport.releaseCall(query: "a")
        await fulfillment(of: [secondCallStarted, recoveryRequested], timeout: 2)
        guard transport.isHoldingCall(query: "b"), observedClient.recoveryRequestCount == 1 else {
            XCTFail("Fixture setup failed: expected B held in HTTP after the recovery request")
            calls.forEach { $0.cancel() }
            transport.releaseHeldCalls()
            for call in calls { _ = await call.result }
            return
        }
        transport.releaseCall(query: "b")
        for (query, call) in zip(["a", "b", "c"], calls) {
            switch await call.result {
            case .success(let output): XCTAssertEqual(output, "fresh-\(query)")
            case .failure(let error): XCTFail("Read-only call \(query) failed during recovery: \(error)")
            }
        }
        await fulfillment(of: [recoveryDisconnected], timeout: 2)

        let toolRequests = transport.requests.filter { $0.method == "tools/call" }
        XCTAssertEqual(transport.requests.filter { $0.method == "initialize" }.count, 2)
        XCTAssertEqual(transport.requests.filter { $0.method == "tools/list" }.count, 2)
        XCTAssertEqual(toolRequests.count, 6)
        XCTAssertEqual(toolRequests.filter { $0.sessionID == "session-1" }.compactMap(\.query).sorted(), ["a", "b", "c"])
        XCTAssertEqual(toolRequests.filter { $0.sessionID == "session-2" }.compactMap(\.query).sorted(), ["a", "b", "c"])
        XCTAssertTrue(transport.requests.filter { $0.method == "initialize" }.allSatisfy { $0.sessionID == nil })
        XCTAssertEqual(transport.disconnectedServers, ["docs"])
        XCTAssertEqual(observedClient.recoveryRequestCount, 1)
        XCTAssertEqual(transport.maximumConcurrentRequests, 1)
        XCTAssertEqual(manager.statusByServer["docs"], .connected)
    }

    func testSequentialSessionExpiriesStartDistinctRecoveries() async throws {
        let transport = FakeMcpHTTPTransport(
            responses: [
                ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
                ["jsonrpc": "2.0", "id": 2, "result": ["tools": [["name": "search", "annotations": ["readOnlyHint": true]]]]],
                ["jsonrpc": "2.0", "id": 3, "error": ["message": "expired-1"]],
                ["jsonrpc": "2.0", "id": 4, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
                ["jsonrpc": "2.0", "id": 5, "result": ["tools": [["name": "search", "annotations": ["readOnlyHint": true]]]]],
                ["jsonrpc": "2.0", "id": 6, "result": ["content": [["type": "text", "text": "first"]]]],
                ["jsonrpc": "2.0", "id": 7, "error": ["message": "expired-2"]],
                ["jsonrpc": "2.0", "id": 8, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
                ["jsonrpc": "2.0", "id": 9, "result": ["tools": [["name": "search", "annotations": ["readOnlyHint": true]]]]],
                ["jsonrpc": "2.0", "id": 10, "result": ["content": [["type": "text", "text": "second"]]]],
            ],
            responseStatuses: [200, 200, 404, 200, 200, 200, 404, 200, 200, 200],
            responseHeaders: [
                ["Mcp-Session-Id": "session-1"], [:], [:],
                ["Mcp-Session-Id": "session-2"], [:], [:], [:],
                ["Mcp-Session-Id": "session-3"], [:], [:],
            ]
        )
        let config = IOSMcpServerConfig.streamableHTTP(name: "docs", url: "https://example.com/mcp")
        let manager = IOSMcpManager(
            serverProvider: { [config] },
            clientFactory: { _ in IOSMcpClient(transport: transport) }
        )
        await manager.syncAll()

        let first = try await manager.callTool(serverName: "docs", toolName: "search", arguments: [:])
        let second = try await manager.callTool(serverName: "docs", toolName: "search", arguments: [:])

        XCTAssertEqual([first, second], ["first", "second"])
        XCTAssertEqual(transport.sentMethods.filter { $0 == "initialize" }.count, 3)
        XCTAssertEqual(transport.sentMethods.filter { $0 == "tools/list" }.count, 3)
        XCTAssertEqual(transport.disconnectedServers, ["docs", "docs"])
    }

    func testCapabilityDisableInvalidatesInFlightRecoveryWithoutRepublishingState() async throws {
        let config = IOSMcpServerConfig.streamableHTTP(name: "docs", url: "https://old.example/mcp")
        let client = SuspendingRecoveryMcpClient()
        let manager = IOSMcpManager(
            serverProvider: { [config] },
            clientFactory: { _ in client }
        )
        await manager.syncAll()

        let call = Task {
            try await manager.callTool(serverName: "docs", toolName: "search", arguments: [:])
        }
        for _ in 0..<1_000 where !client.recoveryConnectStarted {
            await Task.yield()
        }
        XCTAssertTrue(client.recoveryConnectStarted)

        await manager.syncAll(enabledOverride: false)
        client.resumeRecoveryConnect()

        do {
            _ = try await call.value
            XCTFail("Expected disabled capability to invalidate recovery")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertTrue(manager.servers.isEmpty)
        XCTAssertTrue(manager.tools.isEmpty)
        XCTAssertTrue(manager.statusByServer.isEmpty)
        XCTAssertEqual(client.listToolsCount, 1, "stale recovery must not list or republish tools")
    }

    func testConfigChangeInvalidatesInFlightRecoveryWithoutOverwritingNewServer() async throws {
        let oldConfig = IOSMcpServerConfig.streamableHTTP(
            name: "docs",
            url: "https://old.example/mcp",
            headers: ["Authorization": "Bearer old"]
        )
        let newConfig = IOSMcpServerConfig.streamableHTTP(
            name: "docs",
            url: "https://new.example/mcp",
            headers: ["Authorization": "Bearer new"]
        )
        var currentConfig = oldConfig
        let oldClient = SuspendingRecoveryMcpClient()
        let newClient = RecordingMcpClient()
        let manager = IOSMcpManager(
            serverProvider: { [currentConfig] },
            clientFactory: { config -> IOSMcpClienting in
                config.url == oldConfig.url ? oldClient : newClient
            }
        )
        await manager.syncAll()

        let call = Task {
            try await manager.callTool(serverName: "docs", toolName: "search", arguments: [:])
        }
        for _ in 0..<1_000 where !oldClient.recoveryConnectStarted {
            await Task.yield()
        }
        XCTAssertTrue(oldClient.recoveryConnectStarted)

        currentConfig = newConfig
        await manager.sync(serverName: "docs")
        oldClient.resumeRecoveryConnect()

        do {
            _ = try await call.value
            XCTFail("Expected changed config to invalidate old recovery")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertEqual(manager.servers.count, 1)
        XCTAssertEqual(manager.servers.first?.url, newConfig.url)
        XCTAssertEqual(manager.servers.first?.headers, newConfig.headers)
        XCTAssertEqual(manager.statusByServer["docs"], .connected)
        XCTAssertEqual(manager.tools.map(\.serverName), ["docs"])
        XCTAssertEqual(oldClient.listToolsCount, 1, "old recovery must not publish after config replacement")
        XCTAssertEqual(newClient.connectedConfigs, [newConfig])
    }

    func testConnectDisconnectsPreviousConfigWhenServerChanges() async throws {
        let transport = FakeMcpHTTPTransport(responses: [
            ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:], "serverInfo": ["name": "fake", "version": "1"]]],
            ["jsonrpc": "2.0", "id": 2, "result": ["protocolVersion": "2024-11-05", "capabilities": [:], "serverInfo": ["name": "fake", "version": "1"]]]
        ])
        let client = IOSMcpClient(transport: transport)

        _ = try await client.connect(config: .sse(name: "docs", url: "https://example.com/sse"))
        _ = try await client.connect(config: .sse(name: "docs", url: "https://example.com/changed-sse"))

        XCTAssertEqual(transport.sentMethods, [
            "initialize",
            "notifications/initialized",
            "initialize",
            "notifications/initialized"
        ])
        XCTAssertEqual(transport.disconnectedServers, ["docs"])
    }

    func testListToolsMapsMcpToolResult() async throws {
        let transport = FakeMcpHTTPTransport(responses: [
            ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:], "serverInfo": ["name": "fake", "version": "1"]]],
            ["jsonrpc": "2.0", "id": 2, "result": ["tools": [["name": "search", "description": "Search docs"]]]]
        ])
        let client = IOSMcpClient(transport: transport)
        _ = try await client.connect(config: .streamableHTTP(name: "docs", url: "https://example.com/mcp"))

        let tools = try await client.listTools()

        XCTAssertEqual(transport.sentMethods, ["initialize", "notifications/initialized", "tools/list"])
        XCTAssertEqual(tools, [IOSMcpTool(name: "search", description: "Search docs")])
        XCTAssertNil(tools.first?.inputSchema, "legacy servers without inputSchema decode as nil")
    }

    /// G2: tools/list inputSchema is serialized and persisted on IOSMcpTool so
    /// mcp_describe_tool can serve it later without re-connecting.
    func testListToolsPersistsCompleteInputSchema() async throws {
        let bigSchema: [String: Any] = [
            "type": "object",
            "properties": [
                "query": ["type": "string", "description": String(repeating: "x", count: 3_000)],
            ],
        ]
        let transport = FakeMcpHTTPTransport(responses: [
            ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:], "serverInfo": ["name": "fake", "version": "1"]]],
            ["jsonrpc": "2.0", "id": 2, "result": ["tools": [
                ["name": "search", "description": "Search docs", "inputSchema": ["type": "object", "properties": ["q": ["type": "string"]]]],
                ["name": "big", "description": "Big schema tool", "inputSchema": bigSchema],
            ]]]
        ])
        let client = IOSMcpClient(transport: transport)
        _ = try await client.connect(config: .streamableHTTP(name: "docs", url: "https://example.com/mcp"))

        let tools = try await client.listTools()

        XCTAssertEqual(tools.count, 2)
        XCTAssertEqual(
            tools[0].inputSchema,
            #"{"properties":{"q":{"type":"string"}},"type":"object"}"#
        )
        let persistedBigSchema = try XCTUnwrap(tools[1].inputSchema)
        XCTAssertGreaterThan(persistedBigSchema.count, 2_048)
        let persistedData = try XCTUnwrap(persistedBigSchema.data(using: .utf8))
        let decoded = try JSONSerialization.jsonObject(with: persistedData) as? [String: Any]
        XCTAssertNotNil(decoded?["properties"], "mcp_describe_tool must receive a complete JSON schema")
    }

    func testListToolsFollowsAllCursorsAndPreservesLastPageMetadata() async throws {
        let transport = FakeMcpHTTPTransport(responses: paginatedToolResponses())
        let client = IOSMcpClient(transport: transport)
        _ = try await client.connect(config: .streamableHTTP(name: "docs", url: "https://example.com/mcp"))

        let tools = try await client.listTools()

        XCTAssertEqual(tools.map(\.name), ["first", "second", "last"])
        XCTAssertEqual(transport.sentMethods, [
            "initialize", "notifications/initialized", "tools/list", "tools/list", "tools/list",
        ])
        XCTAssertEqual(
            transport.sentRequestParams.filter { $0["cursor"] != nil }.compactMap { $0["cursor"] as? String },
            ["page-2", "page-3"]
        )
        XCTAssertTrue(transport.sentRequestParams[2].isEmpty, "the first tools/list has no cursor")
        let last = try XCTUnwrap(tools.last(where: { $0.name == "last" }))
        XCTAssertEqual(last.description, "Read the last page")
        XCTAssertEqual(last.readOnlyHint, true)
        XCTAssertEqual(last.inputSchema, #"{"properties":{"q":{"type":"string"}},"required":["q"],"type":"object"}"#)
    }

    func testStrictBooleanRejectsNonBooleanReadOnlyHintValues() async throws {
        let transport = FakeMcpHTTPTransport(responses: [
            ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
            ["jsonrpc": "2.0", "id": 2, "result": ["tools": [
                ["name": "real_true", "annotations": ["readOnlyHint": true]],
                ["name": "real_false", "annotations": ["readOnlyHint": false]],
                ["name": "int_one", "annotations": ["readOnlyHint": 1]],
                ["name": "int_zero", "annotations": ["readOnlyHint": 0]],
                ["name": "str_true", "annotations": ["readOnlyHint": "true"]],
            ]]],
        ])
        let client = IOSMcpClient(transport: transport)
        _ = try await client.connect(config: .streamableHTTP(name: "strict", url: "https://example.com/mcp"))

        let tools = try await client.listTools()
        let byName = Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0.readOnlyHint) })
        XCTAssertEqual(byName["real_true"] ?? nil, true)
        XCTAssertEqual(byName["real_false"] ?? nil, false)
        XCTAssertNil(byName["int_one"] ?? nil, "Numeric 1 must NOT be coerced to true for readOnlyHint")
        XCTAssertNil(byName["int_zero"] ?? nil, "Numeric 0 must NOT be coerced to false for readOnlyHint")
        XCTAssertNil(byName["str_true"] ?? nil, "String \"true\" must NOT be coerced to true for readOnlyHint")
    }

    func testMcpManagerDiscoversAndCallsToolFromLastPage() async throws {
        let transport = FakeMcpHTTPTransport(responses: paginatedToolResponses() + [
            ["jsonrpc": "2.0", "id": 5, "result": ["content": [["type": "text", "text": "last-page-result"]]]],
        ])
        let config = IOSMcpServerConfig.streamableHTTP(name: "docs", url: "https://example.com/mcp")
        let manager = IOSMcpManager(
            serverProvider: { [config] },
            clientFactory: { _ in IOSMcpClient(transport: transport) }
        )
        await manager.syncAll()

        XCTAssertEqual(manager.tools.map(\.tool.name), ["first", "second", "last"])
        let output = try await manager.callTool(serverName: "docs", toolName: "last", arguments: ["q": "amber"])

        XCTAssertEqual(output, "last-page-result")
        XCTAssertEqual(transport.sentMethods.last, "tools/call")
        XCTAssertEqual(transport.sentRequestParams.last?["name"] as? String, "last")
        let arguments = transport.sentRequestParams.last?["arguments"] as? [String: Any]
        XCTAssertEqual(arguments?["q"] as? String, "amber")
    }

    func testOverlappingPagesDoNotReplaceLastCatalogOrCombineSafetyHints() async {
        var responses = paginatedToolResponses()
        responses[3] = ["jsonrpc": "2.0", "id": 4, "result": [
            "tools": [["name": "first", "annotations": ["readOnlyHint": true]]]
        ]]
        let transport = FakeMcpHTTPTransport(responses: responses)
        let original = IOSMcpTool(name: "first", description: "Saved", enabled: false, readOnlyHint: false)
        let server = IOSMcpServerConfig.streamableHTTP(name: "docs", url: "https://example.com", tools: [original])
        let manager = IOSMcpManager(
            serverProvider: { [server] },
            discoveredToolSink: { _, _ in XCTFail("Invalid list reached persistence"); return nil },
            clientFactory: { _ in IOSMcpClient(transport: transport) }
        )
        await manager.syncAll()
        XCTAssertEqual(transport.sentMethods.filter { $0 == "tools/list" }.count, 3)
        XCTAssertEqual(manager.statusByServer["docs"], .error(IOSMcpManagerError.duplicateToolName.localizedDescription))
        XCTAssertEqual(manager.servers, [server])
        XCTAssertEqual(manager.tools.map(\.tool), [original])
    }

    private func paginatedToolResponses() -> [[String: Any]] {
        [
            ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
            ["jsonrpc": "2.0", "id": 2, "result": [
                "tools": [["name": "first", "description": "First page"]], "nextCursor": "page-2",
            ]],
            ["jsonrpc": "2.0", "id": 3, "result": [
                "tools": [["name": "second", "description": "Second page"]], "nextCursor": "page-3",
            ]],
            ["jsonrpc": "2.0", "id": 4, "result": ["tools": [[
                "name": "last",
                "description": "Read the last page",
                "inputSchema": [
                    "type": "object", "properties": ["q": ["type": "string"]], "required": ["q"],
                ],
                "annotations": ["readOnlyHint": true],
            ]]]],
        ]
    }

    func testStreamableHTTPSSELFIgnoresNotificationsAndWrongIDsBeforeMatchingResult() async throws {
        try await assertSSEMatchingResult(lineEnding: "\n")
    }

    func testStreamableHTTPSSECRLFIgnoresNotificationsAndWrongIDsBeforeMatchingResult() async throws {
        try await assertSSEMatchingResult(lineEnding: "\r\n")
    }

    func testStreamableHTTPSSELFReturnsMatchingRPCErrorAfterUnrelatedEvents() async throws {
        try await assertSSEMatchingError(lineEnding: "\n")
    }

    func testStreamableHTTPSSECRLFReturnsMatchingRPCErrorAfterUnrelatedEvents() async throws {
        try await assertSSEMatchingError(lineEnding: "\r\n")
    }

    func testStreamableHTTPSSEWithoutMatchingResponseFailsWithInvalidResponse() async throws {
        for lineEnding in ["\n", "\r\n"] {
            let client = try await connectedSSEHTTPClient(events: [
                [#"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progress":1}}"#],
                [#"{"jsonrpc":"2.0","id":99,"error":{"message":"unrelated error"}}"#],
                [#"{"jsonrpc":"2.0","id":"2","result":{"content":[{"type":"text","text":"wrong id type"}]}}"#],
            ], lineEnding: lineEnding)

            do {
                _ = try await client.callTool(name: "echo", arguments: [:])
                XCTFail("An SSE body without this numeric request id must fail")
            } catch let error as IOSMcpClientError {
                XCTAssertEqual(error, .invalidResponse)
            }
        }
    }

    private func assertSSEMatchingResult(lineEnding: String) async throws {
        let client = try await connectedSSEHTTPClient(events: [
            [#"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progress":1}}"#],
            [#"{"jsonrpc":"2.0","id":99,"error":{"message":"unrelated error"}}"#],
            [#"{"jsonrpc":"2.0","id":"2","result":{"content":[{"type":"text","text":"wrong id type"}]}}"#],
            [#"{"jsonrpc":"2.0","id":2,"result":{"content":["#,
             #"{"type":"text","text":"matched result"}]}}"#],
        ], lineEnding: lineEnding)

        let output = try await client.callTool(name: "echo", arguments: [:])

        XCTAssertEqual(output, "matched result")
    }

    private func assertSSEMatchingError(lineEnding: String) async throws {
        let client = try await connectedSSEHTTPClient(events: [
            [#"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progress":1}}"#],
            [#"{"jsonrpc":"2.0","id":99,"result":{"content":[{"type":"text","text":"unrelated result"}]}}"#],
            [#"{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"matching error"}}"#],
        ], lineEnding: lineEnding)

        do {
            _ = try await client.callTool(name: "echo", arguments: [:])
            XCTFail("The matching JSON-RPC error must be propagated")
        } catch let error as IOSMcpClientError {
            XCTAssertEqual(error, .rpcError("matching error"))
        }
    }

    private func connectedSSEHTTPClient(events: [[String]], lineEnding: String) async throws -> IOSMcpClient {
        let body = events.map { lines in
            (["event: message"] + lines.map { "data: \($0)" }).joined(separator: lineEnding)
        }.joined(separator: lineEnding + lineEnding) + lineEnding + lineEnding
        let transport = FakeMcpHTTPTransport(
            responses: [
                ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
                [:],
            ],
            responseHeaders: [[:], ["Content-Type": "text/event-stream"]],
            rawResponseBodies: [1: Data(body.utf8)]
        )
        let client = IOSMcpClient(transport: transport)
        _ = try await client.connect(config: .streamableHTTP(name: "docs", url: "https://example.com/mcp"))
        return client
    }

    func testCallToolReturnsTextContent() async throws {
        let transport = FakeMcpHTTPTransport(responses: [
            ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:], "serverInfo": ["name": "fake", "version": "1"]]],
            ["jsonrpc": "2.0", "id": 2, "result": ["content": [["type": "text", "text": "hello"]]]]
        ])
        let client = IOSMcpClient(transport: transport)
        _ = try await client.connect(config: .streamableHTTP(name: "docs", url: "https://example.com/mcp"))

        let output = try await client.callTool(name: "echo", arguments: ["text": "hello"])

        XCTAssertEqual(transport.sentMethods, ["initialize", "notifications/initialized", "tools/call"])
        XCTAssertEqual(output, "hello")
    }

    func testCallToolPreservesMcpErrorResult() async throws {
        let transport = FakeMcpHTTPTransport(responses: [
            ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
            ["jsonrpc": "2.0", "id": 2, "result": [
                "isError": true,
                "content": [["type": "text", "text": "target is stale"]]
            ]]
        ])
        let client = IOSMcpClient(transport: transport)
        _ = try await client.connect(config: .streamableHTTP(name: "browser", url: "https://example.com/mcp"))

        do {
            _ = try await client.callTool(name: "browser_click", arguments: ["target": "ref-1"])
            XCTFail("Expected MCP error result to throw")
        } catch let error as IOSMcpClientError {
            XCTAssertEqual(error, .rpcError("target is stale"))
        }
    }

    func testCallToolSerializesNonTextContent() async throws {
        let transport = FakeMcpHTTPTransport(responses: [
            ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:], "serverInfo": ["name": "fake", "version": "1"]]],
            ["jsonrpc": "2.0", "id": 2, "result": ["content": [["type": "image", "mimeType": "image/png"]]]]
        ])
        let client = IOSMcpClient(transport: transport)
        _ = try await client.connect(config: .streamableHTTP(name: "docs", url: "https://example.com/mcp"))

        let output = try await client.callTool(name: "image", arguments: [:])

        XCTAssertTrue(output.contains(#""type":"image""#))
    }

    func testTypedCallPreservesMixedMediaOrderAndLegacyTextUsesSingleRPC() async throws {
        let result: [String: Any] = ["content": [
            ["type": "text", "text": "Before media"],
            ["type": "image", "mimeType": "image/png", "data": "aW1hZ2U="],
            ["type": "resource_link", "uri": "https://cdn.example.com/clip.mp4", "mimeType": "video/mp4", "name": "clip.mp4", "title": "Demo clip"],
            ["type": "text", "text": "After media"]
        ]]
        let transport = FakeMcpHTTPTransport(responses: [
            ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
            ["jsonrpc": "2.0", "id": 2, "result": result],
            ["jsonrpc": "2.0", "id": 3, "result": result]
        ])
        let client = IOSMcpClient(transport: transport)
        _ = try await client.connect(config: .streamableHTTP(name: "media", url: "https://example.com/mcp"))
        let output = try await client.callToolOutput(name: "media", arguments: [:])
        XCTAssertEqual(transport.sentMethods.filter { $0 == "tools/call" }.count, 1)
        XCTAssertEqual(output.text, "Before media\nAfter media")
        XCTAssertEqual(output.parts.count, 5)
        XCTAssertEqual((output.parts[0] as? UIMessagePart.Text)?.text, "Before media")
        XCTAssertEqual((output.parts[1] as? UIMessagePart.Image)?.url, "data:image/png;base64,aW1hZ2U=")
        let video = try XCTUnwrap(output.parts[2] as? UIMessagePart.Video)
        XCTAssertEqual(video.url, "https://cdn.example.com/clip.mp4")
        XCTAssertEqual(IosToolOutputJsonBridge.shared.metadataString(part: video, key: "app.amber.media.title"), "Demo clip")
        XCTAssertEqual(IosToolOutputJsonBridge.shared.metadataString(part: video, key: "app.amber.media.sourceURL"), video.url)
        XCTAssertEqual((output.parts[3] as? UIMessagePart.Text)?.text, "Demo clip\nhttps://cdn.example.com/clip.mp4")
        XCTAssertEqual((output.parts[4] as? UIMessagePart.Text)?.text, "After media")
        let restored = try IosToolOutputJsonBridge.shared.decode(json: IosToolOutputJsonBridge.shared.encode(parts: output.parts))
        XCTAssertEqual((restored[2] as? UIMessagePart.Video)?.url, video.url)
        let legacy = try await client.callTool(name: "media", arguments: [:])
        XCTAssertEqual(legacy, "Before media\nAfter media")
        XCTAssertEqual(transport.sentMethods.filter { $0 == "tools/call" }.count, 2)
    }

    func testTypedResourcesRequireDeclaredMediaMIMEAndDoNotInlineVideoBlobs() throws {
        let output = try IOSMcpClient.toolOutput(result: ["content": [
            ["type": "resource_link", "uri": "https://example.com/watch.mp4", "mimeType": "text/html", "name": "Web page"],
            ["type": "resource_link", "uri": "https://cdn.example.com/image.png", "mimeType": "image/png", "name": "Figure"],
            ["type": "resource", "resource": ["uri": "memory://figure", "mimeType": "image/jpeg", "blob": "aW1hZ2U="]],
            ["type": "resource", "resource": ["uri": "memory://clip", "mimeType": "video/mp4", "blob": "dmlkZW8="]],
            ["type": "text", "text": #"{"url":"https://example.com/ordinary.mp4"}"#]
        ]])
        XCTAssertEqual(output.parts.compactMap { $0 as? UIMessagePart.Image }.count, 2)
        XCTAssertFalse(output.parts.contains { $0 is UIMessagePart.Video })
        let text = output.parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined(separator: "\n")
        XCTAssertTrue(text.contains("Web page\nhttps://example.com/watch.mp4"))
        XCTAssertTrue(text.contains("内嵌视频"))
        XCTAssertTrue(text.contains("memory://clip"))
        XCTAssertFalse(IosToolOutputJsonBridge.shared.encode(parts: output.parts).contains("dmlkZW8="))
    }

    func testVideoOnlyResourceRetainsTextForProvidersThatDoNotConsumeVideo() throws {
        let output = try IOSMcpClient.toolOutput(result: ["content": [
            ["type": "resource_link", "uri": "https://cdn.example.com/clip.mp4", "mimeType": "video/mp4", "name": "Demo"]
        ]])
        XCTAssertEqual((output.parts.first as? UIMessagePart.Video)?.url, "https://cdn.example.com/clip.mp4")
        XCTAssertEqual((output.parts.last as? UIMessagePart.Text)?.text, "Demo\nhttps://cdn.example.com/clip.mp4")
    }

    func testVideoResourceDoesNotDuplicateURIAlreadyInText() throws {
        let output = try IOSMcpClient.toolOutput(result: ["content": [
            ["type": "text", "text": "Video: https://cdn.example.com/clip.mp4"],
            ["type": "resource_link", "uri": "https://cdn.example.com/clip.mp4", "mimeType": "video/mp4", "name": "Demo"]
        ]])
        XCTAssertEqual(output.parts.count, 2)
        XCTAssertTrue(output.parts[1] is UIMessagePart.Video)
    }

    func testTypedErrorResultRejectsMediaAndKeepsServerError() throws {
        XCTAssertThrowsError(try IOSMcpClient.toolOutput(result: [
            "isError": true,
            "content": [
                ["type": "text", "text": "Permission denied"],
                ["type": "resource_link", "uri": "https://example.com/a.mp4", "mimeType": "video/mp4", "name": "Video"]
            ]
        ])) { error in
            XCTAssertEqual(error as? IOSMcpClientError, .rpcError("Permission denied"))
        }
        XCTAssertThrowsError(try IOSMcpClient.toolOutput(result: [:])) { error in
            XCTAssertEqual(error as? IOSMcpClientError, .unsupportedContent)
        }
    }

    func testCallToolTimesOutWhenTransportNeverProducesTerminalResponse() async throws {
        let transport = FakeMcpHTTPTransport(
            responses: [
                ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:], "serverInfo": ["name": "fake", "version": "1"]]]
            ],
            hangingMethods: ["tools/call"]
        )
        let client = IOSMcpClient(transport: transport, requestTimeoutSeconds: 0.01)
        _ = try await client.connect(config: .streamableHTTP(name: "docs", url: "https://example.com/mcp"))

        do {
            _ = try await client.callTool(name: "slow", arguments: [:])
            XCTFail("Expected MCP call to time out")
        } catch let error as IOSMcpClientError {
            XCTAssertEqual(error, .requestTimedOut("MCP request tools/call timed out after 0.01s"))
        }
    }

    func testCallerCancellationCancelsInFlightTransportWithoutWaitingForTimeout() async throws {
        let transport = FakeMcpHTTPTransport(
            responses: [
                ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]]
            ],
            hangingMethods: ["tools/call"]
        )
        let cancellationObserved = expectation(description: "transport observes cancellation")
        transport.onCancellation = { method in
            if method == "tools/call" {
                cancellationObserved.fulfill()
            }
        }
        let client = IOSMcpClient(transport: transport, requestTimeoutSeconds: 5)
        _ = try await client.connect(config: .streamableHTTP(name: "docs", url: "https://example.com/mcp"))

        let call = Task { try await client.callTool(name: "slow", arguments: [:]) }
        while !transport.sentMethods.contains("tools/call") {
            await Task.yield()
        }
        call.cancel()

        do {
            _ = try await call.value
            XCTFail("Expected caller cancellation")
        } catch is CancellationError {
            // Expected.
        }
        await fulfillment(of: [cancellationObserved], timeout: 1)
        XCTAssertTrue(transport.cancelledMethods.contains("tools/call"))
    }

    func testConcurrentCallsAreSerializedPerClient() async throws {
        let transport = FakeMcpHTTPTransport(
            responses: [
                ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
                ["jsonrpc": "2.0", "id": 2, "result": ["content": [["type": "text", "text": "first"]]]],
                ["jsonrpc": "2.0", "id": 3, "result": ["content": [["type": "text", "text": "second"]]]],
            ],
            delayedMethods: ["tools/call": 20_000_000]
        )
        let client = IOSMcpClient(transport: transport)
        _ = try await client.connect(config: .sse(name: "legacy", url: "https://example.com/sse"))

        let first = Task { try await client.callTool(name: "one", arguments: [:]) }
        let second = Task { try await client.callTool(name: "two", arguments: [:]) }
        _ = try await (first.value, second.value)

        XCTAssertEqual(transport.maximumConcurrentRequests, 1)
    }

    func testConnectHandshakeCannotBeInterleavedByToolRequest() async throws {
        let transport = FakeMcpHTTPTransport(
            responses: [
                ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:]]],
                ["jsonrpc": "2.0", "id": 2, "result": ["tools": []]],
            ],
            delayedMethods: ["initialize": 20_000_000]
        )
        let client = IOSMcpClient(transport: transport)
        let connect = Task {
            try await client.connect(config: .streamableHTTP(name: "docs", url: "https://example.com/mcp"))
        }
        while !transport.sentMethods.contains("initialize") {
            await Task.yield()
        }
        let list = Task { try await client.listTools() }

        _ = try await connect.value
        _ = try await list.value

        XCTAssertEqual(transport.sentMethods, ["initialize", "notifications/initialized", "tools/list"])
    }

    func testLegacyEndpointMustUseSecureSameOriginTransport() throws {
        XCTAssertEqual(
            try IOSMcpLegacyEndpointPolicy.validatedEndpoint("/messages?id=1", relativeTo: "https://example.com/sse").absoluteString,
            "https://example.com/messages?id=1"
        )
        XCTAssertEqual(
            try IOSMcpLegacyEndpointPolicy.validatedEndpoint("/messages", relativeTo: "http://127.0.0.1:8080/sse").absoluteString,
            "http://127.0.0.1:8080/messages"
        )
        XCTAssertEqual(
            try IOSMcpLegacyEndpointPolicy.validatedEndpoint("/messages", relativeTo: "http://192.168.1.2:8080/sse").absoluteString,
            "http://192.168.1.2:8080/messages"
        )
        XCTAssertThrowsError(
            try IOSMcpLegacyEndpointPolicy.validatedEndpoint("https://attacker.example/messages", relativeTo: "https://example.com/sse")
        )
        XCTAssertThrowsError(
            try IOSMcpLegacyEndpointPolicy.validatedEndpoint("file:///tmp/messages", relativeTo: "https://example.com/sse")
        )
        XCTAssertThrowsError(
            try IOSMcpLegacyEndpointPolicy.validatedEndpoint("http://example.com/messages", relativeTo: "https://example.com/sse")
        )
    }

    func testDisconnectClearsTransportSession() async throws {
        let transport = FakeMcpHTTPTransport(responses: [
            ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2024-11-05", "capabilities": [:], "serverInfo": ["name": "fake", "version": "1"]]]
        ])
        let client = IOSMcpClient(transport: transport)

        _ = try await client.connect(config: .sse(name: "docs", url: "https://example.com/sse"))
        client.disconnect()

        XCTAssertEqual(client.status, .idle)
        XCTAssertEqual(transport.disconnectedServers, ["docs"])
    }
}

private final class FakeMcpHTTPTransport: IOSMcpHTTPTransport {
    private var responses: [IOSMcpHTTPResponse]
    private let hangingMethods: Set<String>
    private let delayedMethods: [String: UInt64]
    private(set) var sentMethods: [String] = []
    private(set) var sentRequestHeaders: [[String: String]] = []
    private(set) var sentRequestParams: [[String: Any]] = []
    private(set) var disconnectedServers: [String] = []
    private(set) var cancelledMethods: Set<String> = []
    var onCancellation: ((String) -> Void)?
    private(set) var maximumConcurrentRequests = 0
    private var activeRequests = 0

    init(
        responses: [[String: Any]],
        responseStatuses: [Int] = [],
        responseHeaders: [[String: String]] = [],
        rawResponseBodies: [Int: Data] = [:],
        hangingMethods: Set<String> = [],
        delayedMethods: [String: UInt64] = [:]
    ) {
        self.responses = responses.enumerated().map { index, object in
            let body = rawResponseBodies[index] ?? (try! JSONSerialization.data(withJSONObject: object))
            let status = responseStatuses.indices.contains(index) ? responseStatuses[index] : 200
            let headers = responseHeaders.indices.contains(index) ? responseHeaders[index] : [:]
            return IOSMcpHTTPResponse(status: status, body: body, headers: headers)
        }
        self.hangingMethods = hangingMethods
        self.delayedMethods = delayedMethods
    }

    func sendJSONRPC(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
        if let method = payload["method"] as? String {
            sentMethods.append(method)
            sentRequestHeaders.append(config.headers)
            sentRequestParams.append(payload["params"] as? [String: Any] ?? [:])
            activeRequests += 1
            maximumConcurrentRequests = max(maximumConcurrentRequests, activeRequests)
            defer { activeRequests -= 1 }
            do {
                if hangingMethods.contains(method) {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    let body = try JSONSerialization.data(withJSONObject: [
                        "jsonrpc": "2.0", "id": payload["id"] as Any, "result": [:]
                    ])
                    return IOSMcpHTTPResponse(status: 200, body: body)
                }
                // Bind each queued response to its request before suspending;
                // concurrent completion order must not make initialize consume a tools/call response.
                let response = responses.removeFirst()
                if let delay = delayedMethods[method] {
                    try await Task.sleep(nanoseconds: delay)
                }
                return response
            } catch is CancellationError {
                cancelledMethods.insert(method)
                onCancellation?(method)
                throw CancellationError()
            }
        }
        return responses.removeFirst()
    }

    func sendJSONRPCNotification(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
        if let method = payload["method"] as? String {
            sentMethods.append(method)
            sentRequestHeaders.append(config.headers)
            sentRequestParams.append(payload["params"] as? [String: Any] ?? [:])
        }
        return IOSMcpHTTPResponse(status: 200)
    }

    func disconnect(config: IOSMcpServerConfig) {
        disconnectedServers.append(config.name)
    }
}

private final class RecordingMcpClient: IOSMcpClienting {
    private(set) var connectedConfigs: [IOSMcpServerConfig] = []
    private(set) var callCount = 0

    func connect(config: IOSMcpServerConfig) async throws -> Bool {
        connectedConfigs.append(config)
        return true
    }

    func listTools() async throws -> [IOSMcpTool] {
        [IOSMcpTool(name: "search", description: "Search")]
    }

    func callTool(name: String, arguments: [String: Any]) async throws -> String {
        callCount += 1
        return "unexpected"
    }

    func disconnect() {}
}

private final class GenericBrowserMcpClient: IOSMcpClienting {
    let tools: [IOSMcpTool]
    let callOutput: String
    private(set) var calledTools: [String] = []

    init(tools: [IOSMcpTool], callOutput: String) {
        self.tools = tools
        self.callOutput = callOutput
    }

    func connect(config: IOSMcpServerConfig) async throws -> Bool { true }

    func listTools() async throws -> [IOSMcpTool] { tools }

    func callTool(name: String, arguments: [String: Any]) async throws -> String {
        calledTools.append(name)
        return callOutput
    }

    func disconnect() {}
}

private final class ConcurrentExpiredMcpClient: IOSMcpClienting {
    private(set) var connectCount = 0
    private(set) var listToolsCount = 0
    private(set) var callCount = 0
    private(set) var initialExpiredCallCount = 0
    private(set) var disconnectCount = 0
    private var initialCalls: [CheckedContinuation<String, Error>] = []

    func connect(config: IOSMcpServerConfig) async throws -> Bool {
        connectCount += 1
        return true
    }

    func listTools() async throws -> [IOSMcpTool] {
        listToolsCount += 1
        return [IOSMcpTool(name: "search", description: "Search", readOnlyHint: true)]
    }

    func callTool(name: String, arguments: [String: Any]) async throws -> String {
        callCount += 1
        if callCount <= 2 {
            // Both callers must enter the original session before either sees
            // expiry; task creation and transport sleeps cannot establish that.
            initialExpiredCallCount += 1
            return try await withCheckedThrowingContinuation { continuation in
                initialCalls.append(continuation)
                guard initialCalls.count == 2 else { return }
                let expiredCalls = initialCalls
                initialCalls.removeAll()
                expiredCalls.forEach { $0.resume(throwing: IOSMcpClientError.mcpSessionExpired) }
            }
        }
        return "fresh-\(arguments["q"] as? String ?? "missing-query")"
    }

    func disconnect() {
        disconnectCount += 1
    }
}

private final class RecoveryObservingMcpClient: IOSMcpClienting {
    private let client: IOSMcpClient
    private let onRecoveryRequest: () -> Void
    private var connectCount = 0
    private(set) var recoveryRequestCount = 0

    init(client: IOSMcpClient, onRecoveryRequest: @escaping () -> Void) {
        self.client = client
        self.onRecoveryRequest = onRecoveryRequest
    }

    func connect(config: IOSMcpServerConfig) async throws -> Bool {
        connectCount += 1
        // Observe the previous Manager's disconnect/connect path as well, so
        // restoring that implementation still exercises the same product failure.
        if connectCount > 1 { recordRecoveryRequest() }
        return try await client.connect(config: config)
    }

    func reconnect(config: IOSMcpServerConfig) async throws -> Bool {
        recordRecoveryRequest()
        return try await client.reconnect(config: config)
    }

    private func recordRecoveryRequest() {
        recoveryRequestCount += 1
        onRecoveryRequest()
    }

    func listTools() async throws -> [IOSMcpTool] { try await client.listTools() }
    func callTool(name: String, arguments: [String: Any]) async throws -> String {
        try await client.callTool(name: name, arguments: arguments)
    }
    func callToolOutput(name: String, arguments: [String: Any]) async throws -> IOSMcpToolOutput {
        try await client.callToolOutput(name: name, arguments: arguments)
    }
    func disconnect() { client.disconnect() }
}

private final class GatedExpiredMcpHTTPTransport: IOSMcpHTTPTransport {
    struct Request {
        let method: String
        let sessionID: String?
        let query: String?
    }

    private let onFirstCall: () -> Void
    private let onSecondCall: () -> Void
    private let onDisconnect: () -> Void
    private var heldCalls: [String: CheckedContinuation<Void, Never>] = [:]
    private var initializeCount = 0
    private var activeRequests = 0
    private(set) var requests: [Request] = []
    private(set) var disconnectedServers: [String] = []
    private(set) var maximumConcurrentRequests = 0

    init(onFirstCall: @escaping () -> Void, onSecondCall: @escaping () -> Void, onDisconnect: @escaping () -> Void) {
        self.onFirstCall = onFirstCall
        self.onSecondCall = onSecondCall
        self.onDisconnect = onDisconnect
    }

    func sendJSONRPC(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
        let method = payload["method"] as? String ?? ""
        let sessionID = config.headers["Mcp-Session-Id"]
        let params = payload["params"] as? [String: Any]
        let query = (params?["arguments"] as? [String: Any])?["q"] as? String
        requests.append(Request(method: method, sessionID: sessionID, query: query))
        activeRequests += 1
        maximumConcurrentRequests = max(maximumConcurrentRequests, activeRequests)
        defer { activeRequests -= 1 }

        let result: [String: Any]
        var headers: [String: String] = [:]
        switch method {
        case "initialize":
            initializeCount += 1
            headers["Mcp-Session-Id"] = "session-\(initializeCount)"
            result = ["protocolVersion": "2024-11-05", "capabilities": [:]]
        case "tools/list":
            result = ["tools": [["name": "search", "annotations": ["readOnlyHint": true]]]]
        case "tools/call" where sessionID == "session-1":
            if let query, query == "a" || query == "b" {
                await withCheckedContinuation { continuation in
                    heldCalls[query] = continuation
                    if query == "a" { onFirstCall() } else { onSecondCall() }
                }
            }
            return IOSMcpHTTPResponse(status: 404, body: Data())
        case "tools/call" where sessionID == "session-2":
            guard let query else { throw IOSMcpClientError.invalidResponse }
            result = ["content": [["type": "text", "text": "fresh-\(query)"]]]
        default:
            throw IOSMcpClientError.invalidResponse
        }
        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": payload["id"] as Any, "result": result
        ])
        return IOSMcpHTTPResponse(status: 200, body: body, headers: headers)
    }

    func sendJSONRPCNotification(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
        requests.append(Request(method: payload["method"] as? String ?? "", sessionID: config.headers["Mcp-Session-Id"], query: nil))
        return IOSMcpHTTPResponse(status: 200)
    }

    func disconnect(config: IOSMcpServerConfig) {
        disconnectedServers.append(config.name)
        onDisconnect()
    }

    func releaseCall(query: String) {
        heldCalls.removeValue(forKey: query)?.resume()
    }

    func isHoldingCall(query: String) -> Bool {
        heldCalls[query] != nil
    }

    func releaseHeldCalls() {
        let continuations = Array(heldCalls.values)
        heldCalls.removeAll()
        continuations.forEach { $0.resume() }
    }
}

private final class SuspendingRecoveryMcpClient: IOSMcpClienting {
    private(set) var connectCount = 0
    private(set) var listToolsCount = 0
    private(set) var recoveryConnectStarted = false
    private var recoveryContinuation: CheckedContinuation<Void, Never>?

    func connect(config: IOSMcpServerConfig) async throws -> Bool {
        connectCount += 1
        if connectCount == 2 {
            recoveryConnectStarted = true
            await withCheckedContinuation { continuation in
                recoveryContinuation = continuation
            }
        }
        return true
    }

    func listTools() async throws -> [IOSMcpTool] {
        listToolsCount += 1
        return [IOSMcpTool(name: "search", description: "Search", readOnlyHint: true)]
    }

    func callTool(name: String, arguments: [String: Any]) async throws -> String {
        throw IOSMcpClientError.mcpSessionExpired
    }

    func disconnect() {}

    func resumeRecoveryConnect() {
        recoveryContinuation?.resume()
        recoveryContinuation = nil
    }
}

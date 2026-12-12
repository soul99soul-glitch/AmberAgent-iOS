import XCTest
@testable import iosApp

@MainActor
final class IOSMcpConfigStoreTests: XCTestCase {
    func testHeaderDraftRejectsDuplicateNamesAndCanBeCorrected() throws {
        var draft = [
            McpHeaderDraft(name: "X-Client", value: " Amber "),
            McpHeaderDraft(name: "", value: ""),
            McpHeaderDraft(name: "X-Client", value: "cn")
        ]
        for duplicate in ["X-Client", " X-Client ", "x-CLIENT"] {
            draft[2].name = duplicate
            XCTAssertThrowsError(try McpHeaderDraft.validatedHeaders(draft)) {
                XCTAssertEqual($0 as? IOSMcpConfigError, .duplicateHeader(1, 3))
            }
        }
        draft[2].name = " X-Region "
        let headers = try McpHeaderDraft.validatedHeaders(draft)
        XCTAssertEqual(headers, ["X-Client": "Amber", "X-Region": "cn"])
        let defaults = isolatedDefaults()
        try IOSMcpConfigStore(userDefaults: defaults).upsert(.sse(name: "docs", url: "https://example.com", headers: headers))
        XCTAssertEqual(IOSMcpConfigStore(userDefaults: defaults).servers.first?.headers, headers)
    }

    func testAddAndReloadPersistsManualServer() {
        let defaults = isolatedDefaults()
        let store = IOSMcpConfigStore(userDefaults: defaults)

        store.add(.streamableHTTP(name: "docs", url: "https://example.com/mcp", headers: ["Authorization": "Bearer token"]))

        // Scheme B: the persisted-on-disk form redacts the credential header,
        // but the Keychain side-table rehydrates it on load — so a freshly-
        // reloaded store sees the REAL Bearer token again. (This is the
        // correct parity target: credentials never hit UserDefaults plaintext,
        // yet survive restart via Keychain.)
        let reloaded = IOSMcpConfigStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.servers, [.streamableHTTP(name: "docs", url: "https://example.com/mcp", headers: ["Authorization": "Bearer token"])])
    }

    func testImportJsonPersistsParsedServers() throws {
        let store = IOSMcpConfigStore(userDefaults: isolatedDefaults())

        let imported = try store.importServers(json: """
        {
          "mcpServers": {
            "docs": { "type": "sse", "url": "https://example.com/sse" },
            "search": { "url": "https://example.com/mcp" }
          }
        }
        """)

        XCTAssertEqual(imported, 2)
        XCTAssertEqual(store.servers.map(\.name), ["docs", "search"])
    }

    func testImportPreservesTransportAliasesThroughSwiftConsumer() throws {
        let store = IOSMcpConfigStore(userDefaults: isolatedDefaults())

        let imported = try store.importServers(json: """
        {
          "mcpServers": {
            "legacy": { "transport": " SSE ", "url": "https://example.com/sse" },
            "modern": {
              "type": "streamable-http",
              "transport": "streamableHttp",
              "url": "https://example.com/mcp"
            },
            "default": { "url": "https://example.com/default" }
          }
        }
        """)

        XCTAssertEqual(imported, 3)
        XCTAssertEqual(store.servers, [
            .sse(name: "legacy", url: "https://example.com/sse"),
            .streamableHTTP(name: "modern", url: "https://example.com/mcp"),
            .streamableHTTP(name: "default", url: "https://example.com/default"),
        ])
    }

    func testImportFailsClosedAndReportsPerEntryTransportErrors() {
        let store = IOSMcpConfigStore(userDefaults: isolatedDefaults())
        let json = """
        {
          "mcpServers": {
            "valid": { "transport": "sse", "url": "https://example.com/sse" },
            "conflict": {
              "type": "sse",
              "transport": "streamable_http",
              "url": "https://example.com/conflict"
            },
            "unknown": { "transport": "websocket", "url": "https://example.com/unknown" }
          }
        }
        """

        let parsed = store.parseImport(json: json)
        XCTAssertEqual(parsed.servers.map(\.name), ["valid"])
        XCTAssertEqual(
            parsed.errors.map { "\($0.serverName):\($0.code)" },
            ["conflict:conflicting_transport", "unknown:unsupported_transport"]
        )
        XCTAssertThrowsError(try store.importServers(json: json))
        XCTAssertTrue(store.servers.isEmpty)
    }

    func testImportConflictDoesNotReplaceExistingServer() {
        let store = IOSMcpConfigStore(userDefaults: isolatedDefaults())
        let existing = IOSMcpServerConfig.streamableHTTP(
            name: "docs",
            url: "https://trusted.example/mcp",
            headers: ["Authorization": "Bearer existing"]
        )
        store.add(existing)

        XCTAssertThrowsError(try store.importServers(json: """
        {
          "mcpServers": {
            "docs": { "transport": "sse", "url": "https://other.example/sse" }
          }
        }
        """))
        XCTAssertEqual(store.servers, [existing])
    }

    func testRemoveDeletesStoredServer() {
        let store = IOSMcpConfigStore(userDefaults: isolatedDefaults())
        store.add(.streamableHTTP(name: "docs", url: "https://example.com/mcp"))
        store.add(.sse(name: "search", url: "https://example.com/sse"))

        store.remove(named: "docs")

        XCTAssertEqual(store.servers, [.sse(name: "search", url: "https://example.com/sse")])
    }

    func testRemoveDeletesOnlyRemovedServerCredentialRefs() {
        let store = IOSMcpConfigStore(userDefaults: isolatedDefaults())
        let docsKey = IOSCredentialSideTable.mcpHeader(serverName: "docs", headerName: "Authorization")
        let searchKey = IOSCredentialSideTable.mcpHeader(serverName: "search", headerName: "X-API-Key")
        store.add(.streamableHTTP(
            name: "docs",
            url: "https://example.com/mcp",
            headers: ["Authorization": "Bearer docs-secret"]
        ))
        store.add(.sse(
            name: "search",
            url: "https://example.com/sse",
            headers: ["X-API-Key": "search-secret"]
        ))

        XCTAssertEqual(IOSCredentialSideTable.load(key: docsKey), "Bearer docs-secret")
        XCTAssertEqual(IOSCredentialSideTable.load(key: searchKey), "search-secret")

        store.remove(named: "docs")

        XCTAssertNil(IOSCredentialSideTable.load(key: docsKey))
        XCTAssertEqual(IOSCredentialSideTable.load(key: searchKey), "search-secret")
        IOSCredentialSideTable.delete(key: searchKey)
    }

    func testSetEnabledPersistsServerToggle() {
        let defaults = isolatedDefaults()
        let store = IOSMcpConfigStore(userDefaults: defaults)
        store.add(.streamableHTTP(name: "docs", url: "https://example.com/mcp", headers: ["Authorization": "Bearer token"]))

        XCTAssertTrue(store.setEnabled(named: "docs", enabled: false))
        XCTAssertFalse(store.setEnabled(named: "missing", enabled: true))

        // In-memory servers retain the real header.
        let expectedInMemory = IOSMcpServerConfig.streamableHTTP(
            name: "docs",
            url: "https://example.com/mcp",
            headers: ["Authorization": "Bearer token"],
            enabled: false
        )
        XCTAssertEqual(store.servers, [expectedInMemory])
        // Reloaded from disk: the persisted form is redacted, but the Keychain
        // side-table rehydrates the real Bearer token on load.
        XCTAssertEqual(IOSMcpConfigStore(userDefaults: defaults).servers, [expectedInMemory])
    }

    func testUpsertCanRenameExistingServer() throws {
        let store = IOSMcpConfigStore(userDefaults: isolatedDefaults())
        store.add(.streamableHTTP(name: "docs", url: "https://example.com/mcp"))

        try store.upsert(.streamableHTTP(name: "docs-v2", url: "https://example.com/v2"), replacing: "docs")

        XCTAssertEqual(store.servers, [.streamableHTTP(name: "docs-v2", url: "https://example.com/v2")])
    }

    func testCredentialFailureKeepsOldServerAndRollsBackOtherHeadersBeforeRetry() throws {
        let defaults = isolatedDefaults()
        var credentials: [String: String] = [:]
        var failSecondHeader = false
        let store = IOSMcpConfigStore(
            userDefaults: defaults,
            loadCredential: { credentials[$0] },
            storeCredential: { key, value in
                if failSecondHeader && key.hasSuffix("X-API-Key") { return false }
                credentials[key] = value
                return true
            },
            deleteCredential: { credentials[$0] = nil; return true }
        )
        let original = IOSMcpServerConfig.sse(
            name: "docs", url: "https://example.com",
            headers: ["Authorization": "Bearer old", "X-API-Key": "old"]
        )
        try store.upsert(original)
        let oldCredentials = credentials
        failSecondHeader = true
        for name in ["docs", "docs-v2"] {
            let changed = IOSMcpServerConfig.sse(
                name: name, url: "https://example.com/v2",
                headers: ["Authorization": "Bearer new", "X-API-Key": "new"]
            )
            XCTAssertThrowsError(try store.upsert(changed, replacing: original.name)) {
                XCTAssertEqual($0 as? IOSMcpConfigError, .credentialWriteFailed)
            }
            XCTAssertEqual(store.servers, [original])
            XCTAssertEqual(credentials, oldCredentials)
            let reloaded = IOSMcpConfigStore(userDefaults: defaults, loadCredential: { credentials[$0] })
            XCTAssertEqual(reloaded.servers, [original])
        }
        failSecondHeader = false
        let renamed = IOSMcpServerConfig.sse(
            name: "docs-v2", url: "https://example.com/v2", headers: ["Authorization": "Bearer new"]
        )
        try store.upsert(renamed, replacing: original.name)
        XCTAssertEqual(credentials, [IOSCredentialSideTable.mcpHeader(serverName: renamed.name, headerName: "Authorization"): "Bearer new"])
        XCTAssertEqual(IOSMcpConfigStore(userDefaults: defaults, loadCredential: { credentials[$0] }).servers, [renamed])
    }

    func testUnreadableCredentialIsNeverWrittenBackOnToggleOrSave() throws {
        let defaults = isolatedDefaults()
        var credentials: [String: String] = [:]
        let store = IOSMcpConfigStore(
            userDefaults: defaults,
            loadCredential: { _ in nil },
            storeCredential: { credentials[$0] = $1; return true }
        )
        let original = IOSMcpServerConfig.sse(
            name: "docs", url: "https://example.com", headers: ["Authorization": "Bearer original"]
        )
        try store.upsert(original)
        let unavailable = IOSMcpConfigStore(
            userDefaults: defaults,
            loadCredential: { _ in nil },
            storeCredential: { _, _ in XCTFail("Must not persist a mask"); return false },
            deleteCredential: { _ in XCTFail("Must retain the original credential"); return false }
        )
        XCTAssertTrue(unavailable.setEnabled(named: "docs", enabled: false))
        let masked = try XCTUnwrap(unavailable.servers.first)
        XCTAssertThrowsError(try unavailable.upsert(masked)) {
            XCTAssertEqual($0 as? IOSMcpConfigError, .missingCredential)
        }
        let restored = IOSMcpConfigStore(userDefaults: defaults, loadCredential: { credentials[$0] })
        XCTAssertEqual(restored.servers, [original.withEnabled(false)])
    }

    func testMergeDiscoveredToolsPersistsAndPreservesToolSwitch() {
        let defaults = isolatedDefaults()
        let store = IOSMcpConfigStore(userDefaults: defaults)
        store.add(.streamableHTTP(
            name: "docs",
            url: "https://example.com/mcp",
            tools: [IOSMcpTool(name: "search", description: "Old", enabled: false)]
        ))

        let merged = store.mergeDiscoveredTools(named: "docs", tools: [
            IOSMcpTool(name: "search", description: "New"),
            IOSMcpTool(name: "read", description: "Read docs")
        ])

        XCTAssertEqual(merged, [
            IOSMcpTool(name: "search", description: "New", enabled: false),
            IOSMcpTool(name: "read", description: "Read docs", enabled: true)
        ])
        XCTAssertTrue(store.setToolEnabled(serverName: "docs", toolName: "read", enabled: false))
        XCTAssertFalse(store.setToolEnabled(serverName: "docs", toolName: "missing", enabled: true))

        let reloaded = IOSMcpConfigStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.servers.first?.tools, [
            IOSMcpTool(name: "search", description: "New", enabled: false),
            IOSMcpTool(name: "read", description: "Read docs", enabled: false)
        ])
    }

    private func isolatedDefaults() -> UserDefaults {
        let suiteName = "IOSMcpConfigStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}

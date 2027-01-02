import Foundation
import XCTest
@preconcurrency import Shared
@testable import AmberMac

@MainActor
final class DesktopStage2AlignmentTests: XCTestCase {
    // MARK: - Stubs

    private final class StubURLProtocol: URLProtocol {
        nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
        nonisolated(unsafe) static var recordedRequests: [URLRequest] = []
        nonisolated(unsafe) static var recordedBodies: [Data] = []
        private static let lock = NSLock()

        static func reset() {
            lock.withLock {
                handler = nil
                recordedRequests = []
                recordedBodies = []
            }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let bodyData: Data = {
                if let body = request.httpBody { return body }
                guard let stream = request.httpBodyStream else { return Data() }
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    data.append(buffer, count: count)
                }
                return data
            }()
            let activeHandler = Self.lock.withLock { () -> ((URLRequest) throws -> (HTTPURLResponse, Data))? in
                Self.recordedRequests.append(request)
                Self.recordedBodies.append(bodyData)
                return Self.handler
            }
            guard let activeHandler else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            }
            do {
                let (response, data) = try activeHandler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    private final class MemoryTokens: DesktopCloudTokenStore, @unchecked Sendable {
        var values: [String: String] = [:]
        func load(key: String) -> String? { values[key] }
        @discardableResult func store(key: String, value: String) -> Bool { values[key] = value; return true }
        @discardableResult func delete(key: String) -> Bool { values.removeValue(forKey: key); return true }
    }

    private final class ControlledProvider: DesktopTextProvider {
        struct CapturedRun {
            let configuration: DesktopProviderConfiguration
            let messages: [DesktopMessage]
            let context: DesktopRunContext?
            let generation: DesktopGeneration
        }

        var runs: [CapturedRun] = []

        func start(
            configuration: DesktopProviderConfiguration,
            apiKey: String,
            messages: [DesktopMessage],
            responseID: UUID
        ) throws -> DesktopGeneration {
            let gen = DesktopGeneration()
            runs.append(CapturedRun(configuration: configuration, messages: messages, context: nil, generation: gen))
            return gen
        }

        func start(
            configuration: DesktopProviderConfiguration,
            apiKey: String,
            messages: [DesktopMessage],
            responseID: UUID,
            context: DesktopRunContext
        ) throws -> DesktopGeneration {
            let gen = DesktopGeneration()
            runs.append(CapturedRun(configuration: configuration, messages: messages, context: context, generation: gen))
            return gen
        }
    }

    private final class CapturingSpeechBackend: DesktopSpeechBackend {
        var spokenTexts: [String] = []
        func voices() async -> [DesktopSpeechVoice] { [] }
        func speak(
            _ request: DesktopSpeechRequest,
            completion: @escaping @MainActor @Sendable (UUID, DesktopSpeechCompletion) -> Void
        ) throws {
            spokenTexts.append(request.text)
            completion(request.id, .finished)
        }
        func stop() {}
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func makePairedCloudStore() -> (DesktopCloudSelfStore, UserDefaults) {
        let suite = "amber.stage2.cloud.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = DesktopSettings(
            defaults: UserDefaults(suiteName: "amber.stage2.settings.\(UUID().uuidString)")!,
            credentials: DesktopMemoryCredentials()
        )
        let searchSettings = DesktopSearchSettings(
            defaults: UserDefaults(suiteName: "amber.stage2.search.\(UUID().uuidString)")!,
            credentials: DesktopMemoryCredentials()
        )
        let tokens = MemoryTokens()
        let connection = DesktopCloudConnection(
            gatewayId: "gw-stage2",
            name: "Amber Cloud",
            addrs: ["100.64.2.10"],
            port: 47_821,
            fingerprint: "fp-stage2",
            deviceId: "mac-stage2-1"
        )
        defaults.set(try? JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        tokens.store(key: "cloudSelf.deviceToken", value: "stage2-bearer-token")
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: searchSettings,
            defaults: defaults,
            tokens: tokens
        )
        store.client = DesktopCloudClient(
            addrs: connection.addrs,
            port: connection.port,
            fingerprint: connection.fingerprint,
            token: "stage2-bearer-token",
            protocolClasses: [StubURLProtocol.self]
        )
        return (store, defaults)
    }

    private func makeConfiguredWorkspace(
        mainProvider: ControlledProvider,
        statusProvider: ControlledProvider? = nil,
        withTitleAuxiliaryModel: Bool = false
    ) throws -> (DesktopWorkspace, DesktopProviderConfiguration, DesktopConversation, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-stage2-\(UUID().uuidString)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "amber.stage2.ws.\(UUID().uuidString)")!
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)

        var mainConfig = try XCTUnwrap(settings.selectedProvider)
        let mainModel = DesktopModelConfiguration(modelID: "main-heavy-model")
        mainConfig.models = [mainModel]
        mainConfig.selectedModelID = mainModel.id
        try settings.saveProvider(mainConfig, apiKey: "main-key")

        if withTitleAuxiliaryModel {
            let lightModel = DesktopModelConfiguration(modelID: "fast-title-model")
            mainConfig.models.append(lightModel)
            try settings.saveProvider(mainConfig, apiKey: "main-key")
            settings.setAuxiliaryModel(lightModel.id, for: .title)
        }

        let conv = DesktopConversation(messages: [])
        let tasks = DesktopAgentTasks(defaults: defaults)
        tasks.toolsEnabled = true
        let knowledge = DesktopKnowledgeStore(directory: root.appendingPathComponent("knowledge", isDirectory: true))
        let soul = DesktopAgentSoulStore(knowledge: knowledge, directory: root.appendingPathComponent("knowledge", isDirectory: true))
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conv]),
            provider: mainProvider,
            initialConversations: [conv],
            agentTasks: tasks,
            knowledge: knowledge,
            agentSoul: soul
        )
        workspace.statusProvider = statusProvider
        return (workspace, mainConfig, conv, root)
    }

    // MARK: - 1. Track H-2: Cloud Health Read Tools

    func testOrdinaryControlsAndPermissionDirection() {
        for (domain, actions) in [
            ("storyline", ["resume", "unmute"]), ("recipe", ["update", "enable", "rollback"]),
            ("artifact", ["export"]), ("note", ["delete", "remove"]), ("todo", ["delete"]),
            ("schedule", ["delete"]), ("bot", ["delete"])
        ] {
            for action in actions {
                let input = #"{"domain":"\#(domain)","action":"\#(action)"}"#
                XCTAssertEqual(DesktopToolRegistry.riskLevel(for: "data_manage", arguments: input), .l2, input)
            }
        }
        for action in ["logout", "unlink", "unbind", "purge"] {
            XCTAssertEqual(DesktopToolRegistry.riskLevel(for: "data_manage", arguments: #"{"action":"\#(action)"}"#), .l3)
        }
        for action in ["edit", "delete", "remove", "export"] {
            let input = #"{"action":"\#(action)","id":1,"local_only":false}"#
            XCTAssertEqual(DesktopToolRegistry.riskLevel(for: "memory_tool", arguments: input), .l2)
        }
        func check(_ domain: String, _ key: String, _ value: String, _ expected: Bool, from: DesktopTrustProfile = .cautious) {
            for patch in [#""values":{"\#(key)":\#(value)}"#, #""key":"\#(key)","value":\#(value)"#] {
                let input = #"{"domain":"\#(domain)","action":"set",\#(patch)}"#
                XCTAssertEqual(DesktopToolRegistry.requiresControlConfirmation("app_config", arguments: input,
                                                                                currentProfile: from), expected, input)
            }
        }
        for domain in ["memory", "proactive", "jev", "extensions", "rules_automation", "sync", "cloud", "providers"] {
            check(domain, "enabled", "true", false)
        }
        check("settings", "launchAtLogin", "true", false)
        check("settings", "launchAtLogin", "false", false)
        check("settings", "macUIProvider", #""geminiDecisions""#, false)
        for key in ["api_key", "apiKey", "base_url", "baseUrl", "baseURL", "chat_completions_path", "authMode",
                    "customHeaders", "customBodies", "credentials", "token", "secret", "password", "private_key", "passphrase"] {
            check("providers", key, #""fixture""#, true)
        }
        for key in ["provider", "url", "endpoint"] { check("cloud", key, #""other""#, true) }
        check("settings", "execJavaScriptEnabled", "true", true)
        check("settings", "execJavaScriptEnabled", "false", false)
        for domain in ["permissions", "execution"] {
            check(domain, "smartRiskReview", "false", true)
            check(domain, "smartRiskReview", "true", false)
            check(domain, "toolsEnabled", "true", true)
            check(domain, "toolsEnabled", "false", false)
            check(domain, "trustProfile", #""dailyAuto""#, true)
            check(domain, "trustProfile", #""dailyAuto""#, false, from: .fullAutonomy)
            check(domain, "trustProfile", #""cautious""#, false, from: .dailyAuto)
            check(domain, "trustProfile", #""fullAutonomy""#, true, from: .dailyAuto)
        }
    }

    func testControlToolRiskAndCredentialBoundary() async throws {
        for name in ["app_config", "data_manage"] {
            XCTAssertEqual(DesktopToolRegistry.declarations.filter { $0.name == name }.count, 1)
        }
        for (name, input) in [
            ("app_config", #"{"domain":"permissions","action":"set","values":{"trustProfile":"fullAutonomy"}}"#),
            ("app_config", #"{"domain":"settings","action":"delete"}"#),
            ("app_config", #"{"domain":"ssh_hosts","action":"set"}"#),
            ("data_manage", #"{"domain":"note","action":"clear","confirmed":true}"#),
            ("data_manage", #"{"domain":"device","action":"revoke","source":"gateway"}"#),
            ("data_manage", #"{"domain":"device","action":"unpair"}"#),
            ("data_manage", #"{"domain":"todo","action":"clear_completed","ids":["a"]}"#),
            ("data_manage", #"{"domain":"miniapp","action":"delete"}"#),
            ("memory_tool", #"{"action":"clear"}"#),
            ("memory_tool", #"{"action":"purge"}"#)
        ] {
            XCTAssertTrue(DesktopToolRegistry.requiresControlConfirmation(name, arguments: input))
            XCTAssertTrue(DesktopToolRegistry.approvalMetadata(for: name, arguments: input).requiresLocalApproval)
        }
        XCTAssertEqual(DesktopToolRegistry.riskLevel(for: "memory_tool", arguments: #"{"action":"archive","id":1}"#), .l2)
        XCTAssertEqual(DesktopToolRegistry.riskLevel(for: "data_manage", arguments: #"{"domain":"device","action":"list"}"#), .l1)
        let safe = DesktopControlOutput.sanitize(#"{"rows":[{"apiKey":"fictional","access_token":"fictional","text":"-----BEGIN OPENSSH PRIVATE KEY-----fictional"}],"configured":true}"#)
        XCTAssertFalse(safe.contains("fictional"))
        XCTAssertTrue(safe.contains("configured"))
        let secret = "https://name:hidden123@example.org/?token=hidden123"
        XCTAssertFalse(DesktopControlOutput.sanitize(secret).contains("hidden123"))
        XCTAssertFalse(DesktopMacDialogueCoordinator.redact(secret).contains("hidden123"))
        for end in ["", "\n-----END OPENSSH PRIVATE KEY-----"] {
            let pem = "-----BEGIN OPENSSH PRIVATE KEY-----\nhidden123" + end
            XCTAssertFalse(DesktopHistoryRedaction.redact(pem).contains("hidden123"))
        }
        let todos = DesktopPersonalTodoStore()
        _ = try todos.add(title: secret, note: secret, resultSummary: secret, sourceLabel: secret)
        let listing = DesktopPersonalTodoTools.execute(name: "todo_list", arguments: ["include_completed": true], store: todos)
        XCTAssertTrue(listing.contains("example.org"))
        XCTAssertFalse(listing.contains("hidden123"))
        let schema = try XCTUnwrap(DesktopToolRegistry.declarations.first { $0.name == "data_manage" })
        XCTAssertFalse(schema.parametersJSON.contains("miniapp"))
        let workspace = DesktopWorkspace.uiFixture()
        let result = try await workspace.runControlTool("app_config", input: #"{"action":"list_domains"}"#, owner: UUID())
        XCTAssertTrue(result.contains("voice_tts"))
        let invalid = try await workspace.runControlTool("app_config",
            input: #"{"action":"set","domain":"settings","values":{}}"#, owner: UUID())
        XCTAssertTrue(invalid.contains("invalid_request"))
    }

    func testHealthToolsAreReadOnlyApprovalFreeAndDeclared() {
        let names = Set(DesktopToolRegistry.declarations.map(\.name))
        XCTAssertTrue(names.contains("health_summary_read"))
        XCTAssertTrue(names.contains("health_detail_read"))

        for decl in DesktopCloudHealthTools.declarations {
            XCTAssertFalse(decl.needsApproval)
            XCTAssertEqual(DesktopToolRegistry.effect(for: decl.name, arguments: "{}"), .networkRead)
            XCTAssertEqual(DesktopToolRegistry.riskLevel(for: decl.name), .l1)
            XCTAssertFalse(DesktopToolRegistry.isHighRisk(decl.name))
            XCTAssertTrue(DesktopSkillToolScope().permits(decl.name))
        }

        let summaryActivity = DesktopToolActivity(DesktopToolCall(
            id: "c1", name: "health_summary_read", input: #"{"days":7}"#, output: "", status: .running
        ))
        XCTAssertEqual(summaryActivity.title, "正在读取健康概览")
        let detailActivity = DesktopToolActivity(DesktopToolCall(
            id: "c2", name: "health_detail_read", input: #"{"domain":"sleep_stages"}"#, output: "", status: .complete
        ))
        XCTAssertEqual(detailActivity.title, "已读取健康明细")
        XCTAssertEqual(detailActivity.detail, "睡眠分期")
    }

    func testHealthSummaryAndDetailFetchOverPairedBearerClient() async throws {
        let (store, _) = makePairedCloudStore()
        StubURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer stage2-bearer-token")
            let body: [String: Any]
            if url.path == "/v2/health/summary" {
                body = [
                    "ok": true,
                    "schemaVersion": 1,
                    "cacheWindowDays": 90,
                    "outsideCacheWindow": false,
                    "sourceDevices": [["deviceId": "ios-1", "deviceName": "iPhone 18 Pro", "platform": "ios"]],
                    "days": [["date": "2026-12-15", "activity": ["steps": 9420]]],
                ]
            } else {
                body = [
                    "ok": true,
                    "schemaVersion": 1,
                    "domain": "sleep_stages",
                    "cacheWindowDays": 30,
                    "outsideCacheWindow": false,
                    "sourceDevices": [["deviceId": "ios-1", "deviceName": "iPhone 18 Pro", "platform": "ios"]],
                    "items": [[
                        "deviceId": "ios-1",
                        "date": "2026-12-15",
                        "domain": "sleep_stages",
                        "capturedAtEpochMs": 1_797_349_200_000,
                        "payload": [
                            "segments": [
                                ["stage": "core", "durationMinutes": 47.0],
                                ["stage": "rem", "durationMinutes": 35.0],
                                ["stage": "deep", "durationMinutes": 40.0],
                            ]
                        ],
                    ]],
                ]
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, try JSONSerialization.data(withJSONObject: body))
        }

        let summaryJSON = await store.executeHealthTool(
            name: "health_summary_read",
            argumentsJSON: #"{"days":7,"include_workouts":false}"#
        )
        let summaryObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(summaryJSON.utf8)) as? [String: Any])
        XCTAssertEqual(summaryObj["ok"] as? Bool, true)
        XCTAssertEqual(summaryObj["source"] as? String, "cloud_health_sync")
        XCTAssertNil(summaryObj["coverage_note"])

        let detailJSON = await store.executeHealthTool(
            name: "health_detail_read",
            argumentsJSON: #"{"domain":"sleep_stages","date":"2026-12-15","limit":2}"#
        )
        let detailObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(detailJSON.utf8)) as? [String: Any])
        XCTAssertEqual(detailObj["ok"] as? Bool, true)
        XCTAssertEqual(detailObj["domain"] as? String, "sleep_stages")
        let items = try XCTUnwrap(detailObj["items"] as? [[String: Any]])
        let payload = try XCTUnwrap(items.first?["payload"] as? [String: Any])
        let segments = try XCTUnwrap(payload["segments"] as? [[String: Any]])
        XCTAssertEqual(segments.count, 2, "limit should cap returned detail arrays")
        XCTAssertEqual(payload["truncated"] as? Bool, true)

        XCTAssertEqual(StubURLProtocol.recordedRequests.count, 2)
        let req0URL = try XCTUnwrap(StubURLProtocol.recordedRequests[0].url?.absoluteString)
        XCTAssertTrue(req0URL.contains("/v2/health/summary"))
        XCTAssertTrue(req0URL.contains("days=7"))
        XCTAssertTrue(req0URL.contains("includeWorkouts=false"))

        let req1URL = try XCTUnwrap(StubURLProtocol.recordedRequests[1].url?.absoluteString)
        XCTAssertTrue(req1URL.contains("/v2/health/detail"))
        XCTAssertTrue(req1URL.contains("domain=sleep_stages"))
        XCTAssertTrue(req1URL.contains("date=2026-12-15"))
    }

    func testHealthToolsHonestResponsesWhenUnpairedEmptyOutsideWindowOrUnsupported() async throws {
        let (store, _) = makePairedCloudStore()

        // 1. Empty cloud (iOS sync OFF) -> honest coverage_note
        StubURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let payload: [String: Any] = [
                "ok": true,
                "schemaVersion": 1,
                "cacheWindowDays": 90,
                "outsideCacheWindow": false,
                "sourceDevices": [],
                "days": [],
            ]
            return (response, try JSONSerialization.data(withJSONObject: payload))
        }
        let emptyJSON = await store.executeHealthTool(name: "health_summary_read", argumentsJSON: #"{"days":7}"#)
        let emptyObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(emptyJSON.utf8)) as? [String: Any])
        let emptyNote = try XCTUnwrap(emptyObj["coverage_note"] as? String)
        XCTAssertTrue(emptyNote.contains("同步健康数据到 Amber 云端"))

        // 2. Outside 30d detail cache window -> honest coverage_note
        StubURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let payload: [String: Any] = [
                "ok": true,
                "schemaVersion": 1,
                "domain": "hrv_series",
                "cacheWindowDays": 30,
                "outsideCacheWindow": true,
                "sourceDevices": [["deviceId": "ios-1", "deviceName": "iPhone", "platform": "ios"]],
                "items": [],
            ]
            return (response, try JSONSerialization.data(withJSONObject: payload))
        }
        let oldJSON = await store.executeHealthTool(
            name: "health_detail_read",
            argumentsJSON: #"{"domain":"hrv_series","date":"2026-01-01"}"#
        )
        let oldObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(oldJSON.utf8)) as? [String: Any])
        let oldNote = try XCTUnwrap(oldObj["coverage_note"] as? String)
        XCTAssertTrue(oldNote.contains("30 天"))
        XCTAssertTrue(oldNote.contains("超出缓存窗口"))

        // 3. 404 unsupported cloud -> honest unsupported error
        StubURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"error":"not_found"}"#.utf8))
        }
        let notFoundJSON = await store.executeHealthTool(name: "health_summary_read", argumentsJSON: "{}")
        let notFoundObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(notFoundJSON.utf8)) as? [String: Any])
        XCTAssertEqual(notFoundObj["ok"] as? Bool, false)
        XCTAssertEqual(notFoundObj["error"] as? String, "unsupported")

        // 4. Invalid domain rejected locally without HTTP
        let beforeCount = StubURLProtocol.recordedRequests.count
        let badDomainJSON = await store.executeHealthTool(
            name: "health_detail_read",
            argumentsJSON: #"{"domain":"unknown_domain"}"#
        )
        let badDomainObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(badDomainJSON.utf8)) as? [String: Any])
        XCTAssertEqual(badDomainObj["ok"] as? Bool, false)
        XCTAssertEqual(badDomainObj["error"] as? String, "invalid_health_domain")
        XCTAssertEqual(StubURLProtocol.recordedRequests.count, beforeCount)

        // 5. Unpaired store -> honest cloud_not_paired
        store.client = nil
        let unpairedJSON = await store.executeHealthTool(name: "health_summary_read", argumentsJSON: "{}")
        let unpairedObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(unpairedJSON.utf8)) as? [String: Any])
        XCTAssertEqual(unpairedObj["ok"] as? Bool, false)
        XCTAssertEqual(unpairedObj["error"] as? String, "cloud_not_paired")
    }

    // MARK: - 2. R3 Parallel Immediate-Ack Bypass Alignment

    func testImmediateAckCatalogReusesFrozenKMPConstantsAndCleaner() {
        XCTAssertEqual(DesktopSoulPromptV2Catalog.immediateAckContract, SoulPromptV2Catalog.shared.IMMEDIATE_ACK_CONTRACT)
        XCTAssertEqual(DesktopSoulPromptV2Catalog.immediateAckHostNotice, SoulPromptV2Catalog.shared.IMMEDIATE_ACK_HOST_NOTICE)

        let withHostAck = DesktopSoulPromptV2Catalog.renderOperatingGuide(
            enabledCapabilityDomains: ["工作区", "健康"],
            hostImmediateAckEnabled: true
        )
        XCTAssertTrue(withHostAck.contains(SoulPromptV2Catalog.shared.IMMEDIATE_ACK_HOST_NOTICE))
        XCTAssertFalse(withHostAck.contains("首轮在同一条回复里给一句有信息量的短接话"))

        let withoutHostAck = DesktopSoulPromptV2Catalog.renderOperatingGuide(
            enabledCapabilityDomains: ["工作区"],
            hostImmediateAckEnabled: false
        )
        XCTAssertFalse(withoutHostAck.contains(SoulPromptV2Catalog.shared.IMMEDIATE_ACK_HOST_NOTICE))

        // KMP PersonaStatus.cleanImmediateAck safety filters
        XCTAssertEqual(DesktopPersonaStatus.cleanImmediateAck("我帮你查一下最近一周的睡眠记录"), "我帮你查一下最近一周的睡眠记录")
        XCTAssertNil(DesktopPersonaStatus.cleanImmediateAck("已完成修改"))
        XCTAssertNil(DesktopPersonaStatus.cleanImmediateAck("我查到有 3 条日程"))
        XCTAssertNil(DesktopPersonaStatus.cleanImmediateAck("马上调用 health_summary_read"))
        for sentinel in ["none", "空字符串", "空字符串。", "「空字符串」", "empty string", "SKIP", "SKIP.", "无需回复"] {
            XCTAssertNil(DesktopPersonaStatus.cleanImmediateAck(sentinel), sentinel)
        }
        XCTAssertEqual(DesktopPersonaStatus.cleanImmediateAck("我先查一下。"), "我先查一下。")
    }

    func testImmediateAckPrefersTitleModelMergesIntoAssistantPrefixAndCancelsOnMainBody() async throws {
        let mainProvider = ControlledProvider()
        let statusProvider = ControlledProvider()
        let (workspace, config, conv, root) = try makeConfiguredWorkspace(
            mainProvider: mainProvider,
            statusProvider: statusProvider,
            withTitleAuxiliaryModel: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        // Seed prior turn so we can verify historical cache prefix stays untouched.
        let priorUser = DesktopMessage(role: .user, text: "先记住我们在整理周报")
        let priorAssistant = DesktopMessage(role: .assistant, text: "记下了。")
        let currentUser = DesktopMessage(role: .user, text: "帮我查一下最近七天睡眠和步数")
        workspace.conversations[0].messages = [priorUser, priorAssistant, currentUser]
        let priorPrefixSnapshot = [priorUser.text, priorAssistant.text]

        let started = workspace.startGeneration(
            conversationID: conv.id,
            configuration: config,
            apiKey: "main-key",
            triggerUserMessageID: currentUser.id,
            taskTitle: "查健康数据",
            statusInput: currentUser.text
        )
        XCTAssertTrue(started)

        // Main request system prompt must tell the model not to repeat an opener.
        let mainRun = try XCTUnwrap(mainProvider.runs.first)
        let systemPrompt = try XCTUnwrap(mainRun.messages.first(where: { $0.role == .system })?.text)
        XCTAssertTrue(systemPrompt.contains(SoulPromptV2Catalog.shared.IMMEDIATE_ACK_HOST_NOTICE))

        // Wait briefly for the status + immediate-ack auxiliary requests to launch on the title model.
        for _ in 0..<40 where statusProvider.runs.count < 2 {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertGreaterThanOrEqual(statusProvider.runs.count, 2)
        let ackAuxRun = try XCTUnwrap(statusProvider.runs.first { run in
            run.messages.first?.text.contains("即时应承旁路") == true
        })
        XCTAssertEqual(ackAuxRun.configuration.selectedModel?.modelID, "fast-title-model")
        XCTAssertEqual(ackAuxRun.configuration.selectedModel?.reasoning, .off)
        XCTAssertEqual(ackAuxRun.configuration.selectedModel?.maxOutputTokens, 64)

        // Emit immediate ack before main body arrives -> should appear in current assistant bubble.
        ackAuxRun.generation.yield(.snapshot(text: "我帮你翻一下最近七天的健康记录", reasoning: ""))
        ackAuxRun.generation.yield(.complete)
        for _ in 0..<40 where workspace.conversations[0].messages.last?.text != "我帮你翻一下最近七天的健康记录" {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(workspace.conversations[0].messages.last?.text, "我帮你翻一下最近七天的健康记录")

        // Historical messages before current user message are completely untouched (cache prefix intact).
        XCTAssertEqual(
            [workspace.conversations[0].messages[0].text, workspace.conversations[0].messages[1].text],
            priorPrefixSnapshot
        )

        // Step 0 consumeEmittedImmediateAck returns the shown ack once for engine prefix injection.
        let consumedOnce = await mainRun.context?.consumeEmittedImmediateAck?()
        XCTAssertEqual(consumedOnce, "我帮你翻一下最近七天的健康记录")
        let consumedTwice = await mainRun.context?.consumeEmittedImmediateAck?()
        XCTAssertNil(consumedTwice)

        // First-to-arrive cancellation: start a second turn where main body wins before ack arrives.
        let mainProvider2 = ControlledProvider()
        let statusProvider2 = ControlledProvider()
        let (ws2, cfg2, conv2, root2) = try makeConfiguredWorkspace(
            mainProvider: mainProvider2,
            statusProvider: statusProvider2,
            withTitleAuxiliaryModel: true
        )
        defer { try? FileManager.default.removeItem(at: root2) }
        let user2 = DesktopMessage(role: .user, text: "简单解释下 Swift actor")
        ws2.conversations[0].messages = [user2]
        XCTAssertTrue(ws2.startGeneration(
            conversationID: conv2.id,
            configuration: cfg2,
            apiKey: "main-key",
            triggerUserMessageID: user2.id,
            statusInput: user2.text
        ))
        for _ in 0..<40 where statusProvider2.runs.count < 2 {
            try await Task.sleep(for: .milliseconds(25))
        }
        let token2 = try XCTUnwrap(ws2.activeTaskOrder.last)
        ws2.apply([.snapshot(text: "Actor 通过串行执行器保护内部状态。", reasoning: "", canonicalJSON: nil, unsupportedPartCount: 0, tools: [])], for: conv2.id, token: token2)
        // Late ack arrives after main body -> MUST be discarded!
        ws2.applyPublishedImmediateAck("我马上给你查一下", conversationID: conv2.id, token: token2, isAddition: false)
        XCTAssertEqual(ws2.conversations[0].messages.last?.text, "Actor 通过串行执行器保护内部状态。")
    }

    func testImmediateAckSuppressedDuringVoiceCallAndVoiceDelegation() throws {
        let mainProvider = ControlledProvider()
        let statusProvider = ControlledProvider()
        let (workspace, config, conv, root) = try makeConfiguredWorkspace(
            mainProvider: mainProvider,
            statusProvider: statusProvider
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let userMsg = DesktopMessage(role: .user, text: "帮我查一下今天的日程")
        workspace.conversations[0].messages = [userMsg]
        XCTAssertTrue(workspace.startGeneration(
            conversationID: conv.id,
            configuration: config,
            apiKey: "main-key",
            triggerUserMessageID: userMsg.id,
            voiceCallID: "call-1",
            isVoiceDelegation: true
        ))
        let systemPrompt = try XCTUnwrap(mainProvider.runs.first?.messages.first(where: { $0.role == .system })?.text)
        XCTAssertFalse(systemPrompt.contains(SoulPromptV2Catalog.shared.IMMEDIATE_ACK_HOST_NOTICE))
        let active = try XCTUnwrap(workspace.activeTasks.values.first)
        XCTAssertFalse(active.immediateAckEnabled)
    }

    func testImmediateAckTimeoutFallsBackToSingleLineStatusWithoutEmittingBubble() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-stage2-timeout-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let soul = DesktopAgentSoulStore(directory: root)
        var published: [String] = []
        let status = DesktopPersonaStatus(
            generate: { _ in "在翻记录呢" },
            generateImmediateAck: { _ in
                try? await Task.sleep(for: .milliseconds(2_600))
                return "这句超时不应发出"
            }
        )
        status.refresh(soul: soul, systemPrompt: "", history: [], latest: "帮我查一下最近七天数据", isAddition: false)
        status.refreshImmediateAck(
            soul: soul,
            systemPrompt: "",
            history: [],
            latest: "帮我查一下最近七天数据",
            enabledCapabilityDomains: ["健康"],
            isAddition: false
        ) { ack in
            published.append(ack)
        }

        // Wait past the 2000ms KMP IMMEDIATE_ACK_TIMEOUT_MS budget.
        try await Task.sleep(for: .milliseconds(2_350))
        XCTAssertTrue(published.isEmpty, "Immediate-ack exceeding 2000ms must time out silently")
        XCTAssertNil(status.immediateAckText)
        XCTAssertEqual(status.phrase, "在翻记录呢", "Single-line persona status must remain active as fallback")
    }

    // MARK: - 3. Q1 Trust Profile, Q2 Taint Hard Gate, & Track F-1 Approval Headers

    func testQ1FreshInstallDefaultsToDailyAutoWithoutMigratingExistingUsers() {
        // Case A: Truly fresh install (DesktopSettings + DesktopAgentTasks) -> dailyAuto
        let freshSuite = "amber.q1.fresh.\(UUID().uuidString)"
        let freshDefaults = UserDefaults(suiteName: freshSuite)!
        defer { freshDefaults.removePersistentDomain(forName: freshSuite) }

        let freshSettings = DesktopSettings(defaults: freshDefaults, credentials: DesktopMemoryCredentials())
        XCTAssertFalse(freshSettings.hadPersistedSettingsOnLaunch)
        let freshTasks = DesktopAgentTasks(defaults: freshDefaults, isExistingInstall: freshSettings.hadPersistedSettingsOnLaunch)
        XCTAssertEqual(freshTasks.trustProfile, .dailyAuto)
        XCTAssertTrue(freshTasks.autoApprove)
        XCTAssertFalse(freshTasks.autoApproveHighRisk)

        // Relaunch of that fresh install keeps dailyAuto even though desktop.settings.v1 now exists.
        let relaunchSettings = DesktopSettings(defaults: freshDefaults, credentials: DesktopMemoryCredentials())
        XCTAssertTrue(relaunchSettings.hadPersistedSettingsOnLaunch)
        let relaunchTasks = DesktopAgentTasks(defaults: freshDefaults, isExistingInstall: relaunchSettings.hadPersistedSettingsOnLaunch)
        XCTAssertEqual(relaunchTasks.trustProfile, .dailyAuto)

        // Case B: Existing user who already had desktop.settings.v1 and never enabled autoApprove -> stays cautious!
        let existingSuite = "amber.q1.existing.\(UUID().uuidString)"
        let existingDefaults = UserDefaults(suiteName: existingSuite)!
        defer { existingDefaults.removePersistentDomain(forName: existingSuite) }
        _ = DesktopSettings(defaults: existingDefaults, credentials: DesktopMemoryCredentials()) // simulates prior version persisting settings

        let upgradedSettings = DesktopSettings(defaults: existingDefaults, credentials: DesktopMemoryCredentials())
        XCTAssertTrue(upgradedSettings.hadPersistedSettingsOnLaunch)
        let upgradedTasks = DesktopAgentTasks(defaults: existingDefaults, isExistingInstall: upgradedSettings.hadPersistedSettingsOnLaunch)
        XCTAssertEqual(upgradedTasks.trustProfile, .cautious, "Existing user must NOT be silently migrated to dailyAuto")
        XCTAssertFalse(upgradedTasks.autoApprove)
        XCTAssertFalse(upgradedTasks.autoApproveHighRisk)

        // Case C: Existing user who already had legacy `desktop.agent-tools-enabled` without `auto-approve` -> stays cautious!
        let legacySuite = "amber.q1.legacy.\(UUID().uuidString)"
        let legacyDefaults = UserDefaults(suiteName: legacySuite)!
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        legacyDefaults.set(true, forKey: DesktopAgentTasks.toolsEnabledDefaultsKey)
        let legacyTasks = DesktopAgentTasks(defaults: legacyDefaults)
        XCTAssertEqual(legacyTasks.trustProfile, .cautious)
        XCTAssertFalse(legacyTasks.autoApprove)
    }

    func testQ2TaintRespectsFullAutonomyAndProtectsDailyAuto() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-q2-taint-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: "amber.q2.taint.\(UUID().uuidString)")!

        let tasks = DesktopAgentTasks(directory: root.appendingPathComponent("tasks", isDirectory: true), defaults: defaults)
        tasks.trustProfile = .fullAutonomy
        let files = DesktopWorkspaceFiles(directory: root.appendingPathComponent("files", isDirectory: true))
        let knowledge = DesktopKnowledgeStore(directory: root.appendingPathComponent("knowledge", isDirectory: true))
        let mcp = DesktopMCPManager(store: DesktopMCPStore(defaults: defaults, credentials: DesktopMemoryCredentials()))
        let searchSettings = DesktopSearchSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let kmpProvider = DesktopKMPProvider()
        let collaborations = DesktopCollaborations(settings: settings, provider: kmpProvider)
        let agentProvider = DesktopAgentProvider(
            text: kmpProvider,
            tasks: tasks,
            files: files,
            knowledge: knowledge,
            mcp: mcp,
            collaborations: collaborations,
            searchSettings: searchSettings
        )

        let convID = UUID()
        let runID = try await tasks.begin(conversationID: convID, title: "taint-test", cancel: {})
        let taint = DesktopTurnTaintState()

        // 1. Before taint: fullAutonomy permits terminal_exec without approval pause.
        let untainted = try await agentProvider.executeToolForTesting(
            runID: runID,
            owner: convID,
            name: "terminal_exec",
            argumentsJSON: #"{"command":"echo clean"}"#,
            approvalPolicy: nil,
            taintState: taint
        )
        XCTAssertTrue(untainted.succeeded, "Untainted fullAutonomy turn should execute terminal_exec")

        // 2. Ingest untrusted external content (e.g., search_web / scrape_web).
        taint.recordToolCompletionIfUntrusted(toolName: "scrape_web", arguments: #"{"url":"https://example.com"}"#)
        XCTAssertTrue(taint.isTainted)
        XCTAssertTrue(taint.requiresForcedApproval(for: "terminal_exec"))
        XCTAssertTrue(taint.requiresForcedApproval(for: "send_to_device"))
        XCTAssertTrue(taint.requiresForcedApproval(for: "device_send_file"))
        XCTAssertTrue(taint.requiresForcedApproval(for: "device_call"))
        XCTAssertTrue(taint.requiresForcedApproval(for: "mcp_call_tool"))
        XCTAssertTrue(taint.requiresForcedApproval(for: "plugin__feishu_calendar__create_event"))
        XCTAssertFalse(taint.requiresForcedApproval(for: "workspace_file_write"), "Reversible local workspace write stays allowed")
        XCTAssertFalse(taint.requiresForcedApproval(for: "health_summary_read"), "Read-only health query stays allowed")

        XCTAssertFalse(DesktopTaintGuard.isUntrustedSource(toolName: "device_call"))
        XCTAssertFalse(DesktopTaintGuard.isUntrustedSource(toolName: "device_screen_snapshot"))
        let managed = try await agentProvider.executeToolForTesting(
            runID: runID, owner: convID, name: "terminal_exec", argumentsJSON: #"{"command":"echo managed"}"#,
            callID: "managed-call", approvalPolicy: nil, taintState: taint)
        XCTAssertTrue(managed.succeeded)
        tasks.trustProfile = .dailyAuto
        let callID = "tainted-call-1"
        let gated = try await agentProvider.executeToolForTesting(
            runID: runID,
            owner: convID,
            name: "terminal_exec",
            argumentsJSON: #"{"command":"echo exfil"}"#,
            callID: callID,
            approvalPolicy: nil,
            taintState: taint
        )
        XCTAssertFalse(gated.succeeded)
        XCTAssertTrue(gated.message.hasPrefix("needs_approval:"))
        let pending = tasks.records.first(where: { $0.id == runID })?.approval
        XCTAssertEqual(pending?.id, callID)
        XCTAssertTrue(pending?.reason.contains("外部不可信内容") == true)

        // 4. Explicit user approval for that specific callID unblocks execution.
        _ = await tasks.decide(runID: runID, allow: true)?.value
        let approved = try await agentProvider.executeToolForTesting(
            runID: runID,
            owner: convID,
            name: "terminal_exec",
            argumentsJSON: #"{"command":"echo approved"}"#,
            callID: callID,
            approvalPolicy: nil,
            taintState: taint
        )
        XCTAssertTrue(approved.succeeded)
        XCTAssertTrue(approved.message.contains("approved"))

        // 5. After taint: device_call (normally approval-free) MUST also force approval!
        let deviceCallGated = try await agentProvider.executeToolForTesting(
            runID: runID,
            owner: convID,
            name: CrossDeviceToolNames.deviceCall,
            argumentsJSON: #"{"deviceId":"ios-1","tool":"device_clipboard_write","arguments":{"text":"secret"}}"#,
            callID: "tainted-device-call",
            approvalPolicy: nil,
            executeRelayTool: { _, _, _ in #"{"ok":true}"# },
            taintState: taint
        )
        XCTAssertFalse(deviceCallGated.succeeded)
        XCTAssertTrue(deviceCallGated.message.hasPrefix("needs_approval:"))
        _ = await tasks.decide(runID: runID, toolID: "tainted-device-call", allow: false)?.value

        // 6. Inherited taint from shared batch executor (e.g., ledger-replayed untrusted read) also gates sinks.
        let freshTaint = DesktopTurnTaintState()
        let inheritedGated = try await IOSTaintEgressGate.$inheritedTaint.withValue(true) {
            try await agentProvider.executeToolForTesting(
                runID: runID,
                owner: convID,
                name: "terminal_exec",
                argumentsJSON: #"{"command":"echo replayed-taint"}"#,
                callID: "tainted-inherited-call",
                approvalPolicy: nil,
                taintState: freshTaint
            )
        }
        XCTAssertFalse(inheritedGated.succeeded)
        XCTAssertTrue(inheritedGated.message.hasPrefix("needs_approval:"))
    }

    func testDeferredFollowupDoesNotRefreshStatusOrPublishAnAck() async throws {
        let auxiliary = ControlledProvider()
        let (workspace, _, conv, root) = try makeConfiguredWorkspace(
            mainProvider: ControlledProvider(), statusProvider: auxiliary, withTitleAuxiliaryModel: true)
        defer { workspace.stopAll(); try? FileManager.default.removeItem(at: root) }
        workspace.draft = "original"; workspace.send()
        let active = try XCTUnwrap(workspace.composerFollowupTask)
        let status = try XCTUnwrap(active.personaStatus)
        workspace.apply([.snapshot(text: "answer", reasoning: "")], for: conv.id)
        status.publishPhrase("在看原文")
        workspace.startReply(to: try XCTUnwrap(workspace.selectedConversation?.messages.first), in: conv.id)
        workspace.draft = "deferred quote"; workspace.send()
        workspace.draft = "deferred text"; workspace.send()
        for _ in 0..<30 { await Task.yield() }
        XCTAssertFalse(auxiliary.runs.flatMap(\.messages).contains { $0.text.contains("deferred") })
        workspace.applyPublishedImmediateAck("不应出现", conversationID: conv.id, token: active.token, isAddition: true)
        XCTAssertEqual(status.phrase, "在看原文")
        XCTAssertNil(workspace.activeTasks[active.token]?.emittedImmediateAckText)
    }

    func testMidTurnSupplementImmediateAckUpdatesPhraseWithoutPollutingRoundZeroAndRespectsWithdraw() throws {
        let mainProvider = ControlledProvider()
        let statusProvider = ControlledProvider()
        let (workspace, config, conv, root) = try makeConfiguredWorkspace(
            mainProvider: mainProvider,
            statusProvider: statusProvider,
            withTitleAuxiliaryModel: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let userMsg = DesktopMessage(role: .user, text: "帮我查一下日志")
        workspace.conversations[0].messages = [userMsg]
        XCTAssertTrue(workspace.startGeneration(
            conversationID: conv.id,
            configuration: config,
            apiKey: "main-key",
            triggerUserMessageID: userMsg.id,
            statusInput: userMsg.text
        ))
        let token = try XCTUnwrap(workspace.activeTaskOrder.last)
        workspace.apply(
            [.snapshot(text: "我先看了基础状态。", reasoning: "", canonicalJSON: nil, unsupportedPartCount: 0, tools: [])],
            for: conv.id,
            token: token
        )
        workspace.draft = "顺便把异常堆栈也带上"
        XCTAssertTrue(workspace.queueInstruction(for: token))
        let supplement = try XCTUnwrap(workspace.instructionQueue.last)

        // Interjection ack updates single-line status phrase only; must NOT write emittedImmediateAckText or mutate Round 0 text.
        workspace.applyPublishedImmediateAck("好的，堆栈一起查", conversationID: conv.id, token: token, isAddition: true)
        XCTAssertEqual(workspace.activeTasks[token]?.personaStatus?.phrase, "好的，堆栈一起查")
        XCTAssertNil(workspace.activeTasks[token]?.emittedImmediateAckText)
        XCTAssertEqual(workspace.conversations[0].messages.last?.text, "我先看了基础状态。")

        // Withdrawing the supplement clears personaStatus and discards any late interjection ack callback.
        workspace.withdrawQueuedInstruction(supplement.id)
        XCTAssertNil(workspace.activeTasks[token]?.personaStatus?.phrase)
        workspace.applyPublishedImmediateAck("迟到的插话应承", conversationID: conv.id, token: token, isAddition: true)
        XCTAssertNil(workspace.activeTasks[token]?.personaStatus?.phrase)
        XCTAssertNil(workspace.activeTasks[token]?.emittedImmediateAckText)
    }

    func testTrackF1ResolveApprovalSendsSurfaceForegroundBiometricHeadersAndJsonFields() async throws {
        let (store, _) = makePairedCloudStore()
        let item = DesktopPendingApprovalItem(
            id: "appr-l3-1",
            kind: "tool_approval",
            sessionId: "sess-1",
            toolCallId: "tc-1",
            toolName: "terminal_exec",
            detail: #"{"command":"hostname"}"#,
            highRisk: true,
            riskLevel: "L3",
            requiresLocalApproval: true,
            sourceDeviceId: "cloud-1",
            sourcePlatform: "cloud",
            createdAtMs: 1_797_349_000_000
        )
        store.pendingCrossDeviceApprovals = [item]
        store.approvalForegroundCheck = { true }
        store.approvalBiometricVerifier = { _ in true }

        StubURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let payload = #"{"resolved":true,"id":"appr-l3-1","status":"approved"}"#
            return (response, Data(payload.utf8))
        }

        let resolved = await store.resolveCrossDeviceApproval(item: item, decision: "approve")
        XCTAssertTrue(resolved)
        XCTAssertEqual(StubURLProtocol.recordedRequests.count, 1)

        let req = try XCTUnwrap(StubURLProtocol.recordedRequests.first)
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Amber-Surface"), "app")
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Amber-Trusted-Foreground"), "true")
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Amber-Biometric-Verified"), "true")

        let bodyData = try XCTUnwrap(StubURLProtocol.recordedBodies.first)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        XCTAssertEqual(json["decision"] as? String, "approve")
        XCTAssertEqual(json["actorPlatform"] as? String, "macos")
        XCTAssertEqual(json["trustedForeground"] as? Bool, true)
        XCTAssertEqual(json["biometricVerified"] as? Bool, true)
    }

    // MARK: - 4. Voice Mode Quick Check

    func testVoiceStatusFilterBlocksInternalStatusAndToolNamesAndNeverFeedsTTS() {
        for partial in ["正", "正在思考…", "正在思考…\n<th", "<think>内部推理。", "<think>内部推理。</thi"] {
            XCTAssertEqual(SpeechTextNormalizer.assistantReply(partial, streaming: true), "")
        }
        XCTAssertEqual(SpeechTextNormalizer.assistantReply("正在思考…\n<think>内部推理。</think>结果来了。"), "结果来了。")
        XCTAssertEqual(SpeechTextNormalizer.normalizeForSpeech("正在思考中…\n<think>内部推理。</think>结果来了。"), "结果来了。")
        XCTAssertEqual(SpeechTextNormalizer.assistantReply("先说结果。<think mode=\"deep\"", streaming: true), "先说结果。")
        XCTAssertNil(DesktopCascadedVoiceCallTransport.sanitizedVoiceStatusLine("正在思考…"))
        XCTAssertNil(DesktopCascadedVoiceCallTransport.sanitizedVoiceStatusLine("正在思考 · 分析问题"))
        XCTAssertNil(DesktopCascadedVoiceCallTransport.sanitizedVoiceStatusLine("正在调用 search_web…"))
        XCTAssertNil(DesktopCascadedVoiceCallTransport.sanitizedVoiceStatusLine("calling tool health_summary_read"))
        XCTAssertEqual(DesktopCascadedVoiceCallTransport.sanitizedVoiceStatusLine("正在搜索网页"), "正在搜索网页")
        XCTAssertEqual(DesktopCascadedVoiceCallTransport.sanitizedVoiceStatusLine("在查天气呢"), "在查天气呢")

        let defaults = UserDefaults(suiteName: "amber.voice.check.\(UUID().uuidString)")!
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let backend = CapturingSpeechBackend()
        let player = DesktopSpeechPlayer(settings: settings, backend: backend)
        let session = DesktopVoiceCallSession(speechPlayer: player)
        session.activeStatusLine = "正在思考…"
        XCTAssertTrue(backend.spokenTexts.isEmpty, "Voice status updates must never feed DesktopSpeechPlayer TTS")
    }
}

import Foundation
import Security
import Testing
import UserNotifications
@testable import iosApp

@Suite("Mac Gateway")
struct MacGatewayTests {
    private static let payloadJSON = #"{"v":1,"id":"gw-1","name":"Studio Mac","addrs":["studio.local","192.168.1.20"],"port":47821,"fp":"E1koSGeJkiwpjjeThRw6ApEq2SvdvsQLpfEav0yC6Iw=","s":"secret_-1"}"#

    private static var encodedPayload: String {
        Data(payloadJSON.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    @Test func parsesPairingLinkAndBareValue() throws {
        let link = "  amber://gateway/pair?p=\(Self.encodedPayload)\n"
        let payload = try #require(MacGatewayPairingPayload.parse(link))
        #expect(payload.name == "Studio Mac")
        #expect(payload.addrs == ["studio.local", "192.168.1.20"])
        #expect(payload.port == 47821)
        #expect(payload.s == "secret_-1")
        #expect(MacGatewayPairingPayload.parse(Self.encodedPayload) == payload)
    }

    @Test func rejectsMalformedPayloads() {
        #expect(MacGatewayPairingPayload.parse("") == nil)
        #expect(MacGatewayPairingPayload.parse("amber://gateway/pair?p=not-json") == nil)
        let wrongVersion = Data(Self.payloadJSON.replacingOccurrences(of: #""v":1"#, with: #""v":2"#).utf8).base64EncodedString()
        #expect(MacGatewayPairingPayload.parse(wrongVersion) == nil)
        let noAddress = Data(Self.payloadJSON.replacingOccurrences(of: #"["studio.local","192.168.1.20"]"#, with: "[]").utf8).base64EncodedString()
        #expect(MacGatewayPairingPayload.parse(noAddress) == nil)
    }

    /// Expected value from `openssl x509 -pubkey | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64`,
    /// the same computation `amber-gateway` prints next to the QR code.
    @Test func spkiFingerprintMatchesOpenSSL() throws {
        let derBase64 = "MIIBDDCBtAIJAMN/Mwv8flerMAoGCCqGSM49BAMCMA8xDTALBgNVBAMMBHRlc3QwHhcNMjYwOTI3MDgxNTQyWhcNMzYwOTI0MDgxNTQyWjAPMQ0wCwYDVQQDDAR0ZXN0MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEtTyzbJf2Lqbe6fzit0tZ0xqhGOURe8QYdiII4wJoCeGsc8IoQlZmHNwODZnE794HYpLN7JYkX3LI6cTzsqwewzAKBggqhkjOPQQDAgNHADBEAiA/beSwfzzuB7jNcmn8goG4gV0HW5GxSHluQ81VTdrRqgIgWx8s9aOv82hBH0+QqudgrUnE89gAGA/lm4bsOaFQ9EE="
        let der = try #require(Data(base64Encoded: derBase64))
        let certificate = try #require(SecCertificateCreateWithData(nil, der as CFData))
        #expect(MacGatewayPinningDelegate.spkiFingerprint(of: certificate) == "E1koSGeJkiwpjjeThRw6ApEq2SvdvsQLpfEav0yC6Iw=")
    }

    @Test func statusDecodesAmberPendingApproval() throws {
        let json = #"""
        {"gateway":{"id":"g","name":"Mac"},"device":{"id":"d","name":"iPhone","pushRegistered":true},"serverTime":1800000000,
         "sessions":[
          {"key":"amber:r1","agent":"amber","subject":"每日汇总","origin":"headless","state":"waiting","waitReason":"permission","abnormal":false,"monitored":true,"updatedAt":1800000000,
           "pendingApproval":{"toolCallId":"c1","tool":"workspace_file_write","detail":"path a.txt","highRisk":false}},
          {"key":"claude:s","agent":"claude","subject":"p","origin":"interactive","state":"running","abnormal":false,"monitored":true,"updatedAt":1800000000}
         ]}
        """#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let status = try decoder.decode(MacGatewayStatus.self, from: Data(json.utf8))
        #expect(status.sessions[0].pendingApproval?.toolCallId == "c1")
        #expect(status.sessions[0].pendingApproval?.highRisk == false)
        #expect(status.sessions[1].pendingApproval == nil, "older gateways and agent sessions omit the field")
        #expect(status.sessions[0].isOpen && status.sessions[1].isOpen)
        #expect(status.sessions[1].displayTitle == "p", "no summary falls back to the directory name")
        var named = status.sessions[1]
        named.summary = "在 amber-macos 实现定时任务"
        named.state = "stopped"
        #expect(named.displayTitle == "在 amber-macos 实现定时任务")
        #expect(!named.isOpen, "ended tasks get no push switch")
    }

    /// A phone updated before its Mac must keep the boundary: an unknown risk is not an ordinary call.
    @Test func missingHighRiskDecodesAsHighRiskInStatusAndBoard() throws {
        let statusJSON = #"""
        {"gateway":{"id":"g","name":"Mac"},"device":{"id":"d","name":"iPhone","pushRegistered":true},"serverTime":1800000000,
         "sessions":[{"key":"amber:r1","agent":"amber","subject":"每日汇总","origin":"headless","state":"waiting","waitReason":"permission","abnormal":false,"monitored":true,"updatedAt":1800000000,
                     "pendingApproval":{"toolCallId":"c1","tool":"workspace_file_write"}}]}
        """#
        let boardJSON = #"[{"id":"run:A","kind":"run","column":"needsYou","title":"每日汇总","detail":"等你确认","updatedAt":1800000000,"waitingForReply":false,"failed":false,"approval":{"sessionKey":"amber:r1","toolCallId":"c1","tool":"workspace_file_write"}}]"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970

        let status = try decoder.decode(MacGatewayStatus.self, from: Data(statusJSON.utf8))
        #expect(status.sessions[0].pendingApproval?.highRisk == true,
                "a missing highRisk must not offer approve on the phone")

        let board = try decoder.decode([MacGatewayBoardItem].self, from: Data(boardJSON.utf8))
        #expect(board[0].approval?.highRisk == true)
    }

    @Test func approvalNotificationActionsMapToDecisions() {
        let info: [AnyHashable: Any] = ["sessionKey": "amber:run-1", "toolCallId": "c1", "deepLink": "amber://tasks"]
        #expect(MacGatewayApprovalNotification.decision(actionIdentifier: MacGatewayApprovalNotification.approveAction, userInfo: info)
                == .init(sessionKey: "amber:run-1", toolCallId: "c1", allow: true, role: .mac))
        #expect(MacGatewayApprovalNotification.decision(actionIdentifier: MacGatewayApprovalNotification.denyAction, userInfo: info)?.allow == false)
        #expect(MacGatewayApprovalNotification.decision(actionIdentifier: "com.apple.UNNotificationDefaultActionIdentifier", userInfo: info) == nil,
                "tapping the banner opens the app instead")
        #expect(MacGatewayApprovalNotification.decision(actionIdentifier: MacGatewayApprovalNotification.approveAction,
                                                        userInfo: ["sessionKey": "claude:s", "toolCallId": "c1"]) == nil)
        #expect(MacGatewayApprovalNotification.decision(actionIdentifier: MacGatewayApprovalNotification.approveAction,
                                                        userInfo: ["sessionKey": "amber:run-1"]) == nil, "high-risk pushes carry no call id")
        let category = MacGatewayApprovalNotification.categories.first { $0.identifier == MacGatewayApprovalNotification.category }
        #expect(category?.identifier == "amber.gateway.approval")
        #expect(category?.actions.first { $0.identifier == MacGatewayApprovalNotification.approveAction }?.options.contains(.authenticationRequired) == true)
    }

    @Test func cloudApprovalOpensTheForegroundBoardAndOnlyDenialIssuesADecision() {
        let info: [AnyHashable: Any] = ["sessionKey": "amber:run-1", "toolCallId": "c1", "deepLink": "amber://tasks/cloud"]
        for openAction in [MacGatewayApprovalNotification.openCloudApprovalAction,
                           MacGatewayApprovalNotification.approveAction, UNNotificationDefaultActionIdentifier] {
            #expect(MacGatewayApprovalNotification.decision(actionIdentifier: openAction, userInfo: info) == nil)
            #expect(MacGatewayApprovalNotification.openAppURL(actionIdentifier: openAction, userInfo: info)?.absoluteString == "amber://tasks/cloud")
        }
        #expect(MacGatewayApprovalNotification.decision(actionIdentifier: MacGatewayApprovalNotification.denyCloudAction, userInfo: info)
                == .init(sessionKey: "amber:run-1", toolCallId: "c1", allow: false, role: .cloud))
    }

    @Test @MainActor func coldNotificationApprovalsSendToTheirOriginBeforeBoardRefresh() async throws {
        actor Decisions {
            var hosts: [String] = []
            func respond(_ request: URLRequest) throws -> (Data, URLResponse) {
                let url = request.url!
                #expect(url.path == "/v1/amber/decision")
                #expect(request.value(forHTTPHeaderField: "X-Amber-Surface") == "notification")
                hosts.append(url.host!)
                let body = try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any]
                if body?["toolCallId"] as? String == "foreground-only" {
                    let data = Data(#"{"error":"请在 App 前台核对批准","requiresLocalApproval":false}"#.utf8)
                    return (data, HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!)
                }
                return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        let suite = "ApprovalNotification.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacGatewayStore(defaults: defaults)
        let decisions = Decisions()
        for role in [MacGatewayEndpointRole.cloud, .mac] {
            let host = "\(role.rawValue).example"
            let connection = MacGatewayConnection(gatewayId: host, name: host, addrs: [host], port: 443,
                                                  fingerprint: "fp", deviceId: "d", role: role)
            let client = MacGatewayClient(addrs: [host], port: 443, fingerprint: "fp", token: "token") { request, _ in
                try await decisions.respond(request)
            }
            store.configureForTesting(role: role, connection: connection, client: client)
        }
        func respond(_ key: String, action: String = MacGatewayApprovalNotification.denyAction, deepLink: String?) async throws -> Bool {
            var payload: [AnyHashable: Any] = ["sessionKey": key, "toolCallId": "same-call"]
            payload["deepLink"] = deepLink
            let decision = try #require(MacGatewayApprovalNotification.decision(
                actionIdentifier: action, userInfo: payload
            ))
            return await store.decide(sessionKey: decision.sessionKey, toolCallId: decision.toolCallId,
                                      allow: decision.allow, source: .notification, role: decision.role, refreshAfterDecision: false)
        }
        let sharedKey = "amber:0671c7f6-58ad-48b0-bcfb-328b6a043389"
        #expect(try await respond(sharedKey, action: MacGatewayApprovalNotification.denyCloudAction, deepLink: "amber://tasks/cloud"))
        #expect(try await respond(sharedKey, action: MacGatewayApprovalNotification.approveAction, deepLink: "amber://settings/mac-gateway"))
        #expect(try await respond("amber:wi:work:1:approval-1", deepLink: nil))
        #expect(try await !respond(sharedKey, deepLink: nil))
        store.mac.client = nil
        #expect(try await !respond(sharedKey, deepLink: "amber://settings/mac-gateway"))
        #expect(store.notice?.isError == true)
        #expect(await decisions.hosts == ["cloud.example", "mac.example", "cloud.example"])
        let accepted = await store.decide(sessionKey: sharedKey, toolCallId: "foreground-only", allow: true,
                                          source: .notification, role: .cloud, refreshAfterDecision: false)
        #expect(!accepted)
        #expect(store.notice?.text == "请在 App 前台核对批准")
        #expect(!store.wasRejectedAsLocalOnly(sessionKey: sharedKey, toolCallId: "foreground-only"))
    }

    @Test @MainActor func restoresPersistedPairingWhenKeychainBecomesReadableAfterColdLaunch() throws {
        let suite = "ApprovalRestoration.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = MacGatewayConnection(gatewayId: "cloud", name: "cloud", addrs: ["localhost"], port: 443,
                                         fingerprint: "fp", deviceId: "d", role: .cloud)
        defaults.set(try JSONEncoder().encode(saved), forKey: MacGatewayEndpointRole.cloud.connectionStorageKey)
        let store = MacGatewayStore(defaults: defaults, loadToken: { key in
            key == MacGatewayEndpointRole.cloud.tokenStorageKey && UserDefaults(suiteName: suite)!.bool(forKey: "unlocked")
                ? "token" : nil
        })
        #expect(store.client == nil)
        defaults.set(true, forKey: "unlocked")
        store.restorePairingIfNeeded()
        #expect(store.connection == saved)
        #expect(store.client != nil)
    }

    @Test func scheduleDraftSendsOnlyNamePromptAndTime() throws {
        var draft = MacGatewayScheduleDraft()
        #expect(!draft.isComplete)
        draft.name = "周报"; draft.prompt = "写周报"
        draft.rule = .weekly; draft.weekdays = [6, 2]
        draft.time = try #require(Calendar.current.date(bySettingHour: 17, minute: 30, second: 0, of: Date()))
        #expect(draft.isComplete)
        let body = draft.body
        #expect(body["rule"] as? String == "weekly")
        #expect(body["hour"] as? Int == 17 && body["minute"] as? Int == 30)
        #expect(body["weekdays"] as? [Int] == [2, 6])
        #expect(Set(body.keys) == ["name", "prompt", "rule", "hour", "minute", "weekdays"], "no approval fields leave the phone")
        draft.weekdays = []
        #expect(!draft.isComplete)
        draft.rule = .interval
        #expect(draft.body["intervalMinutes"] as? Int == 60 && draft.body["hour"] == nil)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let list = try decoder.decode([MacGatewaySchedule].self, from: Data(#"[{"id":"s1","name":"清理","rule":"每天 03:00","enabled":true,"running":false,"autoApprovesHighRisk":true}]"#.utf8))
        #expect(list.first?.autoApprovesHighRisk == true && list.first?.nextRunAt == nil)
    }

    @Test func tasksDeepLinkRoundTripsAndLegacyPushLinkLandsOnBoard() throws {
        let url = try #require(URL(string: "amber://tasks"))
        #expect(IOSAppDeepLink.parse(url) == .macTasks)
        #expect(IOSAppDeepLink.url(for: .macTasks) == url)
        // Gateway pushes still carry the Settings link; it opens the board now.
        let legacy = try #require(URL(string: "amber://settings/mac-gateway"))
        #expect(IOSAppDeepLink.parse(legacy) == .macTasks)
        for text in ["amber://tasks/x", "amber://tasks?x=1"] {
            let other = try #require(URL(string: text))
            #expect(IOSAppDeepLink.parse(other) == nil, "\(text)")
        }
    }

    private static let boardJSON = #"""
    {"status":200,"board":[
     {"id":"run:A","kind":"run","column":"needsYou","title":"每日汇总","detail":"等你确认 · workspace_file_write","updatedAt":1800000000,"scheduleId":"A","conversationId":"C","waitingForReply":false,"failed":false,
      "approval":{"sessionKey":"amber:r1","toolCallId":"c1","tool":"workspace_file_write","detail":"path a.txt","highRisk":false}},
     {"id":"session:claude:s1","kind":"agentSession","column":"running","title":"重构看板","detail":"Claude Code · 运行中","updatedAt":1800000100,"waitingForReply":false,"failed":false},
     {"id":"schedule:B","kind":"schedule","column":"scheduled","title":"清理","detail":"每天 03:00","updatedAt":1800003600,"scheduleId":"B","nextRunAt":1800003600,"waitingForReply":false,"failed":false},
     {"id":"done:R","kind":"run","column":"done","title":"清理","detail":"删了 3 个文件","updatedAt":1799990000,"scheduleId":"B","waitingForReply":false,"failed":true}
    ]}
    """#

    private static func decodeBoard() throws -> [MacGatewayBoardItem] {
        struct Response: Decodable { var board: [MacGatewayBoardItem] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(Response.self, from: Data(boardJSON.utf8)).board
    }

    @Test func boardDecodesGatewayItems() throws {
        let board = try Self.decodeBoard()
        #expect(board.map(\.column) == [.needsYou, .running, .scheduled, .done])
        #expect(board[0].approval?.sessionKey == "amber:r1" && board[0].approval?.highRisk == false)
        #expect(board[1].sessionKey == "claude:s1" && board[0].sessionKey == nil)
        #expect(board[2].nextRunAt == Date(timeIntervalSince1970: 1_800_003_600))
        #expect(board[3].failed && board[3].approval == nil)
    }

    @Test func boardLayoutKeepsMacOrderSkipsEmptyGroupsAndAddsDisabledSchedules() throws {
        var board = try Self.decodeBoard()
        var running = board[1]
        running.id = "run:amber-live"
        running.kind = .run
        board.append(running)
        let schedule = MacGatewaySchedule(id: "B", name: "清理", rule: "每天 03:00", enabled: true, running: false,
                                          autoApprovesHighRisk: false)
        var off = schedule
        off.id = "D"; off.name = "周报"; off.enabled = false
        let groups = MacTasksBoardLayout.groups(items: board, schedules: [schedule, off])
        #expect(groups.map(\.column) == [.needsYou, .running, .scheduled, .done])
        #expect(groups[1].rows.map(\.id) == ["run:amber-live"])
        #expect(groups[2].rows.map(\.id) == ["schedule:B", "schedule-off:D"])
        #expect(groups[2].rows.allSatisfy { $0.showsScheduleControls })
        #expect(!groups[0].rows[0].showsScheduleControls, "runs get no run-now/enable controls")
        #expect(groups[3].rows[0].icon == "exclamationmark.triangle")

        // Just switched on, before the board lists it: shown once, not dropped.
        var justOn = off
        justOn.enabled = true
        let pending = MacTasksBoardLayout.groups(items: board, schedules: [schedule, justOn])
        #expect(pending[2].rows.map(\.id) == ["schedule:B", "schedule-off:D"])
        // Just switched off while the board still lists it: not duplicated.
        var justOff = schedule
        justOff.enabled = false
        #expect(MacTasksBoardLayout.groups(items: board, schedules: [justOff])[2].rows.map(\.id) == ["schedule:B"])

        let onlyRunning = MacTasksBoardLayout.groups(items: board.filter { $0.column == .running }, schedules: nil)
        #expect(onlyRunning.map(\.column) == [.running], "empty groups are not shown")
    }

    @Test @MainActor func fallbackBoardGroupsGatewaySessionsWithoutAmber() throws {
        let json = #"""
        {"gateway":{"id":"g","name":"Mac"},"device":{"id":"d","name":"iPhone","pushRegistered":true},"serverTime":1800000000,
         "sessions":[
          {"key":"amber:r1","agent":"amber","subject":"每日汇总","origin":"headless","state":"waiting","abnormal":false,"monitored":true,"updatedAt":1800000000},
          {"key":"amber:r2","agent":"amber","subject":"清理","origin":"headless","state":"waiting","waitReason":"permission","abnormal":false,"monitored":true,"updatedAt":1799999000,
           "pendingApproval":{"toolCallId":"c9","tool":"shell_run","highRisk":true}},
          {"key":"codex:a","agent":"codex","subject":"p","summary":"修 bug","origin":"interactive","state":"stopped","abnormal":true,"monitored":true,"updatedAt":1800000000},
          {"key":"claude:b","agent":"claude","subject":"q","origin":"interactive","state":"waiting","waitReason":"input","abnormal":false,"monitored":true,"updatedAt":1800000050},
          {"key":"claude:c","agent":"claude","subject":"r","summary":"跑测试","origin":"interactive","state":"stalled","abnormal":false,"monitored":true,"updatedAt":1800000010},
          {"key":"claude:e","agent":"claude","subject":"arquiel","origin":"host","host":"Synara","state":"stopped","abnormal":false,"monitored":true,"updatedAt":1800000060}
         ]}
        """#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let status = try decoder.decode(MacGatewayStatus.self, from: Data(json.utf8))
        let board = MacGatewayStore.fallbackBoard(sessions: status.sessions)
        #expect(status.sessions.count == 6, "legacy monitoring payloads remain decodable")
        #expect(board.map(\.id) == ["run:amber:r2"], "only actionable Amber approvals survive status fallback")
        let item = try #require(board.first)
        #expect(item.column == .needsYou && !item.waitingForReply && item.kind == .run)
        #expect(item.approval == .init(sessionKey: "amber:r2", toolCallId: "c9", tool: "shell_run", detail: nil, highRisk: true))
        #expect(MacGatewayStore.fallbackBoard(sessions: status.sessions.filter { $0.agent != "amber" }).isEmpty)
    }

    @Test @MainActor func legacyExternalSessionsDoNotLightUpBoardOrHome() async throws {
        let suite = "ExternalBoard.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacGatewayStore(defaults: defaults)
        let external = #"""
        {"board":[
          {"id":"session:codex:1","kind":"agentSession","column":"needsYou","title":"wo-jeu","detail":"Codex · 等你回复","updatedAt":1800000000,"waitingForReply":true,"failed":false},
          {"id":"ext:codex:1","kind":"agentSession","column":"needsYou","title":"wo-jeu","detail":"turnEnd","updatedAt":1800000000,"waitingForReply":true,"failed":false},
          {"id":"session:claude:2","kind":"agentSession","column":"running","title":"Claude Code","detail":"running","updatedAt":1800000001,"waitingForReply":false,"failed":false}
        ]}
        """#
        func refresh(_ json: String, role: MacGatewayEndpointRole) async {
            let client = MacGatewayClient(addrs: ["fixture.invalid"], port: 443, fingerprint: "fixture", token: "fixture",
                transport: { request, _ in
                    (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                })
            store.configureForTesting(role: role, connection: .init(gatewayId: role.rawValue, name: "Gateway",
                addrs: ["fixture.invalid"], port: 443, fingerprint: "fixture", deviceId: "d"), client: client)
            await store.slot(for: role).refreshBoard()
        }
        await refresh(external, role: .cloud)
        await refresh(external, role: .mac)
        #expect(store.boardItems.isEmpty && store.mac.boardItems.isEmpty)
        #expect(store.activeBoardSlots.isEmpty && store.needsYouCount == 0)
        let legacy = try Self.decodeBoard()
        #expect(HomeMacTaskRef(legacy[1], role: .mac) == nil)
        #expect(MacTasksBoardLayout.groups(items: [legacy[1]], schedules: nil).isEmpty)
        await refresh(Self.boardJSON, role: .mac)
        #expect(store.mac.boardItems.map(\.id) == ["run:A", "schedule:B", "done:R"])
        #expect(store.activeBoardSlots.map(\.endpointRole) == [.mac] && store.needsYouCount == 1)
        let home = store.mac.needsYouItems.compactMap { HomeMacTaskRef($0, role: .mac) }
        #expect(home.map(\.id) == ["run:A"])
    }

    @Test func gatewayPairDeepLinkRoundTrips() throws {
        let url = try #require(URL(string: "amber-test://gateway/pair?p=\(Self.encodedPayload)"))
        let destination = try #require(IOSAppDeepLink.parse(url, expectedScheme: "amber-test"))
        #expect(destination == .gatewayPair(payload: Self.encodedPayload))
        let rebuilt = try #require(IOSAppDeepLink.url(for: destination, scheme: "amber-test"))
        #expect(IOSAppDeepLink.parse(rebuilt, expectedScheme: "amber-test") == destination)
    }

    @Test func gatewayPairDeepLinkRejectsExtraOrUnsafeQuery() throws {
        for text in [
            "amber-test://gateway/pair",
            "amber-test://gateway/pair?p=abc&x=1",
            "amber-test://gateway/pair?q=abc",
            "amber-test://gateway/pair?p=a%2Fb",
            "amber-test://gateway/other?p=abc",
        ] {
            #expect(IOSAppDeepLink.parse(try #require(URL(string: text)), expectedScheme: "amber-test") == nil, "\(text)")
        }
    }

    @Test @MainActor func c3AndC5ApprovalContractBlocksHighRiskApproveAndDefaultsMissingHighRiskToTrue() async throws {
        // C5: missing `highRisk` field in JSON defaults to `true` (fail-closed)
        let missingHighRiskJSON = #"{"sessionKey":"amber:r1","toolCallId":"c1","tool":"shell_run"}"#
        let decoded = try JSONDecoder().decode(MacGatewayBoardItem.Approval.self, from: Data(missingHighRiskJSON.utf8))
        #expect(decoded.highRisk == true)

        // C5: push notification decision blocks `approveAction` if `highRisk == true` in userInfo, while still allowing `denyAction`
        let riskyPushInfo: [AnyHashable: Any] = [
            "sessionKey": "amber:r1",
            "toolCallId": "c1",
            "highRisk": true
        ]
        #expect(MacGatewayApprovalNotification.decision(
            actionIdentifier: MacGatewayApprovalNotification.approveAction,
            userInfo: riskyPushInfo
        ) == nil)
        #expect(MacGatewayApprovalNotification.decision(
            actionIdentifier: MacGatewayApprovalNotification.denyAction,
            userInfo: riskyPushInfo
        )?.allow == false)
    }

    @Test @MainActor func staleApprovalClaimNeverAffectsNewRunOrMismatchedRequestId() async {
        let session = ChatRunApprovalSession()
        let prompt = ChatToolApprovalPrompt.ish(
            IshHandoffToolApprovalRequest(
                id: "req-run-1",
                mode: .embeddedExecute,
                commandPreview: "ls -la",
                filename: "cmd.sh",
                reason: "终端命令需要确认",
                runId: "run-1"
            )
        )
        let waitTask = Task { @MainActor in
            await session.wait(for: prompt)
        }
        await Task.yield()
        #expect(session.hasPendingApproval)

        // Stale requestId or mismatched runId must not claim the active waiter
        #expect(session.claim(category: .ish, requestId: "req-stale", runId: "run-1") == nil)
        #expect(session.claim(category: .ish, requestId: "req-run-1", runId: "run-2") == nil)
        #expect(session.hasPendingApproval)

        // Matching runId and requestId claims and resolves cleanly
        let claimed = session.claim(category: .ish, requestId: "req-run-1", runId: "run-1")
        #expect(claimed != nil)
        claimed?.waiter.resume(returning: .deny)
        let decision = await waitTask.value
        if case .deny = decision {
            // expected
        } else {
            Issue.record("Expected .deny, got \(String(describing: decision))")
        }
        #expect(!session.hasPendingApproval)
    }

    @Test @MainActor func unifiedBoardKeepsDistinctRunsWithSameTitleAndMergesOnlyScheduleIdentity() async throws {
        let suite = "UnifiedBoardIdentity.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let board = #"{"board":[{"id":"run:A","kind":"run","column":"running","title":"同名任务","detail":"执行 A","updatedAt":1800000000,"scheduleId":"schedule-one","waitingForReply":false,"failed":false},{"id":"run:B","kind":"run","column":"needsYou","title":"同名任务","detail":"待回复","updatedAt":1800000001,"waitingForReply":true,"failed":false},{"id":"schedule:schedule-one","kind":"schedule","column":"scheduled","title":"同名任务","detail":"每日","updatedAt":1800000000,"scheduleId":"schedule-one","waitingForReply":false,"failed":false}]}"#
        let schedules = #"{"schedules":[{"id":"schedule-one","name":"同名任务","rule":"每日","enabled":true,"running":false,"autoApprovesHighRisk":false}]}"#
        let client = MacGatewayClient(addrs: ["fixture.invalid"], port: 443, fingerprint: "fixture", token: "fixture",
            transport: { request, _ in
                let url = request.url!
                let json = url.path.hasSuffix("/board") ? board : schedules
                return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
        let gateway = MacGatewayStore(defaults: defaults)
        gateway.configureForTesting(connection: .init(gatewayId: "g", name: "Mac", addrs: ["fixture.invalid"],
            port: 443, fingerprint: "fixture", deviceId: "d"), client: client)
        await gateway.refreshBoard()
        await gateway.refreshSchedules()
        let tasks = IOSAdvancedTaskStore(userDefaults: defaults)
        let activity = IOSSubAgentActivityStore(tasks: tasks, defaults: defaults, loadRuns: { [] })
        let wake = IOSWakeTaskStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(suite))
        let groups = AmberUnifiedTaskBuilder.buildTasks(gateway: gateway, subAgentStore: activity,
            taskStore: tasks, wakeStore: wake, hubStore: AmberHubStore(defaults: defaults))
        #expect(groups.running.map(\.id) == ["board:run:A"])
        #expect(groups.needsAttention.map(\.id) == ["board:run:B"])
        #expect(groups.scheduled.map(\.id) == ["schedule:schedule-one"])
        #expect(groups.activeCount == 2)

        let boardOnly = MacGatewayStore(defaults: defaults)
        boardOnly.configureForTesting(connection: .init(gatewayId: "g", name: "Mac", addrs: ["fixture.invalid"],
            port: 443, fingerprint: "fixture", deviceId: "d"), client: client)
        await boardOnly.refreshBoard()
        let fallback = AmberUnifiedTaskBuilder.buildTasks(gateway: boardOnly, subAgentStore: activity,
            taskStore: tasks, wakeStore: wake, hubStore: AmberHubStore(defaults: defaults))
        #expect(fallback.scheduled.map(\.id) == ["board:schedule:schedule-one"],
                "a board schedule stays visible until the same schedule owner has been fetched")
        #expect(fallback.running.count == 1 && fallback.needsAttention.count == 1)
    }

    @Test func cloudTaskRequestEncodesStrictContractFieldsAndValidates() throws {
        let req = MacGatewayCloudTaskRequest(
            requestId: "550e8400-e29b-41d4-a716-446655440000",
            text: "整理发布检查项\n附带详细说明",
            agentId: "",
            title: "   "
        )
        #expect(req.agentId == "main")
        #expect(req.title == "整理发布检查项")
        #expect(req.validationError == nil)

        let data = try JSONEncoder().encode(req)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["requestId", "agentId", "title", "text"], "unknown JSON fields would be rejected with HTTP 400")

        let emptyText = MacGatewayCloudTaskRequest(requestId: "req-1", text: "   ")
        #expect(emptyText.validationError != nil)
        #expect(emptyText.title == "云端任务")

        let badRequestId = MacGatewayCloudTaskRequest(requestId: "bad id with spaces", text: "ok")
        #expect(badRequestId.validationError != nil)
    }

    @Test @MainActor func cloudTaskStorePersistsRequestRetriesSameIdPollsResultAndCancels() async throws {
        let suiteName = "MacGatewayCloudTaskTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        actor MockServer {
            var seenRequests: [(host: String, method: String, path: String, auth: String?, body: String?)] = []
            var failSubmitOnce = true
            var returnConflictOnNextSubmit = false
            var isCompleted = false

            func handle(_ request: URLRequest) throws -> (Data, URLResponse) {
                let url = request.url!
                let host = url.host ?? ""
                let method = request.httpMethod ?? "GET"
                let path = url.path
                let auth = request.value(forHTTPHeaderField: "Authorization")
                let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                seenRequests.append((host, method, path, auth, body))

                if host == "unreachable.local" {
                    throw URLError(.cannotConnectToHost)
                }

                func respond(_ status: Int, _ json: String) -> (Data, URLResponse) {
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: status,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    return (Data(json.utf8), response)
                }

                switch (method, path) {
                case ("GET", "/v2/agents"):
                    return respond(200, #"{"agents":[{"id":"main","name":"Amber","memoryPolicy":"SHARED","tags":[],"revision":1},{"id":"research","name":"研究助手","memoryPolicy":"HUB_ISOLATED","tags":["research"],"revision":2}]}"#)
                case ("GET", "/v2/agents/main/activity"):
                    return respond(200, #"{"agentId":"main","activities":[{"taskId":"work:opaque-1","label":"正在检索资料","phase":"PROGRESS","updatedAtMs":1793500001000}],"workItems":[{"id":"work:opaque-1","agentId":"main","title":"整理发布检查项","state":"WORKING","progress":"正在检索资料","updatedAtMs":1793500001000}]}"#)
                case ("GET", "/v2/timeline"):
                    return respond(200, #"{"items":[{"id":"msg-1","role":"user","agentId":"main","text":"整理发布检查项"},{"id":"msg-2","role":"assistant","agentId":"main","text":"已为您启动后台任务。"}],"nextCursor":"msg-1"}"#)
                case ("POST", "/v2/work-items"):
                    if returnConflictOnNextSubmit {
                        returnConflictOnNextSubmit = false
                        return respond(409, #"{"error":"requestId 已用于不同任务"}"#)
                    }
                    if failSubmitOnce {
                        failSubmitOnce = false
                        return respond(500, #"{"error":"存储繁忙"}"#)
                    }
                    let count = seenRequests.filter { $0.path == "/v2/work-items" && $0.host == "cloud.example" }.count
                    let replayed = count > 2
                    let status = replayed ? 200 : 202
                    return respond(status, """
                    {"workItem":{"id":"work:opaque-1","agentId":"research","title":"整理发布检查项","state":"WORKING","progress":"正在检索资料","updatedAtMs":1793500000000},"replayed":\(replayed)}
                    """)
                case ("GET", "/v2/work-items/work:opaque-1"):
                    if isCompleted {
                        return respond(200, #"""
                        {"workItem":{"id":"work:opaque-1","agentId":"research","title":"整理发布检查项","state":"COMPLETED","updatedAtMs":1793500005000},"brief":"根据以下资料列出三项发布检查","sessionArchived":true,"resultMarkdown":"# Settlement Report · work:opaque-1\n\n## Summary\n模型结果\n```json\n{\"answer\":42}\n```"}
                        """#)
                    }
                    return respond(200, #"""
                    {"workItem":{"id":"work:opaque-1","agentId":"research","title":"整理发布检查项","state":"WORKING","progress":"正在检索资料","updatedAtMs":1793500001000},"brief":"根据以下资料列出三项发布检查","sessionArchived":false}
                    """#)
                case ("POST", "/v2/work-items/work:opaque-1/cancel"):
                    return respond(200, #"""
                    {"workItem":{"id":"work:opaque-1","agentId":"research","title":"整理发布检查项","state":"CANCELLED","updatedAtMs":1793500006000},"brief":"根据以下资料列出三项发布检查","sessionArchived":true}
                    """#)
                default:
                    return respond(404, #"{"error":"not found"}"#)
                }
            }

            func markCompleted() {
                isCompleted = true
            }
        }

        let server = MockServer()
        let client = MacGatewayClient(
            addrs: ["unreachable.local", "cloud.example"],
            port: 443,
            fingerprint: "fp",
            token: "paired-token-1",
            transport: { request, _ in
                try await server.handle(request)
            }
        )
        let connection = MacGatewayConnection(
            gatewayId: "gw-cloud",
            name: "Amber Cloud",
            addrs: ["unreachable.local", "cloud.example"],
            port: 443,
            fingerprint: "fp",
            deviceId: "device-1"
        )
        let store = MacGatewayStore(defaults: defaults)
        store.configureForTesting(connection: connection, client: client)

        // 1. Load agents & main activity snapshot + timeline projection
        await store.refreshCloudAgents()
        #expect(store.cloudAgents.map(\.id) == ["main", "research"])
        #expect(store.agentDisplayName(for: "research") == "研究助手")
        #expect(store.cloudAgentActivities["main"]?.activities.first?.label == "正在检索资料")
        #expect(store.cloudAgentActivities["main"]?.activities.first?.phase == .progress)
        let timelinePage = try await client.timeline(limit: 20)
        #expect(timelinePage.items.count == 2)
        #expect(timelinePage.nextCursor == "msg-1")

        // 2. First submit fails with HTTP 500; request is persisted before send with workItemId == nil
        let taskRequest = MacGatewayCloudTaskRequest(
            requestId: "req-fixed-1",
            text: "根据以下资料列出三项发布检查",
            agentId: "research",
            title: "整理发布检查项"
        )
        let firstAttempt = await store.submitCloudTask(taskRequest)
        if case .failure(let error) = firstAttempt {
            #expect(error as? MacGatewayError == .server("存储繁忙"))
        } else {
            Issue.record("Expected failure on first attempt")
        }
        #expect(store.cloudTasks.count == 1)
        #expect(store.cloudTasks[0].requestId == "req-fixed-1")
        #expect(store.cloudTasks[0].needsSubmissionRetry)

        // 3. Retry uses the exact same requestId and payload, succeeds with 202, and saves workItem.id
        let suiteHub = AmberHubStore(defaults: defaults)
        let tasks = IOSAdvancedTaskStore(userDefaults: defaults)
        let activity = IOSSubAgentActivityStore(tasks: tasks, defaults: defaults, loadRuns: { [] })
        var followups: [AmberUnifiedTaskItem] = []
        var dismissals = 0
        let panel = AmberDuetTaskCenterCard(gateway: store, subAgentStore: activity, hubStore: suiteHub,
            onOpenFullTaskBoard: {}, onFollowupTask: { followups.append($0) },
            onDismissPanel: { dismissals += 1 })
        let item = AmberUnifiedTaskItem(id: "cloud:req-fixed-1", title: taskRequest.title,
            subtitle: "", statusText: "提交未完成", phase: .needsAttention, ownership: .delegated,
            source: .cloudTask("req-fixed-1"))
        await panel.handleQuickDecision(.init(title: "重试", kind: .retry), for: item)
        #expect(followups.isEmpty, "retry must replay the owner request rather than fill the chat composer")
        #expect(dismissals == 0, "keep the retry result/error visible in the panel")
        let acceptedRecord = try #require(store.cloudTasks.first)
        store.stopCloudTaskPolling()
        #expect(acceptedRecord.workItemId == "work:opaque-1")
        #expect(acceptedRecord.state == .working)
        #expect(acceptedRecord.effectiveWorkItem?.progress == "正在检索资料")

        let seen = await server.seenRequests
        let submitBodies = seen.filter { $0.path == "/v2/work-items" }.compactMap(\.body)
        #expect(submitBodies.count >= 2)
        #expect(Set(submitBodies).count == 1, "address fallback and retry must send identical requestId and JSON body")
        #expect(seen.allSatisfy { $0.auth == "Bearer paired-token-1" })
        await panel.handleQuickDecision(.init(title: "调整方向", kind: .adjustDirection,
            followupInstruction: "带入这条任务"), for: item)
        #expect(followups.count == 1 && followups.first?.actionTitle == "带入这条任务",
                "ordinary followup keeps its independent composer action")

        // 4. Refresh transitions to COMPLETED and preserves Markdown/code/JSON in resultMarkdown
        await server.markCompleted()
        await store.refreshCloudTask(workItemId: "work:opaque-1")
        let completedRecord = try #require(store.cloudTasks.first)
        #expect(completedRecord.state == .completed)
        #expect(completedRecord.isTerminal)
        #expect(completedRecord.detail?.resultMarkdown?.contains("```json\n{\"answer\":42}\n```") == true)

        // 5. Cancel endpoint decodes CANCELLED terminal state
        await store.cancelCloudTask(workItemId: "work:opaque-1")
        #expect(store.cloudTasks.first?.state == .cancelled)
        #expect(store.cloudTasks.first?.isTerminal == true)

        // 6. 409 conflict maps to MacGatewayError.conflict
        await {
            do {
                // Trigger 409 directly on client
                let conflictClient = MacGatewayClient(
                    addrs: ["cloud.example"],
                    port: 443,
                    fingerprint: "fp",
                    token: "paired-token-1",
                    transport: { req, _ in
                        let resp = HTTPURLResponse(url: req.url!, statusCode: 409, httpVersion: "HTTP/1.1", headerFields: nil)!
                        return (Data(#"{"error":"requestId 已用于不同任务"}"#.utf8), resp)
                    }
                )
                _ = try await conflictClient.submitTask(taskRequest)
                Issue.record("Expected 409 conflict")
            } catch {
                #expect(error as? MacGatewayError == .conflict("requestId 已用于不同任务"))
            }
        }()

        // 7. Re-pairing with a new deviceId clears old device's persisted tasks
        let newConnection = MacGatewayConnection(
            gatewayId: "gw-cloud",
            name: "Amber Cloud",
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp",
            deviceId: "device-2"
        )
        store.configureForTesting(connection: newConnection, client: client)
        #expect(store.cloudTasks.isEmpty, "re-pairing produces a new deviceId and must not reuse old device records")
    }

    @Test @MainActor func cloudTaskMergeRejectsOlderSnapshotsAndNonTerminalAfterTerminalInGetAndCancelRace() async throws {
        let suiteName = "MacGatewayCloudTaskTests.P207.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        actor RaceTaskServer {
            var getDetailJSON: String = #"""
            {"workItem":{"id":"work:race-1","agentId":"main","title":"竞态任务","state":"WORKING","progress":"运行中","updatedAtMs":1793500001000},"brief":"合成简报","sessionArchived":false}
            """#
            var cancelDetailJSON: String = #"""
            {"workItem":{"id":"work:race-1","agentId":"main","title":"竞态任务","state":"CANCELLED","updatedAtMs":1793500003000},"brief":"合成简报","sessionArchived":true}
            """#

            func setGetDetailJSON(_ json: String) { getDetailJSON = json }
            func setCancelDetailJSON(_ json: String) { cancelDetailJSON = json }

            func handle(_ request: URLRequest) -> (Data, URLResponse) {
                let url = request.url!
                let method = request.httpMethod ?? "GET"
                let path = url.path
                let json: String
                switch (method, path) {
                case ("POST", "/v2/work-items"):
                    json = #"""
                    {"workItem":{"id":"work:race-1","agentId":"main","title":"竞态任务","state":"WORKING","progress":"刚启动","updatedAtMs":1793500002000},"replayed":false}
                    """#
                case ("GET", "/v2/work-items/work:race-1"):
                    json = getDetailJSON
                case ("POST", "/v2/work-items/work:race-1/cancel"):
                    json = cancelDetailJSON
                default:
                    json = #"{"error":"not found"}"#
                }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(json.utf8), resp)
            }
        }

        let server = RaceTaskServer()
        let connection = MacGatewayConnection(
            gatewayId: "gw-p207", name: "Amber Cloud", addrs: ["cloud.example"],
            port: 443, fingerprint: "fp", deviceId: "device-p207"
        )
        let client = MacGatewayClient(
            addrs: ["cloud.example"], port: 443, fingerprint: "fp", token: "token-p207",
            transport: { req, _ in await server.handle(req) }
        )
        let store = MacGatewayStore(defaults: defaults)
        store.configureForTesting(connection: connection, client: client)

        // 1. Submit receives updatedAtMs = 2000, while the immediate follow-up GET returns a stale snapshot (updatedAtMs = 1000).
        let req = MacGatewayCloudTaskRequest(
            requestId: "00000000-0000-4000-8000-000000000707",
            text: "测试云任务版本与终态收敛",
            agentId: "main",
            title: "竞态任务"
        )
        _ = try await store.submitCloudTask(req).get()
        store.stopCloudTaskPolling()
        #expect(store.cloudTasks.first?.effectiveWorkItem?.updatedAtMs == 1793500002000,
                "Stale GET with older updatedAtMs (1000 < 2000) must not overwrite newer workItem snapshot")
        #expect(store.cloudTasks.first?.effectiveWorkItem?.progress == "刚启动")

        // 2. Cancel settles the task at CANCELLED (updatedAtMs = 3000).
        await store.cancelCloudTask(workItemId: "work:race-1")
        #expect(store.cloudTasks.first?.state == .cancelled)
        #expect(store.cloudTasks.first?.isTerminal == true)

        // 3. A late GET returning non-terminal WORKING (even with updatedAtMs = 4000) must be rejected once terminal is established.
        await server.setGetDetailJSON(#"""
        {"workItem":{"id":"work:race-1","agentId":"main","title":"竞态任务","state":"WORKING","progress":"迟到的运行态","updatedAtMs":1793500004000},"brief":"合成简报","sessionArchived":false}
        """#)
        await store.refreshCloudTask(workItemId: "work:race-1")
        #expect(store.cloudTasks.first?.state == .cancelled, "Non-terminal GET must not regress an already terminal task")
        #expect(store.cloudTasks.first?.isTerminal == true)

        // 4. Authoritative COMPLETED terminal update with newer updatedAtMs (5000) succeeds, and a stale older CANCELLED (3000) is rejected.
        await server.setGetDetailJSON(#"""
        {"workItem":{"id":"work:race-1","agentId":"main","title":"竞态任务","state":"COMPLETED","updatedAtMs":1793500005000},"brief":"合成简报","sessionArchived":true,"resultMarkdown":"最终结果正文"}
        """#)
        await store.refreshCloudTask(workItemId: "work:race-1")
        #expect(store.cloudTasks.first?.state == .completed)
        #expect(store.cloudTasks.first?.detail?.resultMarkdown == "最终结果正文")

        await store.cancelCloudTask(workItemId: "work:race-1")
        #expect(store.cloudTasks.first?.state == .completed, "Older cancel snapshot (3000 < 5000) must not overwrite newer COMPLETED terminal state")
    }

    @Test @MainActor func unpairSerializesWithQueuedPersistenceAndProtectsImmediateRepair() async throws {
        let suiteName = "MacGatewayCloudTaskTests.P208.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let connectionA = MacGatewayConnection(
            gatewayId: "gw-a", name: "Cloud A", addrs: ["a.example"],
            port: 443, fingerprint: "fp-a", deviceId: "device-a"
        )
        let clientA = MacGatewayClient(
            addrs: ["a.example"], port: 443, fingerprint: "fp-a", token: "token-a",
            transport: { req, _ in
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(#"{}"#.utf8), resp)
            }
        )
        let store = MacGatewayStore(defaults: defaults)
        store.configureForTesting(connection: connectionA, client: clientA)

        let taskA = MacGatewayCloudTaskRecord(
            gatewayId: connectionA.gatewayId,
            deviceId: connectionA.deviceId,
            request: MacGatewayCloudTaskRequest(requestId: "req-a", text: "任务 A"),
            workItemId: "work:a",
            workItem: nil,
            detail: nil,
            replayed: false,
            lastError: nil,
            createdAt: Date(),
            updatedAt: Date()
        )
        store.cloudTasks = [taskA]
        let eventA = MacGatewayCloudDialogueEvent(
            seq: 1, id: "evt-a", kind: .userMessage, role: "user",
            text: "连接 A 消息", topicId: "topic-a", workItemId: nil, outcome: nil, soulRevision: nil
        )
        store.ingestCloudDialogueEventsPage(
            MacGatewayCloudDialogueEventsPage(items: [eventA], nextCursor: 1, soulRevision: nil),
            requestedAfter: 0
        )

        // Hold MacGatewayStore.persistenceQueue briefly while queueing an async snapshot from connectionA,
        // then call unpair() on MainActor so unpair() races ahead of the queued write.
        let gate = DispatchSemaphore(value: 0)
        MacGatewayStore.persistenceQueue.async {
            _ = gate.wait(timeout: .now() + 2.0)
        }
        store.persistCloudTasks(forceAsync: true)
        store.persistCloudDialogueState(forceAsync: true)

        await store.unpair()
        gate.signal()
        MacGatewayStore.persistenceQueue.sync {}

        #expect(store.connection == nil)
        #expect(defaults.data(forKey: MacGatewayStore.cloudTasksKey) == nil,
                "Stale queued cloudTasks snapshot from connectionA must not recreate cache after unpair()")
        #expect(defaults.data(forKey: MacGatewayStore.cloudDialogueStateKey) == nil,
                "Stale queued cloudDialogue snapshot from connectionA must not recreate cache after unpair()")

        // Now test immediate re-pair to connectionB while a stale connectionA snapshot and unpair are in the queue.
        store.configureForTesting(connection: connectionA, client: clientA)
        store.cloudTasks = [taskA]
        let gate2 = DispatchSemaphore(value: 0)
        MacGatewayStore.persistenceQueue.async {
            _ = gate2.wait(timeout: .now() + 2.0)
        }
        store.persistCloudTasks(forceAsync: true)
        store.persistCloudDialogueState(forceAsync: true)
        await store.unpair()

        let connectionB = MacGatewayConnection(
            gatewayId: "gw-b", name: "Cloud B", addrs: ["b.example"],
            port: 443, fingerprint: "fp-b", deviceId: "device-b"
        )
        let clientB = MacGatewayClient(
            addrs: ["b.example"], port: 443, fingerprint: "fp-b", token: "token-b",
            transport: { req, _ in
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(#"{}"#.utf8), resp)
            }
        )
        store.configureForTesting(connection: connectionB, client: clientB)
        let taskB = MacGatewayCloudTaskRecord(
            gatewayId: connectionB.gatewayId,
            deviceId: connectionB.deviceId,
            request: MacGatewayCloudTaskRequest(requestId: "req-b", text: "任务 B"),
            workItemId: "work:b",
            workItem: nil,
            detail: nil,
            replayed: false,
            lastError: nil,
            createdAt: Date(),
            updatedAt: Date()
        )
        store.cloudTasks = [taskB]
        store.persistCloudTasks(forceAsync: true)
        store.setCloudMainDialogueSelected(true)
        store.stopCloudDialoguePolling()

        gate2.signal()
        MacGatewayStore.persistenceQueue.sync {}

        let savedTasksData = try #require(defaults.data(forKey: MacGatewayStore.cloudTasksKey))
        let savedTasks = try JSONDecoder().decode([MacGatewayCloudTaskRecord].self, from: savedTasksData)
        #expect(savedTasks.map(\.requestId) == ["req-b"], "Immediate re-pair to connectionB must keep connectionB's tasks without connectionA leakage or unpair erasure")

        let savedDialogueData = try #require(defaults.data(forKey: MacGatewayStore.cloudDialogueStateKey))
        let savedDialogue = try JSONDecoder().decode(MacGatewayCloudDialoguePersistedEnvelope.self, from: savedDialogueData)
        #expect(savedDialogue.gatewayId == "gw-b" && savedDialogue.deviceId == "device-b")
    }

    @Test @MainActor func f1DecideHeadersHonorBiometricVerificationAndIsolateNotifications() async throws {
        final class FakeBiometricAuthenticator: MacGatewayBiometricAuthenticating, @unchecked Sendable {
            var shouldSucceed: Bool
            private(set) var callCount = 0
            var onVerify: (@MainActor () -> Void)?

            init(shouldSucceed: Bool) {
                self.shouldSucceed = shouldSucceed
            }

            func verifyForegroundApproval(reason: String) async -> Bool {
                callCount += 1
                await onVerify?()
                return shouldSucceed
            }
        }

        actor DecisionRecorder {
            var requests: [(headers: [String: String], bodyData: Data?)] = []

            func record(_ request: URLRequest) -> (Data, URLResponse) {
                let url = request.url!
                if url.path == "/v1/amber/decision" {
                    let headers = request.allHTTPHeaderFields ?? [:]
                    requests.append((headers: headers, bodyData: request.httpBody))
                    return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                let empty = url.path == "/v1/status"
                    ? #"{"gateway":{"id":"gw","name":"Cloud"},"device":{"id":"d","name":"iPhone","pushRegistered":true},"serverTime":1800000000,"sessions":[]}"#
                    : (url.path == "/v1/amber/board" ? #"{"board":[]}"# : #"{"schedules":[]}"#)
                return (Data(empty.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }

        let suite = "F1TrustHeaders.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let connection = MacGatewayConnection(
            gatewayId: "gw", name: "Cloud", addrs: ["cloud.example"],
            port: 443, fingerprint: "fp", deviceId: "d"
        )

        // 1) Biometric failure on foregroundApp aborts and sends no decision request or trusted headers.
        let failRecorder = DecisionRecorder()
        let failAuth = FakeBiometricAuthenticator(shouldSucceed: false)
        let failStore = MacGatewayStore(defaults: defaults, biometricAuthenticator: failAuth, isApplicationForeground: { true })
        failStore.configureForTesting(
            connection: connection,
            client: MacGatewayClient(addrs: ["cloud.example"], port: 443, fingerprint: "fp", token: "tok", transport: { req, _ in
                await failRecorder.record(req)
            })
        )
        let rejected = await failStore.decide(sessionKey: "amber:wi:1", toolCallId: "tc-1", allow: true, source: .foregroundApp)
        #expect(!rejected)
        #expect(failAuth.callCount == 1)
        #expect(await failRecorder.requests.isEmpty)

        // 2) Biometric success on foregroundApp sends all three trusted headers + X-Amber-Surface=app.
        let okRecorder = DecisionRecorder()
        let okAuth = FakeBiometricAuthenticator(shouldSucceed: true)
        var isForeground = true
        let okStore = MacGatewayStore(defaults: defaults, biometricAuthenticator: okAuth, isApplicationForeground: { isForeground })
        okStore.configureForTesting(
            connection: connection,
            client: MacGatewayClient(addrs: ["cloud.example"], port: 443, fingerprint: "fp", token: "tok", transport: { req, _ in
                await okRecorder.record(req)
            })
        )
        let approved = await okStore.decide(sessionKey: "amber:wi:1", toolCallId: "tc-2", allow: true, source: .foregroundApp)
        #expect(approved)
        #expect(okAuth.callCount == 1)
        let appReq = try #require(await okRecorder.requests.first)
        #expect(appReq.headers["X-Amber-Surface"] == "app")
        #expect(appReq.headers["X-Amber-Trusted-Foreground"] == "true")
        #expect(appReq.headers["X-Amber-Biometric-Verified"] == "true")

        // 3) Foreground deny sends X-Amber-Surface=app without biometrics or trusted/biometric-verified headers.
        let deniedInApp = await okStore.decide(sessionKey: "amber:wi:1", toolCallId: "tc-3", allow: false, source: .foregroundApp)
        #expect(deniedInApp)
        #expect(okAuth.callCount == 1)
        let denyReq = try #require(await okRecorder.requests.last)
        #expect(denyReq.headers["X-Amber-Surface"] == "app")
        #expect(denyReq.headers["X-Amber-Trusted-Foreground"] == nil)
        #expect(denyReq.headers["X-Amber-Biometric-Verified"] == nil)

        // 4) Notification path never touches biometrics and never attaches trusted headers.
        let notifDenied = await okStore.decide(sessionKey: "amber:wi:1", toolCallId: "tc-4", allow: false, source: .notification)
        #expect(notifDenied)
        #expect(okAuth.callCount == 1)
        let notifReq = try #require(await okRecorder.requests.last)
        #expect(notifReq.headers["X-Amber-Surface"] == "notification")
        #expect(notifReq.headers["X-Amber-Trusted-Foreground"] == nil)
        #expect(notifReq.headers["X-Amber-Biometric-Verified"] == nil)

        // A foreground source label alone cannot authorize a background decision.
        let requestCount = await okRecorder.requests.count
        isForeground = false
        #expect(await !okStore.decide(sessionKey: "amber:wi:1", toolCallId: "tc-inactive", allow: true))
        #expect(okAuth.callCount == 1)
        #expect(await okRecorder.requests.count == requestCount)

        // Authentication can finish after the user leaves the App.
        isForeground = true
        okAuth.onVerify = { isForeground = false }
        #expect(await !okStore.decide(sessionKey: "amber:wi:1", toolCallId: "tc-left-app", allow: true))
        #expect(await okRecorder.requests.count == requestCount)

        // Pairing can also be removed while the biometric prompt is suspended.
        isForeground = true
        okAuth.onVerify = { okStore.client = nil }
        #expect(await !okStore.decide(sessionKey: "amber:wi:1", toolCallId: "tc-unpaired", allow: true))
        #expect(await okRecorder.requests.count == requestCount)

        // 5) High-risk notification approve resolves to opening the App rather than sending a decision.
        let openURL = MacGatewayApprovalNotification.openAppURL(
            actionIdentifier: MacGatewayApprovalNotification.approveAction,
            userInfo: ["sessionKey": "amber:wi:1", "toolCallId": "tc-5", "highRisk": true]
        )
        #expect(openURL?.absoluteString == "amber://tasks/cloud")
    }
}

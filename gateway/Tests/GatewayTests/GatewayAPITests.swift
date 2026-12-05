import CryptoKit
import Foundation
import Testing
@testable import GatewayCore
@testable import GatewayTransport

/// Phone-side client as the apps implement it: trust = SPKI SHA-256 match, never the system trust store.
final class PinnedClient: NSObject, URLSessionDelegate, @unchecked Sendable {
    let fingerprint: String
    lazy var session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)

    init(fingerprint: String) {
        self.fingerprint = fingerprint
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let trust = challenge.protectionSpace.serverTrust,
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              (try? TLSIdentity.spkiFingerprint(of: leaf)) == fingerprint
        else { return completionHandler(.cancelAuthenticationChallenge, nil) }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func call(_ method: String, _ url: URL, token: String? = nil, headers: [String: String] = [:], body: [String: Any]? = nil) async throws -> (Int, [String: Any]) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, response) = try await session.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return ((response as! HTTPURLResponse).statusCode, json)
    }
}

@Suite("gateway HTTPS API (built binary)", .serialized)
final class GatewayAPITests {
    let bin: URL
    let state: URL
    let paths: GatewayPaths
    let port = TestSupport.freePort()
    var daemon: Process?

    init() throws {
        bin = try TestSupport.binary()
        state = try TestSupport.tempDir()
        paths = GatewayPaths(stateDir: state)
        try TestSupport.payload(["port": Int(port)]).write(to: paths.config)
    }

    deinit {
        // Async tests deinit on a cooperative thread without a run loop, where waitUntilExit never returns.
        if let daemon, daemon.isRunning {
            daemon.terminate()
            _ = TestSupport.eventually { !daemon.isRunning }
        }
        try? FileManager.default.removeItem(at: state)
    }

    func startDaemon() throws {
        let p = Process()
        p.executableURL = bin
        p.arguments = ["daemon"]
        p.environment = [GatewayPaths.stateDirEnv: state.path]
        p.standardError = FileHandle.nullDevice
        try p.run()
        daemon = p
        try #require(TestSupport.eventually { FileManager.default.fileExists(atPath: self.paths.socket.path) })
    }

    func pairingPayload() throws -> PairingPayload {
        let r = try TestSupport.run(bin, ["pair", "--json"], stateDir: state)
        try #require(r.status == 0, "pair failed: \(String(decoding: r.stderr, as: UTF8.self))")
        return try #require(PairingPayload.parse(url: String(decoding: r.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    @Test func fingerprintMatchesOpenSSLsSPKIDigest() throws {
        try startDaemon()
        let payload = try pairingPayload()
        let script = """
        /usr/bin/openssl pkcs12 -in '\(paths.tlsIdentity.path)' -nokeys -passin pass:\(TLSIdentity.passphrase) \
        | /usr/bin/openssl x509 -pubkey -noout | /usr/bin/openssl pkey -pubin -outform DER \
        | /usr/bin/openssl dgst -sha256 -binary | /usr/bin/base64
        """
        let r = try TestSupport.run(URL(fileURLWithPath: "/bin/sh"), ["-c", script], stateDir: state)
        #expect(String(decoding: r.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == payload.fp)
        #expect(payload.port == port)
        #expect(payload.addrs.first?.hasSuffix(".local") == true)
    }

    /// Off-LAN the phone fails `.local` instantly and should hit the public address next, not wait out LAN IPs.
    @Test(.enabled(if: !CandidateAddresses.ipv4Addresses().isEmpty, "needs a LAN IPv4 to check the ordering"))
    func publicAddressesFollowLocalNameAndPrecedeLANIPs() throws {
        try startDaemon()
        try TestSupport.payload(["port": Int(port), "publicAddresses": ["gw.example.net"]]).write(to: paths.config)
        let addrs = try pairingPayload().addrs
        let index = try #require(addrs.firstIndex(of: "gw.example.net"))
        #expect(addrs[..<index].allSatisfy { !$0.first!.isNumber })
        #expect(addrs[(index + 1)...].allSatisfy { $0.first!.isNumber })
        #expect(addrs.first?.hasSuffix(".local") == true)
    }

    /// Exposed on the internet, idle sockets must not starve the daemon of file descriptors.
    @Test func idleConnectionsAreCappedAndReleased() async throws {
        try startDaemon()
        let payload = try pairingPayload()
        let client = PinnedClient(fingerprint: payload.fp)
        let status = URL(string: "https://127.0.0.1:\(payload.port)/v1/status")!
        var idle: [Int32] = []
        defer { idle.forEach { close($0) } }
        for _ in 0..<HTTPServer.maxConnections {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                                   sin_port: payload.port.bigEndian, sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
            let connected = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            try #require(connected == 0)
            idle.append(fd)
        }
        try await Task.sleep(for: .milliseconds(300))
        await #expect(throws: (any Error).self) { _ = try await client.call("GET", status) }
        idle.forEach { close($0) }
        idle = []
        var code = 0
        for _ in 0..<30 where code != 401 {
            code = (try? await client.call("GET", status).0) ?? 0
            if code != 401 { try await Task.sleep(for: .milliseconds(100)) }
        }
        #expect(code == 401, "slots are released once the idle sockets close")
    }

    /// Phone → daemon → Amber app socket. A stand-in app answers; without it the daemon says Amber isn't running.
    @Test func amberRequestsAreForwardedToTheAppSocketAndRelayed() async throws {
        try startDaemon()
        let payload = try pairingPayload()
        let client = PinnedClient(fingerprint: payload.fp)
        let base = URL(string: "https://127.0.0.1:\(payload.port)")!
        let (_, paired) = try await client.call("POST", base.appendingPathComponent("v1/pair"),
                                                body: ["secret": payload.s, "platform": "ios", "deviceName": "测试 iPhone"])
        let token = try #require(paired["token"] as? String)
        let decision = base.appendingPathComponent("v1/amber/decision")
        let body: [String: Any] = ["sessionKey": "amber:run-1", "toolCallId": "c1", "allow": true]

        var (code, json) = try await client.call("POST", decision, token: token, body: body)
        #expect(code == 503)
        #expect((json["error"] as? String)?.contains("Amber 未运行") == true)
        #expect(try await client.call("POST", decision, body: body).0 == 401, "unpaired callers never reach the app")
        #expect(try await client.call("POST", decision, token: token, body: ["sessionKey": "claude:x", "toolCallId": "c", "allow": true]).0 == 400)

        let received = Locked<[AmberControl.Request]>([])
        let queue = DispatchQueue(label: "fake-amber")
        let app = UnixSocketServer(path: paths.amberSocket.path, queue: queue) { data in
            guard let request = try? GatewayJSON.decoder().decode(AmberControl.Request.self, from: data) else { return nil }
            received.mutate { $0.append(request) }
            let response: AmberControl.Response = switch request.action {
            case .decide: request.toolCallId == "c1" ? .init(status: 200) : .failure(409, "这次审批已经结束")
            case .listSchedules: .init(status: 200, schedules: [.init(id: "s1", name: "每日汇总", rule: "每天 09:00", enabled: true, running: false,
                                                                       nextRunAt: nil, lastStatus: "completed", lastRunAt: nil, autoApprovesHighRisk: false)])
            case .board: .init(status: 200, board: [.init(id: "b1", kind: .schedule, column: .scheduled, title: "每日汇总", detail: "每天 09:00",
                                                          updatedAt: Date(timeIntervalSince1970: 1_800_000_000))])
            default: .init(status: 200)
            }
            return try? GatewayJSON.encoder().encode(response)
        }
        try app.start()
        defer { app.stop() }

        (code, _) = try await client.call("POST", decision, token: token, body: body)
        #expect(code == 200)
        (code, json) = try await client.call("POST", decision, token: token, body: ["sessionKey": "amber:run-1", "toolCallId": "old", "allow": false])
        #expect(code == 409)
        #expect(json["error"] as? String == "这次审批已经结束")
        (code, json) = try await client.call("GET", base.appendingPathComponent("v1/amber/schedules"), token: token)
        #expect(code == 200)
        #expect(((json["schedules"] as? [[String: Any]])?.first?["name"] as? String) == "每日汇总")
        (code, _) = try await client.call("POST", base.appendingPathComponent("v1/amber/schedules/s1/enabled"), token: token, body: ["enabled": false])
        #expect(code == 200)
        (code, _) = try await client.call("POST", base.appendingPathComponent("v1/amber/schedules"), token: token,
                                          body: ["name": "周报", "prompt": "写周报", "rule": "weekly", "hour": 17, "minute": 0, "weekdays": [6]])
        #expect(code == 200)

        (code, json) = try await client.call("GET", base.appendingPathComponent("v1/amber/board"), token: token)
        #expect(code == 200)
        #expect(((json["board"] as? [[String: Any]])?.first?["column"] as? String) == "scheduled")

        let requests = received.value
        #expect(requests.map(\.action) == [.decide, .decide, .listSchedules, .setScheduleEnabled, .createSchedule, .board])
        #expect(requests[0].sessionKey == "amber:run-1" && requests[0].allow == true && requests[0].deviceName == "测试 iPhone")
        #expect(requests[3].scheduleId == "s1" && requests[3].enabled == false)
        #expect(requests[4].draft?.weekdays == [6])
        let audit = try String(contentsOf: paths.audit, encoding: .utf8)
        #expect(audit.contains("amber-decision") && audit.contains("amber-schedule-create"))
    }

    @Test func pairStatusMonitorPushTokenRevoke() async throws {
        try startDaemon()
        let payload = try pairingPayload()
        let client = PinnedClient(fingerprint: payload.fp)
        let base = URL(string: "https://127.0.0.1:\(payload.port)")!

        var (code, json) = try await client.call("POST", base.appendingPathComponent("v1/pair"), body: ["secret": "wrong", "platform": "ios"])
        #expect(code == 403)
        (code, json) = try await client.call("POST", base.appendingPathComponent("v1/pair"),
                                             body: ["secret": payload.s, "platform": "ios", "deviceName": "测试 iPhone"])
        #expect(code == 200)
        let token = try #require(json["token"] as? String)
        let deviceId = try #require(json["deviceId"] as? String)
        #expect(json["gatewayId"] as? String == payload.id)
        (code, _) = try await client.call("POST", base.appendingPathComponent("v1/pair"), body: ["secret": payload.s, "platform": "ios"])
        #expect(code == 403, "pairing secret is single use")
        #expect(!(try String(contentsOf: paths.devices, encoding: .utf8)).contains(token), "only the token hash is stored")

        (code, _) = try await client.call("GET", base.appendingPathComponent("v1/status"))
        #expect(code == 401)
        #expect(try TestSupport.run(bin, ["run", "--", "true"], stateDir: state).status == 0)
        #expect(TestSupport.eventually { RegistryStore(url: self.paths.registry).load().sessions.values.contains { $0.agent == .run } })
        (code, json) = try await client.call("GET", base.appendingPathComponent("v1/status"), token: token)
        #expect(code == 200)
        #expect((json["device"] as? [String: Any])?["pushRegistered"] as? Bool == false)
        let sessions = try #require(json["sessions"] as? [[String: Any]])
        let task = try #require(sessions.first { $0["agent"] as? String == "run" })
        #expect(task["state"] as? String == "completed")
        #expect(task["subject"] as? String == "true")

        let key = try #require(task["key"] as? String)
        let monitorURL = URL(string: "https://127.0.0.1:\(payload.port)/v1/tasks/\(key.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)/monitor")!
        (code, _) = try await client.call("POST", monitorURL, token: token, body: ["monitored": false])
        #expect(code == 200)
        #expect(RegistryStore(url: paths.registry).load().sessions[key]?.monitored == false)

        (code, _) = try await client.call("POST", base.appendingPathComponent("v1/push-token"), token: token, body: ["token": "abc123", "platform": "ios"])
        #expect(code == 400, "iOS token needs an APNs environment")
        (code, _) = try await client.call("POST", base.appendingPathComponent("v1/push-token"), token: token,
                                          body: ["token": "abc123", "platform": "ios", "environment": "sandbox"])
        #expect(code == 200)
        let device = try #require(DeviceStore(url: paths.devices).load().first)
        #expect(device.pushToken == "abc123" && device.pushEnvironment == .sandbox)

        (code, json) = try await client.call("POST", base.appendingPathComponent("v1/test-push"), token: token)
        #expect(code == 502)
        #expect((json["error"] as? String)?.contains("APNs") == true, "no credentials imported: the error must say so")

        let revoke = try TestSupport.run(bin, ["devices", "revoke", String(deviceId.prefix(8))], stateDir: state)
        #expect(revoke.status == 0)
        (code, _) = try await client.call("GET", base.appendingPathComponent("v1/status"), token: token)
        #expect(code == 401, "revoked device is locked out immediately")
    }

    /// The phone learns where to reply from the status it already polls; tasks say which app hosts them.
    @Test func statusCarriesSynaraURLAndTaskHost() async throws {
        var rec = SessionRecord(key: "claude:s", agent: .claude, sessionId: "s", cwd: "/w/app", title: nil, origin: .host,
                                state: .waiting, waitReason: .turnEnd, abnormal: false, sawTurnEnd: true, sawFailure: false,
                                process: nil, startedAt: Date(), updatedAt: Date(), monitored: true, pendingPushSince: nil, lastPushAt: [:])
        rec.host = "Synara"
        var registry = Registry()
        registry.sessions[rec.key] = rec
        try RegistryStore(url: paths.registry).save(registry)
        try TestSupport.payload(["port": Int(port), "synaraURL": "https://synara.example/?gate=x"]).write(to: paths.config)
        try startDaemon()
        let payload = try pairingPayload()
        let client = PinnedClient(fingerprint: payload.fp)
        let base = URL(string: "https://127.0.0.1:\(payload.port)")!
        var (_, json) = try await client.call("POST", base.appendingPathComponent("v1/pair"), body: ["secret": payload.s, "platform": "android"])
        let token = try #require(json["token"] as? String)
        (_, json) = try await client.call("GET", base.appendingPathComponent("v1/status"), token: token)
        #expect(json["synaraURL"] as? String == "https://synara.example/?gate=x")
        let task = try #require((json["sessions"] as? [[String: Any]])?.first)
        #expect(task["host"] as? String == "Synara")
    }

    @Test func deviceCanUnpairItself() async throws {
        try startDaemon()
        let payload = try pairingPayload()
        let client = PinnedClient(fingerprint: payload.fp)
        let base = URL(string: "https://127.0.0.1:\(payload.port)")!
        let (_, json) = try await client.call("POST", base.appendingPathComponent("v1/pair"), body: ["secret": payload.s, "platform": "android"])
        let token = try #require(json["token"] as? String)
        var (code, _) = try await client.call("POST", base.appendingPathComponent("v1/unpair"), token: token)
        #expect(code == 200)
        #expect(DeviceStore(url: paths.devices).load().isEmpty)
        (code, _) = try await client.call("GET", base.appendingPathComponent("v1/status"), token: token)
        #expect(code == 401)
    }

    @Test func rePairedPhoneHoldsItsPushTokenOnce() async throws {
        try startDaemon()
        let base = URL(string: "https://127.0.0.1:\(port)")!
        var tokens: [String] = []
        for _ in 0..<2 {
            let payload = try pairingPayload()
            let client = PinnedClient(fingerprint: payload.fp)
            let (_, json) = try await client.call("POST", base.appendingPathComponent("v1/pair"), body: ["secret": payload.s, "platform": "android"])
            let token = try #require(json["token"] as? String)
            let (code, _) = try await client.call("POST", base.appendingPathComponent("v1/push-token"), token: token, body: ["token": "fcm-1"])
            #expect(code == 200)
            tokens.append(token)
        }
        let devices = DeviceStore(url: paths.devices).load()
        #expect(devices.count == 2)
        #expect(devices.filter { $0.pushToken == "fcm-1" }.count == 1, "one phone, one delivery per event")

        let ids = devices.map(\.id)
        let ambiguous = try TestSupport.run(bin, ["devices", "revoke", ""], stateDir: state)
        #expect(ambiguous.status != 0)
        let shared = String(zip(ids[0], ids[1]).prefix { $0 == $1 }.map(\.0))
        if !shared.isEmpty {
            #expect(try TestSupport.run(bin, ["devices", "revoke", shared], stateDir: state).status != 0)
        }
        #expect(DeviceStore(url: paths.devices).load().count == 2, "ambiguous prefixes revoke nothing")

        try Data("not json".utf8).write(to: paths.devices)
        let client = PinnedClient(fingerprint: try pairingPayload().fp)
        let (code, _) = try await client.call("GET", base.appendingPathComponent("v1/status"), token: tokens[0])
        #expect(code == 500, "a broken devices.json must not tell every phone it was revoked")
        #expect(throws: (any Error).self) { try DeviceStore(url: self.paths.devices).update { $0.removeAll() } }
        #expect(try String(contentsOf: paths.devices, encoding: .utf8) == "not json")
    }

    @Test func wrongPinIsRejectedByTheClient() async throws {
        try startDaemon()
        let payload = try pairingPayload()
        let client = PinnedClient(fingerprint: Data(SHA256.hash(data: Data("other".utf8))).base64EncodedString())
        await #expect(throws: (any Error).self) {
            _ = try await client.call("POST", URL(string: "https://127.0.0.1:\(payload.port)/v1/pair")!, body: ["secret": payload.s, "platform": "ios"])
        }
        #expect(FileManager.default.fileExists(atPath: paths.pairing.path), "secret never reached the server")
    }

    @Test func expiredTicketIsRejected() async throws {
        try startDaemon()
        let payload = try pairingPayload()
        let expired = PairingTicket(secretHash: Secrets.sha256(payload.s), expiresAt: Date().addingTimeInterval(-1))
        try GatewayJSON.encoder().encode(expired).write(to: paths.pairing)
        let client = PinnedClient(fingerprint: payload.fp)
        let (code, _) = try await client.call("POST", URL(string: "https://127.0.0.1:\(payload.port)/v1/pair")!, body: ["secret": payload.s, "platform": "android"])
        #expect(code == 403)
    }

    @Test func contractMultiClientReconnectErrorCodesAndLegacyCompatibility() async throws {
        var waitingSession = SessionRecord(
            key: "amber:run-42", agent: .amber, sessionId: "run-42", cwd: nil, title: "每日汇总",
            origin: .headless, state: .waiting, waitReason: .permission, abnormal: false,
            sawTurnEnd: false, sawFailure: false, process: nil, startedAt: Date(), updatedAt: Date(),
            monitored: true, pendingPushSince: nil, lastPushAt: [:]
        )
        waitingSession.waitingTool = "workspace_file_write"
        waitingSession.waitingToolCallId = "call-7"
        waitingSession.remoteConversationId = "phone-conversation"
        waitingSession.workItemId = "work:mac-42"
        waitingSession.waitingDetail = "{ \"path\": \"summary.md\" }"
        waitingSession.waitingHighRisk = false
        var registry = Registry()
        registry.sessions[waitingSession.key] = waitingSession
        try RegistryStore(url: paths.registry).save(registry)

        try startDaemon()
        let base = URL(string: "https://127.0.0.1:\(port)")!

        // 1. Legacy client compatibility: omit optional deviceName on /v1/pair
        let p1 = try pairingPayload()
        let client1 = PinnedClient(fingerprint: p1.fp)
        let (pairCode1, pairJSON1) = try await client1.call("POST", base.appendingPathComponent("v1/pair"),
                                                            body: ["secret": p1.s, "platform": "ios"])
        #expect(pairCode1 == 200)
        let token1 = try #require(pairJSON1["token"] as? String)

        // 2. Second client (HarmonyOS) pairs and registers push token without environment
        let p2 = try pairingPayload()
        let client2 = PinnedClient(fingerprint: p2.fp)
        let (pairCode2, pairJSON2) = try await client2.call("POST", base.appendingPathComponent("v1/pair"),
                                                            body: ["secret": p2.s, "platform": "harmony", "deviceName": "Mate 60"])
        #expect(pairCode2 == 200)
        let token2 = try #require(pairJSON2["token"] as? String)
        let (pushCode2, _) = try await client2.call("POST", base.appendingPathComponent("v1/push-token"),
                                                    token: token2, body: ["token": "hms-token-1"])
        #expect(pushCode2 == 200)

        let (checkpointCode, checkpoint) = try await client1.call(
            "PUT", base.appendingPathComponent("v2/devices/self/checkpoint"), token: token1,
            body: ["continuity": ["mode": "passive_checkpoint", "whatJustHappened": "继续测试"]])
        #expect(checkpointCode == 200)
        let checkpoints = base.appendingPathComponent("v2/devices/checkpoints")
        let (listCode, list) = try await client2.call("GET", checkpoints, token: token2)
        #expect(listCode == 200)
        #expect((list["checkpoints"] as? [[String: Any]])?.first?["summary"] as? String == checkpoint["summary"] as? String)
        let events = try #require(URL(string: "/v2/devices/self/events?sinceSeq=0&wait=0", relativeTo: base)?.absoluteURL)
        let (eventsCode, batch) = try await client2.call("GET", events, token: token2)
        #expect(eventsCode == 200)
        #expect((batch["events"] as? [[String: Any]])?.first?["type"] as? String == DeviceEventType.handoffCheckpoint)

        let handoffURL = base.appendingPathComponent("v2/handoff")
        let targetDeviceId = try #require(pairJSON2["deviceId"] as? String)
        var handoff: [String: Any] = [
            "kind": " RETURN_RESULT ", "sourceConversationId": " result-thread ",
            "targetConversationId": " original-thread ", "targetDeviceId": targetDeviceId,
            "sourceDeviceName": "spoofed", "summary": "完成", "pendingTask": "Bearer test-token-not-real-123",
            "messages": [
                ["role": "assistant", "text": "Bearer test-token-not-real-123"],
                ["role": "assistant", "attachments": [["relayId": "rly_1", "mimeType": "text/plain",
                                                         "name": "Bearer test-token-not-real-123"]]],
                ["role": "user", "text": " "],
            ],
            "padding": "",
        ]
        var invalid = handoff
        invalid.removeValue(forKey: "targetConversationId")
        let (missingCode, missing) = try await client1.call("POST", handoffURL, token: token1, body: invalid)
        #expect(missingCode == 400)
        #expect(missing["error"] as? String == "missing_return_result_target")
        invalid = handoff
        invalid["kind"] = "unknown"
        let (kindCode, kindError) = try await client1.call("POST", handoffURL, token: token1, body: invalid)
        #expect(kindCode == 400)
        #expect(kindError["error"] as? String == "invalid_handoff_kind")

        let fixedBytes = try JSONSerialization.data(withJSONObject: handoff).count
        let padding = String(repeating: "a", count: 262_144 - fixedBytes)
        handoff["padding"] = padding
        let (createdCode, created) = try await client1.call("POST", handoffURL, token: token1, body: handoff)
        #expect(createdCode == 201)
        let item = try JSONDecoder().decode(HandoffItem.self, from: JSONSerialization.data(withJSONObject: created))
        #expect(item.kind == "return_result")
        #expect(item.targetConversationId == "original-thread")
        #expect(item.sourceConversationId == "result-thread")
        #expect(item.conversationId == item.sourceConversationId)
        #expect(item.sourceDeviceName == "ios")
        #expect(item.pendingTask == "[REDACTED]")
        #expect(item.recentMessages.map(\.text) == ["[REDACTED]"])
        #expect(item.messages?.count == 2)
        #expect(item.messages?.last?.attachments == [.init(relayId: "rly_1", mimeType: "text/plain", name: "[REDACTED]")])

        let latestURL = base.appendingPathComponent("v2/handoff/latest")
        let (latestCode, latest) = try await client2.call("GET", latestURL, token: token2)
        #expect(latestCode == 200)
        let stored = try JSONDecoder().decode(HandoffListResponse.self, from: JSONSerialization.data(withJSONObject: latest))
        #expect(stored.items == [item])
        let (_, updatedBatch) = try await client2.call("GET", events, token: token2)
        let published = try JSONDecoder().decode(DeviceEventsResponse.self, from: JSONSerialization.data(withJSONObject: updatedBatch))
        let handoffEvent = try #require(published.events.first { $0.type == DeviceEventType.handoffCreated })
        #expect(handoffEvent.payload?["kind"] == .string("return_result"))
        #expect(handoffEvent.payload?["targetConversationId"] == .string("original-thread"))

        handoff["padding"] = padding + "a"
        #expect(try await client1.call("POST", handoffURL, token: token1, body: handoff).0 == 413)

        // 3. Error codes matrix checks (400, 404, 409)
        #expect(try await client1.call("POST", base.appendingPathComponent("v1/pair"), body: ["platform": "ios"]).0 == 400)
        #expect(try await client1.call("POST", base.appendingPathComponent("v1/test-push"), token: token1).0 == 409)
        #expect(try await client1.call("GET", base.appendingPathComponent("v1/unknown-route"), token: token1).0 == 404)
        #expect(try await client1.call("POST", base.appendingPathComponent("v1/tasks/amber%3Anope/monitor"),
                                       token: token1, body: ["monitored": true]).0 == 404)

        // 4. Both clients see the waiting approval in /v1/status; legacy deviceName defaulted to "ios"
        let (statusCode1, statusJSON1) = try await client1.call("GET", base.appendingPathComponent("v1/status"), token: token1)
        #expect(statusCode1 == 200)
        #expect((statusJSON1["device"] as? [String: Any])?["name"] as? String == "ios")
        let sessionJSON = try #require((statusJSON1["sessions"] as? [[String: Any]])?.first { $0["key"] as? String == "amber:run-42" })
        let pending = try #require(sessionJSON["pendingApproval"] as? [String: Any])
        #expect(pending["tool"] as? String == "workspace_file_write")
        #expect(pending["toolCallId"] as? String == "call-7")
        #expect(pending["highRisk"] as? Bool == false)
        #expect(sessionJSON["conversationId"] as? String == "phone-conversation")
        #expect(pending["conversationId"] as? String == "phone-conversation")
        #expect(pending["workItemId"] as? String == "work:mac-42")

        // 5. Multi-client concurrent decision: first client wins (200), second client gets 409
        let answered = Locked(false)
        let app = UnixSocketServer(path: paths.amberSocket.path, queue: DispatchQueue(label: "contract-amber")) { data in
            guard let req = try? GatewayJSON.decoder().decode(AmberControl.Request.self, from: data) else { return nil }
            let resp: AmberControl.Response
            if req.action == .decide, req.sessionKey == "amber:run-42", req.toolCallId == "call-7" {
                var first = false
                answered.mutate { val in
                    if !val { val = true; first = true }
                }
                resp = first ? .init(status: 200) : .failure(409, "这次审批已经结束")
            } else {
                resp = .failure(409, "这次审批已经结束")
            }
            return try? GatewayJSON.encoder().encode(resp)
        }
        try app.start()
        defer { app.stop() }

        let decisionURL = base.appendingPathComponent("v1/amber/decision")
        let decisionBody: [String: Any] = ["sessionKey": "amber:run-42", "toolCallId": "call-7", "allow": true]
        let (dCode1, _) = try await client1.call("POST", decisionURL, token: token1, body: decisionBody)
        #expect(dCode1 == 200)
        let (dCode2, dJSON2) = try await client2.call("POST", decisionURL, token: token2, body: ["sessionKey": "amber:run-42", "toolCallId": "call-7", "allow": false])
        #expect(dCode2 == 409)
        #expect(dJSON2["error"] as? String == "这次审批已经结束")

        // Audit log contains run, tool, toolCallId and decision
        let auditText = try String(contentsOf: paths.audit, encoding: .utf8)
        #expect(auditText.contains("\"run\":\"run-42\""))
        #expect(auditText.contains("\"tool\":\"workspace_file_write\""))
        #expect(auditText.contains("\"toolCallId\":\"call-7\""))
        #expect(auditText.contains("\"decision\":\"allow\""))

        // 6. Daemon restart & client reconnect: tokens and sessions survive across restart
        daemon?.terminate()
        _ = TestSupport.eventually { self.daemon?.isRunning == false }
        try startDaemon()
        let (reconnectedCode, reconnectedStatus) = try await client2.call("GET", base.appendingPathComponent("v1/status"), token: token2)
        #expect(reconnectedCode == 200)
        #expect((reconnectedStatus["device"] as? [String: Any])?["name"] as? String == "Mate 60")
    }

    @Test func dialogueRoutesForwardAuthQueryStatusCodesAndLargePages() async throws {
        try startDaemon()
        let payload = try pairingPayload()
        let client = PinnedClient(fingerprint: payload.fp)
        let base = URL(string: "https://127.0.0.1:\(payload.port)")!
        let (_, paired) = try await client.call("POST", base.appendingPathComponent("v1/pair"),
                                                body: ["secret": payload.s, "platform": "ios", "deviceName": "测试 iPhone"])
        let token = try #require(paired["token"] as? String)
        let deviceId = try #require(paired["deviceId"] as? String)
        let v1Headers = ["X-Amber-Dialogue-Version": "1"]

        // 1. Auth required & 503 when Amber.app is not running
        #expect(try await client.call("POST", base.appendingPathComponent("v2/dialogue/messages"),
                                      body: ["requestId": "req-1", "text": "hi"]).0 == 401)
        let (offlineCode, offlineJSON) = try await client.call("POST", base.appendingPathComponent("v2/dialogue/messages"),
                                                               token: token, headers: v1Headers,
                                                               body: ["requestId": "req-1", "text": "secret-body-text"])
        #expect(offlineCode == 503)
        #expect((offlineJSON["error"] as? String)?.contains("Amber 未运行") == true)

        let inputURL = base.appendingPathComponent("v2/dialogue/messages")
        for invalid in [Data("{".utf8), Data([0xff]), Data(#"{"text":"hi"}"#.utf16.flatMap { [UInt8($0), 0] }),
                        try JSONSerialization.data(withJSONObject: ["text": String(repeating: "a", count: 100_000)])] {
            var request = URLRequest(url: inputURL)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.httpBody = invalid
            let (data, response) = try await client.session.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 400)
            let error = try JSONSerialization.jsonObject(with: data) as? [String: String]
            #expect(error?["error"] == "invalid_request")
        }

        // 2. Invalid cursor query validation (400 invalid_cursor)
        for badQuery in ["after=-1", "after=abc", "limit=0", "limit=101", "limit=nan"] {
            let url = URL(string: "https://127.0.0.1:\(payload.port)/v2/dialogue/events?\(badQuery)")!
            let (code, json) = try await client.call("GET", url, token: token, headers: v1Headers)
            #expect(code == 400)
            #expect(json["error"] as? String == "invalid_cursor")
        }

        // 3. Stand-in Amber.app socket verifies forwarding, status codes, unwrapped JSON & event page larger than the control request limit
        let received = Locked<[AmberControl.Request]>([])
        let largePayloadText = String(repeating: "界", count: 1_400_000)
        let app = UnixSocketServer(path: paths.amberSocket.path, queue: DispatchQueue(label: "fake-amber-dialogue")) { data in
            guard let req = try? GatewayJSON.decoder().decode(AmberControl.Request.self, from: data) else { return nil }
            received.mutate { $0.append(req) }
            let resp: AmberControl.Response
            switch req.action {
            case .dialogueMessage:
                resp = AmberControl.Response(
                    status: 202,
                    rawJSON: #"{"eventId":"evt-1","requestId":"req-1","topicId":"topic-1","workItemIds":["work:mac-1"],"state":"received","replayed":false,"executorKind":"mac","schemaVersion":1}"#
                )
            case .dialogueFollowup:
                if req.workItemId == "work:mac-conflict" {
                    resp = .failure(409, "request_id_conflict")
                } else {
                    resp = AmberControl.Response(
                        status: 202,
                        rawJSON: #"{"eventId":"evt-2","requestId":"req-2","topicId":"topic-1","workItemIds":["work:mac-1"],"state":"received","replayed":false,"executorKind":"mac","schemaVersion":1}"#
                    )
                }
            case .dialogueStop:
                if req.workItemId == "work:missing" {
                    resp = .failure(404, "task_not_found")
                } else {
                    resp = AmberControl.Response(
                        status: 200,
                        rawJSON: #"{"eventId":"evt-3","requestId":"req-3","topicId":"topic-1","workItemIds":["work:mac-1"],"state":"consumed","replayed":false,"executorKind":"mac","schemaVersion":1}"#
                    )
                }
            case .dialogueReceipt:
                if req.requestId == "req-missing" {
                    resp = .failure(404, "receipt_not_found")
                } else {
                    resp = AmberControl.Response(
                        status: 200,
                        rawJSON: #"{"eventId":"evt-1","requestId":"req-1","topicId":"topic-1","workItemIds":["work:mac-1"],"state":"consumed","replayed":true,"executorKind":"mac","schemaVersion":1}"#
                    )
                }
            case .dialogueEvents:
                let pageObj: [String: Any] = [
                    "items": [[
                        "seq": 7, "id": "evt-big", "kind": "task_result", "role": "assistant",
                        "text": largePayloadText, "topicId": "topic-1", "workItemId": "work:mac-1",
                        "outcome": "completed", "executorKind": "mac", "schemaVersion": 1
                    ]],
                    "nextCursor": 7,
                    "soulRevision": 4,
                    "schemaVersion": 1
                ]
                let pageData = (try? JSONSerialization.data(withJSONObject: pageObj, options: [.sortedKeys])) ?? Data()
                resp = AmberControl.Response(status: 200, rawJSON: String(decoding: pageData, as: UTF8.self))
            default:
                resp = .failure(400, "invalid_request")
            }
            return try? GatewayJSON.encoder().encode(resp)
        }
        try app.start()
        defer { app.stop() }

        // POST /v2/dialogue/messages -> 202 unwrapped receipt
        let (msgCode, msgJSON) = try await client.call("POST", base.appendingPathComponent("v2/dialogue/messages"),
                                                       token: token, headers: v1Headers,
                                                       body: ["requestId": "req-1", "text": "secret-plaintext-must-not-be-logged", "conversationId": "conv-1"])
        #expect(msgCode == 202)
        #expect(msgJSON["eventId"] as? String == "evt-1")
        #expect(msgJSON["status"] == nil, "must not wrap in AmberControl.Response")
        #expect(msgJSON["executorKind"] as? String == "mac")

        // POST /v2/work-items/{id}/inputs (encoded colon) -> 202 and 409 pass-through
        let followupURL = URL(string: "https://127.0.0.1:\(payload.port)/v2/work-items/work%3Amac-1/inputs")!
        let (fCode, fJSON) = try await client.call("POST", followupURL, token: token, headers: v1Headers,
                                                   body: ["requestId": "req-2", "text": "补充一下"])
        #expect(fCode == 202)
        #expect(fJSON["eventId"] as? String == "evt-2")

        let conflictURL = URL(string: "https://127.0.0.1:\(payload.port)/v2/work-items/work:mac-conflict/inputs")!
        let (cCode, cJSON) = try await client.call("POST", conflictURL, token: token, headers: v1Headers,
                                                   body: ["requestId": "req-2", "text": "tampered"])
        #expect(cCode == 409)
        #expect(cJSON["error"] as? String == "request_id_conflict")

        // POST /v2/work-items/{id}/stop -> 200 and 404 pass-through
        let stopURL = URL(string: "https://127.0.0.1:\(payload.port)/v2/work-items/work:mac-1/stop")!
        let (sCode, sJSON) = try await client.call("POST", stopURL, token: token, headers: v1Headers,
                                                   body: ["requestId": "req-3"])
        #expect(sCode == 200)
        #expect(sJSON["state"] as? String == "consumed")

        let missingStopURL = URL(string: "https://127.0.0.1:\(payload.port)/v2/work-items/work:missing/stop")!
        let (msCode, msJSON) = try await client.call("POST", missingStopURL, token: token, headers: v1Headers,
                                                     body: ["requestId": "req-4"])
        #expect(msCode == 404)
        #expect(msJSON["error"] as? String == "task_not_found")

        // GET /v2/dialogue/receipts/{requestId} -> 200 and 404
        let (rCode, rJSON) = try await client.call("GET", base.appendingPathComponent("v2/dialogue/receipts/req-1"),
                                                   token: token, headers: v1Headers)
        #expect(rCode == 200)
        #expect(rJSON["replayed"] as? Bool == true)
        let (mrCode, mrJSON) = try await client.call("GET", base.appendingPathComponent("v2/dialogue/receipts/req-missing"),
                                                     token: token, headers: v1Headers)
        #expect(mrCode == 404)
        #expect(mrJSON["error"] as? String == "receipt_not_found")

        // GET /v2/dialogue/events?after=5&limit=25 and alias /v2/dialogue/timeline (large >100KB body not truncated)
        let eventsURL = URL(string: "https://127.0.0.1:\(payload.port)/v2/dialogue/events?after=5&limit=25")!
        let (eCode, eJSON) = try await client.call("GET", eventsURL, token: token, headers: v1Headers)
        #expect(eCode == 200)
        #expect(eJSON["nextCursor"] as? Int == 7)
        #expect(eJSON["soulRevision"] as? Int == 4)
        let items = try #require(eJSON["items"] as? [[String: Any]])
        #expect(items.first?["text"] as? String == largePayloadText)

        let timelineURL = URL(string: "https://127.0.0.1:\(payload.port)/v2/dialogue/timeline?after=0&limit=100")!
        let (tCode, _) = try await client.call("GET", timelineURL, token: token, headers: v1Headers)
        #expect(tCode == 200)

        // Verify forwarded fields & privacy-safe audit log
        let forwarded = received.value
        #expect(forwarded.count == 9)
        #expect(forwarded[0].action == .dialogueMessage)
        #expect(forwarded[0].deviceId == deviceId)
        #expect(forwarded[0].gatewayId == (paired["gatewayId"] as? String))
        #expect(forwarded[0].deviceName == "测试 iPhone")
        #expect(forwarded[0].dialogueVersion == "1")
        #expect(forwarded[1].workItemId == "work:mac-1")
        #expect(forwarded[7].action == .dialogueEvents && forwarded[7].after == 5 && forwarded[7].limit == 25)
        #expect(forwarded[8].action == .dialogueEvents && forwarded[8].after == 0 && forwarded[8].limit == 100)

        let auditText = try String(contentsOf: paths.audit, encoding: .utf8)
        #expect(!auditText.contains("conv-1"))
        #expect(auditText.contains("amber-dialogue-message"))
        #expect(auditText.contains("amber-dialogue-followup"))
        #expect(auditText.contains("amber-dialogue-stop"))
        #expect(!auditText.contains("secret-plaintext-must-not-be-logged"), "audit log must never persist message plaintext")
    }
}

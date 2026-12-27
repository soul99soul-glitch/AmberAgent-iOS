import Foundation
import Testing
@testable import GatewayCore
@testable import GatewayTransport

@Suite("Wave 1 RelayStore & HTTPS attachments-v1", .serialized)
final class Wave1RelayAndAttachmentsTests {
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

    func pairDevice(platform: String, name: String) async throws -> (fingerprint: String, deviceId: String, token: String) {
        let r = try TestSupport.run(bin, ["pair", "--json"], stateDir: state)
        try #require(r.status == 0)
        let payload = try #require(PairingPayload.parse(url: String(decoding: r.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        let client = PinnedClient(fingerprint: payload.fp)
        let pairResult = try await client.call("POST", URL(string: "https://127.0.0.1:\(payload.port)/v1/pair")!,
            body: ["secret": payload.s, "platform": platform, "deviceName": name])
        try #require(pairResult.0 == 200)
        return (payload.fp, pairResult.1["deviceId"] as! String, pairResult.1["token"] as! String)
    }

    @Test func relayStoreEnforcesSizeTTLAndTargetSelf() {
        final class FakeClock: @unchecked Sendable {
            var nowMs: Int64 = 1_700_000_000_000
        }
        let clock = FakeClock()
        let store = RelayStore(clockMs: { clock.nowMs }, maxItemBytes: 1024, maxTotalBytes: 2048, maxItems: 2)

        // Create item targeting android
        let r1 = store.create(
            sourceDeviceId: "ios-1",
            sourceDeviceName: "iPhone",
            sourcePlatform: "ios",
            request: RelayItemCreateRequest(kind: "clipboard", targetPlatform: "android", mimeType: "text/plain", text: "hi android", ttlSeconds: 30)
        )
        guard case .created(let m1) = r1 else {
            Issue.record("expected created")
            return
        }
        #expect(m1.byteSize == Int64("hi android".utf8.count))
        #expect(m1.expiresAtMs == clock.nowMs + 30_000)
        #expect(m1.textPreview == nil)

        // targetSelf on android matches; on ios does not
        #expect(store.list(deviceId: "and-1", platform: "android", targetSelf: true).items.count == 1)
        #expect(store.list(deviceId: "ios-1", platform: "ios", targetSelf: true).items.isEmpty)

        // Oversized rejected with 413
        let bigB64 = Data(repeating: 0x41, count: 1025).base64EncodedString()
        let rBig = store.create(
            sourceDeviceId: "ios-1",
            sourceDeviceName: "iPhone",
            sourcePlatform: "ios",
            request: RelayItemCreateRequest(kind: "file", mimeType: "application/octet-stream", dataBase64: bigB64)
        )
        guard case .invalid(let status, _) = rBig else {
            Issue.record("expected 413")
            return
        }
        #expect(status == 413)
        let mixed = store.create(sourceDeviceId: "ios-1", sourceDeviceName: "iPhone", sourcePlatform: "ios",
            request: .init(kind: "file", mimeType: "text/plain", text: "😀",
                          dataBase64: Data(repeating: 0, count: 1021).base64EncodedString()))
        #expect(mixed == .invalid(status: 413, error: "relay_payload_too_large"))

        let android = PairedDevice(id: "and-1", name: "Android", platform: .android, tokenHash: "", pairedAt: Date())
        #expect(store.get(id: m1.id, device: android)?.text == "hi android")
        clock.nowMs += 30_000
        #expect(store.get(id: m1.id, device: android) == nil)
    }

    @Test func httpBodyLimitIsRaisedOnlyForAttachmentUploadPaths() {
        for path in ["/v2/relay/items", "/v2/dialogue/messages", "/v2/work-items/work:1/inputs"] {
            let head = Data("POST \(path) HTTP/1.1\r\nContent-Length: \(HTTPServer.maxLargeRequest)\r\n\r\n".utf8)
            if case .incomplete = HTTPServer.parse(head) {} else { Issue.record("large body rejected at \(path)") }
        }
        for path in ["/v1/push-token", "/v2/work-items/work:1/stop", "/v2/work-items/a/b/inputs"] {
            let head = Data("POST \(path) HTTP/1.1\r\nContent-Length: \(HTTPServer.maxRequest + 1)\r\n\r\n".utf8)
            if case .tooLarge = HTTPServer.parse(head) {} else { Issue.record("large body allowed at \(path)") }
        }
    }

    @Test func pairedApprovalHeadersReachBothMacDecisionRoutes() async throws {
        try startDaemon()
        let paired = try await pairDevice(platform: "ios", name: "iPhone")
        let amber = UnixSocketServer(path: paths.amberSocket.path, queue: DispatchQueue(label: "test.proof")) { data in
            let request = try? GatewayJSON.decoder().decode(AmberControl.Request.self, from: data)
            guard request?.deviceId == paired.deviceId, let proof = request?.approvalProof, proof.platform == .ios else { return nil }
            var reply = AmberControl.Response(status: 200, rawJSON: #"{"resolved":true,"status":"approved"}"#)
            if !proof.nativeApp || !proof.foreground || !proof.biometric {
                reply = .failure(403, "请验证", requiresLocalApproval: true)
                reply.code = "biometric_required"
            }
            return try? GatewayJSON.encoder().encode(reply)
        }
        try amber.start()
        defer { amber.stop() }
        let client = PinnedClient(fingerprint: paired.fingerprint)
        for path in ["/v1/amber/decision", "/v2/approvals/test/resolve"] {
            let url = try #require(URL(string: "https://127.0.0.1:\(port)\(path)"))
            let body: [String: Any] = ["decision": "approve", "sessionKey": "amber:test", "toolCallId": "a",
                "allow": true, "biometricVerified": true, "trustedForeground": true]
            let (status, error) = try await client.call("POST", url, token: paired.token, body: body)
            #expect(status == 403)
            #expect(error["code"] as? String == "biometric_required")
            let (ok, _) = try await client.call("POST", url, token: paired.token, headers: [
                "X-Amber-Surface": "app", "X-Amber-Trusted-Foreground": "true", "X-Amber-Biometric-Verified": "true"
            ], body: body)
            #expect(ok == 200)
        }
    }

    @Test func httpsApprovalsPassThroughAndPreserveStorageError() async throws {
        try startDaemon()
        let paired = try await pairDevice(platform: "ios", name: "iPhone")
        let amber = UnixSocketServer(path: paths.amberSocket.path, queue: DispatchQueue(label: "test.approvals")) { data in
            guard let request = try? GatewayJSON.decoder().decode(AmberControl.Request.self, from: data) else { return nil }
            let reply: AmberControl.Response
            if request.action == .pendingApprovals {
                reply = .init(status: 200, rawJSON: #"{"items":[{"id":"ask_1","kind":"ask_user"}],"serverTimeMs":1}"#)
            } else if request.action == .resolveApproval, request.approvalId == "ask_1", request.deviceId == paired.deviceId,
                      request.rawBody?.contains("answer") == true {
                reply = .failure(500, "approval_persist_failed")
            } else {
                reply = .failure(400, "unexpected_approval_request")
            }
            return try? GatewayJSON.encoder().encode(reply)
        }
        try amber.start()
        defer { amber.stop() }

        let client = PinnedClient(fingerprint: paired.fingerprint)
        let base = "https://127.0.0.1:\(port)/v2/approvals"
        let pendingURL = try #require(URL(string: "\(base)/pending"))
        let (unpaired, _) = try await client.call("GET", pendingURL)
        #expect(unpaired == 401)
        let (listed, payload) = try await client.call("GET", pendingURL, token: paired.token)
        #expect(listed == 200)
        #expect((payload["items"] as? [[String: String]])?.first?["kind"] == "ask_user")

        let answerURL = try #require(URL(string: "\(base)/ask_1/resolve"))
        let (failed, error) = try await client.call("POST", answerURL, token: paired.token,
                                                   body: ["decision": "answer", "answer": "测试"])
        #expect(failed == 500)
        #expect(error["error"] as? String == "approval_persist_failed")
        let (oversize, _) = try await client.call("POST", answerURL, token: paired.token,
                                                 body: ["decision": "answer", "answer": String(repeating: "x", count: 32_768)])
        #expect(oversize == 413)
    }

    @Test func httpsRelayAndDialogueAttachmentsV1PassThrough() async throws {
        try startDaemon()
        let ios = try await pairDevice(platform: "ios", name: "iPhone 18 Pro")
        let android = try await pairDevice(platform: "android", name: "Xiaomi")
        let otherAndroid = try await pairDevice(platform: "android", name: "Other Android")

        // Start mock Amber.app control socket to inspect forwarded dialogue requests
        let amberQueue = DispatchQueue(label: "test.amber.socket")
        let lock = NSLock()
        var receivedControlRequests: [AmberControl.Request] = []
        var modern = true
        let amberServer = UnixSocketServer(path: paths.amberSocket.path, queue: amberQueue) { data in
            guard let req = try? GatewayJSON.decoder().decode(AmberControl.Request.self, from: data) else { return nil }
            let supportsAttachments = lock.withLock {
                receivedControlRequests.append(req)
                return modern
            }
            if !supportsAttachments, req.action == .dialogueMessageWithAttachments {
                return try? GatewayJSON.encoder().encode(AmberControl.Response.failure(400, "无法识别的请求"))
            }
            let receipt = """
            {"eventId":"evt-1","requestId":"req-1","topicId":"topic-1","workItemIds":["work:mac-1"],"state":"received","replayed":false,"soulRevision":0,"schemaVersion":1}
            """
            let resp = AmberControl.Response(status: 202, rawJSON: receipt, dialogueFeatures: supportsAttachments ? req.dialogueFeatures : nil)
            return try? GatewayJSON.encoder().encode(resp)
        }
        try amberServer.start()
        defer { amberServer.stop() }

        let client = PinnedClient(fingerprint: ios.fingerprint)
        let base = "https://127.0.0.1:\(port)"

        // 1. Unauthenticated relay rejected with 401
        let (unauthStatus, _) = try await client.call("GET", URL(string: "\(base)/v2/relay/items")!)
        #expect(unauthStatus == 401)

        // 2. POST /v2/relay/items returns 201 Created
        let pngB64 = Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString()
        let (createStatus, created) = try await client.call(
            "POST",
            URL(string: "\(base)/v2/relay/items")!,
            token: ios.token,
            body: [
                "kind": "image",
                "targetDeviceId": android.deviceId,
                "targetPlatform": "android",
                "mimeType": "image/png",
                "filename": "photo.png",
                "dataBase64": pngB64,
                "ttlSeconds": 900,
            ]
        )
        #expect(createStatus == 201)
        let relayId = try #require(created["id"] as? String)
        #expect((created["byteSize"] as? Int) == 4)

        // 3. GET /v2/relay/items?targetSelf=true on Android sees it; on iOS does not
        let (andListStatus, andList) = try await client.call("GET", URL(string: "\(base)/v2/relay/items?since=0&targetSelf=true")!, token: android.token)
        #expect(andListStatus == 200)
        #expect((andList["items"] as? [[String: Any]])?.count == 1)

        let (_, iosList) = try await client.call("GET", URL(string: "\(base)/v2/relay/items?since=0&targetSelf=true")!, token: ios.token)
        #expect((iosList["items"] as? [[String: Any]])?.isEmpty == true)

        // 4. GET /v2/relay/items/{id} returns full payload
        let (getStatus, full) = try await client.call("GET", URL(string: "\(base)/v2/relay/items/\(relayId)")!, token: android.token)
        #expect(getStatus == 200)
        #expect((full["dataBase64"] as? String) == pngB64)
        let itemURL = URL(string: "\(base)/v2/relay/items/\(relayId)")!
        let (otherGet, _) = try await client.call("GET", itemURL, token: otherAndroid.token)
        let (otherDelete, _) = try await client.call("DELETE", itemURL, token: otherAndroid.token)
        #expect(otherGet == 404)
        #expect(otherDelete == 404)
        let (_, otherList) = try await client.call("GET", URL(string: "\(base)/v2/relay/items")!, token: otherAndroid.token)
        #expect((otherList["items"] as? [[String: Any]])?.isEmpty == true)

        // 5. POST /v2/dialogue/messages negotiates attachments-v1 and resolves relayId before forwarding to Amber.app
        var msgReq = URLRequest(url: URL(string: "\(base)/v2/dialogue/messages")!)
        msgReq.httpMethod = "POST"
        msgReq.setValue("Bearer \(ios.token)", forHTTPHeaderField: "Authorization")
        msgReq.setValue("1", forHTTPHeaderField: "X-Amber-Dialogue-Version")
        msgReq.setValue("reply-ref-v1,attachments-v1", forHTTPHeaderField: "X-Amber-Dialogue-Features")
        msgReq.httpBody = try JSONSerialization.data(withJSONObject: [
            "requestId": "req-1",
            "text": "请看这张图",
            "attachments": [
                ["relayId": relayId, "mimeType": "image/png", "caption": "测试图"],
                ["mimeType": "image/png", "dataBase64": pngB64]
            ],
        ])
        let (_, rawResp) = try await client.session.data(for: msgReq)
        let httpResp = try #require(rawResp as? HTTPURLResponse)
        #expect(httpResp.statusCode == 202)
        #expect(httpResp.value(forHTTPHeaderField: "X-Amber-Dialogue-Features") == "attachments-v1")

        let forwarded = try #require(lock.withLock { receivedControlRequests.last })
        #expect(forwarded.action == .dialogueMessageWithAttachments)
        #expect(forwarded.dialogueFeatures == "attachments-v1")
        let forwardedBody = try #require(forwarded.rawBody?.data(using: .utf8))
        let forwardedObj = try #require(JSONSerialization.jsonObject(with: forwardedBody) as? [String: Any])
        let forwardedAtts = try #require(forwardedObj["attachments"] as? [[String: Any]])
        #expect(forwardedAtts.count == 2)
        #expect((forwardedAtts[0]["relayId"] as? String) == relayId)
        #expect((forwardedAtts[0]["dataBase64"] as? String) == pngB64)
        _ = try await client.session.data(for: msgReq)
        let replay = try #require(lock.withLock { receivedControlRequests.last })
        #expect(replay.attachmentFingerprint == forwarded.attachmentFingerprint)
        #expect(replay.attachmentFingerprint != nil)

        var unauthorized = msgReq
        unauthorized.setValue("Bearer \(otherAndroid.token)", forHTTPHeaderField: "Authorization")
        let (_, unauthorizedResponse) = try await client.session.data(for: unauthorized)
        #expect((unauthorizedResponse as? HTTPURLResponse)?.statusCode == 400)
        #expect(lock.withLock { receivedControlRequests.last } == replay)

        lock.withLock { modern = false }
        let (_, legacyResponse) = try await client.session.data(for: msgReq)
        let legacy = try #require(legacyResponse as? HTTPURLResponse)
        #expect(legacy.statusCode == 400)
        #expect(legacy.value(forHTTPHeaderField: "X-Amber-Dialogue-Features") == nil)

        // 6. DELETE /v2/relay/items/{id} removes it
        let (delStatus, delObj) = try await client.call("DELETE", URL(string: "\(base)/v2/relay/items/\(relayId)")!, token: ios.token)
        #expect(delStatus == 200)
        #expect((delObj["deleted"] as? Bool) == true)
        let (goneStatus, _) = try await client.call("GET", URL(string: "\(base)/v2/relay/items/\(relayId)")!, token: ios.token)
        #expect(goneStatus == 404)
    }
}

import CryptoKit
import Network
import XCTest
@testable import iosApp

// MARK: - Deterministic In-Process Loopback Transport for Peer Direct Offline Tests

private actor LoopbackPipe {
    private var buffer: [PeerDirectTransportMessage] = []
    private var waiters: [CheckedContinuation<PeerDirectTransportMessage, Error>] = []
    private var closed = false

    func push(_ msg: PeerDirectTransportMessage) throws {
        guard !closed else { throw PeerDirectSessionError.disconnected }
        if !waiters.isEmpty {
            let w = waiters.removeFirst()
            w.resume(returning: msg)
        } else {
            buffer.append(msg)
        }
    }

    func pop() async throws -> PeerDirectTransportMessage {
        if !buffer.isEmpty {
            return buffer.removeFirst()
        }
        if closed {
            throw PeerDirectSessionError.disconnected
        }
        return try await withCheckedThrowingContinuation { cont in
            waiters.append(cont)
        }
    }

    func close() {
        closed = true
        let pending = waiters
        waiters.removeAll()
        for w in pending { w.resume(throwing: PeerDirectSessionError.disconnected) }
    }
}

private final class LoopbackTransport: PeerDirectWireTransport, @unchecked Sendable {
    let verifiedPeerSpkiSha256: String
    let verifiedPeerPublicKey: P256.Signing.PublicKey
    let direction: PeerDirectConnectionDirection
    private let tx: LoopbackPipe
    private let rx: LoopbackPipe
    var failSendBeforeWrite: Bool = false

    init(
        direction: PeerDirectConnectionDirection,
        verifiedPeerSpkiSha256: String,
        verifiedPeerPublicKey: P256.Signing.PublicKey,
        tx: LoopbackPipe,
        rx: LoopbackPipe
    ) {
        self.direction = direction
        self.verifiedPeerSpkiSha256 = verifiedPeerSpkiSha256
        self.verifiedPeerPublicKey = verifiedPeerPublicKey
        self.tx = tx
        self.rx = rx
    }

    func send(_ message: PeerDirectTransportMessage) async throws {
        if failSendBeforeWrite { throw PeerDirectSessionError.disconnected }
        try await tx.push(message)
    }

    func receive() async throws -> PeerDirectTransportMessage {
        try await rx.pop()
    }

    func close(code: UInt16) async {
        await tx.close()
        await rx.close()
    }

    static func makePair(
        aIdentity: PeerDirectLocalIdentity,
        bIdentity: PeerDirectLocalIdentity,
        aDirection: PeerDirectConnectionDirection = .inbound,
        bDirection: PeerDirectConnectionDirection = .outbound
    ) -> (a: LoopbackTransport, b: LoopbackTransport) {
        let aToB = LoopbackPipe()
        let bToA = LoopbackPipe()
        let tA = LoopbackTransport(
            direction: aDirection,
            verifiedPeerSpkiSha256: bIdentity.spkiSha256,
            verifiedPeerPublicKey: bIdentity.privateKey.publicKey,
            tx: aToB,
            rx: bToA
        )
        let tB = LoopbackTransport(
            direction: bDirection,
            verifiedPeerSpkiSha256: aIdentity.spkiSha256,
            verifiedPeerPublicKey: aIdentity.privateKey.publicKey,
            tx: bToA,
            rx: aToB
        )
        return (tA, tB)
    }
}

final class PeerDirectRoutingTests: XCTestCase {

    private func makeIdentitiesAndTrust(now: Date = Date(timeIntervalSince1970: 1_800_000_000)) throws -> (
        domainA: PeerDirectTrustDomain,
        domainB: PeerDirectTrustDomain,
        idA: PeerDirectLocalIdentity,
        idB: PeerDirectLocalIdentity,
        trustA: PeerDirectTrustStore,
        trustB: PeerDirectTrustStore
    ) {
        let fixedDate = now
        let domainA = PeerDirectTrustDomain(cloudInstanceId: "cloud-1", selfDeviceId: "phone-a")
        let domainB = PeerDirectTrustDomain(cloudInstanceId: "cloud-1", selfDeviceId: "phone-b")
        let idA = try PeerDirectLocalIdentity.ephemeralForTesting(domain: domainA, now: fixedDate)
        let idB = try PeerDirectLocalIdentity.ephemeralForTesting(domain: domainB, now: fixedDate)

        let trustA = PeerDirectTrustStore(defaults: nil)
        trustA.setPeersForTesting([
            PeerDirectTrustedPeer(
                deviceId: "phone-b", name: "Xiaomi", platform: "android", spkiSha256: idB.spkiSha256,
                tools: ["android_virtual_screen_run", "device_status"], consent: ["virtualScreen": true, "deviceStatus": true],
                toolSpecs: nil, updatedAtMs: 1_800_000_000_000
            )
        ], domain: domainA)

        let trustB = PeerDirectTrustStore(defaults: nil)
        trustB.setPeersForTesting([
            PeerDirectTrustedPeer(
                deviceId: "phone-a", name: "iPhone", platform: "ios", spkiSha256: idA.spkiSha256,
                tools: ["device_status"], consent: ["deviceStatus": true],
                toolSpecs: nil, updatedAtMs: 1_800_000_000_000
            )
        ], domain: domainB)
        return (domainA, domainB, idA, idB, trustA, trustB)
    }

    // MARK: - §2 & §7 Offline Loopback Mutual Auth, Replay Rejection, Bidirectional RPC

    func testOfflineLoopbackHandshakeRejectsReplayAndSupportsReverseDialBidirectionalRPC() async throws {
        let env = try makeIdentitiesAndTrust()
        let clockMs: @Sendable () -> Int64 = { 1_800_000_000_000 }
        let nonceA = PeerDirectNonceReplayCache()
        let nonceB = PeerDirectNonceReplayCache()

        // Xiaomi (phone-b) dials iPhone (phone-a) hotspot (bDirection=.outbound, aDirection=.inbound)
        let pair1 = LoopbackTransport.makePair(aIdentity: env.idA, bIdentity: env.idB, aDirection: .inbound, bDirection: .outbound)
        let sessionA = PeerDirectSession(transport: pair1.a, localIdentity: env.idA, trustStore: env.trustA, nonceCache: nonceA, clockMs: clockMs)
        let sessionB = PeerDirectSession(transport: pair1.b, localIdentity: env.idB, trustStore: env.trustB, nonceCache: nonceB, clockMs: clockMs)

        let fixedNonceB = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE="
        let capsA = PeerDirectLocalCapabilities(name: "iPhone", platform: .ios, features: [.rpc, .transfer], tools: ["device_status"], consent: ["deviceStatus": true])
        let capsB = PeerDirectLocalCapabilities(name: "Xiaomi", platform: .android, features: [.rpc, .transfer, .screen], tools: ["android_virtual_screen_run", "device_status"], consent: ["virtualScreen": true, "deviceStatus": true])

        async let hsA = sessionA.performHandshake(localCapabilities: capsA, nonceOverride: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")
        async let hsB = sessionB.performHandshake(localCapabilities: capsB, nonceOverride: fixedNonceB)
        let (infoAtA, infoAtB) = try await (hsA, hsB)
        XCTAssertEqual(infoAtA.deviceId, "phone-b")
        XCTAssertEqual(infoAtA.features, [.rpc, .transfer, .screen])
        XCTAssertEqual(infoAtB.deviceId, "phone-a")

        // Replay of the SAME nonce within 10 minutes MUST be rejected
        let pairReplay = LoopbackTransport.makePair(aIdentity: env.idA, bIdentity: env.idB)
        let replayA = PeerDirectSession(transport: pairReplay.a, localIdentity: env.idA, trustStore: env.trustA, nonceCache: nonceA, clockMs: clockMs)
        let replayB = PeerDirectSession(transport: pairReplay.b, localIdentity: env.idB, trustStore: env.trustB, nonceCache: nonceB, clockMs: clockMs)
        async let rA: PeerDirectAuthenticatedPeerInfo = replayA.performHandshake(localCapabilities: capsA)
        async let rB: PeerDirectAuthenticatedPeerInfo = replayB.performHandshake(localCapabilities: capsB, nonceOverride: fixedNonceB)
        do {
            _ = try await (rA, rB)
            XCTFail("Expected nonce replay rejection")
        } catch {
            // Expected failure
        }

        // Now iPhone (listener side!) issues an RPC to Xiaomi (dialer side!) over the SAME connection, with NO cloud!
        let mgrA = PeerDirectSessionManager(trustStore: env.trustA, nonceCache: nonceA, clockMs: clockMs)
        let transferA = PeerDirectTransferManager(baseDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let routerA = PeerDirectRouter(sessionManager: mgrA, transferManager: transferA, clockMs: clockMs)
        await mgrA.setCallbacks(
            localCapabilitiesProvider: { capsA },
            onInboundTextFrame: { frame, peerInfo, _ in
                switch frame {
                case .rpcProgress(let prog): await routerA.handleInboundProgress(prog, fromPeer: peerInfo.deviceId)
                case .rpcResponse(let resp): await routerA.handleInboundResponse(resp, fromPeer: peerInfo.deviceId)
                default: break
                }
            }
        )
        await mgrA.adoptAuthenticatedSession(sessionA, info: infoAtA)

        // Xiaomi handles inbound RPC and returns completed result
        await sessionB.setHandlers(
            onTextFrame: { frame, _ in
                if case .rpcRequest(let req) = frame {
                    try? await sessionB.sendText(.rpcProgress(PeerDirectRPCProgressFrame(invocationId: req.invocationId, stage: .accepted, runId: nil)))
                    try? await sessionB.sendText(.rpcResponse(PeerDirectRPCResponseFrame(
                        invocationId: req.invocationId,
                        response: CrossDeviceCallResponse(callId: req.invocationId, status: "completed", result: .object(["runId": .string("remote-vd-1")]), error: nil),
                        transferId: nil
                    )))
                }
            },
            onBinaryFrame: nil,
            onClosed: nil
        )

        let routed = await routerA.invokeDeviceCall(
            targetDeviceId: "phone-b",
            request: CrossDeviceCallRequest(tool: "android_virtual_screen_run", arguments: ["action": .string("open")], waitSeconds: 20, conversationId: "c1"),
            legacyCloudInvoke: { _ in XCTFail("Must NOT hit cloud while direct READY"); throw MacGatewayError.unreachable },
            cloudRedeliveryInvoke: { _, _, _ in XCTFail("Must NOT redeliver while direct succeeds"); throw MacGatewayError.unreachable }
        )
        XCTAssertTrue(routed.usedDirect)
        XCTAssertFalse(routed.usedRedelivery)
        XCTAssertEqual(routed.response.status, "completed")
        XCTAssertEqual(routed.response.result?.objectValue?["runId"]?.stringValue, "remote-vd-1")

        let deferred = expectation(description: "late direct response delivered")
        let id = UUID().uuidString.lowercased()
        let early = await routerA.invokeDeviceCall(
            targetDeviceId: "phone-b", request: .init(tool: "device_status", waitSeconds: 0), invocationId: id,
            onDeferredResult: { result in
                XCTAssertEqual(result.response.callId, id)
                XCTAssertEqual(result.response.status, "completed")
                deferred.fulfill()
            },
            legacyCloudInvoke: { _ in XCTFail("Unexpected cloud request"); throw MacGatewayError.unreachable },
            cloudRedeliveryInvoke: { _, _, _ in XCTFail("Unexpected redelivery"); throw MacGatewayError.unreachable }
        )
        XCTAssertEqual(early.response.status, "pending")
        await fulfillment(of: [deferred], timeout: 2)

        await sessionA.close()
        await sessionB.close()
    }

    // MARK: - §5.1 Fault Injection: Zero-Send Legacy Cloud Fallback vs Post-Write Redelivery

    func testZeroSendUsesLegacyCloudWhilePostWriteTimeoutRedeliversSameInvocationId() async throws {
        let env = try makeIdentitiesAndTrust()
        let clockMs: @Sendable () -> Int64 = { 1_800_000_000_000 }
        let trustEmpty = PeerDirectTrustStore(defaults: nil)
        let mgrNoPeer = PeerDirectSessionManager(trustStore: trustEmpty, clockMs: clockMs)
        let transferMgr = PeerDirectTransferManager(baseDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let routerNoPeer = PeerDirectRouter(sessionManager: mgrNoPeer, transferManager: transferMgr, clockMs: clockMs)

        // 1. Zero-send (no trusted direct peer) -> legacy Cloud POST, NOT redelivery
        actor FallbackRecorder {
            var legacyCalled = false
            var capturedRedelivery: (String, Int64)?
            func markLegacy() { legacyCalled = true }
            func recordRedelivery(_ inv: String, _ deadline: Int64) { capturedRedelivery = (inv, deadline) }
        }
        let recorder = FallbackRecorder()
        let zeroSend = await routerNoPeer.invokeDeviceCall(
            targetDeviceId: "legacy-mac",
            request: CrossDeviceCallRequest(tool: "device_status", arguments: [:], waitSeconds: 5),
            legacyCloudInvoke: { req in
                await recorder.markLegacy()
                return CrossDeviceCallResponse(callId: "cloud-call-1", status: "completed", result: .object(["ok": .bool(true)]), error: nil)
            },
            cloudRedeliveryInvoke: { _, _, _ in
                XCTFail("Zero-send must use legacy Cloud, not redelivery")
                throw MacGatewayError.unreachable
            }
        )
        let didCallLegacy = await recorder.legacyCalled
        XCTAssertTrue(didCallLegacy)
        XCTAssertFalse(zeroSend.usedDirect)
        XCTAssertFalse(zeroSend.usedRedelivery)
        XCTAssertEqual(zeroSend.response.callId, "cloud-call-1")

        // 2. Post-write disconnect before accepted -> redelivers ONCE with SAME invocationId & original deadlineAt
        let pair = LoopbackTransport.makePair(aIdentity: env.idA, bIdentity: env.idB)
        let sA = PeerDirectSession(transport: pair.a, localIdentity: env.idA, trustStore: env.trustA, nonceCache: PeerDirectNonceReplayCache(), clockMs: clockMs)
        let sB = PeerDirectSession(transport: pair.b, localIdentity: env.idB, trustStore: env.trustB, nonceCache: PeerDirectNonceReplayCache(), clockMs: clockMs)
        let capsA = PeerDirectLocalCapabilities(name: "iPhone", platform: .ios, features: [.rpc, .transfer], tools: [], consent: [:])
        let capsB = PeerDirectLocalCapabilities(name: "Xiaomi", platform: .android, features: [.rpc, .transfer], tools: ["device_status"], consent: ["deviceStatus": true])
        async let h1 = sA.performHandshake(localCapabilities: capsA)
        async let h2 = sB.performHandshake(localCapabilities: capsB)
        let (infoA, _) = try await (h1, h2)

        let mgr = PeerDirectSessionManager(trustStore: env.trustA, clockMs: clockMs)
        let router = PeerDirectRouter(sessionManager: mgr, transferManager: transferMgr, clockMs: clockMs)
        await mgr.setCallbacks(
            localCapabilitiesProvider: { capsA },
            onPeerDisconnected: { peerId in await router.handlePeerDisconnected(peerId) }
        )
        await mgr.adoptAuthenticatedSession(sA, info: infoA)

        // Peer B drops the connection right after receiving rpc.request without replying
        await sB.setHandlers(
            onTextFrame: { frame, _ in
                if case .rpcRequest = frame {
                    await sB.close(code: 1006)
                }
            },
            onBinaryFrame: nil,
            onClosed: nil
        )

        let invId = "11111111-1111-4111-8111-111111111111"
        let redelivered = await router.invokeDeviceCall(
            targetDeviceId: "phone-b",
            request: CrossDeviceCallRequest(tool: "device_status", arguments: [:], waitSeconds: 5),
            invocationId: invId,
            legacyCloudInvoke: { _ in XCTFail("Post-write must NOT fall back to legacy Cloud without invocationId"); throw MacGatewayError.unreachable },
            cloudRedeliveryInvoke: { receivedInvId, receivedDeadline, _ in
                await recorder.recordRedelivery(receivedInvId, receivedDeadline)
                return CrossDeviceCallResponse(callId: "cloud-redeliv-99", status: "completed", result: .object(["via": .string("cloud")]), error: nil)
            }
        )
        let capturedRedelivery = await recorder.capturedRedelivery
        XCTAssertTrue(redelivered.usedRedelivery)
        XCTAssertEqual(capturedRedelivery?.0, invId)
        XCTAssertEqual(capturedRedelivery?.1, 1_800_000_030_000) // 30s tool cap from 1_800_000_000_000
        XCTAssertEqual(redelivered.response.callId, "cloud-redeliv-99")
        XCTAssertEqual(redelivered.response.status, "completed")
    }

    // MARK: - §5.2 Executor Single-Dedup Arbiter (Exactly-Once Side Effects, Conflict & Restart UNKNOWN)

    func testSimultaneousDirectAndCloudConsentChecksClaimOnce() async {
        actor Gate {
            var first: CheckedContinuation<Void, Never>?
            var count = 0
            func check() async -> Bool {
                if let first {
                    self.first = nil
                    first.resume()
                } else {
                    await withCheckedContinuation { first = $0 }
                }
                return true
            }
            func execute() -> IOSDeviceCallResultPayload {
                count += 1
                return IOSDeviceCallResultPayload(status: "ok", result: .object([:]), durationMs: 0)
            }
        }
        let gate = Gate()
        let arbiter = PeerDirectExecutionArbiter(persistenceURL: nil, clockMs: { 1000 })
        let id = UUID().uuidString.lowercased()
        @Sendable func invoke(_ callId: String) async -> IOSDeviceCallResultPayload {
            await arbiter.executeDeduplicated(
                domainKey: "cloud", requesterDeviceId: "requester", executorDeviceId: "target",
                call: IOSDeviceCallItem(callId: callId, tool: "device_clipboard_write",
                    args: ["text": .string("one")], deadlineAt: 31000, invocationId: id, requesterDeviceId: "requester"),
                isConsentAllowed: { _ in await gate.check() },
                runExecutor: { _ in await gate.execute() }
            )
        }
        async let direct = invoke(id)
        async let cloud = invoke("cloud-call")
        let results = await [direct, cloud]
        XCTAssertEqual(results.map(\.status), ["ok", "ok"])
        let runs = await gate.count
        XCTAssertEqual(runs, 1)
    }

    func testTLS13WebSocketListenerReceivesAuthenticatedMessage() async throws {
        let env = try makeIdentitiesAndTrust(now: Date())
        let queue = DispatchQueue(label: "test.peer.wss")
        let serverPin = expectation(description: "client verifies server pin")
        let clientPin = expectation(description: "server verifies client pin")
        let serverParameters = try XCTUnwrap(PeerDirectNWWebSocketTransport.makeTLSWebSocketParameters(
            localIdentity: env.idA, trustStore: env.trustA, verifyQueue: queue, isListener: true,
            onVerifiedPeer: { peer in
                XCTAssertEqual(peer.spkiSha256, env.idB.spkiSha256)
                clientPin.fulfill()
            }
        ))
        serverParameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: serverParameters)
        defer { listener.cancel() }
        let listening = expectation(description: "listening on loopback")
        let received = expectation(description: "RFC 6455 text message received")
        let message = try PeerDirectWireCodec.encodeTextFrame(.ping(seq: 1))
        listener.stateUpdateHandler = { if case .ready = $0 { listening.fulfill() } }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receiveMessage { data, context, complete, error in
                defer { connection.cancel() }
                XCTAssertNil(error)
                XCTAssertTrue(complete)
                XCTAssertEqual(data, message)
                let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                XCTAssertEqual(metadata?.opcode, .text)
                received.fulfill()
            }
        }
        listener.start(queue: queue)
        await fulfillment(of: [listening], timeout: 3)
        let clientParameters = try XCTUnwrap(PeerDirectNWWebSocketTransport.makeTLSWebSocketParameters(
            localIdentity: env.idB, trustStore: env.trustB, verifyQueue: queue,
            onVerifiedPeer: { peer in
                XCTAssertEqual(peer.spkiSha256, env.idA.spkiSha256)
                serverPin.fulfill()
            }
        ))
        let endpoint = try XCTUnwrap(PeerDirectNWWebSocketTransport.webSocketEndpoint(host: "127.0.0.1", port: try XCTUnwrap(listener.port)))
        let client = NWConnection(to: endpoint, using: clientParameters)
        defer { client.cancel() }
        client.start(queue: queue)
        let context = NWConnection.ContentContext(identifier: "test", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        client.send(content: message, contentContext: context, isComplete: true, completion: .contentProcessed { XCTAssertNil($0) })
        await fulfillment(of: [serverPin, clientPin, received], timeout: 5)
    }

    func testOldReadyTimerCannotCancelNextChunkOrAnotherPeer() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = PeerDirectTransferManager(baseDirectory: directory)
        let id = UUID().uuidString.lowercased()
        let sent = try await manager.sendTransfer(
            peerDeviceId: "B", transferId: id, kind: .file, filename: "test.txt", mimeType: "text/plain",
            source: try PeerDirectDataByteSource(data: Data([1])), initReadyBudgetMs: 150,
            sendText: { frame in
                switch frame {
                case .transferInit:
                    Task {
                        try await Task.sleep(for: .milliseconds(10))
                        await manager.handleInboundAck(.init(transferId: id, state: .ready, nextOffset: 0), fromPeer: "B")
                    }
                case .transferCommit:
                    await manager.handleInboundAck(.init(transferId: id, state: .committed, nextOffset: 1), fromPeer: "B")
                default: XCTFail("Unexpected control frame")
                }
            },
            sendBinary: { _ in
                Task {
                    try await Task.sleep(for: .milliseconds(20))
                    await manager.handlePeerDisconnected(peerDeviceId: "C")
                    try await Task.sleep(for: .milliseconds(200))
                    await manager.handleInboundAck(.init(transferId: id, state: .received, nextOffset: 1), fromPeer: "B")
                }
            }
        )
        XCTAssertEqual(sent, id)
    }

    func testRemoteResponseCannotSupplyLocalScreenshotPath() throws {
        let id = UUID().uuidString.lowercased()
        let remote = CrossDeviceCallResponse(callId: id, status: "completed", result: .object([
            "screenshot": .object(["imageRef": .string("/remote"), "directTransferId": .string(id)])
        ]))
        let delivered = PeerDirectRouter.attachDirectScreenshotIfPresent(remote, transferId: id, screenshotPath: "/local")
        XCTAssertEqual(delivered.localScreenshotPath, "/local")
        let decoded = try JSONDecoder().decode(CrossDeviceCallResponse.self, from: JSONEncoder().encode(delivered))
        XCTAssertNil(decoded.localScreenshotPath)
        XCTAssertNil(remote.localScreenshotPath)
    }

    func testLostCommitAckPreservesOriginalTransferId() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sender = PeerDirectTransferManager(baseDirectory: directory)
        let id = UUID().uuidString.lowercased()
        do {
            _ = try await sender.sendTransfer(
                peerDeviceId: "B", transferId: id, kind: .file, filename: "test.txt", mimeType: "text/plain",
                source: try PeerDirectDataByteSource(data: Data([1])),
                sendText: { frame in
                    switch frame {
                    case .transferInit:
                        await sender.handleInboundAck(.init(transferId: id, state: .ready, nextOffset: 0), fromPeer: "B")
                    case .transferCommit:
                        await sender.handlePeerDisconnected(peerDeviceId: "B")
                    default: XCTFail("Unexpected control frame")
                    }
                },
                sendBinary: { _ in
                    await sender.handleInboundAck(.init(transferId: id, state: .received, nextOffset: 1), fromPeer: "B")
                }
            )
            XCTFail("Missing receipt must not be reported as success")
        } catch let error as PeerDirectTransferError {
            XCTAssertEqual(error, .commitReceiptLost(transferId: id))
        }
    }

    func testKeychainIdentityUsableForTLS() throws {
        let domain = PeerDirectTrustDomain(cloudInstanceId: UUID().uuidString, selfDeviceId: "simulator")
        let store = PeerDirectIdentityStore()
        defer { store.deleteIdentity(for: domain) }
        let identity = try store.loadOrCreateIdentity(for: domain)
        let tls = try XCTUnwrap(identity.makeSecIdentity())
        var certificate: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(tls, &certificate), errSecSuccess)
        XCTAssertEqual(PeerDirectCrypto.spkiFingerprint(certificate: try XCTUnwrap(certificate)), identity.spkiSha256)
    }

    func testExecutionArbiterDeduplicatesAcrossChannelsDetectsConflictAndMarksRestartUnknown() async throws {
        let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent("arbiter-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let nowMs: @Sendable () -> Int64 = { 1_800_000_000_000 }
        let arbiter = PeerDirectExecutionArbiter(persistenceURL: tmpFile, clockMs: nowMs)
        let invId = "22222222-2222-4222-8222-222222222222"
        let deadline = Int64(1_800_000_030_000)

        actor Counter {
            var count = 0
            func inc() -> Int { count += 1; return count }
        }
        let sideEffects = Counter()

        let directCall = IOSDeviceCallItem(
            callId: invId, tool: "device_clipboard_write",
            args: ["text": .string("hello"), "b": .int(2)],
            deadlineAt: deadline, invocationId: invId, requesterDeviceId: "phone-b"
        )
        let cloudSseCall = IOSDeviceCallItem(
            callId: "cloud-call-abc", tool: "device_clipboard_write",
            args: ["b": .int(2), "text": .string("hello")], // reordered keys!
            deadlineAt: deadline, invocationId: invId, requesterDeviceId: "phone-b"
        )

        let res1 = await arbiter.executeDeduplicated(
            domainKey: "dom1", requesterDeviceId: "phone-b", executorDeviceId: "phone-a",
            call: directCall, isConsentAllowed: { _ in true },
            runExecutor: { _ in
                let c = await sideEffects.inc()
                return IOSDeviceCallResultPayload(status: "ok", result: .object(["run": .int(Int64(c))]), durationMs: 5)
            }
        )
        let res2 = await arbiter.executeDeduplicated(
            domainKey: "dom1", requesterDeviceId: "phone-b", executorDeviceId: "phone-a",
            call: cloudSseCall, isConsentAllowed: { _ in true },
            runExecutor: { _ in
                let c = await sideEffects.inc()
                return IOSDeviceCallResultPayload(status: "ok", result: .object(["run": .int(Int64(c))]), durationMs: 5)
            }
        )
        let totalRuns = await sideEffects.count
        XCTAssertEqual(totalRuns, 1)
        XCTAssertEqual(res1.status, "ok")
        XCTAssertEqual(res2.status, "ok")
        XCTAssertEqual(res2.result, .object(["run": .int(1)]))

        // Conflicting args for same invocationId -> invocation_conflict
        let conflictCall = IOSDeviceCallItem(
            callId: "cloud-call-diff", tool: "device_clipboard_write",
            args: ["text": .string("different")],
            deadlineAt: deadline, invocationId: invId, requesterDeviceId: "phone-b"
        )
        let conflictRes = await arbiter.executeDeduplicated(
            domainKey: "dom1", requesterDeviceId: "phone-b", executorDeviceId: "phone-a",
            call: conflictCall, isConsentAllowed: { _ in true },
            runExecutor: { _ in XCTFail("Must not run on conflict"); return IOSDeviceCallResultPayload(status: "ok", result: .null, durationMs: 0) }
        )
        XCTAssertEqual(PeerDirectExecutionArbiter.mapToClientResponse(invocationId: invId, payload: conflictRes).error?.code, "invocation_conflict")

        // Missing requesterDeviceId with invocationId -> denied
        let noReqRes = await arbiter.executeDeduplicated(
            domainKey: "dom1", requesterDeviceId: nil, executorDeviceId: "phone-a",
            call: directCall, isConsentAllowed: { _ in true },
            runExecutor: { _ in XCTFail("Must not run without requesterDeviceId"); return IOSDeviceCallResultPayload(status: "ok", result: .null, durationMs: 0) }
        )
        XCTAssertEqual(noReqRes.status, "denied")

        // Simulate crash leaving RUNNING record on disk -> reload marks it UNKNOWN and refuses re-execution
        let crashInvId = "33333333-3333-4333-8333-333333333333"
        let runningRec = PeerDirectInvocationRecord(
            key: "dom1|phone-b|phone-a|\(crashInvId)",
            domainKey: "dom1", requesterDeviceId: "phone-b", executorDeviceId: "phone-a",
            invocationId: crashInvId, tool: "device_status", canonicalArgsJSON: "{}",
            deadlineAt: deadline, state: .running, status: nil, resultJSON: nil, durationMs: nil, updatedAtMs: nowMs()
        )
        let rawMap = [runningRec.key: runningRec]
        try JSONEncoder().encode(rawMap).write(to: tmpFile)

        let restartedArbiter = PeerDirectExecutionArbiter(persistenceURL: tmpFile, clockMs: nowMs)
        let unknownRes = await restartedArbiter.executeDeduplicated(
            domainKey: "dom1", requesterDeviceId: "phone-b", executorDeviceId: "phone-a",
            call: IOSDeviceCallItem(callId: crashInvId, tool: "device_status", args: [:], deadlineAt: deadline, invocationId: crashInvId, requesterDeviceId: "phone-b"),
            isConsentAllowed: { _ in true },
            runExecutor: { _ in XCTFail("UNKNOWN record must NEVER re-execute"); return IOSDeviceCallResultPayload(status: "ok", result: .null, durationMs: 0) }
        )
        XCTAssertEqual(PeerDirectExecutionArbiter.mapToClientResponse(invocationId: crashInvId, payload: unknownRes).error?.code, "invocation_unknown")
    }

    // MARK: - §4.4 Streaming File & Screenshot Transfer Verification

    func testStreamingFileTransferIntegrityDuplicateCommitAndOversizeGuard() async throws {
        let dirA = FileManager.default.temporaryDirectory.appendingPathComponent("xfer-a-\(UUID().uuidString)")
        let dirB = FileManager.default.temporaryDirectory.appendingPathComponent("xfer-b-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }
        let sender = PeerDirectTransferManager(baseDirectory: dirA)
        let receiver = PeerDirectTransferManager(baseDirectory: dirB)

        actor CommittedBox {
            var receipts: [PeerDirectTransferReceipt] = []
            func add(_ r: PeerDirectTransferReceipt) { receipts.append(r) }
        }
        let committed = CommittedBox()
        await receiver.setCallbacks(onFileCommitted: { r in await committed.add(r) })

        // 1. Exact 3-byte abc.txt transfer matching §7 vector
        let payload = Data("abc".utf8)
        let source = try PeerDirectDataByteSource(data: payload)
        let tid = "00112233-4455-4677-8899-aabbccddeeff"
        let sentId = try await sender.sendTransfer(
            peerDeviceId: "phone-b",
            transferId: tid,
            kind: .file,
            filename: "abc.txt",
            mimeType: "text/plain",
            source: source,
            sendText: { frame in
                switch frame {
                case .transferInit(let initF):
                    let reply = await receiver.handleInboundInit(initF, senderDeviceId: "phone-a", domainKey: "dom1")
                    if case .transferAck(let ack) = reply { await sender.handleInboundAck(ack, fromPeer: "phone-b") }
                    if case .transferCancel(let c) = reply { await sender.handleInboundCancel(c, fromPeer: "phone-b") }
                case .transferCommit(let commitF):
                    let reply = await receiver.handleInboundCommit(commitF, senderDeviceId: "phone-a", domainKey: "dom1")
                    if case .transferAck(let ack) = reply { await sender.handleInboundAck(ack, fromPeer: "phone-b") }
                default: break
                }
            },
            sendBinary: { bin in
                let reply = await receiver.handleInboundChunk(bin, senderDeviceId: "phone-a")
                if case .transferAck(let ack) = reply { await sender.handleInboundAck(ack, fromPeer: "phone-b") }
                if case .transferCancel(let c) = reply { await sender.handleInboundCancel(c, fromPeer: "phone-b") }
            }
        )
        XCTAssertEqual(sentId, tid)
        let receipts = await committed.receipts
        XCTAssertEqual(receipts.count, 1)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: receipts[0].localPath)), payload)
        XCTAssertEqual(receipts[0].sha256, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

        // Duplicate commit replays committed without creating duplicate receipt!
        let dupCommitReply = await receiver.handleInboundCommit(PeerDirectTransferCommitFrame(transferId: tid), senderDeviceId: "phone-a", domainKey: "dom1")
        XCTAssertEqual(dupCommitReply, .transferAck(PeerDirectTransferAckFrame(transferId: tid, state: .committed, nextOffset: 3)))
        let receiptsAfterDup = await committed.receipts
        XCTAssertEqual(receiptsAfterDup.count, 1)

        // Duplicate init with mismatched metadata -> conflict
        let conflictInit = await receiver.handleInboundInit(
            PeerDirectTransferInitFrame(transferId: tid, kind: .file, filename: "evil.txt", mimeType: "text/plain", sizeBytes: 3, sha256: receipts[0].sha256, invocationId: nil),
            senderDeviceId: "phone-a", domainKey: "dom1"
        )
        XCTAssertEqual(conflictInit, .transferCancel(PeerDirectTransferCancelFrame(transferId: tid, code: .conflict)))

        // 2. Bad checksum cancels & cleans up temp file
        let badTid = "44444444-4444-4444-8444-444444444444"
        let badInit = await receiver.handleInboundInit(
            PeerDirectTransferInitFrame(transferId: badTid, kind: .file, filename: "bad.bin", mimeType: "application/octet-stream", sizeBytes: 3, sha256: String(repeating: "0", count: 64), invocationId: nil),
            senderDeviceId: "phone-a", domainKey: "dom1"
        )
        XCTAssertEqual(badInit, .transferAck(PeerDirectTransferAckFrame(transferId: badTid, state: .ready, nextOffset: 0)))
        let badChunkReply = await receiver.handleInboundChunk(
            PeerDirectBinaryFrame(kind: .transferChunk, id: badTid, seq: 1, value: 0, width: 0, height: 0, payload: payload),
            senderDeviceId: "phone-a"
        )
        XCTAssertEqual(badChunkReply, .transferCancel(PeerDirectTransferCancelFrame(transferId: badTid, code: .checksum)))

        // 3. Oversize > 512 MiB rejected
        let overTid = "55555555-5555-4555-8555-555555555555"
        let overInit = await receiver.handleInboundInit(
            PeerDirectTransferInitFrame(transferId: overTid, kind: .file, filename: "huge.bin", mimeType: "application/octet-stream", sizeBytes: PeerDirectWireLimits.maxTransferSizeBytes + 1, sha256: String(repeating: "a", count: 64), invocationId: nil),
            senderDeviceId: "phone-a", domainKey: "dom1"
        )
        XCTAssertEqual(overInit, .transferCancel(PeerDirectTransferCancelFrame(transferId: overTid, code: .invalid)))
    }

    // MARK: - Stage 4 Regression Tests (Race, Clock Skew, Keepalive, Tie-Break)

    func testSlowDirectSurvivesOfflineCloudRedeliveryAndWinsOverSlowCloud() async throws {
        let env = try makeIdentitiesAndTrust()
        let clockMs: @Sendable () -> Int64 = { 1_800_000_000_000 }
        let pair = LoopbackTransport.makePair(aIdentity: env.idA, bIdentity: env.idB)
        let sA = PeerDirectSession(transport: pair.a, localIdentity: env.idA, trustStore: env.trustA, nonceCache: PeerDirectNonceReplayCache(), clockMs: clockMs)
        let sB = PeerDirectSession(transport: pair.b, localIdentity: env.idB, trustStore: env.trustB, nonceCache: PeerDirectNonceReplayCache(), clockMs: clockMs)
        let capsA = PeerDirectLocalCapabilities(name: "iPhone", platform: .ios, features: [.rpc, .transfer], tools: [], consent: [:])
        let capsB = PeerDirectLocalCapabilities(name: "Xiaomi", platform: .android, features: [.rpc, .transfer], tools: ["device_status"], consent: ["deviceStatus": true])
        async let h1 = sA.performHandshake(localCapabilities: capsA)
        async let h2 = sB.performHandshake(localCapabilities: capsB)
        let (infoA, _) = try await (h1, h2)

        let mgr = PeerDirectSessionManager(trustStore: env.trustA, clockMs: clockMs)
        let transferMgr = PeerDirectTransferManager(baseDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let router = PeerDirectRouter(sessionManager: mgr, transferManager: transferMgr, clockMs: clockMs)
        await mgr.setCallbacks(
            localCapabilitiesProvider: { capsA },
            onInboundTextFrame: { frame, peerInfo, _ in
                switch frame {
                case .rpcProgress(let prog): await router.handleInboundProgress(prog, fromPeer: peerInfo.deviceId)
                case .rpcResponse(let resp): await router.handleInboundResponse(resp, fromPeer: peerInfo.deviceId)
                default: break
                }
            },
            onPeerDisconnected: { peerId in await router.handlePeerDisconnected(peerId) }
        )
        await mgr.adoptAuthenticatedSession(sA, info: infoA)

        // Peer B replies after 1,350 ms (slightly past the 1,200 ms accept budget) while staying connected
        await sB.setHandlers(
            onTextFrame: { frame, _ in
                if case .rpcRequest(let req) = frame {
                    Task {
                        try? await Task.sleep(for: .milliseconds(1_350))
                        try? await sB.sendText(.rpcResponse(PeerDirectRPCResponseFrame(
                            invocationId: req.invocationId,
                            response: CrossDeviceCallResponse(callId: req.invocationId, status: "completed", result: .object(["via": .string("direct-late")]), error: nil),
                            transferId: nil
                        )))
                    }
                }
            },
            onBinaryFrame: nil,
            onClosed: nil
        )

        // Subcase 1: Offline Cloud fails immediately -> direct still completes instead of aborting with result_unconfirmed
        let offlineRes = await router.invokeDeviceCall(
            targetDeviceId: "phone-b",
            request: CrossDeviceCallRequest(tool: "device_status", arguments: [:], waitSeconds: 5),
            legacyCloudInvoke: { _ in XCTFail("Must not use legacy fallback after socket write"); throw MacGatewayError.unreachable },
            cloudRedeliveryInvoke: { _, _, _ in throw MacGatewayError.unreachable }
        )
        XCTAssertTrue(offlineRes.usedDirect)
        XCTAssertEqual(offlineRes.response.status, "completed")
        XCTAssertEqual(offlineRes.response.result?.objectValue?["via"]?.stringValue, "direct-late")

        // Subcase 2: Slow Cloud (10s) -> direct terminal wins promptly (~1.35s) without waiting 10s
        let started = Date()
        let slowCloudRes = await router.invokeDeviceCall(
            targetDeviceId: "phone-b",
            request: CrossDeviceCallRequest(tool: "device_status", arguments: [:], waitSeconds: 5),
            legacyCloudInvoke: { _ in XCTFail("Must not use legacy fallback"); throw MacGatewayError.unreachable },
            cloudRedeliveryInvoke: { _, _, _ in
                try await Task.sleep(for: .seconds(10))
                return CrossDeviceCallResponse(callId: "cloud-slow", status: "completed", result: .object(["via": .string("cloud")]), error: nil)
            }
        )
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(slowCloudRes.usedDirect)
        XCTAssertEqual(slowCloudRes.response.status, "completed")
        XCTAssertLessThan(elapsed, 4.0)

        await sA.close()
        await sB.close()
    }

    func testArbiterAcceptsCrossDeviceClockSkewAndCapsErrorLength() async {
        let nowMs: @Sendable () -> Int64 = { 1_800_000_000_000 }
        let arbiter = PeerDirectExecutionArbiter(persistenceURL: nil, clockMs: nowMs)

        // Peer clock 5s ahead (within 15s skew tolerance) -> accepted
        let invSkew = UUID().uuidString.lowercased()
        let skewRes = await arbiter.executeDeduplicated(
            domainKey: "dom1", requesterDeviceId: "phone-b", executorDeviceId: "phone-a",
            call: IOSDeviceCallItem(
                callId: invSkew, tool: "device_status", args: [:],
                deadlineAt: nowMs() + 30_000 + 5_000, invocationId: invSkew, requesterDeviceId: "phone-b"
            ),
            isConsentAllowed: { _ in true },
            runExecutor: { _ in IOSDeviceCallResultPayload(status: "ok", result: .object([:]), durationMs: 1) }
        )
        XCTAssertEqual(skewRes.status, "ok")

        // Peer clock 20s ahead (beyond 15s skew tolerance) -> rejected
        let invOver = UUID().uuidString.lowercased()
        let overRes = await arbiter.executeDeduplicated(
            domainKey: "dom1", requesterDeviceId: "phone-b", executorDeviceId: "phone-a",
            call: IOSDeviceCallItem(
                callId: invOver, tool: "device_status", args: [:],
                deadlineAt: nowMs() + 30_000 + 20_000, invocationId: invOver, requesterDeviceId: "phone-b"
            ),
            isConsentAllowed: { _ in true },
            runExecutor: { _ in XCTFail("Must reject excessive deadline"); return IOSDeviceCallResultPayload(status: "ok", result: .null, durationMs: 0) }
        )
        XCTAssertEqual(PeerDirectExecutionArbiter.mapToClientResponse(invocationId: invOver, payload: overRes).error?.code, "invalid_deadline_at")

        // Mapped error message stays <= 240 chars even if input is long
        let mapped = PeerDirectExecutionArbiter.mapToClientResponse(
            invocationId: invOver,
            payload: IOSDeviceCallResultPayload(status: "error", result: .object(["message": .string(String(repeating: "x", count: 500))]), durationMs: 0)
        )
        XCTAssertLessThanOrEqual(mapped.error?.message.count ?? 999, 240)
    }

    func testIdleToActiveKeepaliveDoesNotCloseHealthySessionBeforeProbeTimeout() async throws {
        final class MonoBox: @unchecked Sendable {
            private let lock = NSLock()
            private var v: Int64 = 1_000
            func get() -> Int64 { lock.lock(); defer { lock.unlock() }; return v }
            func advance(_ delta: Int64) { lock.lock(); v += delta; lock.unlock() }
        }
        let mono = MonoBox()
        let env = try makeIdentitiesAndTrust()
        let clockMs: @Sendable () -> Int64 = { 1_800_000_000_000 }
        let pair = LoopbackTransport.makePair(aIdentity: env.idA, bIdentity: env.idB)
        let sA = PeerDirectSession(transport: pair.a, localIdentity: env.idA, trustStore: env.trustA, nonceCache: PeerDirectNonceReplayCache(), clockMs: clockMs, monotonicMs: { mono.get() })
        let sB = PeerDirectSession(transport: pair.b, localIdentity: env.idB, trustStore: env.trustB, nonceCache: PeerDirectNonceReplayCache(), clockMs: clockMs, monotonicMs: { mono.get() })
        let capsA = PeerDirectLocalCapabilities(name: "iPhone", platform: .ios, features: [.rpc, .transfer], tools: [], consent: [:])
        let capsB = PeerDirectLocalCapabilities(name: "Xiaomi", platform: .android, features: [.rpc, .transfer], tools: [], consent: [:])
        async let h1 = sA.performHandshake(localCapabilities: capsA)
        async let h2 = sB.performHandshake(localCapabilities: capsB)
        _ = try await (h1, h2)
        // Simulate 4s of idle silence before an RPC starts; ping goes out, then 300 ms passes with no pong yet.
        // Previously this falsely killed the session because silentMs (4,300) >= 1,200 even though ping was just sent!
        mono.advance(4_000)
        await sA.setActiveRPCCount(1)
        await sA.setHandlers(onTextFrame: { _, _ in }, onBinaryFrame: nil, onClosed: nil)
        try await Task.sleep(for: .milliseconds(350)) // first active keepalive tick sends ping
        mono.advance(300)
        try await Task.sleep(for: .milliseconds(350)) // second active keepalive tick: only 300 ms since ping sent!
        let stateAfter300 = await sA.state
        XCTAssertEqual(stateAfter300, .ready)

        // Once 1,200 ms elapses since ping was sent with still no inbound, keepalive closes the session
        mono.advance(1_000)
        try await Task.sleep(for: .milliseconds(400))
        let stateAfterTimeout = await sA.state
        XCTAssertEqual(stateAfterTimeout, .closed)
        await sB.close()
    }

    func testTieBreakReplacementNotifiesOldDisconnectBeforePublishingWinner() async throws {
        let env = try makeIdentitiesAndTrust()
        let clockMs: @Sendable () -> Int64 = { 1_800_000_000_000 }
        let capsA = PeerDirectLocalCapabilities(name: "iPhone", platform: .ios, features: [.rpc, .transfer], tools: [], consent: [:])
        let capsB = PeerDirectLocalCapabilities(name: "Xiaomi", platform: .android, features: [.rpc, .transfer], tools: [], consent: [:])

        // Session 1: inbound (initiated by phone-b, lexicographically larger -> loses tie-break)
        let pair1 = LoopbackTransport.makePair(aIdentity: env.idA, bIdentity: env.idB, aDirection: .inbound, bDirection: .outbound)
        let s1A = PeerDirectSession(transport: pair1.a, localIdentity: env.idA, trustStore: env.trustA, nonceCache: PeerDirectNonceReplayCache(), clockMs: clockMs)
        let s1B = PeerDirectSession(transport: pair1.b, localIdentity: env.idB, trustStore: env.trustB, nonceCache: PeerDirectNonceReplayCache(), clockMs: clockMs)
        async let hs1A = s1A.performHandshake(localCapabilities: capsA)
        async let hs1B = s1B.performHandshake(localCapabilities: capsB)
        let (info1, _) = try await (hs1A, hs1B)

        // Session 2: outbound (initiated by phone-a, lexicographically smaller -> wins tie-break)
        let pair2 = LoopbackTransport.makePair(aIdentity: env.idA, bIdentity: env.idB, aDirection: .outbound, bDirection: .inbound)
        let s2A = PeerDirectSession(transport: pair2.a, localIdentity: env.idA, trustStore: env.trustA, nonceCache: PeerDirectNonceReplayCache(), clockMs: clockMs)
        let s2B = PeerDirectSession(transport: pair2.b, localIdentity: env.idB, trustStore: env.trustB, nonceCache: PeerDirectNonceReplayCache(), clockMs: clockMs)
        async let hs2A = s2A.performHandshake(localCapabilities: capsA)
        async let hs2B = s2B.performHandshake(localCapabilities: capsB)
        let (info2, _) = try await (hs2A, hs2B)

        let idStore = PeerDirectIdentityStore(inMemoryOnly: true)
        let mgr = PeerDirectSessionManager(identityStore: idStore, trustStore: env.trustA, clockMs: clockMs)
        _ = await mgr.configure(domain: env.domainA)

        actor EventLog {
            var sessionVisibleDuringDisconnect: String? = "unset"
            func record(_ id: String?) { sessionVisibleDuringDisconnect = id }
        }
        let log = EventLog()
        await mgr.setCallbacks(
            localCapabilitiesProvider: { capsA },
            onPeerDisconnected: { peerId in
                let active = await mgr.readySession(for: peerId)
                await log.record(active?.id)
            }
        )

        let adopted1 = await mgr.adoptAuthenticatedSession(s1A, info: info1)
        XCTAssertTrue(adopted1)
        let adopted2 = await mgr.adoptAuthenticatedSession(s2A, info: info2)
        XCTAssertTrue(adopted2)

        // During disconnect notification of replaced session 1, winner session 2 must NOT yet be published!
        let visibleDuringDisconnect = await log.sessionVisibleDuringDisconnect
        XCTAssertNil(visibleDuringDisconnect)
        let finalActive = await mgr.readySession(for: "phone-b")
        let finalActiveId = await finalActive?.id
        let expectedWinnerId = await s2A.id
        XCTAssertEqual(finalActiveId, expectedWinnerId)

        await s1A.close()
        await s1B.close()
        await s2A.close()
        await s2B.close()
    }

    func testKeepaliveSleepIntervalsMatchIdle15sAndActive500ms() {
        // Idle with fresh inbound: sleeps full 15s idlePingIntervalMs (not 5s chunks).
        XCTAssertEqual(
            PeerDirectSession.nextKeepaliveSleepMs(
                isActive: false,
                nowMs: 10_000,
                lastValidInboundMonoMs: 10_000,
                outstandingPingSentMonoMs: nil
            ),
            PeerDirectNetworkConstants.idlePingIntervalMs
        )
        // Idle with partial silence: sleeps exact remaining time to 15s.
        XCTAssertEqual(
            PeerDirectSession.nextKeepaliveSleepMs(
                isActive: false,
                nowMs: 16_000,
                lastValidInboundMonoMs: 10_000,
                outstandingPingSentMonoMs: nil
            ),
            9_000
        )
        // Idle awaiting pong: sleeps full remaining 5s timeout (not 1s chunks).
        XCTAssertEqual(
            PeerDirectSession.nextKeepaliveSleepMs(
                isActive: false,
                nowMs: 25_000,
                lastValidInboundMonoMs: 10_000,
                outstandingPingSentMonoMs: 25_000
            ),
            PeerDirectNetworkConstants.idleNoInboundTimeoutMs
        )
        // Active RPC: uses 500ms activePingIntervalMs (not 250ms).
        XCTAssertEqual(
            PeerDirectSession.nextKeepaliveSleepMs(
                isActive: true,
                nowMs: 10_000,
                lastValidInboundMonoMs: 10_000,
                outstandingPingSentMonoMs: nil
            ),
            PeerDirectNetworkConstants.activePingIntervalMs
        )
        XCTAssertEqual(
            PeerDirectSession.nextKeepaliveSleepMs(
                isActive: true,
                nowMs: 10_500,
                lastValidInboundMonoMs: 10_000,
                outstandingPingSentMonoMs: 10_500
            ),
            PeerDirectNetworkConstants.activePingIntervalMs
        )
    }

    func testSessionManagerStopsBonjourBrowserWhenNoTrustedPeersOrAllPeersReady() async throws {
        let env = try makeIdentitiesAndTrust()
        let clockMs: @Sendable () -> Int64 = { 1_800_000_000_000 }
        let capsA = PeerDirectLocalCapabilities(name: "iPhone", platform: .ios, features: [.rpc, .transfer], tools: [], consent: [:])
        let capsB = PeerDirectLocalCapabilities(name: "Xiaomi", platform: .android, features: [.rpc, .transfer], tools: [], consent: [:])

        // 1) Zero trusted peers -> NWBrowser must stay off even when foreground active.
        let emptySuite = "test.pd.empty.\(UUID().uuidString)"
        let emptyDefaults = UserDefaults(suiteName: emptySuite)!
        defer { emptyDefaults.removePersistentDomain(forName: emptySuite) }
        let emptyTrust = PeerDirectTrustStore(defaults: emptyDefaults)
        let emptyMgr = PeerDirectSessionManager(
            identityStore: PeerDirectIdentityStore(inMemoryOnly: true),
            trustStore: emptyTrust,
            clockMs: clockMs
        )
        _ = await emptyMgr.configure(domain: env.domainA)
        await emptyMgr.setForegroundActive(true)
        let emptyActive = await emptyMgr.isBrowserActive
        XCTAssertFalse(emptyActive, "No trusted peers must not start NWBrowser")
        await emptyMgr.setForegroundActive(false)

        // 2) Trusted unready peer -> NWBrowser starts; once all trusted peers are READY -> NWBrowser stops; on disconnect -> restarts.
        let mgr = PeerDirectSessionManager(
            identityStore: PeerDirectIdentityStore(inMemoryOnly: true),
            trustStore: env.trustA,
            clockMs: clockMs
        )
        await mgr.setCallbacks(localCapabilitiesProvider: { capsA })
        _ = await mgr.configure(domain: env.domainA)
        await mgr.setForegroundActive(true)
        let activeWhileUnready = await mgr.isBrowserActive
        XCTAssertTrue(activeWhileUnready, "Unready trusted peer in foreground must run NWBrowser")

        let pair = LoopbackTransport.makePair(aIdentity: env.idA, bIdentity: env.idB)
        let sA = PeerDirectSession(transport: pair.a, localIdentity: env.idA, trustStore: env.trustA, nonceCache: PeerDirectNonceReplayCache(), clockMs: clockMs)
        let sB = PeerDirectSession(transport: pair.b, localIdentity: env.idB, trustStore: env.trustB, nonceCache: PeerDirectNonceReplayCache(), clockMs: clockMs)
        async let hsA = sA.performHandshake(localCapabilities: capsA)
        async let hsB = sB.performHandshake(localCapabilities: capsB)
        let (infoA, _) = try await (hsA, hsB)

        let adopted = await mgr.adoptAuthenticatedSession(sA, info: infoA)
        XCTAssertTrue(adopted)
        let activeWhenAllReady = await mgr.isBrowserActive
        XCTAssertFalse(activeWhenAllReady, "NWBrowser must stop once all trusted peers are READY")

        // Disconnecting the peer must restart NWBrowser on-demand in foreground.
        await sA.close(code: 1006)
        await sB.close(code: 1000)
        for _ in 0..<20 {
            if await mgr.isBrowserActive { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let restartedAfterDisconnect = await mgr.isBrowserActive
        XCTAssertTrue(restartedAfterDisconnect, "Peer disconnect must restart NWBrowser on-demand")

        await mgr.setForegroundActive(false)
        let activeInBackground = await mgr.isBrowserActive
        XCTAssertFalse(activeInBackground)
    }
}

import CryptoKit
import Network
import XCTest
@testable import iosApp

final class PeerDirectWireTests: XCTestCase {

    // MARK: - §7 Shared Cross-Platform Test Vectors

    func testSharedSignatureInputVectorMatchesExactSHA256() {
        let helloA = #"{"type":"hello","v":1,"from":"phone-a","to":"phone-b","nonce":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","platform":"ios","name":"iPhone","features":["rpc","transfer"],"tools":[],"consent":{}}"#
        let helloB = #"{"type":"hello","v":1,"from":"phone-b","to":"phone-a","nonce":"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=","platform":"android","name":"Xiaomi","features":["rpc","transfer","screen"],"tools":["android_virtual_screen_run"],"consent":{"virtualScreen":true}}"#

        let signingInput = PeerDirectCrypto.handshakeSigningInput(
            signerHelloRawUTF8: Data(helloA.utf8),
            peerHelloRawUTF8: Data(helloB.utf8)
        )
        let digestHex = SHA256.hash(data: signingInput).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digestHex, "4ad09aaed5e4e3579e8df461bc01e074cf9fd5319992cdf988e7e4879314f91d")

        // Also verify both JSONL lines decode strictly as valid hello frames
        XCTAssertNoThrow(try PeerDirectWireCodec.decodeTextFrame(Data(helloA.utf8)))
        XCTAssertNoThrow(try PeerDirectWireCodec.decodeTextFrame(Data(helloB.utf8)))
    }

    func testShared51ByteBinaryFrameVectorMatchesByteForByte() throws {
        let frame = PeerDirectBinaryFrame(
            kind: .transferChunk,
            id: "00112233-4455-4677-8899-aabbccddeeff",
            seq: 1,
            value: 0,
            width: 0,
            height: 0,
            payload: Data("abc".utf8)
        )
        let encoded = try PeerDirectWireCodec.encodeBinaryFrame(frame)
        XCTAssertEqual(encoded.count, 51)
        let hex = encoded.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(
            hex,
            "415044310200003000112233445546778899aabbccddeeff000000010000000000000000000000030000000000000000616263"
        )
        let decoded = try PeerDirectWireCodec.decodeBinaryFrame(encoded)
        XCTAssertEqual(decoded, frame)
    }

    // MARK: - §4.1 All 14 Text Frames Positive & Negative Schema Validation

    func testAll14TextFrameTypesRoundTripStrictly() throws {
        let uuid1 = "11111111-1111-4111-8111-111111111111"
        let uuid2 = "00112233-4455-4677-8899-aabbccddeeff"
        let nonce = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        let sha = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

        let frames: [PeerDirectTextFrame] = [
            .hello(PeerDirectHelloFrame(v: 1, from: "phone-a", to: "phone-b", nonce: nonce, platform: .ios, name: "iPhone", features: [.rpc, .transfer], tools: ["device_status"], consent: ["deviceStatus": true]), rawUTF8: Data()),
            .helloAck(PeerDirectHelloAckFrame(nonce: nonce, sig: Data([1, 2, 3, 4]).base64EncodedString())),
            .ping(seq: 1),
            .pong(seq: 1),
            .rpcRequest(PeerDirectRPCRequestFrame(invocationId: uuid1, deadlineAt: 1_800_000_060_000, request: CrossDeviceCallRequest(tool: "android_virtual_screen_run", arguments: ["action": .string("open")], waitSeconds: 20, conversationId: "c1"))),
            .rpcProgress(PeerDirectRPCProgressFrame(invocationId: uuid1, stage: .running, runId: "remote-vd-1")),
            .rpcResponse(PeerDirectRPCResponseFrame(invocationId: uuid1, response: CrossDeviceCallResponse(callId: uuid1, status: "completed", result: .object(["runId": .string("remote-vd-1")]), error: nil), transferId: uuid2)),
            .screenSubscribe(PeerDirectScreenSubscribeFrame(streamId: uuid2, runId: "remote-vd-1", invocationId: uuid1, maxEdgePx: 960, maxFps: 10)),
            .screenAck(PeerDirectScreenAckFrame(streamId: uuid2, seq: 7)),
            .screenUnsubscribe(PeerDirectScreenUnsubscribeFrame(streamId: uuid2, reason: .hidden)),
            .transferInit(PeerDirectTransferInitFrame(transferId: uuid2, kind: .file, filename: "abc.txt", mimeType: "text/plain", sizeBytes: 3, sha256: sha, invocationId: nil)),
            .transferInit(PeerDirectTransferInitFrame(transferId: uuid2, kind: .screenshot, filename: "shot.jpg", mimeType: "image/jpeg", sizeBytes: 1200, sha256: sha, invocationId: uuid1)),
            .transferAck(PeerDirectTransferAckFrame(transferId: uuid2, state: .received, nextOffset: 3)),
            .transferCommit(PeerDirectTransferCommitFrame(transferId: uuid2)),
            .transferCancel(PeerDirectTransferCancelFrame(transferId: uuid2, code: .checksum)),
        ]

        for frame in frames {
            let encoded = try PeerDirectWireCodec.encodeTextFrame(frame)
            let decoded = try PeerDirectWireCodec.decodeTextFrame(encoded)
            if case .hello(let expectedH, _) = frame, case .hello(let actualH, let raw) = decoded {
                XCTAssertEqual(actualH, expectedH)
                XCTAssertEqual(raw, encoded)
            } else {
                XCTAssertEqual(decoded, frame)
            }
        }
    }

    func testStrictWireParserRejectsMalformedAndSchemaViolatingFrames() {
        let uuid1 = "11111111-1111-4111-8111-111111111111"
        let sha = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

        // UTF-8 BOM rejected
        let bomPayload = Data([0xEF, 0xBB, 0xBF]) + Data(#"{"type":"ping","seq":1}"#.utf8)
        XCTAssertThrowsError(try PeerDirectWireCodec.decodeTextFrame(bomPayload))

        // Duplicate key rejected
        let dupKey = Data(#"{"type":"ping","seq":1,"seq":2}"#.utf8)
        XCTAssertThrowsError(try PeerDirectWireCodec.decodeTextFrame(dupKey))

        // Unknown type & extra properties rejected
        XCTAssertThrowsError(try PeerDirectWireCodec.decodeTextFrame(Data(#"{"type":"unknown","seq":1}"#.utf8)))
        XCTAssertThrowsError(try PeerDirectWireCodec.decodeTextFrame(Data(#"{"type":"ping","seq":1,"extra":true}"#.utf8)))
        XCTAssertThrowsError(try PeerDirectWireCodec.decodeTextFrame(Data(#"{"type":"ping","seq":0}"#.utf8)))

        // Uppercase or non-v4 UUID rejected
        XCTAssertThrowsError(try PeerDirectWireCodec.decodeTextFrame(Data(#"{"type":"transfer.commit","transferId":"11111111-1111-4111-8111-11111111111A"}"#.utf8)))
        XCTAssertThrowsError(try PeerDirectWireCodec.decodeTextFrame(Data(#"{"type":"transfer.commit","transferId":"11111111-1111-3111-8111-111111111111"}"#.utf8)))

        // rpc.response oneOf violations (failed with non-null result, pending with error, callId != invocationId)
        let badFailed = #"{"type":"rpc.response","invocationId":"\#(uuid1)","response":{"callId":"\#(uuid1)","status":"failed","result":{},"error":{"code":"x","message":"y"}}}"#
        XCTAssertThrowsError(try PeerDirectWireCodec.decodeTextFrame(Data(badFailed.utf8)))
        let badPending = #"{"type":"rpc.response","invocationId":"\#(uuid1)","response":{"callId":"\#(uuid1)","status":"pending","result":null,"error":{"code":"x","message":"y"}}}"#
        XCTAssertThrowsError(try PeerDirectWireCodec.decodeTextFrame(Data(badPending.utf8)))

        // transfer.init oneOf violations (file with invocationId, screenshot without invocationId, screenshot non-jpeg)
        let badFileInit = #"{"type":"transfer.init","transferId":"\#(uuid1)","kind":"file","filename":"a.txt","mimeType":"text/plain","sizeBytes":3,"sha256":"\#(sha)","invocationId":"\#(uuid1)"}"#
        XCTAssertThrowsError(try PeerDirectWireCodec.decodeTextFrame(Data(badFileInit.utf8)))
        let badShotInit = #"{"type":"transfer.init","transferId":"\#(uuid1)","kind":"screenshot","filename":"a.png","mimeType":"image/png","sizeBytes":3,"sha256":"\#(sha)","invocationId":"\#(uuid1)"}"#
        XCTAssertThrowsError(try PeerDirectWireCodec.decodeTextFrame(Data(badShotInit.utf8)))

        // Oversized text frame (> 131,072 bytes) -> 1009
        let huge = Data(repeating: 0x20, count: PeerDirectWireLimits.maxTextFrameBytes + 1)
        do {
            _ = try PeerDirectWireCodec.decodeTextFrame(huge)
            XCTFail("Expected messageTooLarge")
        } catch let err as PeerDirectWireError {
            XCTAssertEqual(err, .messageTooLarge)
            XCTAssertEqual(err.webSocketCloseCode, 1009)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Int64.min in JSON arguments must NOT crash StrictJSONParser (overflow trap)
        let minIntReq = #"{"type":"rpc.request","invocationId":"\#(uuid1)","deadlineAt":1800000060000,"request":{"tool":"device_status","arguments":{"minInt":-9223372036854775808},"waitSeconds":5}}"#
        XCTAssertNoThrow(try PeerDirectWireCodec.decodeTextFrame(Data(minIntReq.utf8)))

        // Oversized transfer.chunk (> 65,536 bytes) -> 1009 messageTooLarge
        var oversizeChunk = Data([0x41, 0x50, 0x44, 0x31, 0x02, 0x00, 0x00, 0x30])
        oversizeChunk.append(PeerDirectWireCodec.uuidDisplayHexBytes(uuid1)!)
        var seqBE = UInt32(1).bigEndian
        withUnsafeBytes(of: &seqBE) { oversizeChunk.append(contentsOf: $0) }
        var offBE = UInt64(0).bigEndian
        withUnsafeBytes(of: &offBE) { oversizeChunk.append(contentsOf: $0) }
        let overLen = UInt32(PeerDirectWireLimits.maxTransferChunkBytes + 1)
        var lenBE = overLen.bigEndian
        withUnsafeBytes(of: &lenBE) { oversizeChunk.append(contentsOf: $0) }
        oversizeChunk.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0]) // width, height, reserved
        oversizeChunk.append(Data(repeating: 0x41, count: Int(overLen)))
        do {
            _ = try PeerDirectWireCodec.decodeBinaryFrame(oversizeChunk)
            XCTFail("Expected messageTooLarge for oversized transfer chunk")
        } catch let err as PeerDirectWireError {
            XCTAssertEqual(err, .messageTooLarge)
            XCTAssertEqual(err.webSocketCloseCode, 1009)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - §2 X.509 Certificate, SPKI Pinning & Trust Store

    func testSelfSignedP256CertificateVerificationAndSPKIPinMatchMacGatewayDelegate() throws {
        let domain = PeerDirectTrustDomain(cloudInstanceId: "cloud-1", selfDeviceId: "phone-a")
        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let identity = try PeerDirectLocalIdentity.ephemeralForTesting(domain: domain, now: fixedNow)

        let verified = try PeerDirectCrypto.verifySelfSignedP256Certificate(der: identity.certificateDER, now: fixedNow)
        XCTAssertEqual(verified.spkiSha256, identity.spkiSha256)
        XCTAssertTrue(PeerDirectIdentityInfo.isValidSpkiSha256(verified.spkiSha256))

        // Must match MacGatewayPinningDelegate.spkiFingerprint(of:) identically (§2)
        let secCert = try XCTUnwrap(identity.secCertificate)
        XCTAssertEqual(MacGatewayPinningDelegate.spkiFingerprint(of: secCert), identity.spkiSha256)

        // Expired certificate rejected
        let future = fixedNow.addingTimeInterval(400 * 86_400)
        XCTAssertThrowsError(try PeerDirectCrypto.verifySelfSignedP256Certificate(der: identity.certificateDER, now: future))

        // Tampered certificate rejected
        var tampered = identity.certificateDER
        tampered[tampered.count - 1] ^= 0xFF
        XCTAssertThrowsError(try PeerDirectCrypto.verifySelfSignedP256Certificate(der: tampered, now: fixedNow))

        // Certificate renewal preserves the exact same private key & SPKI fingerprint
        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            var value: Date
            init(_ v: Date) { value = v }
            func get() -> Date { lock.lock(); defer { lock.unlock() }; return value }
            func set(_ v: Date) { lock.lock(); value = v; lock.unlock() }
        }
        let clock = ClockBox(fixedNow)
        let store = PeerDirectIdentityStore(inMemoryOnly: true, nowProvider: { clock.get() })
        let id1 = try store.loadOrCreateIdentity(for: domain)
        clock.set(fixedNow.addingTimeInterval(350 * 86_400)) // within 30d renewal window
        let id2 = try store.loadOrCreateIdentity(for: domain)
        XCTAssertEqual(id1.spkiSha256, id2.spkiSha256)
        XCTAssertGreaterThan(id2.notAfter, id1.notAfter)
    }

    func testTrustStoreAuthoritativeSyncProtectsAgainstLegacyPartialResponses() throws {
        let domain = PeerDirectTrustDomain(cloudInstanceId: "cloud-1", selfDeviceId: "phone-a")
        let idA = try PeerDirectLocalIdentity.ephemeralForTesting(domain: domain)
        let idB = try PeerDirectLocalIdentity.ephemeralForTesting(domain: PeerDirectTrustDomain(cloudInstanceId: "cloud-1", selfDeviceId: "phone-b"))
        let trustStore = PeerDirectTrustStore(defaults: nil)

        let snapA = IOSPairedDeviceCapabilitiesSnapshot(
            deviceId: "phone-a", deviceName: "iPhone", platform: "ios", protocol: "device-tool/1",
            appVersion: "2.0", tools: [], consent: [:], live: true, updatedAtMs: 1, peerDirect: idA.identityInfo
        )
        let snapB = IOSPairedDeviceCapabilitiesSnapshot(
            deviceId: "phone-b", deviceName: "Xiaomi", platform: "android", protocol: "device-tool/1",
            appVersion: "2.0", tools: ["android_virtual_screen_run"], consent: ["virtualScreen": true], live: false, updatedAtMs: 0, peerDirect: idB.identityInfo
        )

        // Missing X-Amber-Peer-Direct header must NOT overwrite or delete trust
        let legacyOutcome = trustStore.replaceFromAuthoritativeCloudSync(
            domain: domain, selfSpkiSha256: idA.spkiSha256, snapshots: [snapA, snapB], peerDirectHeaderPresent: false
        )
        XCTAssertFalse(legacyOutcome.accepted)
        XCTAssertTrue(trustStore.trustedPeers(for: domain).isEmpty)

        // Authoritative sync succeeds
        let okOutcome = trustStore.replaceFromAuthoritativeCloudSync(
            domain: domain, selfSpkiSha256: idA.spkiSha256, snapshots: [snapA, snapB], peerDirectHeaderPresent: true
        )
        XCTAssertTrue(okOutcome.accepted)
        XCTAssertEqual(okOutcome.trustedPeers.map(\.deviceId), ["phone-b"])

        // Legacy partial list without header after sync must NOT delete phone-b
        let partialLegacy = trustStore.replaceFromAuthoritativeCloudSync(
            domain: domain, selfSpkiSha256: idA.spkiSha256, snapshots: [snapA], peerDirectHeaderPresent: false
        )
        XCTAssertFalse(partialLegacy.accepted)
        XCTAssertEqual(trustStore.trustedPeers(for: domain).map(\.deviceId), ["phone-b"])

        // Authoritative sync removing phone-b reports phone-b in removedPeerIds
        let removeOutcome = trustStore.replaceFromAuthoritativeCloudSync(
            domain: domain, selfSpkiSha256: idA.spkiSha256, snapshots: [snapA], peerDirectHeaderPresent: true
        )
        XCTAssertTrue(removeOutcome.accepted)
        XCTAssertEqual(removeOutcome.removedPeerIds, ["phone-b"])
        XCTAssertTrue(trustStore.trustedPeers(for: domain).isEmpty)
    }

    func testAddressFilterAndTieBreakingRules() {
        XCTAssertTrue(PeerDirectAddressFilter.isEligibleLocalUnicastHost("172.20.10.1"))
        XCTAssertTrue(PeerDirectAddressFilter.isEligibleLocalUnicastHost("192.168.43.1"))
        XCTAssertTrue(PeerDirectAddressFilter.isEligibleLocalUnicastHost("192.168.43.1%en0"))
        XCTAssertTrue(PeerDirectAddressFilter.isEligibleLocalUnicastHost("10.0.0.2"))
        XCTAssertTrue(PeerDirectAddressFilter.isEligibleLocalUnicastHost("fe80::1%en0"))
        XCTAssertTrue(PeerDirectAddressFilter.isEligibleLocalUnicastHost("::ffff:172.20.10.2"))
        XCTAssertTrue(PeerDirectAddressFilter.isEligibleLocalUnicastHost("::ffff:192.168.43.1%en0"))
        XCTAssertFalse(PeerDirectAddressFilter.isEligibleLocalUnicastHost("::ffff:127.0.0.1"))
        XCTAssertFalse(PeerDirectAddressFilter.isEligibleLocalUnicastHost("::ffff:8.8.8.8"))
        XCTAssertFalse(PeerDirectAddressFilter.isEligibleLocalUnicastHost("127.0.0.1"))
        XCTAssertFalse(PeerDirectAddressFilter.isEligibleLocalUnicastHost("8.8.8.8"))
        XCTAssertFalse(PeerDirectAddressFilter.isEligibleLocalUnicastHost("192.168.1.255"))
        XCTAssertFalse(PeerDirectAddressFilter.isEligibleLocalUnicastHost("224.0.0.251"))

        // NWWebSocket endpoint construction handles IPv4 zone suffixes (e.g. NWPath.gateways "192.168.43.1%en0") and IPv6 zones
        let port = NWEndpoint.Port(rawValue: PeerDirectNetworkConstants.port)!
        XCTAssertNotNil(PeerDirectNWWebSocketTransport.webSocketEndpoint(host: "192.168.43.1%en0", port: port))
        XCTAssertNotNil(PeerDirectNWWebSocketTransport.webSocketEndpoint(host: "172.20.10.1", port: port))
        XCTAssertNotNil(PeerDirectNWWebSocketTransport.webSocketEndpoint(host: "fe80::1%en0", port: port))

        // Tie-breaking: lexicographically smaller initiator deviceId wins
        XCTAssertTrue(PeerDirectAddressFilter.shouldKeepFirstConnection(
            selfDeviceId: "phone-a", peerDeviceId: "phone-b",
            firstDirection: .outbound, firstInitiatorNonceRaw: Data([9]),
            secondDirection: .inbound, secondInitiatorNonceRaw: Data([1])
        ))
        // Same direction: smaller initiator nonce wins
        XCTAssertFalse(PeerDirectAddressFilter.shouldKeepFirstConnection(
            selfDeviceId: "phone-a", peerDeviceId: "phone-b",
            firstDirection: .outbound, firstInitiatorNonceRaw: Data([9]),
            secondDirection: .outbound, secondInitiatorNonceRaw: Data([1])
        ))
    }
}

import CryptoKit
import Foundation
import Network
import Security
import UIKit

// MARK: - §2 & §3 Transport Abstraction (Supports Real NWConnection TLS 1.3 WSS + Deterministic Loopback Tests)

enum PeerDirectTransportMessage: Equatable, Sendable {
    case text(Data)
    case binary(Data)
}

enum PeerDirectConnectionDirection: Equatable, Sendable {
    case outbound
    case inbound
}

protocol PeerDirectWireTransport: AnyObject, Sendable {
    var verifiedPeerSpkiSha256: String { get }
    var verifiedPeerPublicKey: P256.Signing.PublicKey { get }
    var direction: PeerDirectConnectionDirection { get }

    func send(_ message: PeerDirectTransportMessage) async throws
    func receive() async throws -> PeerDirectTransportMessage
    func close(code: UInt16) async
}

// MARK: - §3 Discovery & Endpoint Filtering Helpers

enum PeerDirectNetworkConstants {
    static let port: UInt16 = 47824
    static let bonjourType = "_amber-peer._tcp"
    static let handshakeTimeoutMs: Int64 = 1_200
    static let idlePingIntervalMs: Int64 = 15_000
    static let activePingIntervalMs: Int64 = 500
    static let idleNoInboundTimeoutMs: Int64 = 5_000
    static let activeNoInboundTimeoutMs: Int64 = 1_200
    static let pathDebounceMs: Int64 = 300
    static let maxConcurrentDialsPerGeneration = 2
    static let maxBackoffFailures = 6
    static let backoffScheduleSeconds: [Double] = [1, 2, 4, 8, 16, 30]
}

enum PeerDirectAddressFilter {
    /// Returns true only for local-link unicast IPv4/IPv6 addresses (RFC1918, IPv4 link-local, IPv6 ULA/fe80::),
    /// excluding loopback, broadcast, multicast, unspecified, and public/cellular addresses (§3).
    static func isEligibleLocalUnicastHost(_ rawHost: String) -> Bool {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // Strip IPv6 zone scope (%en0 / %bridge100) for address classification, preserving it when dialing.
        let hostWithoutZone = trimmed.split(separator: "%", maxSplits: 1).first.map(String.init) ?? trimmed

        var ipv4 = in_addr()
        if inet_pton(AF_INET, hostWithoutZone, &ipv4) == 1 {
            return isEligibleLocalUnicastIPv4(UInt32(bigEndian: ipv4.s_addr))
        }

        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, hostWithoutZone, &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: ipv6) { Array($0) }
            guard bytes.count == 16 else { return false }
            // Unwrap IPv4-mapped IPv6 addresses (::ffff:a.b.c.d) delivered by dual-stack sockets.
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                let mapped = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16)
                    | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
                return isEligibleLocalUnicastIPv4(mapped)
            }
            let isAllZero = bytes.allSatisfy { $0 == 0 }
            let isLoopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
            let isMulticast = bytes[0] == 0xFF
            if isAllZero || isLoopback || isMulticast { return false }
            let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
            let isULA = (bytes[0] & 0xFE) == 0xFC
            return isLinkLocal || isULA
        }
        return false
    }

    private static func isEligibleLocalUnicastIPv4(_ addr: UInt32) -> Bool {
        let a = (addr >> 24) & 0xFF
        let b = (addr >> 16) & 0xFF
        let d = addr & 0xFF
        if a == 0 || a == 127 || a >= 224 { return false } // unspecified, loopback, multicast, broadcast
        if d == 0 || d == 255 { return false } // network/broadcast host
        let is10 = (a == 10)
        let is172 = (a == 172 && (16...31).contains(b))
        let is192 = (a == 192 && b == 168)
        let isLinkLocal = (a == 169 && b == 254)
        return is10 || is172 || is192 || isLinkLocal
    }

    static func isDisallowedInterfaceName(_ name: String) -> Bool {
        let lower = name.lowercased()
        // Exclude cellular (pdp_ip*), VPN (utun*, ipsec*, ppp*), loopback (lo*)
        return lower.hasPrefix("pdp_ip") || lower.hasPrefix("utun") || lower.hasPrefix("ipsec")
            || lower.hasPrefix("ppp") || lower.hasPrefix("lo")
    }

    static func backoffDelaySeconds(failureCount: Int, jitterUnit: Double? = nil) -> Double {
        let schedule = PeerDirectNetworkConstants.backoffScheduleSeconds
        let idx = min(max(0, failureCount - 1), schedule.count - 1)
        let base = schedule[idx]
        let unit = max(-1.0, min(1.0, jitterUnit ?? Double.random(in: -1.0...1.0)))
        return max(0.1, base * (1.0 + 0.2 * unit))
    }

    /// §3 Tie-breaking rule when 2 READY connections exist for the same peer:
    /// Prefer connection initiated by the lexicographically smaller `deviceId` (UTF-8 bytes);
    /// if same direction, prefer smaller initiator nonce raw bytes.
    static func shouldKeepFirstConnection(
        selfDeviceId: String,
        peerDeviceId: String,
        firstDirection: PeerDirectConnectionDirection,
        firstInitiatorNonceRaw: Data,
        secondDirection: PeerDirectConnectionDirection,
        secondInitiatorNonceRaw: Data
    ) -> Bool {
        let firstInitiator = firstDirection == .outbound ? selfDeviceId : peerDeviceId
        let secondInitiator = secondDirection == .outbound ? selfDeviceId : peerDeviceId
        if firstInitiator != secondInitiator {
            return Array(firstInitiator.utf8).lexicographicallyPrecedes(Array(secondInitiator.utf8))
        }
        return firstInitiatorNonceRaw.lexicographicallyPrecedes(secondInitiatorNonceRaw)
    }
}

// MARK: - §2 Handshake & Live Peer Connection Session

struct PeerDirectLocalCapabilities: Sendable {
    var name: String
    var platform: PeerDirectPlatform = .ios
    var features: [PeerDirectFeature] = [.rpc, .transfer]
    var tools: [String]
    var consent: [String: Bool]
    var toolSpecs: [CrossDeviceJSONValue]? = nil
}

struct PeerDirectAuthenticatedPeerInfo: Equatable, Sendable {
    let deviceId: String
    let spkiSha256: String
    let name: String
    let platform: PeerDirectPlatform
    let features: [PeerDirectFeature]
    let tools: [String]
    let consent: [String: Bool]
    let direction: PeerDirectConnectionDirection
    let initiatorNonceRaw: Data
}

enum PeerDirectSessionError: Error, Equatable, Sendable {
    case untrustedCertificate
    case handshakeTimeout
    case handshakeMismatch(String)
    case nonceReplay
    case invalidSignature
    case notReady
    case disconnected
    case protocolViolation(String)
}

/// Authenticated full-duplex Peer Direct WebSocket connection (§2, §4.2).
/// Handles mutual `hello`/`hello_ack`, keepalive ping/pong, and demultiplexes RPC, Screen, and Transfer frames.
actor PeerDirectSession {
    enum State: Equatable, Sendable {
        case handshaking
        case ready
        case closed
    }

    let id: String = UUID().uuidString.lowercased()
    let transport: any PeerDirectWireTransport
    let localIdentity: PeerDirectLocalIdentity
    let trustStore: PeerDirectTrustStore
    let nonceCache: PeerDirectNonceReplayCache
    let clockMs: @Sendable () -> Int64
    let monotonicMs: @Sendable () -> Int64

    private(set) var state: State = .handshaking
    private(set) var peerInfo: PeerDirectAuthenticatedPeerInfo?
    private(set) var lastMeasuredRttMs: Int64?

    private var readLoopTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var nextPingSeq: UInt32 = 1
    private var outstandingPing: (seq: UInt32, sentMonoMs: Int64)?
    private var lastValidInboundMonoMs: Int64 = 0
    private var activeRPCCount: Int = 0
    private var sendQueueInFlight = false
    private var controlSendWaiters: [CheckedContinuation<Void, Never>] = []
    private var dataSendWaiters: [CheckedContinuation<Void, Never>] = []

    var onTextFrame: (@Sendable (PeerDirectTextFrame, PeerDirectAuthenticatedPeerInfo) async -> Void)?
    var onBinaryFrame: (@Sendable (PeerDirectBinaryFrame, PeerDirectAuthenticatedPeerInfo) async -> Void)?
    var onClosed: (@Sendable (String, PeerDirectAuthenticatedPeerInfo?) async -> Void)?

    init(
        transport: any PeerDirectWireTransport,
        localIdentity: PeerDirectLocalIdentity,
        trustStore: PeerDirectTrustStore,
        nonceCache: PeerDirectNonceReplayCache,
        clockMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) },
        monotonicMs: @escaping @Sendable () -> Int64 = { Int64(ProcessInfo.processInfo.systemUptime * 1_000) }
    ) {
        self.transport = transport
        self.localIdentity = localIdentity
        self.trustStore = trustStore
        self.nonceCache = nonceCache
        self.clockMs = clockMs
        self.monotonicMs = monotonicMs
    }

    func setHandlers(
        onTextFrame: (@Sendable (PeerDirectTextFrame, PeerDirectAuthenticatedPeerInfo) async -> Void)?,
        onBinaryFrame: (@Sendable (PeerDirectBinaryFrame, PeerDirectAuthenticatedPeerInfo) async -> Void)?,
        onClosed: (@Sendable (String, PeerDirectAuthenticatedPeerInfo?) async -> Void)?
    ) {
        self.onTextFrame = onTextFrame
        self.onBinaryFrame = onBinaryFrame
        self.onClosed = onClosed
        if state == .ready, readLoopTask == nil, let peerInfo { startLoops(peerInfo: peerInfo) }
    }

    func setActiveRPCCount(_ count: Int) {
        let wasActive = activeRPCCount > 0
        activeRPCCount = max(0, count)
        let isNowActive = activeRPCCount > 0
        if !wasActive && isNowActive && state == .ready && keepaliveTask != nil {
            // Wake immediately from a long idle sleep so active keepalive cadence begins without delay.
            keepaliveTask?.cancel()
            keepaliveTask = Task { [weak self] in
                guard let self else { return }
                await self.runKeepaliveLoop()
            }
        }
    }

    /// Executes the full §2 mutual `hello` + `hello_ack` handshake within `budgetMs` (capped at 1,200 ms).
    /// Enters `.ready` ONLY after local `hello_ack` is sent AND peer `hello_ack` signature verifies.
    func performHandshake(
        localCapabilities: PeerDirectLocalCapabilities,
        nonceOverride: String? = nil,
        budgetMs: Int64 = PeerDirectNetworkConstants.handshakeTimeoutMs
    ) async throws -> PeerDirectAuthenticatedPeerInfo {
        guard state == .handshaking else { throw PeerDirectSessionError.disconnected }
        guard budgetMs > 0 else { await close(); throw PeerDirectSessionError.handshakeTimeout }
        let effectiveBudgetMs = min(PeerDirectNetworkConstants.handshakeTimeoutMs, budgetMs)
        let domain = localIdentity.domain

        // Reverse-lookup peer deviceId strictly from verified TLS certificate SPKI pin (§2)
        guard let trustedPeer = trustStore.peer(forSpkiSha256: transport.verifiedPeerSpkiSha256, in: domain),
              trustedPeer.deviceId != domain.selfDeviceId else {
            await close(code: 1008)
            throw PeerDirectSessionError.untrustedCertificate
        }

        let localNonce = nonceOverride ?? PeerDirectCrypto.generateNonce()
        guard let localNonceRaw = Data(base64Encoded: localNonce), localNonceRaw.count == 32 else {
            await close(code: 1002)
            throw PeerDirectSessionError.protocolViolation("invalid_local_nonce")
        }

        let localHello = PeerDirectHelloFrame(
            v: 1,
            from: domain.selfDeviceId,
            to: trustedPeer.deviceId,
            nonce: localNonce,
            platform: localCapabilities.platform,
            name: localCapabilities.name.isEmpty ? "iPhone" : String(localCapabilities.name.prefix(160)),
            features: localCapabilities.features,
            tools: localCapabilities.tools,
            consent: localCapabilities.consent,
            toolSpecs: localCapabilities.toolSpecs
        )
        let localHelloRawUTF8 = try PeerDirectWireCodec.encodeTextFrame(.hello(localHello, rawUTF8: Data()))

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(effectiveBudgetMs)))
            guard !Task.isCancelled else { return }
            await self?.close(code: 1008)
        }
        defer { timeoutTask.cancel() }

        do {
            // Send our hello immediately
            try await sendRaw(.text(localHelloRawUTF8))

            // Receive peer hello (must be first frame; any business frame before READY is rejected!)
            let peerHelloMsg = try await transport.receive()
            guard case .text(let peerHelloData) = peerHelloMsg else {
                await close(code: 1002)
                throw PeerDirectSessionError.protocolViolation("expected_hello_text")
            }
            let decodedPeerHelloFrame = try PeerDirectWireCodec.decodeTextFrame(peerHelloData)
            guard case .hello(let peerHello, let peerHelloRawUTF8) = decodedPeerHelloFrame else {
                await close(code: 1002)
                throw PeerDirectSessionError.protocolViolation("expected_hello_first")
            }

            // Validate hello identity fields against pinned peer & self (§2)
            guard peerHello.v == 1,
                  peerHello.from == trustedPeer.deviceId,
                  peerHello.to == domain.selfDeviceId,
                  peerHello.from != domain.selfDeviceId,
                  peerHello.platform.rawValue == trustedPeer.platform.lowercased(),
                  peerHello.features.contains(.rpc),
                  peerHello.features.contains(.transfer),
                  (peerHello.platform == .android || !peerHello.features.contains(.screen)),
                  let peerNonceRaw = Data(base64Encoded: peerHello.nonce), peerNonceRaw.count == 32 else {
                await close(code: 1008)
                throw PeerDirectSessionError.handshakeMismatch("hello_identity_mismatch")
            }

            // Reject 10-minute nonce replay per peer
            let peerReplayKey = "\(domain.storageKeySuffix)|\(trustedPeer.deviceId)"
            guard nonceCache.consume(peerKey: peerReplayKey, nonce: peerHello.nonce, nowMs: clockMs()) else {
                await close(code: 1008)
                throw PeerDirectSessionError.nonceReplay
            }

            // Sign and send our hello_ack (echoing receiver/peer hello.nonce!)
            let localSig = try PeerDirectCrypto.signHandshake(
                privateKey: localIdentity.privateKey,
                signerHelloRawUTF8: localHelloRawUTF8,
                peerHelloRawUTF8: peerHelloRawUTF8
            )
            let localAck = PeerDirectHelloAckFrame(nonce: peerHello.nonce, sig: localSig)
            let localAckData = try PeerDirectWireCodec.encodeTextFrame(.helloAck(localAck))
            try await sendRaw(.text(localAckData))

            // Receive and verify peer hello_ack (must echo OUR localNonce and verify with TLS peer leaf key)
            let peerAckMsg = try await transport.receive()
            guard case .text(let peerAckData) = peerAckMsg else {
                await close(code: 1002)
                throw PeerDirectSessionError.protocolViolation("expected_hello_ack_text")
            }
            let decodedPeerAckFrame = try PeerDirectWireCodec.decodeTextFrame(peerAckData)
            guard case .helloAck(let peerAck) = decodedPeerAckFrame else {
                await close(code: 1002)
                throw PeerDirectSessionError.protocolViolation("expected_hello_ack_second")
            }
            guard peerAck.nonce == localNonce else {
                await close(code: 1008)
                throw PeerDirectSessionError.handshakeMismatch("ack_nonce_mismatch")
            }
            guard PeerDirectCrypto.verifyHandshake(
                signatureBase64: peerAck.sig,
                publicKey: transport.verifiedPeerPublicKey,
                signerHelloRawUTF8: peerHelloRawUTF8,
                peerHelloRawUTF8: localHelloRawUTF8
            ) else {
                await close(code: 1008)
                throw PeerDirectSessionError.invalidSignature
            }

            // Prefer locally paired display name over peer-asserted name (§4.2)
            let resolvedName = trustedPeer.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? peerHello.name
                : trustedPeer.name
            let initiatorNonceRaw = transport.direction == .outbound ? localNonceRaw : peerNonceRaw
            let info = PeerDirectAuthenticatedPeerInfo(
                deviceId: trustedPeer.deviceId,
                spkiSha256: trustedPeer.spkiSha256,
                name: resolvedName,
                platform: peerHello.platform,
                features: peerHello.features,
                tools: peerHello.tools,
                consent: peerHello.consent,
                direction: transport.direction,
                initiatorNonceRaw: initiatorNonceRaw
            )
            guard state == .handshaking else { throw PeerDirectSessionError.handshakeTimeout }
            self.peerInfo = info
            self.state = .ready
            self.lastValidInboundMonoMs = monotonicMs()
            if onTextFrame != nil { startLoops(peerInfo: info) }
            return info
        } catch {
            if state == .closed {
                throw PeerDirectSessionError.handshakeTimeout
            }
            if let wireErr = error as? PeerDirectWireError {
                await close(code: wireErr.webSocketCloseCode)
            } else {
                await close(code: 1008)
            }
            throw error
        }
    }

    func sendText(_ frame: PeerDirectTextFrame) async throws {
        guard state == .ready else { throw PeerDirectSessionError.notReady }
        let data = try PeerDirectWireCodec.encodeTextFrame(frame)
        try await sendRaw(.text(data), priorityControl: true)
    }

    func sendBinary(_ frame: PeerDirectBinaryFrame) async throws {
        guard state == .ready else { throw PeerDirectSessionError.notReady }
        let data = try PeerDirectWireCodec.encodeBinaryFrame(frame)
        try await sendRaw(.binary(data), priorityControl: false)
    }

    func close(code: UInt16 = 1000) async {
        guard state != .closed else { return }
        state = .closed
        let info = peerInfo
        readLoopTask?.cancel()
        readLoopTask = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
        await transport.close(code: code)
        let closedHandler = onClosed
        onClosed = nil
        onTextFrame = nil
        onBinaryFrame = nil
        if let closedHandler {
            await closedHandler(id, info)
        }
    }

    // Serialized single-frame WS writer prioritizing control frames over binary data chunks (§4.4 #2)
    private func sendRaw(_ message: PeerDirectTransportMessage, priorityControl: Bool = true) async throws {
        while sendQueueInFlight {
            await withCheckedContinuation { cont in
                if priorityControl {
                    controlSendWaiters.append(cont)
                } else {
                    dataSendWaiters.append(cont)
                }
            }
        }
        sendQueueInFlight = true
        defer {
            sendQueueInFlight = false
            if !controlSendWaiters.isEmpty {
                controlSendWaiters.removeFirst().resume()
            } else if !dataSendWaiters.isEmpty {
                dataSendWaiters.removeFirst().resume()
            }
        }
        try Task.checkCancellation()
        guard state != .closed else { throw PeerDirectSessionError.disconnected }
        try await transport.send(message)
    }

    private func startLoops(peerInfo: PeerDirectAuthenticatedPeerInfo) {
        readLoopTask = Task { [weak self] in
            guard let self else { return }
            await self.runReadLoop(peerInfo: peerInfo)
        }
        keepaliveTask = Task { [weak self] in
            guard let self else { return }
            await self.runKeepaliveLoop()
        }
    }

    private func runReadLoop(peerInfo: PeerDirectAuthenticatedPeerInfo) async {
        while !Task.isCancelled && state == .ready {
            do {
                let raw = try await transport.receive()
                lastValidInboundMonoMs = monotonicMs()
                switch raw {
                case .text(let data):
                    let frame = try PeerDirectWireCodec.decodeTextFrame(data)
                    switch frame {
                    case .hello, .helloAck:
                        // Unexpected duplicate handshake frame after READY -> protocol error
                        await close(code: 1002)
                        return
                    case .ping(let seq):
                        try? await sendText(.pong(seq: seq))
                    case .pong(let seq):
                        if let pending = outstandingPing, pending.seq == seq {
                            lastMeasuredRttMs = max(0, monotonicMs() - pending.sentMonoMs)
                            outstandingPing = nil
                        }
                    default:
                        await onTextFrame?(frame, peerInfo)
                    }
                case .binary(let data):
                    let frame = try PeerDirectWireCodec.decodeBinaryFrame(data)
                    await onBinaryFrame?(frame, peerInfo)
                }
            } catch let wireErr as PeerDirectWireError {
                await close(code: wireErr.webSocketCloseCode)
                return
            } catch {
                await close(code: 1006)
                return
            }
        }
    }

    nonisolated static func nextKeepaliveSleepMs(
        isActive: Bool,
        nowMs: Int64,
        lastValidInboundMonoMs: Int64,
        outstandingPingSentMonoMs: Int64?
    ) -> Int64 {
        if isActive {
            if let sentMonoMs = outstandingPingSentMonoMs {
                let remainingTimeout = PeerDirectNetworkConstants.activeNoInboundTimeoutMs - (nowMs - sentMonoMs)
                return remainingTimeout <= 0 ? 0 : min(PeerDirectNetworkConstants.activePingIntervalMs, remainingTimeout)
            }
            let remainingToPing = PeerDirectNetworkConstants.activePingIntervalMs - (nowMs - lastValidInboundMonoMs)
            return remainingToPing <= 0 ? 0 : min(PeerDirectNetworkConstants.activePingIntervalMs, remainingToPing)
        }
        if let sentMonoMs = outstandingPingSentMonoMs {
            let remainingTimeout = PeerDirectNetworkConstants.idleNoInboundTimeoutMs - (nowMs - sentMonoMs)
            return remainingTimeout <= 0 ? 0 : min(PeerDirectNetworkConstants.idleNoInboundTimeoutMs, remainingTimeout)
        }
        let remainingToPing = PeerDirectNetworkConstants.idlePingIntervalMs - (nowMs - lastValidInboundMonoMs)
        return remainingToPing <= 0 ? 0 : min(PeerDirectNetworkConstants.idlePingIntervalMs, remainingToPing)
    }

    private func runKeepaliveLoop() async {
        while !Task.isCancelled && state == .ready {
            let nowBeforeSleep = monotonicMs()
            let sleepMs = Self.nextKeepaliveSleepMs(
                isActive: activeRPCCount > 0,
                nowMs: nowBeforeSleep,
                lastValidInboundMonoMs: lastValidInboundMonoMs,
                outstandingPingSentMonoMs: outstandingPing?.sentMonoMs
            )
            if sleepMs > 0 {
                try? await Task.sleep(for: .milliseconds(Int(sleepMs)))
            }
            guard !Task.isCancelled && state == .ready else { return }

            let now = monotonicMs()
            let silentMs = now - lastValidInboundMonoMs
            let isActive = activeRPCCount > 0
            let disconnectThreshold = isActive
                ? PeerDirectNetworkConstants.activeNoInboundTimeoutMs
                : PeerDirectNetworkConstants.idleNoInboundTimeoutMs

            var madeProgress = sleepMs > 0
            if let ping = outstandingPing {
                if lastValidInboundMonoMs >= ping.sentMonoMs {
                    // Valid inbound arrived after probe was sent; link is healthy (§4.2).
                    outstandingPing = nil
                    madeProgress = true
                } else if silentMs >= disconnectThreshold && now - ping.sentMonoMs >= disconnectThreshold {
                    await close(code: 1001)
                    return
                }
            }

            let pingInterval = isActive
                ? PeerDirectNetworkConstants.activePingIntervalMs
                : PeerDirectNetworkConstants.idlePingIntervalMs
            if outstandingPing == nil && silentMs >= pingInterval {
                if nextPingSeq == PeerDirectWireLimits.maxSeq {
                    await close(code: 1000)
                    return
                }
                let seq = nextPingSeq
                nextPingSeq += 1
                outstandingPing = (seq: seq, sentMonoMs: now)
                madeProgress = true
                do {
                    try await sendText(.ping(seq: seq))
                } catch {
                    await close(code: 1006)
                    return
                }
            }
            if !madeProgress {
                let fallbackMs = Int(PeerDirectNetworkConstants.activePingIntervalMs)
                try? await Task.sleep(for: .milliseconds(fallbackMs))
            }
        }
    }
}

// MARK: - §2 & §3 Real Network.framework TLS 1.3 WebSocket Transport

final class PeerDirectNWWebSocketTransport: PeerDirectWireTransport, @unchecked Sendable {
    let verifiedPeerSpkiSha256: String
    let verifiedPeerPublicKey: P256.Signing.PublicKey
    let direction: PeerDirectConnectionDirection

    private let connection: NWConnection
    private let queue: DispatchQueue

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        direction: PeerDirectConnectionDirection,
        verifiedPeerSpkiSha256: String,
        verifiedPeerPublicKey: P256.Signing.PublicKey
    ) {
        self.connection = connection
        self.queue = queue
        self.direction = direction
        self.verifiedPeerSpkiSha256 = verifiedPeerSpkiSha256
        self.verifiedPeerPublicKey = verifiedPeerPublicKey
    }

    // Network.framework needs a URL endpoint to construct the RFC 6455 GET / upgrade.
    static func webSocketEndpoint(host: String, port: NWEndpoint.Port) -> NWEndpoint? {
        let authority: String
        if host.contains(":") {
            authority = "[\(host.replacingOccurrences(of: "%", with: "%25"))]"
        } else {
            // NWPath.gateways may include an interface zone suffix on IPv4 (e.g. "192.168.43.1%en0").
            authority = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        }
        guard let url = URL(string: "wss://\(authority):\(port.rawValue)/") else { return nil }
        return .url(url)
    }

    func send(_ message: PeerDirectTransportMessage) async throws {
        let opcode: NWProtocolWebSocket.Opcode
        let payload: Data
        switch message {
        case .text(let data):
            opcode = .text
            payload = data
        case .binary(let data):
            opcode = .binary
            payload = data
        }
        let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
        let context = NWConnection.ContentContext(identifier: "amber-peer", metadata: [metadata])
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: payload, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: ())
                }
            })
        }
    }

    func receive() async throws -> PeerDirectTransportMessage {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<PeerDirectTransportMessage, Error>) in
            connection.receiveMessage { data, context, isComplete, error in
                if let error {
                    cont.resume(throwing: error)
                    return
                }
                guard isComplete, let data else {
                    cont.resume(throwing: PeerDirectSessionError.disconnected)
                    return
                }
                let wsMeta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                switch wsMeta?.opcode {
                case .binary:
                    cont.resume(returning: .binary(data))
                case .text, .none:
                    cont.resume(returning: .text(data))
                case .close:
                    cont.resume(throwing: PeerDirectSessionError.disconnected)
                default:
                    cont.resume(throwing: PeerDirectWireError.protocolError("unexpected_ws_opcode"))
                }
            }
        }
    }

    func close(code: UInt16) async {
        connection.cancel()
    }

    /// Builds `NWParameters` enforcing TLS 1.3 mutual cert verification + SPKI pin + RFC 6455 WebSocket (no proxy/redirect/compression/0-RTT).
    static func makeTLSWebSocketParameters(
        localIdentity: PeerDirectLocalIdentity,
        trustStore: PeerDirectTrustStore,
        verifyQueue: DispatchQueue,
        isListener: Bool = false,
        onVerifiedPeer: @escaping @Sendable (PeerDirectCrypto.VerifiedPeerCertificate) -> Void = { _ in }
    ) -> NWParameters? {
        guard let secIdentity = localIdentity.makeSecIdentity(),
              let secRef = sec_identity_create(secIdentity) else {
            return nil
        }

        let tlsOptions = NWProtocolTLS.Options()
        let secOpts = tlsOptions.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(secOpts, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(secOpts, .TLSv13)
        sec_protocol_options_set_local_identity(secOpts, secRef)
        sec_protocol_options_set_peer_authentication_required(secOpts, true)
        sec_protocol_options_set_tls_tickets_enabled(secOpts, false)
        sec_protocol_options_set_tls_resumption_enabled(secOpts, false)

        let domain = localIdentity.domain
        sec_protocol_options_set_verify_block(secOpts, { _, trust, completion in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
                  let leaf = chain.first,
                  let verified = try? PeerDirectCrypto.verifySelfSignedP256Certificate(leaf),
                  trustStore.peer(forSpkiSha256: verified.spkiSha256, in: domain) != nil else {
                completion(false)
                return
            }
            onVerifiedPeer(verified)
            completion(true)
        }, verifyQueue)

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = 2

        let wsOptions = NWProtocolWebSocket.Options()
        if isListener {
            wsOptions.setClientRequestHandler(verifyQueue) { _, _ in
                NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
            }
        }
        wsOptions.autoReplyPing = true
        wsOptions.maximumMessageSize = PeerDirectWireLimits.binaryHeaderBytes + PeerDirectWireLimits.maxScreenFramePayloadBytes

        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        params.allowLocalEndpointReuse = true
        params.preferNoProxies = true
        // Allow hotspot downstream interfaces (e.g. bridge100) as well as Wi-Fi; prohibit cellular uplink & VPN.
        params.prohibitedInterfaceTypes = [.cellular]
        return params
    }
}

// MARK: - §3 Network Listener, Bonjour Browser & Gateway Discovery Coordinator

/// Owns `NWListener` (port 47824 + `_amber-peer._tcp` Bonjour), `NWBrowser`, `NWPathMonitor` (Wi-Fi gateways),
/// and manages READY `PeerDirectSession`s per trusted peer with §3 tie-breaking and backoff.
actor PeerDirectSessionManager {
    private struct DialState {
        var generation: UInt64 = 0
        var consecutiveFailures: Int = 0
        var activeDials: Int = 0
        var lastSuccessfulHost: String?
        var backoffTask: Task<Void, Never>?
    }

    let identityStore: PeerDirectIdentityStore
    let trustStore: PeerDirectTrustStore
    let nonceCache: PeerDirectNonceReplayCache
    let clockMs: @Sendable () -> Int64
    let monotonicMs: @Sendable () -> Int64

    private let networkQueue = DispatchQueue(label: "app.amber.ios.peerDirect.net", qos: .userInitiated)
    private var activeDomain: PeerDirectTrustDomain?
    private var localIdentity: PeerDirectLocalIdentity?
    private var isForegroundActive = false
    private var localCapabilitiesProvider: (@Sendable () async -> PeerDirectLocalCapabilities)?

    private var listener: NWListener?
    private var browser: NWBrowser?
    private var pathMonitor: NWPathMonitor?
    private var pathDebounceTask: Task<Void, Never>?
    private var discoveredEndpoints: [NWEndpoint] = []
    private var gatewayHosts: [String] = []
    private var dialState = DialState()

    private struct ReadyWaiter {
        let continuation: CheckedContinuation<PeerDirectSession?, Never>
        let timeout: Task<Void, Never>
    }

    private var sessionsByPeerId: [String: PeerDirectSession] = [:]
    private var peerInfoByPeerId: [String: PeerDirectAuthenticatedPeerInfo] = [:]
    private var readyWaitersByPeerId: [String: [UUID: ReadyWaiter]] = [:]

    var onReadyPeersChanged: (@Sendable (Set<String>, [String: PeerDirectAuthenticatedPeerInfo]) async -> Void)?
    var onInboundTextFrame: (@Sendable (PeerDirectTextFrame, PeerDirectAuthenticatedPeerInfo, PeerDirectSession) async -> Void)?
    var onInboundBinaryFrame: (@Sendable (PeerDirectBinaryFrame, PeerDirectAuthenticatedPeerInfo, PeerDirectSession) async -> Void)?
    var onPeerDisconnected: (@Sendable (String) async -> Void)?

    init(
        identityStore: PeerDirectIdentityStore = PeerDirectIdentityStore(),
        trustStore: PeerDirectTrustStore = PeerDirectTrustStore(),
        nonceCache: PeerDirectNonceReplayCache = PeerDirectNonceReplayCache(),
        clockMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) },
        monotonicMs: @escaping @Sendable () -> Int64 = { Int64(ProcessInfo.processInfo.systemUptime * 1_000) }
    ) {
        self.identityStore = identityStore
        self.trustStore = trustStore
        self.nonceCache = nonceCache
        self.clockMs = clockMs
        self.monotonicMs = monotonicMs
    }

    func setCallbacks(
        localCapabilitiesProvider: @escaping @Sendable () async -> PeerDirectLocalCapabilities,
        onReadyPeersChanged: (@Sendable (Set<String>, [String: PeerDirectAuthenticatedPeerInfo]) async -> Void)? = nil,
        onInboundTextFrame: (@Sendable (PeerDirectTextFrame, PeerDirectAuthenticatedPeerInfo, PeerDirectSession) async -> Void)? = nil,
        onInboundBinaryFrame: (@Sendable (PeerDirectBinaryFrame, PeerDirectAuthenticatedPeerInfo, PeerDirectSession) async -> Void)? = nil,
        onPeerDisconnected: (@Sendable (String) async -> Void)? = nil
    ) {
        self.localCapabilitiesProvider = localCapabilitiesProvider
        self.onReadyPeersChanged = onReadyPeersChanged
        self.onInboundTextFrame = onInboundTextFrame
        self.onInboundBinaryFrame = onInboundBinaryFrame
        self.onPeerDisconnected = onPeerDisconnected
    }

    /// Configures or switches the active pairing domain. Switching domains closes all sessions of the old domain.
    func configure(domain: PeerDirectTrustDomain?) async -> PeerDirectLocalIdentity? {
        if activeDomain != domain {
            await stopNetworkingAndCloseAllSessions()
            activeDomain = domain
            localIdentity = nil
        }
        guard let domain else { return nil }
        let loaded = try? identityStore.loadOrCreateIdentity(for: domain)
        localIdentity = loaded
        if isForegroundActive {
            await startNetworkingIfEligible()
        }
        return loaded
    }

    func setForegroundActive(_ active: Bool) async {
        guard active || isForegroundActive else { return }
        isForegroundActive = active
        if active {
            await startNetworkingIfEligible()
        } else {
            // §3: Backgrounding immediately stops discovery/listener and releases connections.
            await stopNetworkingAndCloseAllSessions()
        }
    }

    func handleUnpairOrRevocation(domain: PeerDirectTrustDomain) async {
        await stopNetworkingAndCloseAllSessions()
        trustStore.clearDomain(domain)
        nonceCache.clear()
        if activeDomain == domain {
            activeDomain = nil
            localIdentity = nil
        }
    }

    var isBrowserActive: Bool {
        browser != nil
    }

    func disconnectPeers(_ peerIds: Set<String>) async {
        for peerId in peerIds {
            if let session = sessionsByPeerId.removeValue(forKey: peerId) {
                peerInfoByPeerId.removeValue(forKey: peerId)
                await session.close(code: 1008)
                await onPeerDisconnected?(peerId)
            }
            resumeReadyWaiters(for: peerId, with: nil)
        }
        syncBrowserLifecycle()
        await notifyReadyPeersChanged()
    }

    func readySession(for peerDeviceId: String) -> PeerDirectSession? {
        sessionsByPeerId[peerDeviceId]
    }

    func readyPeerInfo(for peerDeviceId: String) -> PeerDirectAuthenticatedPeerInfo? {
        peerInfoByPeerId[peerDeviceId]
    }

    func allReadyPeerInfos() -> [String: PeerDirectAuthenticatedPeerInfo] {
        peerInfoByPeerId
    }

    func hasTrustedPeer(_ peerDeviceId: String) -> Bool {
        guard let activeDomain else { return false }
        return trustStore.peer(forDeviceId: peerDeviceId, in: activeDomain) != nil
    }

    /// Registers an already-authenticated session (used by both live NWConnection and loopback unit tests),
    /// applying §3 tie-breaking if a READY session already exists for the same peer.
    @discardableResult
    func adoptAuthenticatedSession(_ session: PeerDirectSession, info: PeerDirectAuthenticatedPeerInfo) async -> Bool {
        let peerId = info.deviceId
        while let existing = sessionsByPeerId[peerId], let existingInfo = peerInfoByPeerId[peerId],
              let selfId = activeDomain?.selfDeviceId {
            let keepExisting = PeerDirectAddressFilter.shouldKeepFirstConnection(
                selfDeviceId: selfId,
                peerDeviceId: peerId,
                firstDirection: existingInfo.direction,
                firstInitiatorNonceRaw: existingInfo.initiatorNonceRaw,
                secondDirection: info.direction,
                secondInitiatorNonceRaw: info.initiatorNonceRaw
            )
            if keepExisting {
                await session.close(code: 1000)
                return false
            }
            // Close replaced session and notify disconnected BEFORE publishing the winning session so
            // in-flight operations on the new session cannot be torn down by the replaced session's cleanup.
            sessionsByPeerId.removeValue(forKey: peerId)
            peerInfoByPeerId.removeValue(forKey: peerId)
            await existing.close(code: 1000)
            await onPeerDisconnected?(peerId)
        }

        guard await session.state == .ready else { return false }
        sessionsByPeerId[peerId] = session
        peerInfoByPeerId[peerId] = info
        dialState.consecutiveFailures = 0
        await wireSessionHandlers(session)
        syncBrowserLifecycle()
        resumeReadyWaiters(for: peerId, with: session)
        await notifyReadyPeersChanged()
        return true
    }

    /// Waits up to `budgetMs` for a peer session to become READY, triggering an immediate discovery/dial attempt if needed.
    func waitForReadySession(peerDeviceId: String, budgetMs: Int64) async -> PeerDirectSession? {
        if let existing = sessionsByPeerId[peerDeviceId] {
            return existing
        }
        guard isForegroundActive, activeDomain != nil, localIdentity != nil, hasTrustedPeer(peerDeviceId), budgetMs > 0 else {
            return nil
        }
        triggerImmediateDialIfNeeded()

        return await withCheckedContinuation { cont in
            let id = UUID()
            let timeout = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(max(10, budgetMs))))
                guard !Task.isCancelled else { return }
                await self?.expireReadyWaiter(for: peerDeviceId, id: id)
            }
            readyWaitersByPeerId[peerDeviceId, default: [:]][id] = ReadyWaiter(continuation: cont, timeout: timeout)
        }
    }

    /// Triggers an immediate dial attempt (e.g., on explicit cross-device action or foreground resume).
    func triggerImmediateDialIfNeeded() {
        guard isForegroundActive, activeDomain != nil, localIdentity != nil else { return }
        dialState.consecutiveFailures = 0
        dialState.backoffTask?.cancel()
        dialState.backoffTask = nil
        syncBrowserLifecycle()
        Task { [weak self] in
            await self?.dialCandidatesIfNeeded(generation: self?.dialState.generation ?? 0)
        }
    }

    /// Refreshes local capabilities on consent change: drops existing sessions so peers re-handshake with updated consent/tools.
    func refreshAfterConsentChange() async {
        guard isForegroundActive, activeDomain != nil else { return }
        for session in sessionsByPeerId.values {
            await session.close(code: 1000)
        }
        triggerImmediateDialIfNeeded()
    }

    // MARK: - Networking Lifecycle (§3)

    private func hasUnreadyTrustedPeers() -> Bool {
        guard let domain = activeDomain else { return false }
        let trusted = trustStore.trustedPeers(for: domain)
        guard !trusted.isEmpty else { return false }
        return trusted.contains { sessionsByPeerId[$0.deviceId] == nil }
    }

    private func stopBrowser() {
        browser?.cancel()
        browser = nil
    }

    private func syncBrowserLifecycle() {
        guard isForegroundActive, localIdentity != nil, hasUnreadyTrustedPeers() else {
            stopBrowser()
            return
        }
        startBrowserIfNeeded()
    }

    private func startNetworkingIfEligible() async {
        guard isForegroundActive,
              let domain = activeDomain,
              let identity = localIdentity,
              !trustStore.trustedPeers(for: domain).isEmpty else {
            stopBrowser()
            return
        }
        startListenerIfNeeded(identity: identity)
        syncBrowserLifecycle()
        startPathMonitorIfNeeded()
    }

    private func stopNetworkingAndCloseAllSessions() async {
        dialState.generation &+= 1
        dialState.backoffTask?.cancel()
        dialState.backoffTask = nil
        pathDebounceTask?.cancel()
        pathDebounceTask = nil

        listener?.cancel()
        listener = nil
        browser?.cancel()
        browser = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        discoveredEndpoints.removeAll()
        gatewayHosts.removeAll()
        dialState.lastSuccessfulHost = nil
        dialState.consecutiveFailures = 0

        let existing = sessionsByPeerId
        sessionsByPeerId.removeAll()
        peerInfoByPeerId.removeAll()
        for (peerId, session) in existing {
            await session.close(code: 1000)
            await onPeerDisconnected?(peerId)
        }
        for peerId in Array(readyWaitersByPeerId.keys) {
            resumeReadyWaiters(for: peerId, with: nil)
        }
        await notifyReadyPeersChanged()
    }

    private func startListenerIfNeeded(identity: PeerDirectLocalIdentity) {
        guard listener == nil else { return }
        guard let port = NWEndpoint.Port(rawValue: PeerDirectNetworkConstants.port) else { return }

        guard let params = PeerDirectNWWebSocketTransport.makeTLSWebSocketParameters(
            localIdentity: identity,
            trustStore: trustStore,
            verifyQueue: networkQueue,
            isListener: true
        ) else { return }

        do {
            let newListener = try NWListener(using: params, on: port)
            // Advertise Bonjour _amber-peer._tcp with random instance name and ONLY `v=1` TXT record (§3)
            var txt = NWTXTRecord()
            txt["v"] = "1"
            let randomName = "ap-\(UUID().uuidString.prefix(8).lowercased())"
            newListener.service = NWListener.Service(name: randomName, type: PeerDirectNetworkConstants.bonjourType, txtRecord: txt)
            newListener.newConnectionHandler = { [weak self, weak newListener] connection in
                guard let self, let newListener else { connection.cancel(); return }
                Task {
                    await self.handleInboundNWConnection(connection, listener: newListener)
                }
            }
            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                if case .failed = state, let newListener {
                    Task { await self?.handleListenerFailed(newListener) }
                }
            }
            newListener.start(queue: networkQueue)
            self.listener = newListener
        } catch {
            self.listener = nil
        }
    }

    private func handleListenerFailed(_ failed: NWListener) {
        guard listener === failed else { return }
        listener?.cancel()
        listener = nil
    }

    private func startBrowserIfNeeded() {
        guard browser == nil else { return }
        let descriptor = NWBrowser.Descriptor.bonjour(type: PeerDirectNetworkConstants.bonjourType, domain: nil)
        let params = NWParameters()
        params.includePeerToPeer = false
        let randomName = listener?.service?.name
        let newBrowser = NWBrowser(for: descriptor, using: params)
        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            let endpoints = results.compactMap { result -> NWEndpoint? in
                guard case .service(let name, _, _, let interface) = result.endpoint,
                      name != randomName,
                      interface.map({ !PeerDirectAddressFilter.isDisallowedInterfaceName($0.name) }) ?? true else { return nil }
                return result.endpoint
            }
            Task { [weak self] in
                await self?.handleDiscoveredEndpoints(endpoints)
            }
        }
        newBrowser.start(queue: networkQueue)
        self.browser = newBrowser
    }

    private func startPathMonitorIfNeeded() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        monitor.pathUpdateHandler = { [weak self] path in
            let gateways: [String] = path.gateways.compactMap { endpoint in
                guard case .hostPort(let host, _) = endpoint else { return nil }
                let str = "\(host)"
                guard PeerDirectAddressFilter.isEligibleLocalUnicastHost(str) else { return nil }
                return str
            }
            let hasWiFi = path.usesInterfaceType(.wifi)
            Task { [weak self] in
                await self?.schedulePathUpdate(gateways: hasWiFi ? gateways : [])
            }
        }
        monitor.start(queue: networkQueue)
        self.pathMonitor = monitor
    }

    private func schedulePathUpdate(gateways: [String]) {
        pathDebounceTask?.cancel()
        pathDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(PeerDirectNetworkConstants.pathDebounceMs)))
            guard !Task.isCancelled else { return }
            await self?.applyPathUpdate(gateways: gateways)
        }
    }

    private func applyPathUpdate(gateways: [String]) async {
        let changed = gateways != gatewayHosts
        gatewayHosts = gateways
        if changed {
            dialState.generation &+= 1
            dialState.consecutiveFailures = 0
            dialState.lastSuccessfulHost = nil
            await disconnectPeers(Set(sessionsByPeerId.keys))
            await startNetworkingIfEligible()
            await dialCandidatesIfNeeded(generation: dialState.generation)
        }
    }

    private func handleDiscoveredEndpoints(_ endpoints: [NWEndpoint]) async {
        discoveredEndpoints = endpoints
        dialState.consecutiveFailures = 0
        await dialCandidatesIfNeeded(generation: dialState.generation)
    }

    private func dialCandidatesIfNeeded(generation: UInt64) async {
        guard isForegroundActive,
              generation == dialState.generation,
              let domain = activeDomain,
              let identity = localIdentity else { return }

        let trusted = trustStore.trustedPeers(for: domain)
        guard trusted.contains(where: { sessionsByPeerId[$0.deviceId] == nil }) else {
            return // All trusted peers already READY (§3: stop probing once READY)
        }
        guard dialState.activeDials < PeerDirectNetworkConstants.maxConcurrentDialsPerGeneration else { return }

        var targets: [NWEndpoint] = []
        if let lastHost = dialState.lastSuccessfulHost,
           let port = NWEndpoint.Port(rawValue: PeerDirectNetworkConstants.port) {
            targets.append(.hostPort(host: NWEndpoint.Host(lastHost), port: port))
        }
        for gw in gatewayHosts {
            if let port = NWEndpoint.Port(rawValue: PeerDirectNetworkConstants.port) {
                let ep = NWEndpoint.endpointForHost(gw, port: port)
                if !targets.contains(ep) { targets.append(ep) }
            }
        }
        for ep in discoveredEndpoints where !targets.contains(ep) {
            targets.append(ep)
        }

        // Reserve one slot for Bonjour even when the router advertises IPv4 and IPv6 gateways.
        if let service = discoveredEndpoints.first, targets.count > 1 {
            targets.removeAll { $0 == service }
            targets.insert(service, at: min(1, targets.count))
        }
        let slots = PeerDirectNetworkConstants.maxConcurrentDialsPerGeneration - dialState.activeDials
        for endpoint in targets.prefix(slots) {
            dialState.activeDials += 1
            Task { [weak self] in
                await self?.dialSingleEndpoint(endpoint, identity: identity, generation: generation)
            }
        }
    }

    private func dialSingleEndpoint(_ endpoint: NWEndpoint, identity: PeerDirectLocalIdentity, generation: UInt64) async {
        defer {
            dialState.activeDials = max(0, dialState.activeDials - 1)
        }
        guard generation == dialState.generation, isForegroundActive else { return }

        let started = monotonicMs()
        let host: String
        switch endpoint {
        case .hostPort(let address, _):
            host = "\(address)"
        case .service(let name, let type, let domain, _):
            guard let address = await PeerBonjourAddress.resolve(name: name, type: type, domain: domain) else {
                recordDialFailure(generation: generation)
                return
            }
            host = address
        default: return
        }
        guard generation == dialState.generation, isForegroundActive,
              PeerDirectAddressFilter.isEligibleLocalUnicastHost(host),
              let port = NWEndpoint.Port(rawValue: PeerDirectNetworkConstants.port),
              let urlEndpoint = PeerDirectNWWebSocketTransport.webSocketEndpoint(host: host, port: port) else { return }

        final class CertBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: PeerDirectCrypto.VerifiedPeerCertificate?
            func set(_ v: PeerDirectCrypto.VerifiedPeerCertificate) { lock.lock(); value = v; lock.unlock() }
            func get() -> PeerDirectCrypto.VerifiedPeerCertificate? { lock.lock(); defer { lock.unlock() }; return value }
        }
        let certBox = CertBox()
        guard let params = PeerDirectNWWebSocketTransport.makeTLSWebSocketParameters(
            localIdentity: identity,
            trustStore: trustStore,
            verifyQueue: networkQueue,
            onVerifiedPeer: { certBox.set($0) }
        ) else { return }

        if case .service(_, _, _, let interface) = endpoint { params.requiredInterface = interface }
        let connection = NWConnection(to: urlEndpoint, using: params)
        let remaining = PeerDirectNetworkConstants.handshakeTimeoutMs - (monotonicMs() - started)
        let ready = await startAndWaitForNWReady(connection: connection, timeoutMs: max(1, remaining))
        guard ready, generation == dialState.generation, isForegroundActive,
              let verified = certBox.get() else {
            connection.cancel()
            recordDialFailure(generation: generation)
            return
        }

        let transport = PeerDirectNWWebSocketTransport(
            connection: connection,
            queue: networkQueue,
            direction: .outbound,
            verifiedPeerSpkiSha256: verified.spkiSha256,
            verifiedPeerPublicKey: verified.publicKey
        )
        await completeHandshakeAndAdopt(transport: transport, identity: identity, endpoint: endpoint, generation: generation, started: started)
    }

    private func handleInboundNWConnection(
        _ connection: NWConnection,
        listener: NWListener
    ) async {
        guard self.listener === listener, isForegroundActive, let identity = localIdentity,
              case .hostPort(let host, _) = connection.endpoint,
              PeerDirectAddressFilter.isEligibleLocalUnicastHost("\(host)") else {
            connection.cancel()
            return
        }
        let generation = dialState.generation
        let started = monotonicMs()
        let ready = await startAndWaitForNWReady(connection: connection, timeoutMs: PeerDirectNetworkConstants.handshakeTimeoutMs)
        guard ready, isForegroundActive, self.listener === listener, generation == dialState.generation,
              let tlsMeta = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            connection.cancel()
            return
        }
        var verifiedLeaf: PeerDirectCrypto.VerifiedPeerCertificate?
        sec_protocol_metadata_access_peer_certificate_chain(tlsMeta.securityProtocolMetadata) { secCert in
            guard verifiedLeaf == nil else { return }
            let cert = sec_certificate_copy_ref(secCert).takeRetainedValue()
            verifiedLeaf = try? PeerDirectCrypto.verifySelfSignedP256Certificate(cert)
        }
        guard let verified = verifiedLeaf,
              let domain = activeDomain,
              trustStore.peer(forSpkiSha256: verified.spkiSha256, in: domain) != nil else {
            connection.cancel()
            return
        }
        let transport = PeerDirectNWWebSocketTransport(
            connection: connection,
            queue: networkQueue,
            direction: .inbound,
            verifiedPeerSpkiSha256: verified.spkiSha256,
            verifiedPeerPublicKey: verified.publicKey
        )
        await completeHandshakeAndAdopt(transport: transport, identity: identity, endpoint: nil, generation: generation, started: started)
    }

    private func completeHandshakeAndAdopt(
        transport: any PeerDirectWireTransport,
        identity: PeerDirectLocalIdentity,
        endpoint: NWEndpoint?,
        generation: UInt64,
        started: Int64
    ) async {
        let caps = await localCapabilitiesProvider?() ?? PeerDirectLocalCapabilities(name: "iPhone", tools: [], consent: [:])
        let session = PeerDirectSession(
            transport: transport,
            localIdentity: identity,
            trustStore: trustStore,
            nonceCache: nonceCache,
            clockMs: clockMs,
            monotonicMs: monotonicMs
        )
        do {
            let remaining = PeerDirectNetworkConstants.handshakeTimeoutMs - (monotonicMs() - started)
            let info = try await session.performHandshake(localCapabilities: caps, budgetMs: remaining)
            guard generation == dialState.generation, isForegroundActive, activeDomain == identity.domain,
                  trustStore.peer(forDeviceId: info.deviceId, in: identity.domain)?.spkiSha256 == info.spkiSha256 else {
                await session.close(code: 1000)
                return
            }
            if case .hostPort(let host, _) = endpoint {
                dialState.lastSuccessfulHost = "\(host)"
            }
            await adoptAuthenticatedSession(session, info: info)
        } catch {
            await session.close()
            if endpoint != nil {
                recordDialFailure(generation: generation)
            }
        }
    }

    private func recordDialFailure(generation: UInt64) {
        guard generation == dialState.generation, isForegroundActive else { return }
        dialState.consecutiveFailures += 1
        guard dialState.consecutiveFailures <= PeerDirectNetworkConstants.maxBackoffFailures else {
            return // §3: stop active polling after 6 consecutive failures, keep event discovery
        }
        let delaySec = PeerDirectAddressFilter.backoffDelaySeconds(failureCount: dialState.consecutiveFailures)
        dialState.backoffTask?.cancel()
        dialState.backoffTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delaySec * 1_000)))
            guard !Task.isCancelled else { return }
            await self?.dialCandidatesIfNeeded(generation: generation)
        }
    }

    private func startAndWaitForNWReady(connection: NWConnection, timeoutMs: Int64) async -> Bool {
        final class OnceBox: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func tryClaim() -> Bool {
                lock.lock(); defer { lock.unlock() }
                if done { return false }
                done = true
                return true
            }
        }
        let once = OnceBox()
        return await withCheckedContinuation { cont in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.tryClaim() { cont.resume(returning: true) }
                case .failed, .cancelled:
                    if once.tryClaim() { cont.resume(returning: false) }
                default:
                    break
                }
            }
            connection.start(queue: networkQueue)
            networkQueue.asyncAfter(deadline: .now() + .milliseconds(Int(timeoutMs))) {
                if once.tryClaim() {
                    connection.cancel()
                    cont.resume(returning: false)
                }
            }
        }
    }

    private func wireSessionHandlers(_ session: PeerDirectSession) async {
        await session.setHandlers(
            onTextFrame: { [weak self] frame, info in
                await self?.onInboundTextFrame?(frame, info, session)
            },
            onBinaryFrame: { [weak self] frame, info in
                await self?.onInboundBinaryFrame?(frame, info, session)
            },
            onClosed: { [weak self] closedSessionId, info in
                await self?.handleSessionClosed(sessionId: closedSessionId, peerInfo: info)
            }
        )
    }

    private func handleSessionClosed(sessionId: String, peerInfo: PeerDirectAuthenticatedPeerInfo?) async {
        guard let peerId = peerInfo?.deviceId else { return }
        if let current = sessionsByPeerId[peerId], current.id == sessionId {
            sessionsByPeerId.removeValue(forKey: peerId)
            peerInfoByPeerId.removeValue(forKey: peerId)
            syncBrowserLifecycle()
            await onPeerDisconnected?(peerId)
            await notifyReadyPeersChanged()
            recordDialFailure(generation: dialState.generation)
        }
    }

    private func resumeReadyWaiters(for peerId: String, with session: PeerDirectSession?) {
        guard let waiters = readyWaitersByPeerId.removeValue(forKey: peerId) else { return }
        for w in waiters.values {
            w.timeout.cancel()
            w.continuation.resume(returning: session)
        }
    }

    private func expireReadyWaiter(for peerId: String, id: UUID) {
        if let waiter = readyWaitersByPeerId[peerId]?.removeValue(forKey: id) {
            waiter.timeout.cancel()
            waiter.continuation.resume(returning: sessionsByPeerId[peerId])
        }
        if readyWaitersByPeerId[peerId]?.isEmpty == true { readyWaitersByPeerId[peerId] = nil }
    }

    private func notifyReadyPeersChanged() async {
        await onReadyPeersChanged?(Set(sessionsByPeerId.keys), peerInfoByPeerId)
    }
}

private extension NWEndpoint {
    static func endpointForHost(_ host: String, port: NWEndpoint.Port) -> NWEndpoint {
        .hostPort(host: NWEndpoint.Host(host), port: port)
    }
}

// Resolve the service on the run loop, then dial only a numeric LAN address at the fixed port.
@MainActor
private final class PeerBonjourAddress: NSObject, @preconcurrency NetServiceDelegate {
    private var reply: CheckedContinuation<String?, Never>?

    static func resolve(name: String, type: String, domain: String) async -> String? {
        let delegate = PeerBonjourAddress()
        let service = NetService(domain: domain, type: type, name: name)
        service.delegate = delegate
        defer {
            service.stop()
            service.delegate = nil
            withExtendedLifetime(delegate) {}
        }
        return await withCheckedContinuation { continuation in
            delegate.reply = continuation
            service.resolve(withTimeout: 1)
        }
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        let address = sender.addresses?.lazy.compactMap { data -> String? in
            data.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress, buffer.count >= MemoryLayout<sockaddr>.size else { return nil }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(base.assumingMemoryBound(to: sockaddr.self), socklen_t(buffer.count),
                                  &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
                let value = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                return PeerDirectAddressFilter.isEligibleLocalUnicastHost(value) ? value : nil
            }
        }.first
        reply?.resume(returning: address)
        reply = nil
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        reply?.resume(returning: nil)
        reply = nil
    }
}

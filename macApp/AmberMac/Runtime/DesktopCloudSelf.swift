import CryptoKit
import Foundation
@preconcurrency import GatewayCore
import Security

/// C3 §2.1 pairing payload. `amber-cli pair` on the cloud host prints the same
/// `amber://gateway/pair?p=` deep link the embedded Mac gateway uses; here the Mac is the client.
struct DesktopCloudPairingPayload: Codable, Equatable, Sendable {
    var v: Int
    var id: String
    var name: String
    var addrs: [String]
    var port: Int
    /// base64 SHA-256 of the cloud certificate's SubjectPublicKeyInfo.
    var fp: String
    var s: String
    /// Optional non-secret single-scan bootstrap metadata (never contains keys or OAuth tokens).
    var bootstrap: DesktopPairingBootstrapHint? = nil

    static let maximumLinkLength = 4_096

    /// Accepts the full link (pasted, surrounding whitespace allowed) or a bare `p` value.
    static func parse(_ text: String) -> DesktopCloudPairingPayload? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maximumLinkLength else { return nil }
        let encoded = URLComponents(string: trimmed)?.queryItems?.first(where: { $0.name == "p" })?.value ?? trimmed
        guard let data = Data(base64URLEncoded: encoded),
              let payload = try? JSONDecoder().decode(DesktopCloudPairingPayload.self, from: data),
              payload.v == 1, !payload.addrs.isEmpty, (1...65_535).contains(payload.port),
              !payload.fp.isEmpty, !payload.s.isEmpty
        else { return nil }
        return payload
    }
}

/// Non-secret part of a cloud pairing, persisted in UserDefaults. The device token lives in the Keychain.
struct DesktopCloudConnection: Codable, Equatable, Sendable {
    var gatewayId: String
    var name: String
    var addrs: [String]
    var port: Int
    var fingerprint: String
    var deviceId: String
}

struct DesktopCloudRestraintSnapshot: Codable, Equatable, Sendable {
    var quietHoursEnabled: Bool = true
    var pulseTime: String = "08:30"
    var quietHoursStart: String = "23:00"
    var quietHoursEnd: String = "08:00"
    var zoneId: String = "Asia/Shanghai"
    var dailyMaxPushes: Int = 5
    var pushesToday: Int = 0
    var remainingToday: Int = 5
    var heartbeatIntervalMinutes: Int = 0
    var heartbeatMaxDigsPerDay: Int = 8
    var heartbeatMaxTokensPerDay: Int = 60_000
    var heartbeatMaxDeliveriesPerDay: Int = 2
    var heartbeatDigsToday: Int = 0
    var heartbeatTokensUsedToday: Int = 0
    var heartbeatTokensReservedToday: Int = 0
    var heartbeatDeliveriesToday: Int = 0
    var heartbeatLastCheckAtMs: Int64? = nil
    var heartbeatNextEligibleAtMs: Int64? = nil
    var autoReactionsEnabled: Bool = true

    private enum CodingKeys: String, CodingKey {
        case pulseTime, quietHoursEnabled, quietHoursStart, quietHoursEnd, zoneId
        case dailyMaxPushes, pushesToday, remainingToday
        case heartbeatIntervalMinutes, heartbeatMaxDigsPerDay, heartbeatMaxTokensPerDay, heartbeatMaxDeliveriesPerDay
        case heartbeatDigsToday, heartbeatTokensUsedToday, heartbeatTokensReservedToday, heartbeatDeliveriesToday
        case heartbeatLastCheckAtMs, heartbeatNextEligibleAtMs, autoReactionsEnabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        quietHoursEnabled = try c.decodeIfPresent(Bool.self, forKey: .quietHoursEnabled) ?? true
        pulseTime = try c.decodeIfPresent(String.self, forKey: .pulseTime) ?? "08:30"
        quietHoursStart = try c.decodeIfPresent(String.self, forKey: .quietHoursStart) ?? "23:00"
        quietHoursEnd = try c.decodeIfPresent(String.self, forKey: .quietHoursEnd) ?? "08:00"
        zoneId = try c.decodeIfPresent(String.self, forKey: .zoneId) ?? "Asia/Shanghai"
        dailyMaxPushes = try c.decodeIfPresent(Int.self, forKey: .dailyMaxPushes) ?? 5
        pushesToday = try c.decodeIfPresent(Int.self, forKey: .pushesToday) ?? 0
        remainingToday = try c.decodeIfPresent(Int.self, forKey: .remainingToday) ?? 0
        heartbeatIntervalMinutes = try c.decodeIfPresent(Int.self, forKey: .heartbeatIntervalMinutes) ?? 0
        heartbeatMaxDigsPerDay = try c.decodeIfPresent(Int.self, forKey: .heartbeatMaxDigsPerDay) ?? 8
        heartbeatMaxTokensPerDay = try c.decodeIfPresent(Int.self, forKey: .heartbeatMaxTokensPerDay) ?? 60_000
        heartbeatMaxDeliveriesPerDay = try c.decodeIfPresent(Int.self, forKey: .heartbeatMaxDeliveriesPerDay) ?? 2
        heartbeatDigsToday = try c.decodeIfPresent(Int.self, forKey: .heartbeatDigsToday) ?? 0
        heartbeatTokensUsedToday = try c.decodeIfPresent(Int.self, forKey: .heartbeatTokensUsedToday) ?? 0
        heartbeatTokensReservedToday = try c.decodeIfPresent(Int.self, forKey: .heartbeatTokensReservedToday) ?? 0
        heartbeatDeliveriesToday = try c.decodeIfPresent(Int.self, forKey: .heartbeatDeliveriesToday) ?? 0
        heartbeatLastCheckAtMs = try c.decodeIfPresent(Int64.self, forKey: .heartbeatLastCheckAtMs)
        heartbeatNextEligibleAtMs = try c.decodeIfPresent(Int64.self, forKey: .heartbeatNextEligibleAtMs)
        autoReactionsEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoReactionsEnabled) ?? true
    }

    init() {}
}

struct DesktopCloudMailWatchSummary: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var conversationId: String
    var pairedDeviceId: String
    var accountBinding: String
    var status: String
    var lastFullCheckAtMs: Int64? = nil
    var lastCheckStatus: String = "pending"
    var gapDetected: Bool = false
    var gapFromMs: Int64? = nil
    var gapToMs: Int64? = nil
    var expiresAtMs: Int64
    var filterSummary: String = ""
}

struct DesktopCloudProactiveSummary: Codable, Equatable, Sendable {
    var restraint: DesktopCloudRestraintSnapshot = DesktopCloudRestraintSnapshot()
    var openLoopsCount: Int = 0
    var mailWatches: [DesktopCloudMailWatchSummary] = []

    var activeStorylinesCount = 0
    var storylines: [DesktopCloudStoryline] = []
    var silentNotes: [DesktopCloudSilentNote] = []

    private enum CodingKeys: String, CodingKey {
        case restraint, openLoopsCount, mailWatches, activeStorylinesCount, storylines, silentNotes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        restraint = try c.decodeIfPresent(DesktopCloudRestraintSnapshot.self, forKey: .restraint) ?? DesktopCloudRestraintSnapshot()
        openLoopsCount = try c.decodeIfPresent(Int.self, forKey: .openLoopsCount) ?? 0
        mailWatches = try c.decodeIfPresent([DesktopCloudMailWatchSummary].self, forKey: .mailWatches) ?? []
        storylines = try c.decodeIfPresent([DesktopCloudStoryline].self, forKey: .storylines) ?? []
        activeStorylinesCount = try c.decodeIfPresent(Int.self, forKey: .activeStorylinesCount) ?? storylines.count
        silentNotes = try c.decodeIfPresent([DesktopCloudSilentNote].self, forKey: .silentNotes) ?? []
    }

    init() {}
}

struct DesktopCloudRestraintEnvelope: Codable, Equatable, Sendable {
    var restraint: DesktopCloudRestraintSnapshot
}

/// `/v1/status` fields this client uses; the cloud may send more (sessions, health) which we ignore.
struct DesktopCloudStatus: Decodable, Equatable, Sendable {
    struct Gateway: Decodable, Equatable, Sendable { var id: String; var name: String }
    struct Device: Decodable, Equatable, Sendable { var id: String; var name: String }
    var gateway: Gateway
    var device: Device
    var serverTime: Date?
    var soulRevision: Int64?
    var memoryRev: Int64?
    struct Session: Decodable, Equatable, Sendable { var conversationId: String?; var subject: String? }
    var sessions: [Session]? = nil
}

enum DesktopCloudError: LocalizedError, Equatable {
    case unreachable
    /// The cloud answered with a different certificate than the one pinned at pairing.
    case certificateMismatch
    case unauthorized
    /// HTTP 403 when remote high-risk approval is suspended or requires confirmation on the target device.
    case remoteHighRiskApprovalSuspended
    /// HTTP 409: a config update raced another writer; the caller keeps its draft and re-reads.
    case conflict(String)
    /// HTTP 410: the signed envelope outlived its window; sealing a fresh one and retrying is safe.
    case envelopeExpired
    /// The import public key changed versus the kid pinned for this gateway; re-pair to re-trust.
    case importKeyChanged
    case notFound
    case taskNotFound
    case server(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .unreachable:
            "无法连接云端主机：确认云端服务已启动且网络可达"
        case .certificateMismatch:
            "云端的证书与配对时不一致，请取消配对后重新连接"
        case .unauthorized:
            "此设备已在云端被吊销，请重新配对"
        case .remoteHighRiskApprovalSuspended:
            "远程高危批准已暂停，请在目标设备本机确认，或直接拒绝"
        case .conflict(let message):
            message
        case .envelopeExpired:
            "配置信封已过期，请重试"
        case .importKeyChanged:
            "云端导入公钥与配对时固定的不一致，请取消配对后重新配对再继续"
        case .taskNotFound:
            "该跨端任务已结束或不存在"
        case .notFound:
            "当前云端版本暂不支持此功能"
        case .server(let message):
            message
        case .invalidResponse:
            "云端返回了无法识别的数据"
        }
    }
}

/// Trust is the SPKI SHA-256 from the pairing link, never the system trust store (the certificate is
/// self-signed). Pinning the key rather than an address keeps working when the host's IP changes.
final class DesktopCloudPinningDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let fingerprint: String

    /// DER prefix of an EC P-256 SubjectPublicKeyInfo; followed by the 65-byte uncompressed point.
    private static let p256SPKIPrefix: [UInt8] = [
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
        0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
    ]

    init(fingerprint: String) {
        self.fingerprint = fingerprint
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              Self.spkiFingerprint(of: leaf) == fingerprint
        else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let origin = response.url, let target = request.url,
              target.scheme == "https", origin.host == target.host,
              (origin.port ?? 443) == (target.port ?? 443) else { return nil }
        return request
    }

    static func spkiFingerprint(of certificate: SecCertificate) -> String? {
        guard let key = SecCertificateCopyKey(certificate),
              let raw = SecKeyCopyExternalRepresentation(key, nil) as Data?,
              raw.count == 65 else { return nil }
        return Data(SHA256.hash(data: Data(p256SPKIPrefix) + raw)).base64EncodedString()
    }
}

/// One HTTPS client per cloud host. Candidate addresses are tried in order; the first that answers
/// is remembered for the next call. Separate from the local DesktopGateway server slot.
actor DesktopCloudClient {
    private let addrs: [String]
    private let port: Int
    private let token: String?
    private let session: URLSession
    private let slowSession: URLSession
    private let longPollSession: URLSession
    private var preferredAddress: String?
    private(set) var supportsCollabDelivery = false
    private var serverFeatures = Set<String>()
    private var peerFeatures: [String: Set<String>] = [:]
    var supportsCollabCenter: Bool { supportsCollabDelivery && serverFeatures.contains("collab_center_v1") }

    func deliveryMode(for device: String, preference: DesktopCollabMode) async -> DesktopCollabMode {
        guard preference != .raw, supportsCollabCenter else { return .raw }
        struct Participant: Decodable { let deviceId: String; let features: [String]? }
        struct Roster: Decodable { let features: [String]; let items: [Participant] }
        guard let roster: Roster = try? await collabRequest("participants"),
              let features = roster.items.first(where: { $0.deviceId == device })?.features else { return .raw }
        let peer = Set(features)
        return preference.negotiated(server: serverFeatures.intersection(roster.features),
            peer: peerFeatures[device]?.intersection(peer) ?? peer)
    }
    let onUnsupportedDelivery: (@MainActor @Sendable (Data) -> Void)?

    init(addrs: [String], port: Int, fingerprint: String, token: String?, protocolClasses: [AnyClass]? = nil,
         onUnsupportedDelivery: (@MainActor @Sendable (Data) -> Void)? = nil) {
        self.onUnsupportedDelivery = onUnsupportedDelivery
        self.addrs = Self.orderedAddresses(addrs)
        self.port = port
        self.token = token
        func makeSession(timeout: TimeInterval) -> URLSession {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = timeout
            configuration.waitsForConnectivity = false
            if let protocolClasses { configuration.protocolClasses = protocolClasses }
            return URLSession(configuration: configuration, delegate: DesktopCloudPinningDelegate(fingerprint: fingerprint), delegateQueue: nil)
        }
        session = makeSession(timeout: 5)
        slowSession = makeSession(timeout: 25)
        longPollSession = makeSession(timeout: 35)
    }

    static func orderedAddresses(_ addresses: [String]) -> [String] {
        var publicAddresses: [String] = []
        var localAddresses: [String] = []
        for address in addresses {
            if isLocalAddress(address) {
                localAddresses.append(address)
            } else {
                publicAddresses.append(address)
            }
        }
        return publicAddresses + localAddresses
    }

    private static func isLocalAddress(_ address: String) -> Bool {
        let host = address.lowercased()
        if host.hasSuffix(".local") || host.hasSuffix(".local.") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { UInt8($0) }
        guard parts.count == 4, octets.count == 4 else { return false }
        switch (octets[0], octets[1]) {
        case (10, _), (127, _), (172, 16...31), (192, 168), (169, 254): return true
        default: return false
        }
    }

    deinit {
        session.invalidateAndCancel()
        slowSession.invalidateAndCancel()
        longPollSession.invalidateAndCancel()
    }

    struct PairResponse: Decodable, Sendable {
        var deviceId: String
        var token: String
        var gatewayId: String
        var gatewayName: String
        var bootstrap: DesktopPairingBootstrapSnapshot?
    }

    func pair(
        secret: String,
        deviceName: String,
        requestBootstrapSync: Bool = false,
        clientPublicJwk: [String: String]? = nil
    ) async throws -> PairResponse {
        var body: [String: Any] = ["secret": secret, "platform": "macos", "deviceName": deviceName]
        if requestBootstrapSync { body["requestBootstrapSync"] = true }
        if let clientPublicJwk { body["clientPublicJwk"] = clientPublicJwk }
        return try decode(await send("POST", "/v1/pair", body: body))
    }

    func issuePairingTicket() async throws -> DesktopIssuedPairingTicket {
        try decode(await send("POST", "/v2/pairing/issue", body: [:]))
    }

    func fetchBootstrapSnapshot(clientPublicJwk: [String: String]? = nil) async throws -> DesktopPairingBootstrapSnapshot {
        var body: [String: Any] = [:]
        if let clientPublicJwk { body["clientPublicJwk"] = clientPublicJwk }
        return try decode(await send("POST", "/v2/pairing/bootstrap-sync", body: body))
    }

    func fetchRules() async throws -> [DesktopProceduralRule] {
        let response: DesktopProceduralRuleListResponse = try decode(await send("GET", "/v2/rules"))
        return response.rules
    }

    func proposeRule(title: String?, instruction: String, scope: String) async throws -> DesktopRuleProposalOutcome {
        var body: [String: Any] = ["instruction": instruction, "scope": scope]
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["title"] = title
        }
        let (status, data) = try await sendRaw("POST", "/v2/rules/propose", body: body)
        if status == 422 {
            if let redirect = try? JSONDecoder().decode(DesktopProceduralRuleRedirectResponse.self, from: data) {
                if redirect.redirectToSoul == true {
                    return .redirectToSoul(
                        target: redirect.target ?? "C-SOUL-V1",
                        message: redirect.message ?? "该内容属于形象人设，请前往 C-SOUL-V1 编辑器调整。"
                    )
                }
                return .rejected(
                    code: redirect.error ?? "rejected",
                    message: redirect.message ?? "规则提议被拒绝"
                )
            }
        }
        if let mapped = Self.responseError(status: status, data: data) { throw mapped }
        let response: DesktopProceduralRuleResponse = try decode(data)
        return .proposed(response.rule, deduplicated: response.deduplicated ?? false)
    }

    func confirmRule(id: String) async throws -> DesktopProceduralRule {
        let response: DesktopProceduralRuleResponse = try decode(await send("POST", "/v2/rules/\(id)/confirm"))
        return response.rule
    }

    func archiveRule(id: String) async throws -> DesktopProceduralRule {
        let response: DesktopProceduralRuleResponse = try decode(await send("POST", "/v2/rules/\(id)/archive"))
        return response.rule
    }

    func revokeRule(id: String) async throws -> DesktopProceduralRule {
        let response: DesktopProceduralRuleResponse = try decode(await send("POST", "/v2/rules/\(id)/revoke"))
        return response.rule
    }

    func status() async throws -> DesktopCloudStatus {
        try decode(await send("GET", "/v1/status"))
    }

    func fetchProactiveSummary() async throws -> DesktopCloudProactiveSummary {
        try decode(await send("GET", "/v2/proactive/summary"))
    }

    func patchProactiveRestraint(_ fields: [String: Any]) async throws -> DesktopCloudRestraintSnapshot {
        let env: DesktopCloudRestraintEnvelope = try decode(await send("PATCH", "/v2/proactive/restraint", body: fields))
        return env.restraint
    }

    static let dialogueHeaders: [String: String] = [
        "X-Amber-Dialogue-Version": "1",
        DesktopMessageReactionConstants.dialogueFeaturesHeader: DesktopMessageReactionConstants.defaultFeaturesHeaderValue,
    ]

    private(set) var negotiatedDialogueFeatures: DesktopDialogueFeatureSupport = DesktopDialogueFeatureSupport()

    /// `PUT /v2/dialogue/messages/{eventId}/reaction` — handles 200 (applied/replayed/unchanged) and 409 (`reaction_conflict` + `current`).
    func putMessageReaction(
        target: DesktopMessageOriginRef,
        requestId: String,
        baseSeq: Int64,
        emoji: String?
    ) async throws -> DesktopMessageReactionResult {
        guard target.isValid, !target.isLocalLedger else {
            throw DesktopCloudError.server("invalid_reaction_target")
        }
        let encodedID = target.eventId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target.eventId
        let payload = DesktopMessageReactionRequest(
            conversationId: target.conversationId,
            originLedgerId: target.originLedgerId,
            requestId: requestId,
            baseSeq: max(0, baseSeq),
            emoji: emoji
        )
        let bodyData = try JSONEncoder().encode(payload)
        let (status, data, headers) = try await sendRawWithHeaders(
            "PUT",
            "/v2/dialogue/messages/\(encodedID)/reaction",
            rawBody: bodyData,
            headers: Self.dialogueHeaders
        )
        if let echoed = headers.first(where: { $0.key.lowercased() == DesktopMessageReactionConstants.dialogueFeaturesHeader.lowercased() })?.value {
            negotiatedDialogueFeatures = DesktopDialogueFeatureSupport.parse(echoed)
        }
        if status == 409,
           let envelope = try? JSONDecoder().decode(DesktopMessageReactionConflictEnvelope.self, from: data),
           envelope.error == "reaction_conflict" {
            var converged = envelope.current
            converged.conflict = true
            return converged
        }
        if let mapped = Self.responseError(status: status, data: data) { throw mapped }
        return try decode(data)
    }

    func fetchSoul() async throws -> AmberControl.SoulState {
        try decode(await send("GET", "/v2/soul"))
    }

    func putSoul(_ request: AmberControl.SoulPutRequest) async throws -> AmberControl.SoulState {
        let encoded = try JSONEncoder().encode(request)
        return try decode(await send("PUT", "/v2/soul", rawBody: encoded))
    }

    func fetchMemoryChanges(since: Int64, limit: Int = MemorySyncContract.maxChangesLimit) async throws -> DesktopCloudMemoryChangesResponse {
        let clampedLimit = min(max(1, limit), MemorySyncContract.maxChangesLimit)
        let safeSince = max(0, since)
        return try decode(await send("GET", "/v2/memory/changes?since=\(safeSince)&limit=\(clampedLimit)"))
    }

    func pushMemoryBatch(_ request: DesktopCloudMemoryBatchRequest) async throws -> DesktopCloudMemoryBatchResponse {
        let encoded = try JSONEncoder().encode(request)
        return try decode(await send("POST", "/v2/memory/batch", rawBody: encoded))
    }

    func unpair() async throws {
        _ = try await send("POST", "/v1/unpair")
    }

    // MARK: - P3 Device Self-Service Endpoints

    func putDeviceCapabilities(_ payload: DesktopDeviceCapabilitiesPayload) async throws {
        let encoded = try JSONEncoder().encode(payload)
        _ = try await send("PUT", "/v2/devices/self/capabilities", rawBody: encoded)
    }

    func pollDeviceCalls(waitSeconds: Int = 25) async throws -> [DesktopDeviceCallItem] {
        let clamped = min(max(0, waitSeconds), 25)
        let data = try await collabRead("/v2/devices/self/calls?wait=\(clamped)", longPoll: true)
        guard let rawArray = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw DesktopCloudError.invalidResponse
        }
        let calls = await supportedPackets(rawArray)
        return calls.compactMap { entry in
            guard let callId = entry["callId"] as? String,
                  let tool = entry["tool"] as? String else { return nil }
            let rawArgs = (entry["args"] as? [String: Any]) ?? [:]
            let deadlineAt = (entry["deadlineAt"] as? NSNumber)?.int64Value ?? 0
            return DesktopDeviceCallItem(
                callId: callId,
                tool: tool,
                args: rawArgs.mapValues(AnySendableValue.from(jsonObject:)),
                deadlineAt: deadlineAt,
                requesterDeviceId: entry["requesterDeviceId"] as? String,
                originConversationId: (entry["originConversationId"] ?? entry["conversationId"]) as? String,
                workItemId: entry["workItemId"] as? String
            )
        }
    }

    func submitDeviceCallResult(callId: String, payload: DesktopDeviceCallResultPayload) async throws -> Int {
        let body = try payload.encodeJSONData()
        let encodedID = callId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? callId
        let (status, data) = try await sendRaw("POST", "/v2/devices/self/calls/\(encodedID)/result", rawBody: body)
        if status == 401 { throw DesktopCloudError.unauthorized }
        if status == 200 || status == 409 || status == 410 || status == 404 || status == 400 {
            return status
        }
        if let mapped = Self.responseError(status: status, data: data) { throw mapped }
        return status
    }

    // MARK: - Wave 1 Multi-Device Capabilities & Amber Drop (/v2/relay/items)

    struct PairedDeviceCapabilitiesSnapshot: Codable, Equatable, Sendable, Identifiable {
        var deviceId: String
        var deviceName: String
        var platform: String
        var `protocol`: String
        var appVersion: String
        var tools: [String]
        var consent: [String: Bool]
        var live: Bool
        var pushReachable: Bool = false
        var updatedAtMs: Int64
        var toolSpecs: [DesktopDeviceToolSpec]? = nil
        var lanAccel: DesktopLanAccelDescriptor? = nil
        var features: [String]?

        init(
            deviceId: String,
            deviceName: String,
            platform: String,
            protocol: String,
            appVersion: String,
            tools: [String],
            consent: [String: Bool],
            live: Bool,
            pushReachable: Bool = false,
            updatedAtMs: Int64,
            toolSpecs: [DesktopDeviceToolSpec]? = nil,
            lanAccel: DesktopLanAccelDescriptor? = nil
        ) {
            self.deviceId = deviceId
            self.deviceName = deviceName
            self.platform = platform
            self.protocol = `protocol`
            self.appVersion = appVersion
            self.tools = tools
            self.consent = consent
            self.live = live
            self.pushReachable = pushReachable
            self.updatedAtMs = updatedAtMs
            self.toolSpecs = toolSpecs
            self.lanAccel = lanAccel
        }

        private enum CodingKeys: String, CodingKey {
            case deviceId, deviceName, platform, `protocol`, appVersion, tools, consent, live, pushReachable, updatedAtMs, toolSpecs, lanAccel, features
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            deviceId = try c.decode(String.self, forKey: .deviceId)
            deviceName = try c.decode(String.self, forKey: .deviceName)
            platform = try c.decode(String.self, forKey: .platform)
            `protocol` = try c.decode(String.self, forKey: .protocol)
            appVersion = try c.decode(String.self, forKey: .appVersion)
            tools = try c.decode([String].self, forKey: .tools)
            consent = try c.decode([String: Bool].self, forKey: .consent)
            live = try c.decode(Bool.self, forKey: .live)
            pushReachable = try c.decodeIfPresent(Bool.self, forKey: .pushReachable) ?? false
            updatedAtMs = try c.decode(Int64.self, forKey: .updatedAtMs)
            toolSpecs = try c.decodeIfPresent([DesktopDeviceToolSpec].self, forKey: .toolSpecs)
            lanAccel = try c.decodeIfPresent(DesktopLanAccelDescriptor.self, forKey: .lanAccel)
            features = try c.decodeIfPresent([String].self, forKey: .features)
        }

        var id: String { deviceId }
    }

    struct DeviceRenameRequest: Codable, Equatable, Sendable {
        var name: String
    }

    struct DeviceRenameResponse: Codable, Equatable, Sendable {
        var ok: Bool
        var deviceId: String
        var name: String
    }

    static let maxDeviceNameLength = 64

    func fetchDeviceCapabilities(fullRoster: Bool = false, negotiate: Bool = true) async throws -> [PairedDeviceCapabilitiesSnapshot] {
        let path = "/v2/devices/capabilities" + (fullRoster ? "?peerDirect=1" : "")
        if !negotiate { supportsCollabDelivery = false }
        let response = try await sendRawWithHeaders("GET", path, headers: negotiate ? DesktopCollabDelivery.headers : [:])
        if let error = Self.responseError(status: response.status, data: response.data) { throw error }
        let list: [PairedDeviceCapabilitiesSnapshot] = try decode(response.data)
        let features = response.headers.first { $0.key.lowercased() == "x-amber-features" }?.value
        serverFeatures = Set((features ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        supportsCollabDelivery = negotiate && serverFeatures.contains(DesktopCollabDelivery.feature)
        peerFeatures.removeAll()
        for peer in list { peerFeatures[peer.deviceId] = peer.features.map { Set($0) } }
        return list
    }

    private static func devicePath(_ id: String) throws -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, id != ".", id != "..",
              let encoded = id.addingPercentEncoding(withAllowedCharacters: allowed) else {
            throw DesktopCloudError.invalidResponse
        }
        return "/v2/devices/\(encoded)"
    }

    func removeDevice(deviceId: String) async throws {
        struct Receipt: Decodable {
            let ok: Bool
            let deviceId: String
            let removed: Bool
        }
        let (status, data) = try await sendRaw("DELETE", Self.devicePath(deviceId))
        if status == 200 {
            let receipt: Receipt = try decode(data)
            guard receipt.ok, receipt.removed, receipt.deviceId == deviceId else { throw DesktopCloudError.invalidResponse }
            return
        }
        let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
        switch status {
        case 404 where code == "device_not_found": return
        case 404, 405: throw DesktopCloudError.server("当前云端暂不支持移除设备。")
        case 400 where code == "cannot_remove_self": throw DesktopCloudError.server("移除本机请使用「断开连接」。")
        case 401: throw DesktopCloudError.unauthorized
        default: throw DesktopCloudError.server("移除设备失败，请重试。")
        }
    }

    func renameDevice(deviceId: String, name: String) async throws -> DeviceRenameResponse {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= Self.maxDeviceNameLength else {
            throw DesktopCloudError.server("设备名称需为 1 到 64 个字符")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(DeviceRenameRequest(name: trimmed))
        let (status, data) = try await sendRaw("PATCH", Self.devicePath(deviceId), rawBody: body)
        if (200..<300).contains(status) {
            let decoded: DeviceRenameResponse = try decode(data)
            guard decoded.ok else {
                throw DesktopCloudError.server("重命名设备失败，请稍后重试")
            }
            return decoded
        }
        if let mapped = Self.responseError(status: status, data: data) {
            throw mapped
        }
        throw DesktopCloudError.invalidResponse
    }

    // MARK: - Phase 2 Cross-Device Endpoints

    func createPhase2Handoff(_ request: DesktopPhase2HandoffCreateRequest, delivery: DesktopCollabDelivery? = nil) async throws -> DesktopUnifiedHandoffItem {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try delivery?.merging(request) ?? encoder.encode(request)
        let response = try await sendRawWithHeaders("POST", "/v2/handoff", rawBody: body,
            headers: delivery == nil ? [:] : DesktopCollabDelivery.headers, singleAddress: delivery != nil)
        if let error = Self.responseError(status: response.status, data: response.data) { throw error }
        return try decode(response.data)
    }

    func reportProgress(_ progress: DesktopTaskProgress, route: DesktopTaskRoute) async throws {
        try await send("POST", route.path, rawBody: JSONEncoder().encode(progress))
    }

    func fetchDecision(id: String) async throws -> DesktopSSEApprovalResolvedPayload {
        guard let encoded = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { throw DesktopCloudError.invalidResponse }
        return try decode(await send("GET", "/v2/approvals/\(encoded)"))
    }

    func reportDeviceApproval(_ request: DesktopMacApprovalReportRequest) async throws -> DesktopMacApprovalReportResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(request)
        let (status, data) = try await sendRaw("POST", "/v2/devices/self/approvals", rawBody: body)
        if (200..<300).contains(status) { return try decode(data) }
        if let err = Self.responseError(status: status, data: data) { throw err }
        throw DesktopCloudError.invalidResponse
    }

    func putDeviceTasksSnapshot(_ request: DesktopMacTasksSnapshotRequest) async throws -> DesktopMacTasksSnapshotResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(request)
        return try decode(await send("PUT", "/v2/devices/self/tasks-snapshot", rawBody: body))
    }

    func postExternalSessions(_ request: DesktopMacExternalSessionsRequest) async throws -> DesktopMacExternalSessionsResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(request)
        return try decode(await send("POST", "/v2/devices/self/external-sessions", rawBody: body))
    }

    func issueLanTicket(targetDeviceId: String, request: DesktopLanTicketRequest) async throws -> DesktopLanTicketResponse {
        let encodedId = targetDeviceId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? targetDeviceId
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(request)
        return try decode(await send("POST", "/v2/devices/\(encodedId)/lan-ticket", rawBody: body))
    }

    func createRelayItem(_ request: RelayItemCreateRequest, taskId: String? = nil) async throws -> RelayItemMetadata {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var encoded = try encoder.encode(request)
        if let taskId {
            guard !taskId.isEmpty, var fields = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
            else { throw DesktopCloudError.invalidResponse }
            fields["scope"] = "collaboration"
            fields["taskId"] = taskId
            fields["silent"] = true
            encoded = try JSONSerialization.data(withJSONObject: fields)
        }
        let (status, data) = try await sendRaw("POST", "/v2/relay/items", rawBody: encoded)
        if status == 201 || status == 200 {
            return try decode(data)
        }
        if let mapped = Self.responseError(status: status, data: data) { throw mapped }
        throw DesktopCloudError.invalidResponse
    }

    func listRelayItems(since: Int64 = 0, targetSelf: Bool = false) async throws -> RelayItemListResponse {
        var query = "?since=\(max(0, since))"
        if targetSelf { query += "&targetSelf=true" }
        let data = try await send("GET", "/v2/relay/items\(query)")
        guard var body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = body["items"] as? [[String: Any]] else { throw DesktopCloudError.invalidResponse }
        body["items"] = items.filter(Self.isStandaloneRelay)
        return try decode(JSONSerialization.data(withJSONObject: body))
    }

    // GatewayCore's generic metadata drops task ownership. Filter before decoding into that DTO.
    nonisolated static func isStandaloneRelay(_ item: [String: Any]) -> Bool {
        item["scope"] as? String != "collaboration" && item["purpose"] as? String != "collaboration" &&
            (item["taskId"] as? String ?? "").isEmpty && item["silent"] as? Bool != true &&
            item["deliveryMode"] as? String != "silent" &&
            item["textPreview"] as? String != CrossDeviceRoundtripAttachment.relayText
    }

    func getRelayItem(id: String) async throws -> RelayItemFull {
        let encodedID = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        return try decode(await send("GET", "/v2/relay/items/\(encodedID)"))
    }

    func deleteRelayItem(id: String) async throws -> RelayItemDeleteResponse {
        let encodedID = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        return try decode(await send("DELETE", "/v2/relay/items/\(encodedID)"))
    }

    func decode<T: Decodable>(_ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw DesktopCloudError.invalidResponse
        }
    }

    @discardableResult
    func send(
        _ method: String,
        _ path: String,
        body: [String: Any]? = nil,
        rawBody: Data? = nil,
        slow: Bool = false,
        longPoll: Bool = false
    ) async throws -> Data {
        let advertise = ["/v1/pair", "/v1/status", "/v2/devices/self/capabilities"].contains(path)
        let (status, data, _) = try await sendRawWithHeaders(method, path, body: body, rawBody: rawBody,
            headers: advertise ? DesktopCollabDelivery.headers : [:], slow: slow, longPoll: longPoll)
        if let mapped = Self.responseError(status: status, data: data) { throw mapped }
        return data
    }

    func sendRaw(
        _ method: String,
        _ path: String,
        body: [String: Any]? = nil,
        rawBody: Data? = nil,
        slow: Bool = false,
        longPoll: Bool = false
    ) async throws -> (status: Int, data: Data) {
        let res = try await sendRawWithHeaders(method, path, body: body, rawBody: rawBody, slow: slow, longPoll: longPoll)
        return (res.status, res.data)
    }

    func sendRawWithHeaders(
        _ method: String,
        _ path: String,
        body: [String: Any]? = nil,
        rawBody: Data? = nil,
        headers: [String: String] = [:],
        slow: Bool = false,
        longPoll: Bool = false,
        singleAddress: Bool = false
    ) async throws -> (status: Int, data: Data, headers: [String: String]) {
        let bodyData = try rawBody ?? body.map { try JSONSerialization.data(withJSONObject: $0) }
        let ordered = preferredAddress.map { [$0] + addrs.filter { $0 != preferredAddress } } ?? addrs
        var sawPinMismatch = false
        // A watch creation can succeed even when its response is lost.
        for address in ordered.prefix(singleAddress ? 1 : ordered.count) {
            guard let url = URL(string: "https://\(Self.hostLiteral(address)):\(port)\(path)") else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.httpBody = bodyData
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
            let data: Data
            let response: URLResponse
            do {
                let targetSession = longPoll ? longPollSession : (slow ? slowSession : session)
                (data, response) = try await targetSession.data(for: request)
            } catch {
                if Task.isCancelled { throw CancellationError() }
                // The pinning delegate cancels the challenge on mismatch, which surfaces as `.cancelled`.
                if (error as? URLError)?.code == .cancelled { sawPinMismatch = true }
                continue
            }
            preferredAddress = address
            let httpResponse = response as? HTTPURLResponse
            let status = httpResponse?.statusCode ?? 0
            var responseHeaders: [String: String] = [:]
            if let all = httpResponse?.allHeaderFields {
                for (k, v) in all {
                    if let ks = k as? String, let vs = v as? String {
                        responseHeaders[ks] = vs
                    }
                }
            }
            return (status, data, responseHeaders)
        }
        throw sawPinMismatch ? DesktopCloudError.certificateMismatch : DesktopCloudError.unreachable
    }

    /// Maps a completed HTTP response to an error, or nil on 2xx. Pure so tests can cover every code.
    static func responseError(status: Int, data: Data) -> DesktopCloudError? {
        guard !(200..<300).contains(status) else { return nil }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let message = json?["error"] as? String
        switch status {
        case 401: return .unauthorized
        case 403:
            let code = (json?["code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let requiresLocal = json?["requiresLocalApproval"] as? Bool == true
            switch code {
            case "native_app_required": return .server("请在已配对的原生 App 内批准。")
            case "approval_actor_mismatch": return .server("审批设备与当前配对不一致。")
            case "foreground_required": return .server("请回到 App 前台批准。")
            case "biometric_required": return .server("请先通过生物识别验证。")
            default: break
            }
            if requiresLocal
                || code == "remote_l3_approval_suspended"
                || code == "requires_local_approval"
                || code == "untrusted_approval_surface" {
                return .remoteHighRiskApprovalSuspended
            }
            return .server(message ?? "云端服务暂时不可用，请稍后重试")
        case 404: return message == "task_not_found" ? .taskNotFound : .notFound
        case 409: return .conflict(message ?? "云端配置已被其它来源更新，请重新读取后再保存")
        case 410: return .envelopeExpired
        default: return .server(message ?? "云端服务暂时不可用，请稍后重试")
        }
    }

    private static func hostLiteral(_ address: String) -> String {
        address.contains(":") ? "[\(address)]" : address
    }
}

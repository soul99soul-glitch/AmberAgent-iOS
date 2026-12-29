import CryptoKit
import Foundation
import Security

/// Independent paired endpoint role so Cloud (`amberd`) and local Mac (`amber-gateway`)
/// can stay paired and online simultaneously without overwriting each other.
enum MacGatewayEndpointRole: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case cloud
    case mac

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .cloud:
            IOSAppLocalization.string("云端", defaultValue: "云端")
        case .mac:
            IOSAppLocalization.string("Mac", defaultValue: "Mac")
        }
    }

    /// 统一主对话流助手发送者名后缀（如 `赵匡胤·云端`、`赵匡胤·Mac`）。
    var assistantSourceSuffix: String {
        switch self {
        case .cloud:
            IOSAppLocalization.string("云端", defaultValue: "云端")
        case .mac:
            "Mac"
        }
    }

    var iconName: String {
        switch self {
        case .cloud: "icloud"
        case .mac: "desktopcomputer"
        }
    }

    var connectionStorageKey: String {
        switch self {
        case .cloud: "macGateway.connection.cloud.v2"
        case .mac: "macGateway.connection.mac.v2"
        }
    }

    var tokenStorageKey: String {
        switch self {
        case .cloud: "macGateway.deviceToken.cloud"
        case .mac: "macGateway.deviceToken.mac"
        }
    }

    var dialogueStorageKey: String {
        switch self {
        case .cloud: "macGateway.cloudDialogue.v1"
        case .mac: "macGateway.macDialogue.v1"
        }
    }

    var tasksStorageKey: String {
        switch self {
        case .cloud: "macGateway.cloudTasks.v1"
        case .mac: "macGateway.macTasks.v1"
        }
    }

    /// Infers which dual-slot endpoint should inherit a legacy v1 single-slot pairing.
    /// Defaults to `.cloud` unless explicit metadata or Mac hardware + LAN heuristics clearly indicate a local Mac.
    static func inferMigrationRole(for connection: MacGatewayConnection) -> MacGatewayEndpointRole {
        if let explicit = connection.role {
            return explicit
        }
        return inferRole(name: connection.name, addrs: connection.addrs)
    }

    /// Infers target slot for an incoming QR / deep link when the user hasn't picked a tab explicitly.
    static func inferPairingRole(for payload: MacGatewayPairingPayload) -> MacGatewayEndpointRole {
        if let explicit = payload.role {
            return explicit
        }
        return inferRole(name: payload.name, addrs: payload.addrs)
    }

    private static func inferRole(name: String, addrs: [String]) -> MacGatewayEndpointRole {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cloudKeywords = ["cloud", "amberd", "云端", "服务器", "server", "vps", "linux"]
        if cloudKeywords.contains(where: { lower.contains($0) }) {
            return .cloud
        }
        let macHardwareKeywords = ["macbook", "imac", "mac studio", "mac mini", "mac pro", "studio mac"]
        if macHardwareKeywords.contains(where: { lower.contains($0) }) {
            return .mac
        }
        if lower.contains("mac"), !addrs.isEmpty, addrs.allSatisfy(Self.isLocalOrPrivateAddress) {
            return .mac
        }
        return .cloud
    }

    private static func isLocalOrPrivateAddress(_ raw: String) -> Bool {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local") {
            return true
        }
        if host.hasPrefix("192.168.") || host.hasPrefix("10.") || host.hasPrefix("100.") {
            return true
        }
        if host.hasPrefix("172.") {
            let parts = host.split(separator: ".")
            if parts.count >= 2, let second = Int(parts[1]), (16...31).contains(second) {
                return true
            }
        }
        return false
    }
}

/// Segmented tab for the unified "Amber 多终端" settings page.
enum AmberMultiDeviceTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case cloud
    case mac
    case local
    case watch

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cloud: IOSAppLocalization.string("云端", defaultValue: "云端")
        case .mac: IOSAppLocalization.string("Mac", defaultValue: "Mac")
        case .local: IOSAppLocalization.string("本机", defaultValue: "本机")
        case .watch: IOSAppLocalization.string("Watch", defaultValue: "Watch")
        }
    }

    init(role: MacGatewayEndpointRole) {
        switch role {
        case .cloud: self = .cloud
        case .mac: self = .mac
        }
    }
}

/// Contents of the `amber-gateway pair` QR code / `amber://gateway/pair?p=` link.
struct MacGatewayPairingPayload: Codable, Equatable, Sendable {
    var v: Int
    var id: String
    var name: String
    var addrs: [String]
    var port: Int
    /// base64 SHA-256 of the gateway certificate's SubjectPublicKeyInfo.
    var fp: String
    var s: String
    /// Optional non-secret single-scan bootstrap sync metadata (Stage 3-A / 3-D).
    /// Legacy v1 payloads omit this key and decode with `bootstrap == nil`.
    var bootstrap: MacGatewayPairingBootstrapHint?
    /// Optional endpoint role (`cloud` / `mac`) when advertised by newer gateways.
    var role: MacGatewayEndpointRole? = nil

    static let maximumLinkLength = 4_096

    /// Accepts the full link (scanned or pasted, surrounding whitespace allowed) or a bare `p` value.
    static func parse(_ text: String) -> MacGatewayPairingPayload? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maximumLinkLength else { return nil }
        let encoded = URLComponents(string: trimmed)?.queryItems?.first(where: { $0.name == "p" })?.value ?? trimmed
        guard let data = Data(base64URLEncoded: encoded),
              let rawString = String(data: data, encoding: .utf8),
              !IOSPairingBootstrapCrypto.containsForbiddenSecretPattern(rawString),
              let payload = try? JSONDecoder().decode(MacGatewayPairingPayload.self, from: data),
              payload.v == 1, !payload.addrs.isEmpty, (1...65_535).contains(payload.port),
              !payload.fp.isEmpty, !payload.s.isEmpty
        else { return nil }
        return payload
    }
}

/// Non-secret part of a pairing, persisted in UserDefaults. The device token lives in the Keychain.
struct MacGatewayConnection: Codable, Equatable, Sendable {
    var gatewayId: String
    var name: String
    var addrs: [String]
    var port: Int
    var fingerprint: String
    var deviceId: String
    var role: MacGatewayEndpointRole? = nil
}

struct MacGatewayStatus: Decodable, Equatable, Sendable {
    struct Gateway: Decodable, Equatable, Sendable { var id: String; var name: String }
    struct Device: Decodable, Equatable, Sendable { var id: String; var name: String; var pushRegistered: Bool }
    struct Health: Decodable, Equatable, Sendable {
        var sampledAt: Date
        var diskFreeBytes: Int64?
        var batteryPercent: Int?
        var onBattery: Bool?
        var memoryPressure: String
        var thermal: String
    }
    struct Session: Decodable, Equatable, Sendable, Identifiable {
        var key: String
        var agent: String
        var subject: String
        /// Opening words of the session's first prompt (newer gateways); a better name than the directory.
        var summary: String?
        var origin: String
        /// App hosting the session on the Mac, e.g. "Synara".
        var host: String?
        var state: String
        var waitReason: String?
        var abnormal: Bool
        var monitored: Bool
        var updatedAt: Date
        var displayTitle: String { summary ?? subject }
        /// Running or waiting; only these can still push, so only these get a push switch.
        var isOpen: Bool { state == "running" || state == "waiting" || state == "stalled" }
        /// Amber scheduled runs waiting on a tool call (answered with `decide`).
        var conversationId: String? = nil
        var pendingApproval: PendingApproval?
        var id: String { key }
    }

    struct PendingApproval: Decodable, Equatable, Sendable {
        var toolCallId: String
        var tool: String
        var detail: String? = nil
        /// High-risk calls are only approved on the Mac; the phone can still deny.
        var highRisk: Bool = true
        /// Explicit Mac-only redline flag from the gateway/daemon: unlocking iPhone never expands scope.
        var requiresLocalApproval: Bool = false
        /// Optional human-readable change summary for the half-sheet approval card.
        var summary: String? = nil
        /// Optional read-only diff or body preview shown in the half-sheet approval card.
        var diffPreview: String? = nil
        /// Optional target device name reported by the Mac/gateway.
        var targetDeviceName: String? = nil
        /// Optional risk level ("L1"/"L2"/"L3" or numeric/text alias).
        var riskLevel: String? = nil
        /// Optional linked work item id for targeted modification follow-ups.
        var workItemId: String? = nil
        /// Optional linked conversation id for unified timeline routing.
        var conversationId: String? = nil

        private enum CodingKeys: String, CodingKey {
            case toolCallId, tool, detail, highRisk, requiresLocalApproval
            case targetSummary, summary, diffPreview, targetDevice, targetDeviceName, riskLevel, workItemId, conversationId
        }
    }

    var gateway: Gateway
    var device: Device
    var serverTime: Date
    var health: Health?
    /// Where Synara-hosted tasks are answered from outside the LAN; opened in the browser.
    var synaraURL: String?
    /// Monotonically increasing revision of `/v2/soul` (`C-SOUL-V1`) when supported by the gateway.
    var soulRevision: Int64?
    /// Monotonically increasing revision of `/v2/memory/*` (`C-MEM-V1`) when supported by the gateway.
    var memoryRev: Int64?
    var sessions: [Session]
}

extension MacGatewayStatus.PendingApproval {
    /// Older gateways omit `highRisk`. Unknown risk fails closed: only the Mac may approve it then.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        toolCallId = try container.decode(String.self, forKey: .toolCallId)
        tool = try container.decode(String.self, forKey: .tool)
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
        highRisk = try container.decodeIfPresent(Bool.self, forKey: .highRisk) ?? true
        requiresLocalApproval = try container.decodeIfPresent(Bool.self, forKey: .requiresLocalApproval) ?? false
        summary = try container.decodeIfPresent(String.self, forKey: .targetSummary)
            ?? container.decodeIfPresent(String.self, forKey: .summary)
        diffPreview = try container.decodeIfPresent(String.self, forKey: .diffPreview)
        targetDeviceName = try container.decodeIfPresent(String.self, forKey: .targetDevice)
            ?? container.decodeIfPresent(String.self, forKey: .targetDeviceName)
        riskLevel = try container.decodeIfPresent(String.self, forKey: .riskLevel)
        workItemId = try container.decodeIfPresent(String.self, forKey: .workItemId)
        conversationId = try container.decodeIfPresent(String.self, forKey: .conversationId)
    }
}

/// An Amber scheduled task as the Mac reports it (`/v1/amber/schedules`).
struct MacGatewaySchedule: Decodable, Equatable, Sendable, Identifiable {
    var id: String
    var name: String
    var rule: String
    var enabled: Bool
    var running: Bool
    var paused: Bool?
    var nextRunAt: Date?
    var lastStatus: String?
    var lastRunAt: Date?
    var autoApprovesHighRisk: Bool
}

/// One card on the Mac's task board (`/v1/amber/board`). Older gateways can include external sessions.
struct MacGatewayBoardItem: Decodable, Equatable, Sendable, Identifiable {
    enum Kind: String, Decodable, Sendable { case schedule, run, agentSession }
    enum Column: String, Decodable, Sendable, CaseIterable { case needsYou, running, scheduled, done }
    struct Approval: Decodable, Equatable, Sendable {
        var sessionKey: String
        var toolCallId: String
        var tool: String
        var detail: String? = nil
        /// High-risk calls are only approved on the Mac; the phone can still deny.
        var highRisk: Bool = true
        /// Explicit Mac-only redline flag: when true, remote approval from iOS is forbidden.
        var requiresLocalApproval: Bool = false
        var summary: String? = nil
        var diffPreview: String? = nil
        var targetDeviceName: String? = nil
        var riskLevel: String? = nil
        var workItemId: String? = nil
        var conversationId: String? = nil

        private enum CodingKeys: String, CodingKey {
            case sessionKey, toolCallId, tool, detail, highRisk, requiresLocalApproval
            case targetSummary, summary, diffPreview, targetDevice, targetDeviceName, riskLevel, workItemId, conversationId
        }
    }

    var id: String
    var kind: Kind
    var column: Column
    var title: String
    var detail: String
    var updatedAt: Date
    var scheduleId: String?
    var conversationId: String? = nil
    var nextRunAt: Date?
    var waitingForReply: Bool
    var failed: Bool
    var approval: Approval?

    var isAmberTask: Bool { kind != .agentSession }
    var isActiveTask: Bool { isAmberTask && (column == .running || column == .needsYou) }

    /// Gateway session key of an agent session card (`session:<key>`).
    var sessionKey: String? {
        guard kind == .agentSession, id.hasPrefix("session:") else { return nil }
        return String(id.dropFirst("session:".count))
    }
}

extension MacGatewayBoardItem.Approval {
    /// Same rule as the status payload: a missing `highRisk` must not unlock remote approval.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionKey = try container.decode(String.self, forKey: .sessionKey)
        toolCallId = try container.decode(String.self, forKey: .toolCallId)
        tool = try container.decode(String.self, forKey: .tool)
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
        highRisk = try container.decodeIfPresent(Bool.self, forKey: .highRisk) ?? true
        requiresLocalApproval = try container.decodeIfPresent(Bool.self, forKey: .requiresLocalApproval) ?? false
        summary = try container.decodeIfPresent(String.self, forKey: .targetSummary)
            ?? container.decodeIfPresent(String.self, forKey: .summary)
        diffPreview = try container.decodeIfPresent(String.self, forKey: .diffPreview)
        targetDeviceName = try container.decodeIfPresent(String.self, forKey: .targetDevice)
            ?? container.decodeIfPresent(String.self, forKey: .targetDeviceName)
        riskLevel = try container.decodeIfPresent(String.self, forKey: .riskLevel)
        workItemId = try container.decodeIfPresent(String.self, forKey: .workItemId)
        conversationId = try container.decodeIfPresent(String.self, forKey: .conversationId)
    }
}

/// What the phone can set on a new task. Approval rules are Mac-only: remote tasks start with nothing auto-approved.
struct MacGatewayScheduleDraft: Equatable, Sendable {
    enum Rule: String, CaseIterable, Sendable { case daily, weekdays, weekly, interval }
    var name = ""
    var prompt = ""
    var rule = Rule.daily
    var time = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date()) ?? Date()
    /// Calendar weekdays, 1 = Sunday.
    var weekdays: Set<Int> = [2]
    var intervalMinutes = 60

    var body: [String: Any] {
        let calendar = Calendar.current
        var value: [String: Any] = ["name": name, "prompt": prompt, "rule": rule.rawValue]
        switch rule {
        case .daily, .weekdays, .weekly:
            value["hour"] = calendar.component(.hour, from: time)
            value["minute"] = calendar.component(.minute, from: time)
            if rule == .weekly { value["weekdays"] = weekdays.sorted() }
        case .interval:
            value["intervalMinutes"] = intervalMinutes
        }
        return value
    }

    var isComplete: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (rule != .weekly || !weekdays.isEmpty)
    }
}

struct IOSDeviceContextSnapshotPayload: Encodable, Equatable, Sendable {
    struct CalendarItem: Encodable, Equatable, Sendable {
        var title: String
        var startMs: Int64
        var endMs: Int64
        var allDay: Bool
        var routine: Bool? = nil
        var seriesKey: String? = nil
        var important: Bool? = nil

        private enum CodingKeys: String, CodingKey {
            case title, startMs, endMs, allDay, routine, seriesKey, important
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(title, forKey: .title)
            try container.encode(startMs, forKey: .startMs)
            try container.encode(endMs, forKey: .endMs)
            try container.encode(allDay, forKey: .allDay)
            if routine == true {
                try container.encode(true, forKey: .routine)
            }
            if let seriesKey, !seriesKey.isEmpty {
                try container.encode(seriesKey, forKey: .seriesKey)
            }
            if important == true {
                try container.encode(true, forKey: .important)
            }
        }
    }

    struct CalendarDomain: Encodable, Equatable, Sendable {
        var items: [CalendarItem]
    }

    struct ReminderItem: Encodable, Equatable, Sendable {
        var title: String
        var dueMs: Int64?
        var priority: Int?
    }

    struct RemindersDomain: Encodable, Equatable, Sendable {
        var items: [ReminderItem]
    }

    struct WorkspaceArtifactItem: Encodable, Equatable, Sendable {
        var id: String
        var title: String
        var type: String
        var updatedAtMs: Int64
        var summary: String
    }

    struct WorkspaceArtifactsDomain: Encodable, Equatable, Sendable {
        var items: [WorkspaceArtifactItem]
    }

    struct Domains: Encodable, Equatable, Sendable {
        var calendarUpcoming: CalendarDomain? = nil
        var remindersDue: RemindersDomain? = nil
        var workspaceArtifacts: WorkspaceArtifactsDomain? = nil
    }

    var deviceId: String?
    var capturedAtEpochMs: Int64
    var ttlSeconds: Int64?
    var domains: Domains? = Domains()
    var platform: String? = nil
    var foregroundState: String? = nil
    var batteryPercent: Int? = nil
    var charging: Bool? = nil
    var networkType: String? = nil
    var lastActiveAtMs: Int64? = nil
    var activeSummary: String? = nil
}

struct IOSDeviceContextSnapshotMetadata: Decodable, Equatable, Sendable {
    var status: String
    var deviceId: String?
    var capturedAtEpochMs: Int64?
    var ttlSeconds: Int64?
    var expiresAtEpochMs: Int64?
    var domains: [String]
    var platform: String? = nil
    var foregroundState: String? = nil
    var batteryPercent: Int? = nil
    var charging: Bool? = nil
    var networkType: String? = nil
    var lastActiveAtMs: Int64? = nil
    var activeSummary: String? = nil
}

enum MacGatewayError: LocalizedError, Equatable {
    case unreachable
    /// The Mac answered with a different certificate than the one pinned at pairing.
    case certificateMismatch
    case unauthorized
    /// Remote approval or privileged action rejected by Mac policy (HTTP 403).
    case forbidden(String)
    case localApprovalRequired(suspended: Bool)
    case conflict(String)
    case notFound
    case server(String)
    case invalidResponse
    case dialogueAttachmentsUnsupported

    var errorDescription: String? {
        switch self {
        case .unreachable:
            IOSAppLocalization.string("无法连接 Mac：确认 Mac 未睡眠，且网络可达（同一局域网、Tailscale 或公网地址）", defaultValue: "无法连接 Mac：确认 Mac 未睡眠，且网络可达（同一局域网、Tailscale 或公网地址）")
        case .certificateMismatch:
            IOSAppLocalization.string("Mac 的证书与配对时不一致（可能重装过 amber-gateway），请取消配对后重新扫码", defaultValue: "Mac 的证书与配对时不一致（可能重装过 amber-gateway），请取消配对后重新扫码")
        case .unauthorized:
            IOSAppLocalization.string("此设备已在 Mac 上被吊销，请重新配对", defaultValue: "此设备已在 Mac 上被吊销，请重新配对")
        case .forbidden(let message):
            message.isEmpty
                ? IOSAppLocalization.string("此高危操作请在 Mac 上批准", defaultValue: "此高危操作请在 Mac 上批准")
                : message
        case .localApprovalRequired(let suspended):
            suspended ? macGatewayL("远程高危批准已暂挂，任务保持等待，请在目标设备本机确认或直接拒绝")
                : macGatewayL("该操作需在目标设备确认")
        case .conflict(let message), .server(let message):
            message
        case .notFound:
            IOSAppLocalization.string("当前云端版本暂不支持此功能", defaultValue: "当前云端版本暂不支持此功能")
        case .invalidResponse:
            IOSAppLocalization.string("Amber · 云端返回了无法识别的数据", defaultValue: "Amber · 云端返回了无法识别的数据")
        case .dialogueAttachmentsUnsupported:
            macGatewayL("当前连接不支持发送附件。草稿已保留，可更新后重试或移除附件发送。")
        }
    }
}

/// Trust is the SPKI SHA-256 from the QR code, never the system trust store (the certificate is
/// self-signed). Pinning the key rather than an address keeps working when the Mac's IP changes.
final class MacGatewayPinningDelegate: NSObject, URLSessionDelegate, Sendable {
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

    static func spkiFingerprint(of certificate: SecCertificate) -> String? {
        guard let key = SecCertificateCopyKey(certificate),
              let raw = SecKeyCopyExternalRepresentation(key, nil) as Data?,
              raw.count == 65 else { return nil }
        return Data(SHA256.hash(data: Data(p256SPKIPrefix) + raw)).base64EncodedString()
    }
}

enum MacGatewayDecisionSurface: String, Equatable, Sendable {
    case app
    case notification
}

/// Trust provenance attached to `POST /v1/amber/decision`.
/// Trusted foreground/biometric headers are emitted ONLY on `.app` when both flags are true;
/// notification decisions are fail-closed to `X-Amber-Surface: notification`.
struct MacGatewayDecisionTrustContext: Equatable, Sendable {
    var surface: MacGatewayDecisionSurface
    var trustedForeground: Bool
    var biometricVerified: Bool

    var httpHeaders: [String: String] {
        var headers: [String: String] = ["X-Amber-Surface": surface.rawValue]
        if surface == .app && trustedForeground && biometricVerified {
            headers["X-Amber-Trusted-Foreground"] = "true"
            headers["X-Amber-Biometric-Verified"] = "true"
        }
        return headers
    }

    static let untrustedNotification = MacGatewayDecisionTrustContext(
        surface: .notification,
        trustedForeground: false,
        biometricVerified: false
    )

    static let unverifiedForegroundApp = MacGatewayDecisionTrustContext(
        surface: .app,
        trustedForeground: false,
        biometricVerified: false
    )

    static func verifiedForegroundApp() -> MacGatewayDecisionTrustContext {
        MacGatewayDecisionTrustContext(
            surface: .app,
            trustedForeground: true,
            biometricVerified: true
        )
    }
}

/// One HTTPS client per gateway. Candidate addresses are tried in order; the first that answers is
/// remembered for the next call.
actor MacGatewayClient {
    typealias Transport = @Sendable (URLRequest, Bool) async throws -> (Data, URLResponse)
    typealias SSETransport = @Sendable (URLRequest) async throws -> (Int, AsyncThrowingStream<String, Error>)

    private let addrs: [String]
    private let port: Int
    private let token: String?
    private let session: URLSession
    /// test-push waits on APNs inside the request; the Mac answers within 20 s, so a short timeout would
    /// retry the next address and send the push twice.
    private let slowSession: URLSession
    /// Phase 2 §2.2: SSE long-lived session with 45s half-open read timeout, reusing SPKI pinning.
    private let streamSession: URLSession
    private let transport: Transport?
    private let sseTransport: SSETransport?
    private var preferredAddress: String?

    init(
        addrs: [String],
        port: Int,
        fingerprint: String,
        token: String?,
        transport: Transport? = nil,
        sseTransport: SSETransport? = nil
    ) {
        self.addrs = addrs
        self.port = port
        self.token = token
        self.transport = transport
        self.sseTransport = sseTransport
        func makeSession(timeout: TimeInterval, resourceTimeout: TimeInterval? = nil) -> URLSession {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = timeout
            if let resourceTimeout {
                configuration.timeoutIntervalForResource = resourceTimeout
            }
            configuration.waitsForConnectivity = false
            return URLSession(configuration: configuration, delegate: MacGatewayPinningDelegate(fingerprint: fingerprint), delegateQueue: nil)
        }
        session = makeSession(timeout: 5)
        slowSession = makeSession(timeout: 25)
        streamSession = makeSession(timeout: 45, resourceTimeout: 86_400)
    }

    deinit {
        session.invalidateAndCancel()
        slowSession.invalidateAndCancel()
        streamSession.invalidateAndCancel()
    }

    struct PairResponse: Decodable, Sendable {
        var deviceId: String
        var token: String
        var gatewayId: String
        var gatewayName: String
        var bootstrap: IOSPairingBootstrapSnapshot?
    }

    func pair(
        secret: String,
        deviceName: String,
        requestBootstrapSync: Bool = false,
        clientPublicJwk: [String: String]? = nil
    ) async throws -> PairResponse {
        var body: [String: Any] = [
            "secret": secret,
            "platform": "ios",
            "deviceName": deviceName,
            "trustedApprovalSurface": true,
        ]
        if requestBootstrapSync || clientPublicJwk != nil {
            body["requestBootstrapSync"] = true
        }
        if let clientPublicJwk {
            body["clientPublicJwk"] = clientPublicJwk
        }
        let bodyData = try JSONSerialization.data(withJSONObject: body)
        let response = try await requestData("POST", "/v1/pair", bodyData: bodyData, headers: IOSCollabDelivery.headers)
        if (200..<300).contains(response.status) {
            return try decode(response.data)
        }
        if response.status == 400, Self.isInvalidRequestResponse(response) {
            // Legacy gateways that strictly reject unknown fields (`trustedApprovalSurface`,
            // `requestBootstrapSync`, `clientPublicJwk`) with HTTP 400 `invalid_request`:
            // fall back cleanly to the minimal v1 pairing body.
            let legacyBody: [String: Any] = [
                "secret": secret,
                "platform": "ios",
                "deviceName": deviceName,
            ]
            return try decode(await send("POST", "/v1/pair", body: legacyBody, headers: IOSCollabDelivery.headers))
        }
        throw Self.mappedHTTPError(from: response)
    }

    private static func isInvalidRequestResponse(_ response: MacGatewayRawResponse) -> Bool {
        if response.errorCode?.lowercased() == "invalid_request" {
            return true
        }
        if let extracted = extractErrorMessage(from: response.data)?.lowercased(),
           extracted.contains("invalid_request") {
            return true
        }
        return false
    }

    static func humanReadableHTTPFallback(for status: Int) -> String {
        switch status {
        case 403:
            return "没有权限执行此操作"
        case 404:
            return "请求的目标不存在或已过期"
        case 408:
            return "请求超时，请稍后重试"
        case 409:
            return "状态已被其他设备更新，请刷新后重试"
        case 429:
            return "请求过于频繁，请稍后再试"
        case 500...599:
            return "服务暂时不可用，请稍后重试"
        default:
            return "请求未能完成，请稍后重试"
        }
    }

    static func mappedHTTPError(from response: MacGatewayRawResponse) -> MacGatewayError {
        switch response.status {
        case 401:
            return .unauthorized
        case 403:
            if let fields = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any] {
                if fields["code"] as? String == "remote_l3_approval_suspended" { return .localApprovalRequired(suspended: true) }
                // The L3 metadata flag is also present on retryable foreground / biometric failures.
                if let code = fields["code"] as? String,
                   ["native_app_required", "approval_actor_mismatch", "foreground_required", "biometric_required"].contains(code) {
                    return .forbidden(fields["error"] as? String ?? macGatewayL("请在已配对的 App 前台重新验证"))
                }
                if fields["code"] as? String == "requires_local_approval" || fields["requiresLocalApproval"] as? Bool == true {
                    return .localApprovalRequired(suspended: false)
                }
            }
            let message = extractErrorMessage(from: response.data) ?? response.errorCode
            return .forbidden(message ?? humanReadableHTTPFallback(for: response.status))
        case 409:
            let message = extractErrorMessage(from: response.data) ?? response.errorCode
            return .conflict(message ?? humanReadableHTTPFallback(for: response.status))
        default:
            let message = extractErrorMessage(from: response.data) ?? response.errorCode
            return .server(message ?? humanReadableHTTPFallback(for: response.status))
        }
    }

    func requestPairingBootstrapSync(clientPublicJwk: [String: String]?) async throws -> IOSPairingBootstrapSnapshot {
        var body: [String: Any] = [:]
        if let clientPublicJwk {
            body["clientPublicJwk"] = clientPublicJwk
        }
        return try decode(await send("POST", "/v2/pairing/bootstrap-sync", body: body))
    }

    func status() async throws -> MacGatewayStatus {
        try decode(await send("GET", "/v1/status", headers: IOSCollabDelivery.headers))
    }

    func setMonitored(taskKey: String, monitored: Bool) async throws {
        let encoded = taskKey.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? taskKey
        _ = try await send("POST", "/v1/tasks/\(encoded)/monitor", body: ["monitored": monitored])
    }

    func registerPushToken(_ token: String, environment: String) async throws {
        var body: [String: Any] = [
            "token": token,
            "platform": "ios",
            "provider": "apns",
            "environment": environment,
        ]
        if let appId = Bundle.main.bundleIdentifier, !appId.isEmpty {
            body["appId"] = appId
        }
        _ = try await send("POST", "/v1/push-token", body: body)
    }

    func unregisterPushToken() async throws {
        let response = try await requestData("DELETE", "/v1/push-token")
        switch response.status {
        case 200..<300:
            return
        case 401:
            throw MacGatewayError.unauthorized
        case 404:
            throw MacGatewayError.notFound
        default:
            throw MacGatewayError.server(macGatewayL("暂时无法关闭推送通知，请重试"))
        }
    }

    func testPush() async throws {
        let response = try await requestData("POST", "/v1/test-push", slow: true)
        switch response.status {
        case 200..<300:
            return
        case 401:
            throw MacGatewayError.unauthorized
        case 503 where response.errorCode == "push_provider_not_configured":
            throw MacGatewayError.server("云端尚未配置该平台推送凭据")
        default:
            let message = Self.extractErrorMessage(from: response.data) ?? "测试推送发送失败，请稍后重试"
            throw MacGatewayError.server(message)
        }
    }

    /// Approve or deny the tool call an Amber scheduled run is waiting on. The Mac answers within ~5 s (it reports
    /// "busy" rather than going silent), so the long timeout keeps a slow answer from being re-sent to another address.
    func decide(
        sessionKey: String,
        toolCallId: String,
        allow: Bool,
        trustContext: MacGatewayDecisionTrustContext = .unverifiedForegroundApp
    ) async throws {
        _ = try await send(
            "POST",
            "/v1/amber/decision",
            body: ["sessionKey": sessionKey, "toolCallId": toolCallId, "allow": allow],
            headers: trustContext.httpHeaders,
            slow: true
        )
    }

    func schedules() async throws -> [MacGatewaySchedule] {
        struct Response: Decodable { var schedules: [MacGatewaySchedule] }
        let response: Response = try decode(await send("GET", "/v1/amber/schedules", slow: true))
        return response.schedules
    }

    func board() async throws -> [MacGatewayBoardItem] {
        struct Response: Decodable { var board: [MacGatewayBoardItem] }
        let response: Response = try decode(await send("GET", "/v1/amber/board", slow: true))
        return response.board
    }

    func createSchedule(_ draft: MacGatewayScheduleDraft) async throws {
        _ = try await send("POST", "/v1/amber/schedules", body: draft.body, slow: true)
    }

    func setScheduleEnabled(id: String, enabled: Bool) async throws {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        _ = try await send("POST", "/v1/amber/schedules/\(encoded)/enabled", body: ["enabled": enabled], slow: true)
    }

    func runSchedule(id: String) async throws {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        _ = try await send("POST", "/v1/amber/schedules/\(encoded)/run", slow: true)
    }

    func unpair() async throws {
        _ = try await send("POST", "/v1/unpair")
    }

    func putDeviceContextSnapshot(_ payload: IOSDeviceContextSnapshotPayload) async throws -> IOSDeviceContextSnapshotMetadata {
        let data = try JSONEncoder().encode(payload)
        let response = try await sendData("PUT", "/v2/device-context/snapshot", bodyData: data, slow: false)
        return try JSONDecoder().decode(IOSDeviceContextSnapshotMetadata.self, from: response)
    }

    func getDeviceContextSnapshotMetadata() async throws -> IOSDeviceContextSnapshotMetadata {
        let response = try await send("GET", "/v2/device-context/snapshot")
        return try JSONDecoder().decode(IOSDeviceContextSnapshotMetadata.self, from: response)
    }

    func deleteDeviceContextSnapshot() async throws {
        _ = try await send("DELETE", "/v2/device-context/snapshot")
    }

    func decode<T: Decodable>(_ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw MacGatewayError.invalidResponse
        }
    }

    func send(
        _ method: String,
        _ path: String,
        body: [String: Any]? = nil,
        headers: [String: String] = [:],
        slow: Bool = false
    ) async throws -> Data {
        let bodyData = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        return try await sendData(method, path, bodyData: bodyData, headers: headers, slow: slow)
    }

    /// Raw response for APIs that carry their own error contract (e.g. /v2/configuration's
    /// `{"error": code, "currentRevision": n}`): the status and body come back untouched so the
    /// caller maps them; only connectivity-level failures throw.
    struct MacGatewayRawResponse: Sendable {
        var status: Int
        var data: Data
        var headers: [String: String] = [:]
        var errorCode: String? { (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String }
        var currentRevision: Int? { (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["currentRevision"] as? Int }
        var supportsCollabDelivery: Bool {
            headerValue("X-Amber-Features")?.split(separator: ",").contains {
                $0.trimmingCharacters(in: .whitespaces) == IOSCollabDelivery.feature
            } == true
        }
        func headerValue(_ name: String) -> String? {
            let lower = name.lowercased()
            return headers.first { $0.key.lowercased() == lower }?.value
        }
    }

    func sendData(
        _ method: String,
        _ path: String,
        bodyData: Data? = nil,
        headers: [String: String] = [:],
        slow: Bool = false
    ) async throws -> Data {
        let response = try await requestData(method, path, bodyData: bodyData, headers: headers, slow: slow)
        if (200..<300).contains(response.status) {
            return response.data
        }
        throw Self.mappedHTTPError(from: response)
    }

    func requestData(
        _ method: String,
        _ path: String,
        bodyData: Data? = nil,
        headers: [String: String] = [:],
        slow: Bool = false,
        requestTimeout: TimeInterval? = nil,
        retryAddresses: Bool = true
    ) async throws -> MacGatewayRawResponse {
        let ordered = preferredAddress.map { [$0] + addrs.filter { $0 != preferredAddress } } ?? addrs
        var sawPinMismatch = false
        for address in ordered {
            try Task.checkCancellation()
            guard let url = URL(string: "https://\(Self.hostLiteral(address)):\(port)\(path)") else { continue }
            var request = URLRequest(url: url)
            if let requestTimeout { request.timeoutInterval = requestTimeout }
            request.httpMethod = method
            request.httpBody = bodyData
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            for (field, value) in headers {
                request.setValue(value, forHTTPHeaderField: field)
            }
            let data: Data
            let response: URLResponse
            do {
                if let transport {
                    (data, response) = try await transport(request, slow)
                } else {
                    (data, response) = try await (slow ? slowSession : session).data(for: request)
                }
            } catch {
                if Task.isCancelled { throw CancellationError() }
                // The pinning delegate cancels the challenge on mismatch, which surfaces as `.cancelled`.
                if (error as? URLError)?.code == .cancelled { sawPinMismatch = true }
                if !retryAddresses { break }
                continue
            }
            try Task.checkCancellation()
            preferredAddress = address
            let httpResponse = response as? HTTPURLResponse
            var responseHeaders: [String: String] = [:]
            if let all = httpResponse?.allHeaderFields {
                for (k, v) in all {
                    if let ks = k as? String, let vs = v as? String {
                        responseHeaders[ks] = vs
                    }
                }
            }
            return MacGatewayRawResponse(
                status: httpResponse?.statusCode ?? 0,
                data: data,
                headers: responseHeaders
            )
        }
        throw sawPinMismatch ? MacGatewayError.certificateMismatch : MacGatewayError.unreachable
    }

    /// Phase 2 §2.2: Opens a pinned SSE line stream against `GET /v2/events/stream`.
    func openEventStream(
        after: Int64? = nil,
        topics: [String]? = nil,
        deviceState: String = "active"
    ) async throws -> AsyncThrowingStream<String, Error> {
        var queryItems: [String] = ["deviceState=\(deviceState)"]
        if let after, after >= 0 {
            queryItems.append("after=\(after)")
        }
        if let topics, !topics.isEmpty {
            let joined = topics.joined(separator: ",")
            let encoded = joined.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? joined
            queryItems.append("topics=\(encoded)")
        }
        let path = "/v2/events/stream?\(queryItems.joined(separator: "&"))"
        let ordered = preferredAddress.map { [$0] + addrs.filter { $0 != preferredAddress } } ?? addrs
        var sawPinMismatch = false

        for address in ordered {
            try Task.checkCancellation()
            guard let url = URL(string: "https://\(Self.hostLiteral(address)):\(port)\(path)") else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            if supportsCollabDelivery {
                request.setValue(IOSCollabDelivery.advertised, forHTTPHeaderField: "X-Amber-Features")
            }
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            if let token {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            if let after, after >= 0 {
                request.setValue("\(after)", forHTTPHeaderField: "Last-Event-ID")
            }

            if let sseTransport {
                let (status, lineStream) = try await sseTransport(request)
                preferredAddress = address
                switch status {
                case 200..<300:
                    return lineStream
                case 401:
                    throw MacGatewayError.unauthorized
                case 404:
                    throw MacGatewayError.notFound
                default:
                    throw MacGatewayError.server("实时通道暂不可用")
                }
            }

            if let transport {
                // Fallback for unit-test stub clients that only inject `transport` (e.g. returning 404).
                let (data, response) = try await transport(request, false)
                preferredAddress = address
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                switch status {
                case 200..<300:
                    let text = String(decoding: data, as: UTF8.self)
                    return AsyncThrowingStream { continuation in
                        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                            continuation.yield(String(line).trimmingCharacters(in: CharacterSet(charactersIn: "\r")))
                        }
                        continuation.finish()
                    }
                case 401:
                    throw MacGatewayError.unauthorized
                case 404:
                    throw MacGatewayError.notFound
                default:
                    throw MacGatewayError.server("实时通道暂不可用")
                }
            }

            do {
                let (bytes, response) = try await streamSession.bytes(for: request)
                try Task.checkCancellation()
                preferredAddress = address
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                switch status {
                case 200..<300:
                    return AsyncThrowingStream { continuation in
                        let task = Task {
                            do {
                                var buffer = Data()
                                for try await byte in bytes {
                                    if Task.isCancelled { break }
                                    if byte == 0x0A { // '\n'
                                        if buffer.last == 0x0D { buffer.removeLast() }
                                        continuation.yield(String(decoding: buffer, as: UTF8.self))
                                        buffer.removeAll(keepingCapacity: true)
                                    } else {
                                        buffer.append(byte)
                                    }
                                }
                                if !buffer.isEmpty {
                                    if buffer.last == 0x0D { buffer.removeLast() }
                                    continuation.yield(String(decoding: buffer, as: UTF8.self))
                                }
                                continuation.finish()
                            } catch {
                                continuation.finish(throwing: error)
                            }
                        }
                        continuation.onTermination = { _ in
                            task.cancel()
                        }
                    }
                case 401:
                    throw MacGatewayError.unauthorized
                case 404:
                    throw MacGatewayError.notFound
                default:
                    throw MacGatewayError.server("实时通道暂不可用")
                }
            } catch let error as MacGatewayError {
                throw error
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if (error as? URLError)?.code == .cancelled { sawPinMismatch = true }
                continue
            }
        }
        throw sawPinMismatch ? MacGatewayError.certificateMismatch : MacGatewayError.unreachable
    }

    var supportsCollabDelivery = false

    func fetchDeviceCapabilitiesWithPeerDirect(collabEnabled: Bool = true) async throws -> (
        snapshots: [IOSPairedDeviceCapabilitiesSnapshot],
        peerDirectHeaderPresent: Bool
    ) {
        if !collabEnabled { supportsCollabDelivery = false }
        let response = try await requestData("GET", "/v2/devices/capabilities?peerDirect=1",
            headers: collabEnabled ? IOSCollabDelivery.headers : [:])
        switch response.status {
        case 200..<300:
            let decoded: [IOSPairedDeviceCapabilitiesSnapshot]
            do {
                decoded = try JSONDecoder().decode([IOSPairedDeviceCapabilitiesSnapshot].self, from: response.data)
            } catch {
                throw MacGatewayError.invalidResponse
            }
            let headerPresent = response.headers.first {
                $0.key.caseInsensitiveCompare("X-Amber-Peer-Direct") == .orderedSame
            }?.value.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
            supportsCollabDelivery = collabEnabled && response.supportsCollabDelivery
            return (decoded, headerPresent)
        case 401:
            throw MacGatewayError.unauthorized
        case 404:
            throw MacGatewayError.notFound
        default:
            throw Self.mappedHTTPError(from: response)
        }
    }

    /// §1.3 & §5.1 Same-invocation redelivery POST shape: `{"invocationId":I,"deadlineAt":D,"peerRequest":R}` (no top-level `tool`).
    func invokeDeviceCallRedelivery(
        targetDeviceId: String,
        invocationId: String,
        deadlineAt: Int64,
        peerRequest: CrossDeviceCallRequest
    ) async throws -> CrossDeviceCallResponse {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let encodedDeviceId = targetDeviceId.addingPercentEncoding(withAllowedCharacters: allowed) ?? targetDeviceId
        var inner: [String: Any] = [
            "tool": peerRequest.tool,
            "arguments": peerRequest.arguments.mapValues(\.foundationObject),
            "waitSeconds": peerRequest.waitSeconds,
        ]
        if let convId = peerRequest.conversationId {
            inner["conversationId"] = convId
        }
        let bodyObj: [String: Any] = [
            "invocationId": invocationId,
            "deadlineAt": deadlineAt,
            "peerRequest": inner,
        ]
        let bodyData = try JSONSerialization.data(withJSONObject: bodyObj, options: [.withoutEscapingSlashes])
        let response = try await requestData("POST", "/v2/devices/\(encodedDeviceId)/calls", bodyData: bodyData, slow: true)
        switch response.status {
        case 200..<300:
            do {
                return try JSONDecoder().decode(CrossDeviceCallResponse.self, from: response.data)
            } catch {
                throw MacGatewayError.invalidResponse
            }
        case 401:
            throw MacGatewayError.unauthorized
        case 404:
            throw MacGatewayError.notFound
        default:
            throw Self.mappedHTTPError(from: response)
        }
    }

    static func extractErrorMessage(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let errorString = object["error"] as? String, !errorString.isEmpty {
            return errorString
        }
        if let nested = object["error"] as? [String: Any] {
            if let code = nested["code"] as? String, !code.isEmpty { return code }
            if let message = nested["message"] as? String, !message.isEmpty { return message }
        }
        if let code = object["code"] as? String, !code.isEmpty {
            return code
        }
        if let message = object["message"] as? String, !message.isEmpty {
            return message
        }
        return nil
    }

    private static func hostLiteral(_ address: String) -> String {
        address.contains(":") ? "[\(address)]" : address
    }
}

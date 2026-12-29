import AppKit
import Foundation
import ImageIO
@preconcurrency import GatewayCore
import IOKit.ps
import LocalAuthentication
import Network
import SwiftUI

// MARK: - Wave 2 Locked Wire DTOs (macOS)

struct DesktopPendingApprovalItem: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var kind: String
    var sessionId: String? = nil
    var conversationId: String? = nil
    var workItemId: String? = nil
    var toolCallId: String
    var toolName: String
    var detail: String
    var highRisk: Bool
    var riskLevel: String
    var requiresLocalApproval: Bool
    var sourceDeviceId: String? = nil
    var sourcePlatform: String? = nil
    var question: String? = nil
    var options: [String]? = nil
    var createdAtMs: Int64
    var expiresAtMs: Int64? = nil

    var isAskUser: Bool { kind == "ask_user" }
    var isHighRiskOrL3: Bool { highRisk || riskLevel.uppercased() == "L3" }
}

struct DesktopPendingApprovalsResponse: Codable, Equatable, Sendable {
    var items: [DesktopPendingApprovalItem]
    var serverTimeMs: Int64
}

typealias DesktopApprovalResolveRequest = CrossDeviceApprovalResolveRequest
typealias DesktopApprovalResolveResponse = CrossDeviceApprovalResolveResponse
typealias DesktopSyncTodoItem = CrossDeviceSyncTodoItem
typealias DesktopTodoListResponse = CrossDeviceTodoListResponse
typealias DesktopTodoBatchRequest = CrossDeviceTodoBatchRequest
typealias DesktopTodoBatchResponse = CrossDeviceTodoBatchResponse
typealias DesktopRemoteScreenPeekResponse = CrossDeviceRemoteScreenPeekResponse

struct DesktopDeviceContextSnapshotPayload: Encodable, Equatable, Sendable {
    var deviceId: String?
    var capturedAtEpochMs: Int64
    var ttlSeconds: Int64?
    var platform: String?
    var foregroundState: String?
    var batteryPercent: Int?
    var charging: Bool?
    var networkType: String?
    var lastActiveAtMs: Int64?
    var activeSummary: String?
}

struct DesktopDeviceContextSnapshotMetadata: Decodable, Equatable, Sendable {
    var status: String
    var deviceId: String?
    var capturedAtEpochMs: Int64?
    var ttlSeconds: Int64?
    var expiresAtEpochMs: Int64?
    var platform: String?
    var foregroundState: String?
    var batteryPercent: Int?
    var charging: Bool?
    var networkType: String?
}

// MARK: - Lightweight macOS Power & Network Probes

final class DesktopLivePresenceProbe: @unchecked Sendable {
    static let shared = DesktopLivePresenceProbe()
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "app.amber.macos.networkProbe")
    private let lock = NSLock()
    private var currentNetwork: String = "ethernet"

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let net: String
            if path.status != .satisfied {
                net = "offline"
            } else if path.usesInterfaceType(.wiredEthernet) {
                net = "ethernet"
            } else if path.usesInterfaceType(.wifi) {
                net = "wifi"
            } else if path.usesInterfaceType(.cellular) {
                net = "cellular"
            } else {
                net = "wifi"
            }
            self?.lock.lock()
            self?.currentNetwork = net
            self?.lock.unlock()
        }
        monitor.start(queue: queue)
    }

    func networkType() -> String {
        lock.lock()
        defer { lock.unlock() }
        return currentNetwork
    }

    nonisolated static func powerStatus() -> (batteryPercent: Int?, charging: Bool?) {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return (nil, nil)
        }
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                  (desc[kIOPSTypeKey as String] as? String) == (kIOPSInternalBatteryType as String) else {
                continue
            }
            let current = desc[kIOPSCurrentCapacityKey as String] as? Int
            let maxCap = desc[kIOPSMaxCapacityKey as String] as? Int
            let pct: Int? = if let current, let maxCap, maxCap > 0 {
                min(100, max(0, Int((Double(current) / Double(maxCap) * 100.0).rounded())))
            } else {
                nil
            }
            let isCharging = (desc[kIOPSIsChargingKey as String] as? Bool)
                ?? ((desc[kIOPSPowerSourceStateKey as String] as? String) == (kIOPSACPowerValue as String))
            return (pct, isCharging)
        }
        return (nil, nil)
    }
}

// MARK: - DesktopCloudClient Wave 2 Endpoints

extension DesktopCloudClient {
    func fetchPendingApprovals() async throws -> DesktopPendingApprovalsResponse {
        try decode(await send("GET", "/v2/approvals/pending"))
    }

    func resolveApproval(
        id: String,
        request: DesktopApprovalResolveRequest,
        trustedForeground: Bool = true,
        biometricVerified: Bool = false
    ) async throws -> DesktopApprovalResolveResponse {
        let encodedId = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(request)
        var headers: [String: String] = [
            "X-Amber-Surface": "app",
        ]
        if trustedForeground { headers["X-Amber-Trusted-Foreground"] = "true" }
        if biometricVerified { headers["X-Amber-Biometric-Verified"] = "true" }
        let res = try await sendRawWithHeaders(
            "POST",
            "/v2/approvals/\(encodedId)/resolve",
            rawBody: body,
            headers: headers
        )
        if let err = Self.responseError(status: res.status, data: res.data) { throw err }
        return try decode(res.data)
    }

    func putDeviceContextSnapshot(_ payload: DesktopDeviceContextSnapshotPayload) async throws -> DesktopDeviceContextSnapshotMetadata {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(payload)
        return try decode(await send("PUT", "/v2/device-context/snapshot", rawBody: body))
    }

    func fetchSyncedTodos(since: Int64 = 0) async throws -> DesktopTodoListResponse {
        try decode(await send("GET", "/v2/todos?since=\(max(0, since))"))
    }

    func pushSyncedTodosBatch(_ items: [DesktopSyncTodoItem]) async throws -> DesktopTodoBatchResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(DesktopTodoBatchRequest(items: items))
        return try decode(await send("POST", "/v2/todos/batch", rawBody: body))
    }

    func createHandoff(_ request: HandoffCreateRequest) async throws -> HandoffItem {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(request)
        let (status, data) = try await sendRaw("POST", "/v2/handoff", rawBody: body)
        if status == 201 || status == 200 { return try decode(data) }
        if let err = Self.responseError(status: status, data: data) { throw err }
        throw DesktopCloudError.invalidResponse
    }

    func createUnifiedHandoff(_ request: CrossDeviceHandoffCreateRequest) async throws -> DesktopUnifiedHandoffItem {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(request)
        let (status, data) = try await sendRaw("POST", "/v2/handoff", rawBody: body)
        if (200..<300).contains(status) { return try decode(data) }
        if let err = Self.responseError(status: status, data: data) { throw err }
        throw DesktopCloudError.invalidResponse
    }

    func fetchLatestHandoffs(since: Int64 = 0) async throws -> HandoffListResponse {
        try decode(await send("GET", "/v2/handoff/latest?since=\(max(0, since))"))
    }

    func fetchUnifiedHandoffs() async throws -> [DesktopUnifiedHandoffItem] {
        struct Response: Decodable { let items: [DesktopUnifiedHandoffItem] }
        let response: Response = try decode(await collabRead("/v2/handoff/latest?since=0"))
        return response.items
    }

    func deleteHandoff(id: String) async throws -> HandoffDeleteResponse {
        let encodedId = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        return try decode(await send("DELETE", "/v2/handoff/\(encodedId)"))
    }

    func requestRemoteScreenPeek(
        deviceId: String? = nil,
        maxEdgePx: Int = 1280,
        uploadToRelay: Bool = true
    ) async throws -> DesktopRemoteScreenPeekResponse {
        var payload: [String: Any] = ["maxEdgePx": maxEdgePx, "uploadToRelay": uploadToRelay]
        if let deviceId, !deviceId.isEmpty { payload["deviceId"] = deviceId }
        return try decode(await send("POST", "/v2/devices/screen-peek", body: payload, slow: true))
    }

    /// §2.1 Client-initiated device call.
    func invokeDeviceCall(
        targetDeviceId: String,
        request: CrossDeviceCallRequest, delivery: DesktopCollabDelivery? = nil
    ) async throws -> CrossDeviceCallResponse {
        let encodedId = targetDeviceId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? targetDeviceId
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try delivery?.merging(request) ?? encoder.encode(request)
        // A block may have committed a side effect before its response was lost.
        let response = try await sendRawWithHeaders("POST", "/v2/devices/\(encodedId)/calls", rawBody: body,
            headers: delivery == nil ? [:] : DesktopCollabDelivery.headers, slow: true,
            singleAddress: delivery != nil || request.tool.trimmingCharacters(in: .whitespacesAndNewlines) == "block_run")
        if let error = Self.responseError(status: response.status, data: response.data) {
            guard delivery != nil, (400..<500).contains(response.status), response.status != 408, error != .unauthorized else { throw error }
            let fields = try? JSONDecoder().decode([String: CrossDeviceJSONValue].self, from: response.data)
            let message = fields?["error"]?.objectValue?["message"]?.stringValue ?? fields?["error"]?.stringValue
            return .init(callId: "", status: "failed", error: .init(code: fields?["code"]?.stringValue ?? "http_\(response.status)",
                message: message ?? error.localizedDescription))
        }
        let routing = try JSONDecoder().decode(DesktopCollabRouting.self, from: response.data)
        guard routing.supported else { throw DesktopUnsupportedDelivery(data: response.data) }
        return try decode(response.data)
    }

    /// §2.1 Poll client-initiated device call.
    func fetchDeviceCall(callId: String) async throws -> CrossDeviceCallResponse {
        let encodedId = callId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? callId
        return try decode(await send("GET", "/v2/devices/calls/\(encodedId)"))
    }

    /// §2.4 Aggregated cross-device inbox for 10s foreground polling.
    func fetchCrossDeviceInbox(
        since: Int64
    ) async throws -> CrossDeviceInboxResponse<DesktopPendingApprovalItem, DesktopUnifiedHandoffItem, RelayItemMetadata> {
        let data = try await collabRead("/v2/cross-device/inbox?since=\(max(0, since))")
        guard var body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DesktopCloudError.invalidResponse
        }
        if let calls = body["callReceipts"] as? [[String: Any]], !calls.isEmpty {
            body["callReceipts"] = await supportedPackets(calls)
        }
        if let items = body["relayItems"] as? [[String: Any]] {
            body["relayItems"] = items.filter(Self.isStandaloneRelay)
        }
        return try decode(JSONSerialization.data(withJSONObject: body))
    }

    /// Plan A Phase 1: Unified device-level real-time event long-poll (`GET /v2/devices/self/events`).
    func fetchDeviceEvents(sinceSeq: Int64, wait: Int = 25) async throws -> DeviceEventsResponse {
        let clampedWait = min(DeviceEventHub.maxWaitSeconds, max(0, wait))
        return try decode(await send(
            "GET",
            "/v2/devices/self/events?sinceSeq=\(max(0, sinceSeq))&wait=\(clampedWait)",
            longPoll: true
        ))
    }

    /// Plan A Phase 1: Passive active-session checkpoint upload (`PUT /v2/devices/self/checkpoint`).
    func putDeviceCheckpoint(_ request: DeviceSessionCheckpointPutRequest) async throws -> DeviceSessionCheckpoint {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(request)
        return try decode(await send("PUT", "/v2/devices/self/checkpoint", rawBody: body))
    }

    /// Plan A Phase 1: List active checkpoints from other paired devices (`GET /v2/devices/checkpoints`).
    func fetchDeviceCheckpoints() async throws -> DeviceSessionCheckpointListResponse {
        try decode(await send("GET", "/v2/devices/checkpoints"))
    }
}

/// Decodes both frozen §2.3 handoff items (`messages`, `sourceConversationId`, `pendingTask`)
/// and legacy `HandoffItem` (`recentMessages`, `conversationId`, `host`), plus Plan A Phase 1 `continuity`.
struct DesktopUnifiedHandoffItem: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var kind: String? = nil
    var roundtripId: String? = nil
    var autoReturn: Bool = false
    var conversationId: String? = nil
    var sourceConversationId: String? = nil
    var targetConversationId: String? = nil
    var host: String = "cloud"
    var title: String? = nil
    var summary: String
    var recentMessages: [HandoffRecentMessage] = []
    var messages: [CrossDeviceHandoffMessage]? = nil
    var pendingTask: String? = nil
    var sourceDeviceId: String
    var sourceDeviceName: String
    var sourcePlatform: String
    var targetDeviceId: String? = nil
    var createdAtMs: Int64
    var expiresAtMs: Int64
    var continuity: HandoffContinuityPacket? = nil

    var phase: String?
    var delivery: DesktopCollabDelivery?
    var unsupportedPacket: Data?
    var permitsIntake: Bool {
        guard unsupportedPacket == nil else { return false }
        guard let row = delivery else { return true }
        guard row.supported, row.realm == "cloud", row.scope == "collaboration",
              row.taskId == roundtripId, row.aliases.roundtripId == roundtripId,
              row.deliveryId?.isEmpty == false, !row.isLocal, row.owner == row.origin.deviceId else { return false }
        if isReturnResult {
            return (row.messageKind == "raw_result" || row.deliveryMode == "silent" && row.messageKind == "receipt") && row.executor == sourceDeviceId && row.owner == targetDeviceId &&
                row.origin.conversationId.lowercased() == targetConversationId?.lowercased()
        }
        return isUnifiedRoundtrip && row.messageKind == "execute" && row.executor == targetDeviceId &&
            row.owner == sourceDeviceId && row.origin.conversationId == (sourceConversationId ?? conversationId)
    }

    var isReturnResult: Bool {
        kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == DesktopHandoffKind.returnResult.rawValue
    }

    var isUnifiedRoundtrip: Bool {
        !isReturnResult && autoReturn
    }

    var roundtripKey: String {
        let trimmed = roundtripId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? id : trimmed
    }

    /// §3.2: Single priority order for extracting the incoming roundtrip message body:
    /// `messages.last(where: { role == "user" }).text` -> `pendingTask` -> `summary`.
    var incomingRoundtripMessageText: String {
        if let lastUser = resolvedMessages.last(where: { $0.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "user" }) {
            let trimmed = lastUser.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let pending = pendingTask?.trimmingCharacters(in: .whitespacesAndNewlines), !pending.isEmpty {
            return pending
        }
        return summary.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, phase, roundtripId, autoReturn, conversationId, sourceConversationId, targetConversationId, host, title, summary
        case recentMessages, messages, pendingTask, sourceDeviceId, sourceDeviceName
        case sourcePlatform, targetDeviceId, createdAtMs, expiresAtMs, continuity
    }

    init(
        id: String,
        kind: String? = nil,
        roundtripId: String? = nil,
        autoReturn: Bool = false,
        conversationId: String? = nil,
        sourceConversationId: String? = nil,
        targetConversationId: String? = nil,
        host: String = "cloud",
        title: String? = nil,
        summary: String,
        recentMessages: [HandoffRecentMessage] = [],
        messages: [CrossDeviceHandoffMessage]? = nil,
        pendingTask: String? = nil,
        sourceDeviceId: String,
        sourceDeviceName: String,
        sourcePlatform: String,
        targetDeviceId: String? = nil,
        createdAtMs: Int64,
        expiresAtMs: Int64,
        continuity: HandoffContinuityPacket? = nil
    ) {
        self.id = id
        self.kind = kind
        let trimmedRoundtrip = roundtripId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.roundtripId = (trimmedRoundtrip?.isEmpty == false) ? trimmedRoundtrip : nil
        self.autoReturn = autoReturn
        self.conversationId = conversationId
        self.sourceConversationId = sourceConversationId
        self.targetConversationId = targetConversationId
        self.host = host
        self.title = title
        self.summary = summary
        self.recentMessages = recentMessages
        self.messages = messages
        self.pendingTask = pendingTask
        self.sourceDeviceId = sourceDeviceId
        self.sourceDeviceName = sourceDeviceName
        self.sourcePlatform = sourcePlatform
        self.targetDeviceId = targetDeviceId
        self.createdAtMs = createdAtMs
        self.expiresAtMs = expiresAtMs
        self.continuity = continuity
    }

    init(legacy: HandoffItem) {
        self.init(
            id: legacy.id,
            kind: DesktopHandoffKind.continue.rawValue,
            roundtripId: nil,
            autoReturn: false,
            conversationId: legacy.conversationId,
            sourceConversationId: legacy.conversationId,
            targetConversationId: nil,
            host: legacy.host,
            title: legacy.title,
            summary: legacy.summary,
            recentMessages: legacy.recentMessages,
            messages: legacy.recentMessages.map { CrossDeviceHandoffMessage(role: $0.role, text: $0.text) },
            pendingTask: nil,
            sourceDeviceId: legacy.sourceDeviceId,
            sourceDeviceName: legacy.sourceDeviceName,
            sourcePlatform: legacy.sourcePlatform,
            targetDeviceId: legacy.targetDeviceId,
            createdAtMs: legacy.createdAtMs,
            expiresAtMs: legacy.expiresAtMs,
            continuity: legacy.continuity
        )
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
        phase = try c.decodeIfPresent(String.self, forKey: .phase)
        let rawRoundtrip = try c.decodeIfPresent(String.self, forKey: .roundtripId)?.trimmingCharacters(in: .whitespacesAndNewlines)
        roundtripId = (rawRoundtrip?.isEmpty == false) ? rawRoundtrip : nil
        autoReturn = try c.decodeIfPresent(Bool.self, forKey: .autoReturn) ?? false
        conversationId = try c.decodeIfPresent(String.self, forKey: .conversationId)
        sourceConversationId = try c.decodeIfPresent(String.self, forKey: .sourceConversationId)
        targetConversationId = try c.decodeIfPresent(String.self, forKey: .targetConversationId)
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? "cloud"
        title = try c.decodeIfPresent(String.self, forKey: .title)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        recentMessages = try c.decodeIfPresent([HandoffRecentMessage].self, forKey: .recentMessages) ?? []
        messages = try c.decodeIfPresent([CrossDeviceHandoffMessage].self, forKey: .messages)
        pendingTask = try c.decodeIfPresent(String.self, forKey: .pendingTask)
        sourceDeviceId = try c.decodeIfPresent(String.self, forKey: .sourceDeviceId) ?? ""
        sourceDeviceName = try c.decodeIfPresent(String.self, forKey: .sourceDeviceName) ?? "另一台设备"
        sourcePlatform = try c.decodeIfPresent(String.self, forKey: .sourcePlatform) ?? ""
        targetDeviceId = try c.decodeIfPresent(String.self, forKey: .targetDeviceId)
        createdAtMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtMs) ?? Int64(Date().timeIntervalSince1970 * 1_000)
        expiresAtMs = try c.decodeIfPresent(Int64.self, forKey: .expiresAtMs) ?? (createdAtMs + 15 * 60 * 1_000)
        continuity = try c.decodeIfPresent(HandoffContinuityPacket.self, forKey: .continuity)
        let routing = try DesktopCollabRouting(from: decoder)
        if !routing.supported {
            unsupportedPacket = try JSONEncoder().encode(CrossDeviceJSONValue(from: decoder))
        } else if routing.deliveryId != nil {
            delivery = try DesktopCollabDelivery(from: decoder)
            delivery?.visibleMessageId = nil
            delivery?.cardMessageId = nil
        } else if !routing.legacyOrChat {
            throw DesktopCloudError.invalidResponse
        }
    }

    var legacyDisplayItem: HandoffItem {
        HandoffItem(
            id: id,
            conversationId: sourceConversationId ?? conversationId ?? "",
            host: host,
            title: title,
            summary: summary,
            recentMessages: resolvedMessages.map { HandoffRecentMessage(role: $0.role, text: $0.text) },
            sourceDeviceId: sourceDeviceId,
            sourceDeviceName: sourceDeviceName,
            sourcePlatform: sourcePlatform,
            targetDeviceId: targetDeviceId,
            createdAtMs: createdAtMs,
            expiresAtMs: expiresAtMs,
            continuity: continuity
        )
    }

    var resolvedMessages: [CrossDeviceHandoffMessage] {
        if let messages, !messages.isEmpty { return messages }
        return recentMessages.map { CrossDeviceHandoffMessage(role: $0.role, text: $0.text) }
    }

    @MainActor var returnBody: String {
        let lines = resolvedMessages.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let text = lines.isEmpty ? summary : lines.joined(separator: "\n\n")
        if delivery?.committed == true || phase == "completed" || phase == "failed" || phase == "cancelled" {
            return IOSCredentialRedactor.redactCredentials(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return DesktopToolHumanDetailFormatter.rawReturnBody(text)
    }
}

// MARK: - DesktopCloudSelfStore Wave 2 Behaviors

extension DesktopCloudSelfStore {
    static let shareLivePresenceKey = "desktop.cloudSelf.shareLivePresence.v1"
    static let pendingLivePresenceDeleteKey = "desktop.cloudSelf.presenceDelete.v1"
    static let livePresenceThrottleSeconds: TimeInterval = 60

    func setShareLiveDevicePresence(_ enabled: Bool) {
        shareLiveDevicePresenceEnabled = enabled
        defaults.set(enabled, forKey: Self.shareLivePresenceKey)
        if !enabled { defaults.set(true, forKey: Self.pendingLivePresenceDeleteKey) }
        Task { _ = await reportLiveDevicePresence(foregroundState: NSApp.isActive ? "active" : "background", force: true) }
    }

    @discardableResult
    func reportLiveDevicePresence(
        foregroundState: String,
        activeSummary: String? = nil,
        force: Bool = false,
        now: Date = Date()
    ) async -> Bool {
        guard let client = activeCloudClient,
              shareLiveDevicePresenceEnabled || defaults.bool(forKey: Self.pendingLivePresenceDeleteKey) else { return false }
        let previous = livePresenceMutation
        let operation = Task { @MainActor in
            _ = await previous?.value
            return await performLiveDevicePresence(foregroundState: foregroundState, activeSummary: activeSummary,
                                                   force: force, now: now, client: client)
        }
        livePresenceMutation = operation
        return await operation.value
    }

    private func performLiveDevicePresence(
        foregroundState: String, activeSummary: String?, force: Bool, now: Date, client: DesktopCloudClient
    ) async -> Bool {
        guard activeCloudClient === client, let connection else { return false }
        if defaults.bool(forKey: Self.pendingLivePresenceDeleteKey) {
            do {
                _ = try await client.send("DELETE", "/v2/device-context/snapshot")
                guard activeCloudClient === client else { return false }
                defaults.removeObject(forKey: Self.pendingLivePresenceDeleteKey)
                lastLivePresencePushAt = nil
                lastLivePresenceState = nil
            } catch {
                _ = handleWave2Error(error, for: client)
                return false
            }
        }
        guard shareLiveDevicePresenceEnabled else { return false }
        if !force, lastLivePresenceState == foregroundState,
           let last = lastLivePresencePushAt, now.timeIntervalSince(last) < Self.livePresenceThrottleSeconds {
            return false
        }
        let power = DesktopLivePresenceProbe.powerStatus()
        let net = DesktopLivePresenceProbe.shared.networkType()
        let nowMs = Int64(now.timeIntervalSince1970 * 1_000)
        let payload = DesktopDeviceContextSnapshotPayload(
            deviceId: connection.deviceId,
            capturedAtEpochMs: nowMs,
            ttlSeconds: 3_600,
            platform: "macos",
            foregroundState: foregroundState,
            batteryPercent: power.batteryPercent,
            charging: power.charging,
            networkType: net,
            lastActiveAtMs: foregroundState == "active" ? nowMs : nil,
            activeSummary: activeSummary.map { String(DesktopHistoryRedaction.redact($0).trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)) }
        )
        do {
            _ = try await client.putDeviceContextSnapshot(payload)
            guard activeCloudClient === client, shareLiveDevicePresenceEnabled else { return false }
            lastLivePresencePushAt = now
            lastLivePresenceState = foregroundState
            return true
        } catch {
            _ = handleWave2Error(error, for: client)
            return false
        }
    }

    func makeApprovalCard(_ item: DesktopPendingApprovalItem) -> CrossDeviceCard {
        let resolvedDeviceName = item.sourceDeviceId.flatMap { id in
            pairedDevicesCapabilities.first(where: { $0.deviceId == id })?.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return CrossDeviceCard(
            kind: .approval,
            cardId: "approval:\(item.id)",
            sourceDeviceId: item.sourceDeviceId ?? "",
            sourceDeviceName: (resolvedDeviceName?.isEmpty == false ? resolvedDeviceName! : nil)
                ?? item.sourcePlatform.map(CrossDeviceCapabilityDisplay.platformName)
                ?? "其他设备",
            title: "待你确认",
            status: .pending,
            createdAt: item.createdAtMs,
            payload: CrossDeviceCardPayload(
                requestId: item.id,
                actionSummary: DesktopToolHumanDetailFormatter.sanitizeApprovalText(
                    item.question ?? item.detail,
                    fallbackTitle: DesktopToolHumanDetailFormatter.humanTitle(for: item.toolName, arguments: "{}")
                ),
                riskLevel: item.riskLevel,
                expiresAt: item.expiresAtMs,
                requiresLocalApproval: item.requiresLocalApproval
            )
        )
    }

    func isLocalApproval(_ item: DesktopPendingApprovalItem) -> Bool {
        if let local = connection?.deviceId, !local.isEmpty,
           item.sourceDeviceId?.caseInsensitiveCompare(local) == .orderedSame { return true }
        return macCloudBridge?.waitingRun(for: item.id) != nil
    }

    func refreshPendingCrossDeviceApprovals() async {
        guard let client = activeCloudClient else { return }
        approvalRefreshGeneration += 1
        let generation = approvalRefreshGeneration
        do {
            let res = try await client.fetchPendingApprovals()
            guard activeCloudClient === client, approvalRefreshGeneration == generation else { return }
            pendingCrossDeviceApprovals = res.items.filter { !isLocalApproval($0) }
        } catch {
            _ = handleWave2Error(error, for: client)
        }
    }

    @discardableResult
    func resolveCrossDeviceApproval(
        item: DesktopPendingApprovalItem,
        decision: String,
        answer: String? = nil,
        reason: String? = nil
    ) async -> Bool {
        if isLocalApproval(item) {
            guard ["approve", "deny", "answer"].contains(decision),
                  await macCloudBridge?.decideLocally(id: item.id, toolID: item.toolCallId, allow: decision != "deny", answer: answer) == true else {
                notice = .init(text: "本机审批未生效，请核对待批任务或存储权限。", isError: true)
                return false
            }
            approvalRefreshGeneration += 1
            pendingCrossDeviceApprovals.removeAll { $0.id == item.id }
            return true
        }
        guard let client = activeCloudClient, let connection, pendingCrossDeviceApprovals.contains(item) else { return false }
        guard !busyCrossDeviceApprovalIds.contains(item.id) else { return false }
        busyCrossDeviceApprovalIds.insert(item.id)
        defer { if activeCloudClient === client { busyCrossDeviceApprovalIds.remove(item.id) } }

        // D6 (2026-12-04 frozen): allow remote approval of L3 / requiresLocalApproval when foreground + biometric verified.
        var biometricVerified = false
        let isForeground = approvalForegroundCheck?() ?? (NSApp?.isActive == true)
        if decision == "approve", item.isHighRiskOrL3 || item.requiresLocalApproval {
            guard isForeground else { return false }
            if let verifier = approvalBiometricVerifier {
                biometricVerified = await verifier(item)
            } else {
                let context = LAContext()
                biometricVerified = (try? await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                    localizedReason: "确认批准「\(CrossDeviceCapabilityDisplay.humanLabel(for: item.toolName))」")) == true
            }
            guard activeCloudClient === client else { return false }
            let stillForeground = approvalForegroundCheck?() ?? (NSApp?.isActive == true)
            guard biometricVerified, stillForeground else {
                notice = .init(text: "高风险审批需在 App 前台完成生物识别验证", isError: true)
                return false
            }
        }
        guard activeCloudClient === client, pendingCrossDeviceApprovals.contains(item) else { return false }
        let isActive = approvalForegroundCheck?() ?? (NSApp?.isActive == true)
        let req = DesktopApprovalResolveRequest(
            decision: decision,
            answer: answer,
            reason: reason,
            actorDeviceId: connection.deviceId,
            actorPlatform: "macos",
            trustedForeground: isActive,
            biometricVerified: biometricVerified
        )
        do {
            let res = try await client.resolveApproval(
                id: item.id,
                request: req,
                trustedForeground: isActive,
                biometricVerified: biometricVerified
            )
            guard activeCloudClient === client, res.resolved, res.id == item.id else { return false }
            approvalRefreshGeneration += 1
            pendingCrossDeviceApprovals.removeAll { $0.id == item.id }
            let status: CrossDeviceCard.Status? = switch res.status {
            case "approved", "answered": .done
            case "denied": .failed
            case "expired": .expired
            default: nil
            }
            if let status {
                await activeCrossDeviceCardStatusUpdater?("approval:\(item.id)", status)
                guard activeCloudClient === client else { return false }
            }
            let msg: String
            switch res.status {
            case "approved": msg = "已批准操作"
            case "denied": msg = "已拒绝操作"
            case "answered": msg = "已提交回复"
            default: msg = "该确认已在其他端处理"
            }
            notice = .init(text: msg, isError: false)
            return true
        } catch DesktopCloudError.remoteHighRiskApprovalSuspended {
            guard activeCloudClient === client else { return false }
            notice = .init(text: DesktopCloudError.remoteHighRiskApprovalSuspended.localizedDescription, isError: true)
            return false
        } catch {
            guard activeCloudClient === client else { return false }
            if !handleWave2Error(error, for: client) {
                let message: String
                if case DesktopCloudError.server(let reason) = error {
                    message = IOSCredentialRedactor.redactCredentials(reason)
                } else { message = "暂时无法提交审批，请重试" }
                notice = .init(text: message, isError: true)
            }
            return false
        }
    }

    @discardableResult
    func syncCloudTodos() async -> Bool {
        guard let client = activeCloudClient, let connection, let todoStore = boundPersonalTodoStore else { return false }
        if let todoSyncTask { return await todoSyncTask.value }
        let operation = Task { @MainActor in
            defer { if activeCloudClient === client { todoSyncTask = nil } }
            do {
                let remote = try await client.fetchSyncedTodos()
                guard activeCloudClient === client else { return false }
                let known = Dictionary(remote.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                var synced = remote.items
                let changes = todoStore.exportSyncItems(deviceId: connection.deviceId).filter { item in
                    guard let current = known[item.id] else { return true }
                    let localTime = max(item.updatedAtMs, item.deletedAtMs ?? 0)
                    let remoteTime = max(current.updatedAtMs, current.deletedAtMs ?? 0)
                    return localTime > remoteTime || (localTime == remoteTime && item.deletedAtMs != nil && current.deletedAtMs == nil)
                }
                for offset in stride(from: 0, to: changes.count, by: 40) {
                    let batch = Array(changes[offset..<min(offset + 40, changes.count)])
                    let result = try await client.pushSyncedTodosBatch(batch)
                    guard activeCloudClient === client else { return false }
                    synced = result.items
                }
                try todoStore.mergeSyncedItems(synced)
                return true
            } catch {
                _ = handleWave2Error(error, for: client)
                return false
            }
        }
        todoSyncTask = operation
        return await operation.value
    }

    func syncAllCrossDeviceData() async {
        guard let client = activeCloudClient, !isSyncingUnifiedData else { return }
        isSyncingUnifiedData = true
        defer { isSyncingUnifiedData = false }
        let syncChat = cloudChatSyncEnabled
        if syncChat { chatSync.schedule(self) }
        let todosOK = await syncCloudTodos()
        guard activeCloudClient === client else { return }
        if hasAnyMemorySyncEnabled { await syncMemoryNow() }
        guard activeCloudClient === client else { return }
        await refreshRules()
        guard activeCloudClient === client else { return }
        await syncSoulNow()
        if syncChat { await chatSync.worker?.value }
        guard activeCloudClient === client else { return }

        var pending: [String] = []
        let includedChat = syncChat && cloudChatSyncEnabled
        if includedChat && (chatSync.workspace == nil || chatSync.needsRetry) { pending.append("对话") }
        if !todosOK { pending.append("待办") }
        if hasAnyMemorySyncEnabled && lastMemorySyncError != nil { pending.append("记忆") }
        if rulesError != nil || isRefreshingRules || isMutatingRule { pending.append("规则") }
        if lastSoulSyncError != nil { pending.append("人设") }
        lastUnifiedSyncAt = Date()
        let synced = (includedChat ? "对话、" : "") +
            (hasAnyMemorySyncEnabled ? "待办、记忆、规则与人设已同步" : "待办、规则与人设已同步，记忆同步已关闭")
        let summary = pending.isEmpty ? synced : "以下内容暂未同步：\(pending.joined(separator: "、"))"
        lastUnifiedSyncSummary = summary
        notice = .init(text: summary, isError: !pending.isEmpty)
    }

    func refreshIncomingHandoffs() async {
        guard let client = activeCloudClient, !Task.isCancelled else { return }
        handoffRefreshGeneration += 1
        let generation = handoffRefreshGeneration
        do {
            let items = try await client.fetchUnifiedHandoffs()
            guard activeCloudClient === client, handoffRefreshGeneration == generation, !Task.isCancelled else { return }
            let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
            let current = items.filter { $0.expiresAtMs > nowMs && permitsDelivery($0) }.sorted { $0.createdAtMs < $1.createdAtMs }
            unifiedIncomingHandoffs = current.filter { !$0.isReturnResult }
            incomingHandoffs = unifiedIncomingHandoffs.map(\.legacyDisplayItem)
            for item in current {
                guard activeCloudClient === client, !Task.isCancelled else { return }
                if item.isReturnResult {
                    _ = await receiveReturnResultHandoff(item)
                } else {
                    _ = await autoAcceptIncomingHandoff(item)
                }
            }
        } catch {
            _ = handleWave2Error(error, for: client)
        }
    }

    private static func normalizedReturnResultConversationKey(_ conversationId: String) -> String {
        conversationId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func hasPendingReturnResultHandoffs(for conversationId: String) -> Bool {
        let key = Self.normalizedReturnResultConversationKey(conversationId)
        guard !key.isEmpty else { return false }
        return !(pendingReturnResultHandoffsByConversation[key]?.isEmpty ?? true)
    }

    private func enqueuePendingReturnResultHandoff(_ item: DesktopUnifiedHandoffItem, conversationKey: String) {
        let roundtripKey = item.roundtripKey
        var queue = pendingReturnResultHandoffsByConversation[conversationKey] ?? []
        if queue.contains(where: { $0.roundtripKey == roundtripKey }) {
            deliveryCounts.duplicate_suppressed += 1
            return
        }
        queue.append(item)
        pendingReturnResultHandoffsByConversation[conversationKey] = queue
    }

    private func removePendingReturnResultHandoff(roundtripKey: String, conversationKey: String) {
        guard var queue = pendingReturnResultHandoffsByConversation[conversationKey] else { return }
        queue.removeAll { $0.roundtripKey == roundtripKey }
        if queue.isEmpty {
            pendingReturnResultHandoffsByConversation.removeValue(forKey: conversationKey)
        } else {
            pendingReturnResultHandoffsByConversation[conversationKey] = queue
        }
    }

    func removePendingReturnResultHandoff(id handoffId: String) {
        for key in Array(pendingReturnResultHandoffsByConversation.keys) {
            guard var queue = pendingReturnResultHandoffsByConversation[key] else { continue }
            let before = queue.count
            queue.removeAll { $0.id == handoffId }
            guard queue.count != before else { continue }
            if queue.isEmpty {
                pendingReturnResultHandoffsByConversation.removeValue(forKey: key)
            } else {
                pendingReturnResultHandoffsByConversation[key] = queue
            }
        }
    }

    func settleReturnExpectation(_ item: DesktopUnifiedHandoffItem) {
        guard let target = item.targetConversationId, item.targetDeviceId == connection?.deviceId else { return }
        _ = PendingDeviceReply.claim(id: item.roundtripKey, conversationId: target,
                                     source: item.sourceDeviceId, defaults: defaults)
    }

    func matchesReturnExpectation(_ item: DesktopUnifiedHandoffItem) -> Bool {
        guard let expected = PendingDeviceReply.load(defaults)[item.roundtripKey] else { return true }
        return expected.target == item.sourceDeviceId &&
            expected.conversationId.lowercased() == item.targetConversationId?.lowercased()
    }

    /// Timing Gate for incoming `kind == "return_result"` handoffs:
    /// Defers persistence and cloud ACK (`DELETE /v2/handoff/{id}`) in an in-memory per-conversation
    /// FIFO queue (deduplicated by `roundtripId ?? handoffId`) while the target conversation is busy.
    @discardableResult
    func receiveReturnResultHandoff(
        _ item: DesktopUnifiedHandoffItem,
        notifyIfInactive: Bool = false
    ) async -> Bool {
        guard permitsDelivery(item), item.isReturnResult, matchesReturnExpectation(item) else { return false }
        let cardId = "handoff:return:\(item.roundtripKey)"
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        if let deviceId = connection?.deviceId {
            let history = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: deviceId, now: nowMs)
            if history[cardId] != nil, collabStorage == nil {
                deliveryCounts.duplicate_suppressed += 1
                settleReturnExpectation(item)
                _ = await dismissUnifiedIncomingHandoff(id: item.id)
                return true
            }
        }

        let targetMatchesLocal = connection?.deviceId == nil || item.targetDeviceId == connection?.deviceId
        if targetMatchesLocal,
           let rawTargetConvId = item.targetConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTargetConvId.isEmpty {
            let convKey = Self.normalizedReturnResultConversationKey(rawTargetConvId)
            // An empty acknowledgement must not occupy the FIFO slot ahead of the real answer.
            let busy = activeReturnResultConversationBusy?(rawTargetConvId) == true
            if busy || pendingReturnResultHandoffsByConversation[convKey]?.isEmpty == false {
                guard item.delivery?.deliveryMode == "silent" || !item.returnBody.isEmpty || item.resolvedMessages.contains(where: { $0.attachments?.isEmpty == false })
                else { return false }
            }
            if busy {
                enqueuePendingReturnResultHandoff(item, conversationKey: convKey)
                return false
            }
            if let existing = pendingReturnResultHandoffsByConversation[convKey], !existing.isEmpty {
                enqueuePendingReturnResultHandoff(item, conversationKey: convKey)
                let applied = await flushPendingReturnResultHandoffs(for: rawTargetConvId, notifyIfInactive: notifyIfInactive)
                return applied.contains(item.roundtripKey)
            }
        }

        return await applyAndAckReturnResultHandoff(item, notifyIfInactive: notifyIfInactive)
    }

    /// Flushes deferred `return_result` handoffs for `conversationId` in strict FIFO order once the
    /// target conversation is idle.
    @discardableResult
    func flushPendingReturnResultHandoffs(
        for conversationId: String,
        notifyIfInactive: Bool = true
    ) async -> Set<String> {
        let trimmed = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = Self.normalizedReturnResultConversationKey(trimmed)
        var applied = Set<String>()
        guard !key.isEmpty, flushingReturnResultConversations.insert(key).inserted else { return applied }
        defer { flushingReturnResultConversations.remove(key) }

        while let queue = pendingReturnResultHandoffsByConversation[key], !queue.isEmpty {
            guard !Task.isCancelled, activeReturnResultConversationBusy?(trimmed) != true else { break }
            let next = queue[0]
            if await applyAndAckReturnResultHandoff(next, notifyIfInactive: notifyIfInactive) {
                applied.insert(next.roundtripKey)
            } else {
                // The ledger and the undismissed handoff now own re-delivery of missing files.
                guard let actor = connection?.deviceId, next.targetDeviceId == actor,
                      let local = try? await collabStorage?.view(actor, task: next.roundtripKey),
                      local.missingAttachment == true, local.executor == next.sourceDeviceId,
                      local.origin.conversationId.lowercased() == key else { break }
            }
            guard !Task.isCancelled else { break }
            removePendingReturnResultHandoff(roundtripKey: next.roundtripKey, conversationKey: key)
        }
        return applied
    }

    private func applyAndAckReturnResultHandoff(
        _ item: DesktopUnifiedHandoffItem,
        notifyIfInactive: Bool
    ) async -> Bool {
        let cardId = "handoff:return:\(item.roundtripKey)"
        guard returnHandoffsInFlight.insert(cardId).inserted else {
            deliveryCounts.duplicate_suppressed += 1
            return false
        }
        defer { returnHandoffsInFlight.remove(cardId) }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        if let deviceId = connection?.deviceId {
            let history = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: deviceId, now: nowMs)
            if history[cardId] != nil, collabStorage == nil {
                deliveryCounts.duplicate_suppressed += 1
                settleReturnExpectation(item)
                _ = await dismissUnifiedIncomingHandoff(id: item.id)
                return true
            }
        }

        let initialClient = activeCloudClient
        guard let handler = activeReturnResultHandoffHandler,
              await handler(item),
              !Task.isCancelled,
              activeCloudClient === initialClient else { return false }

        if let deviceId = connection?.deviceId {
            var updatedHistory = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: deviceId, now: nowMs)
            updatedHistory[cardId] = max(item.expiresAtMs, nowMs + 86_400_000)
            CrossDeviceInboxCardHistory.save(updatedHistory, defaults: defaults, deviceId: deviceId)
        }
        _ = await dismissUnifiedIncomingHandoff(id: item.id)
        let local = try? await collabStorage?.view(item.targetDeviceId ?? "", task: item.roundtripKey)
        if notifyIfInactive && NSApp?.isActive != true && local?.deliveryMode != .silent && item.delivery?.deliveryMode != "silent" {
            _ = await notifications?.notifyCrossDeviceHandoff(
                handoffId: item.id,
                sourceDeviceName: item.sourceDeviceName,
                isReturnResult: true
            )
        }
        return true
    }

    @discardableResult
    func autoAcceptIncomingHandoff(_ item: DesktopUnifiedHandoffItem) async -> Bool {
        guard permitsDelivery(item) else { return false }
        if !item.isUnifiedRoundtrip,
           CrossDeviceInboxCardHistory.hasAcceptedHandoff(item.id, defaults: defaults, deviceId: connection?.deviceId) {
            return await dismissUnifiedIncomingHandoff(id: item.id)
        }
        guard let accept = activeIncomingHandoffAutoAcceptor else { return false }
        return await accept(item)
    }

    @discardableResult
    func createConversationHandoff(_ request: HandoffCreateRequest) async -> HandoffItem? {
        guard let client = activeCloudClient else {
            notice = .init(text: "请先配对云端节点", isError: true)
            return nil
        }
        do {
            let created = try await client.createHandoff(request)
            guard activeCloudClient === client else { return nil }
            notice = .init(text: "已发起对话接力，15 分钟内可在其他设备一键续聊", isError: false)
            return created
        } catch {
            guard activeCloudClient === client else { return nil }
            if !handleWave2Error(error, for: client) {
                notice = .init(text: "对话接力失败：\(error.localizedDescription)", isError: true)
            }
            return nil
        }
    }

    @discardableResult
    func dismissIncomingHandoff(_ item: HandoffItem) async -> Bool {
        guard let client = activeCloudClient, incomingHandoffs.contains(item),
              item.expiresAtMs > Int64(Date().timeIntervalSince1970 * 1_000) else { return false }
        do {
            let result = try await client.deleteHandoff(id: item.id)
            guard activeCloudClient === client, result.deleted, result.id == item.id else { return false }
            handoffRefreshGeneration += 1
            incomingHandoffs.removeAll { $0.id == item.id }
            return true
        } catch {
            guard activeCloudClient === client else { return false }
            if !handleWave2Error(error, for: client) {
                notice = .init(text: "暂时无法接收对话接力，请重试", isError: true)
            }
            return false
        }
    }

    /// §3 `device_list` projection of paired devices.
    var pairedDeviceListEntries: [CrossDeviceListEntry] {
        pairedDevicesCapabilities.map { item in
            CrossDeviceListEntry(
                deviceId: item.deviceId,
                name: item.deviceName,
                platform: item.platform,
                online: item.live,
                pushReachable: item.pushReachable,
                lastActiveAt: item.updatedAtMs,
                capabilities: item.tools
            )
        }
        .sorted { lhs, rhs in
            let localID = connection?.deviceId
            if lhs.deviceId == localID || rhs.deviceId == localID {
                return lhs.deviceId == localID && rhs.deviceId != localID
            }
            return CrossDeviceListEntry.sortByPresenceAndActivity(lhs, rhs)
        }
    }

    /// §1 Recent cross-device activities (up to 5 items).
    var recentCrossDeviceActivities: [CrossDeviceRecentActivityItem] {
        var combined: [CrossDeviceRecentActivityItem] = []
        for item in pendingCrossDeviceApprovals {
            combined.append(
                CrossDeviceRecentActivityItem(
                    id: "approval:\(item.id)",
                    kind: .approval,
                    title: item.isAskUser ? "跨设备待回答" : "待确认 · \(CrossDeviceCapabilityDisplay.humanLabel(for: item.toolName))",
                    detail: item.question ?? item.detail,
                    sourceDeviceName: item.sourcePlatform.map(CrossDeviceCapabilityDisplay.platformName) ?? "另一台设备",
                    timestampMs: item.createdAtMs,
                    statusLabel: "等待确认"
                )
            )
        }
        for item in unifiedIncomingHandoffs {
            combined.append(
                CrossDeviceRecentActivityItem(
                    id: "handoff:\(item.id)",
                    kind: .handoff,
                    title: item.title?.isEmpty == false ? item.title! : "对话接力",
                    detail: item.summary,
                    sourceDeviceName: item.sourceDeviceName,
                    timestampMs: item.createdAtMs,
                    statusLabel: "可继续"
                )
            )
        }
        for item in relayInboxItems {
            combined.append(
                CrossDeviceRecentActivityItem(
                    id: "relay:\(item.id)",
                    kind: .relay,
                    title: item.filename ?? (item.kind == "clipboard" ? "剪贴板" : "跨设备文件"),
                    detail: item.textPreview ?? CrossDeviceCard.formatByteSize(item.byteSize),
                    sourceDeviceName: item.sourceDeviceName,
                    timestampMs: item.createdAtMs,
                    statusLabel: "待接收"
                )
            )
        }
        for receipt in recentCallReceipts {
            combined.append(
                CrossDeviceRecentActivityItem(
                    id: "call:\(receipt.callId)",
                    kind: .call,
                    title: receipt.tool.map(CrossDeviceCapabilityDisplay.humanLabel(for:)) ?? "跨设备调用",
                    detail: receipt.summary ?? receipt.errorMessage ?? "",
                    sourceDeviceName: receipt.targetDeviceName ?? "其他设备",
                    timestampMs: receipt.createdAtMs ?? Int64(Date().timeIntervalSince1970 * 1_000),
                    statusLabel: receipt.status == "completed" ? "已完成" : (receipt.status == "failed" ? "未完成" : "进行中")
                )
            )
        }
        return Array(combined.sorted { $0.timestampMs > $1.timestampMs }.prefix(5))
    }

    private func removePendingCall(_ start: DesktopCollabDelivery) {
        var calls = CrossDevicePendingCall.load(from: defaults, deviceId: start.owner)
        calls[start.taskId] = nil
        CrossDevicePendingCall.save(calls, to: defaults, deviceId: start.owner)
    }

    func invokeRemoteDeviceCall(
        deviceId: String,
        tool: String,
        arguments: [String: CrossDeviceJSONValue] = [:],
        waitSeconds: Int = 20,
        conversationId: String? = nil,
        step: LocalOrchestrationStepHandle? = nil
    ) async -> Result<CrossDeviceCallResponse, Error> {
        guard let client = activeCloudClient else {
            return .failure(DesktopCloudError.server("请先连接 Amber 云端后再调用其他设备"))
        }
        do {
            var start: DesktopCollabDelivery?
            if tool == "mac_run_task", let conversationId, let connection {
                start = try await startDelivery(task: UUID().uuidString.lowercased(), source: deviceId,
                    conversation: conversationId, call: true, client: client)
                if let start {
                    // Bind the running step before an immediate result can beat the HTTP response.
                    await finishLocalOrchestrationStep(handle: step,
                        response: .init(callId: start.taskId, status: "pending"), errorMessage: nil)
                    guard activeCloudClient === client, !Task.isCancelled else { throw CancellationError() }
                    var pending = CrossDevicePendingCall.load(from: defaults, deviceId: connection.deviceId)
                    pending[start.taskId] = .init(conversationId: conversationId, deviceId: deviceId,
                        deviceName: pairedDevicesCapabilities.first { $0.deviceId == deviceId }?.deviceName ?? "其他设备",
                        tool: tool, negotiatedDelivery: true)
                    CrossDevicePendingCall.save(pending, to: defaults, deviceId: connection.deviceId)
                }
            }
            var response: CrossDeviceCallResponse
            do {
                response = try await client.invokeDeviceCall(targetDeviceId: deviceId,
                    request: .init(tool: tool, arguments: arguments, waitSeconds: waitSeconds, conversationId: conversationId),
                    delivery: start)
            } catch let error as DesktopCloudError {
                guard let start, activeCloudClient === client else { throw error }
                switch error {
                case .unauthorized, .certificateMismatch:
                    removePendingCall(start)
                    throw error
                case .unreachable, .server:
                    // A lost response does not mean the task failed. Recovery uses the prebound ID.
                    return .success(.init(callId: start.taskId, status: "pending"))
                default: throw error
                }
            }
            guard activeCloudClient === client else { return .failure(DesktopCloudError.unauthorized) }
            if let start {
                if response.callId.isEmpty, response.status == "failed" {
                    removePendingCall(start)
                    return .success(response)
                }
                guard response.callId == start.taskId else { throw DesktopCloudError.invalidResponse }
                // Raw delivery owns the final answer even when the HTTP call finishes synchronously.
                if response.status != "pending", response.status != "accepted" {
                    await recoverDeliveries()
                }
                return .success(.init(callId: start.taskId, status: "pending"))
            }
            cloudFeatureAvailability.deviceCallsSupported = true
            CrossDeviceScreenRelay.recordCallResult(response.result, tool: tool, defaults: defaults, deviceId: connection?.deviceId)
            let deviceName = pairedDevicesCapabilities.first(where: { $0.deviceId == deviceId })?.deviceName
            if response.status == "accepted" || response.result?.objectValue?["accepted"] == .bool(true) {
                response.status = "pending"
            }
            if let conversationId, !response.callId.isEmpty, response.status == "pending", let connection {
                var calls = CrossDevicePendingCall.load(from: defaults, deviceId: connection.deviceId)
                let owner = CrossDevicePendingCall(conversationId: conversationId,
                    deviceId: deviceId, deviceName: deviceName ?? "其他设备", tool: tool)
                calls[response.callId] = owner
                CrossDevicePendingCall.save(calls, to: defaults, deviceId: connection.deviceId)
                // A terminal SSE frame can arrive while the original HTTP request is still returning.
                if let receipt = recentCallReceipts.first(where: { $0.callId == response.callId && $0.status != "pending" }) {
                    if await insertDeviceCallReceipt(receipt, owner: owner, now: receipt.createdAtMs ?? 0), activeCloudClient === client {
                        var updated = CrossDevicePendingCall.load(from: defaults, deviceId: connection.deviceId)
                        updated.removeValue(forKey: response.callId)
                        CrossDevicePendingCall.save(updated, to: defaults, deviceId: connection.deviceId)
                    }
                    return .success(response)
                }
            }
            recentCallReceipts.insert(
                CrossDeviceInboxCallReceipt(
                    callId: response.callId,
                    targetDeviceId: deviceId,
                    targetDeviceName: deviceName,
                    tool: tool,
                    status: response.status,
                    summary: response.error?.message,
                    createdAtMs: Int64(Date().timeIntervalSince1970 * 1_000)
                ),
                at: 0
            )
            if recentCallReceipts.count > 20 { recentCallReceipts = Array(recentCallReceipts.prefix(20)) }
            return .success(response)
        } catch let unsupported as DesktopUnsupportedDelivery {
            retainUnsupported(unsupported.data)
            return .failure(DesktopCloudError.invalidResponse)
        } catch DesktopCloudError.notFound {
            guard activeCloudClient === client else { return .failure(DesktopCloudError.notFound) }
            cloudFeatureAvailability.deviceCallsSupported = false
            return .failure(DesktopCloudError.notFound)
        } catch {
            guard activeCloudClient === client else { return .failure(error) }
            _ = handleWave2Error(error, for: client)
            return .failure(error)
        }
    }

    @discardableResult
    func createUnifiedConversationHandoff(_ request: CrossDeviceHandoffCreateRequest) async -> DesktopUnifiedHandoffItem? {
        guard let client = activeCloudClient else {
            notice = .init(text: "请先连接 Amber 云端后再发起接力", isError: true)
            return nil
        }
        do {
            let created = try await client.createUnifiedHandoff(request)
            guard activeCloudClient === client else { return nil }
            guard created.messages != nil else { cloudFeatureAvailability.handoffSupported = false; return nil }
            cloudFeatureAvailability.handoffSupported = true
            notice = .init(text: "已发起对话接力，15 分钟内可在目标设备继续", isError: false)
            return created
        } catch DesktopCloudError.notFound {
            guard activeCloudClient === client else { return nil }
            cloudFeatureAvailability.handoffSupported = false
            return nil
        } catch {
            guard activeCloudClient === client else { return nil }
            if !handleWave2Error(error, for: client) {
                notice = .init(text: "暂时无法发起对话接力，请重试", isError: true)
            }
            return nil
        }
    }

    @discardableResult
    func dismissUnifiedIncomingHandoff(id: String) async -> Bool {
        guard let client = activeCloudClient else { return false }
        do {
            let result = try await client.deleteHandoff(id: id)
            guard activeCloudClient === client, result.deleted, result.id == id else { return false }
            handoffRefreshGeneration += 1
            incomingHandoffs.removeAll { $0.id == id }
            unifiedIncomingHandoffs.removeAll { $0.id == id }
            return true
        } catch {
            guard activeCloudClient === client else { return false }
            _ = handleWave2Error(error, for: client)
            return false
        }
    }

    struct RemoteScreenSnapshotResult: Sendable {
        let imageData: Data
        let mimeType: String
        let deviceId: String
        let deviceName: String
        let savedPath: String
        var relayId: String? = nil
    }

    func requestRemoteScreenSnapshot(deviceId: String? = nil) async -> Result<RemoteScreenSnapshotResult, Error> {
        guard let client = activeCloudClient, let connection else {
            let msg = "请先连接 Amber 云端后再查看其他设备的屏幕"
            remoteScreenPeekStatus = msg
            return .failure(DesktopCloudError.server(msg))
        }
        guard !isPeekingRemoteScreen else {
            return .failure(DesktopCloudError.server("正在获取屏幕画面，请稍候"))
        }
        isPeekingRemoteScreen = true
        remoteScreenPeekStatus = "正在获取屏幕画面…"
        defer { if activeCloudClient === client { isPeekingRemoteScreen = false } }
        do {
            // §3.3: Prefer LAN direct acceleration (1.5s connect timeout) when peer advertises lanAccel; silently fallback to cloud.
            if let requestedId = deviceId,
               let peer = pairedDevicesCapabilities.first(where: { $0.deviceId == requestedId }),
               let lan = peer.lanAccel, lan.enabled,
               phase2FeatureAvailability.lanTicketSupported {
                do {
                    let ticket = try await client.issueLanTicket(
                        targetDeviceId: requestedId,
                        request: DesktopLanTicketRequest(scope: "screen_peek")
                    )
                    if let lanData = await DesktopLanAccelClient.fetchScreenFrame(ticket: ticket, maxEdgePx: 1280) {
                        let saved = Self.persistCrossDeviceMedia(
                            data: lanData,
                            mimeType: "image/jpeg",
                            preferredName: "screen-\(requestedId.prefix(8))"
                        )
                        if !saved.isEmpty {
                            remoteScreenPeekDeviceID = requestedId
                            remoteScreenPeekDeviceName = peer.deviceName
                            remoteScreenPeekImageData = lanData
                            remoteScreenPeekStatus = "已更新 \(peer.deviceName) 画面"
                            return .success(RemoteScreenSnapshotResult(
                                imageData: lanData,
                                mimeType: "image/jpeg",
                                deviceId: requestedId,
                                deviceName: peer.deviceName,
                                savedPath: saved
                            ))
                        }
                    }
                } catch DesktopCloudError.notFound {
                    phase2FeatureAvailability.lanTicketSupported = false
                } catch {
                    // Transparently fallback to cloud screen-peek.
                }
            }
            let response = try await client.requestRemoteScreenPeek(
                deviceId: deviceId,
                maxEdgePx: 1280,
                uploadToRelay: true
            )
            guard activeCloudClient === client else { return .failure(DesktopCloudError.unauthorized) }
            cloudFeatureAvailability.screenPeekSupported = true
            if response.status != "ok" {
                let msg = response.message ?? "当前没有支持看屏的在线设备，请在目标设备保持在线后重试"
                remoteScreenPeekStatus = msg
                return .failure(DesktopCloudError.server(msg))
            }
            guard let sender = response.deviceId, deviceId == nil || deviceId == sender else {
                throw DesktopCloudError.invalidResponse
            }
            let base64: String?
            var resolvedMime = response.mimeType ?? "image/jpeg"
            if let relayId = response.relayId {
                let full = try await client.getRelayItem(id: relayId)
                guard activeCloudClient === client else { return .failure(DesktopCloudError.unauthorized) }
                guard full.id == relayId,
                      full.sourceDeviceId == sender,
                      full.kind == "image",
                      full.targetDeviceId == nil || full.targetDeviceId == connection.deviceId,
                      full.byteSize > 0 && full.byteSize <= RelayStore.maxItemBytes else {
                    throw DesktopCloudError.invalidResponse
                }
                CrossDeviceInboxCardHistory.recordScreenRelay(
                    relayId, defaults: defaults, deviceId: connection.deviceId, expiresAt: full.expiresAtMs
                )
                base64 = full.dataBase64
                if !full.mimeType.isEmpty { resolvedMime = full.mimeType }
            } else {
                base64 = response.dataBase64
            }
            guard let base64,
                  base64.utf8.count <= ((RelayStore.maxItemBytes + 2) / 3) * 4,
                  let data = Data(base64Encoded: base64),
                  data.count <= RelayStore.maxItemBytes,
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetCount(source) >= 1,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...4_096).contains(width),
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...4_096).contains(height) else {
                throw DesktopCloudError.invalidResponse
            }
            let name = response.deviceName
                ?? pairedDevicesCapabilities.first(where: { $0.deviceId == sender })?.deviceName
                ?? "远程设备"
            let saved = Self.persistCrossDeviceMedia(data: data, mimeType: resolvedMime, preferredName: "screen-\(sender.prefix(8))")
            guard !saved.isEmpty else { throw DesktopCloudError.invalidResponse }
            remoteScreenPeekDeviceID = sender
            remoteScreenPeekDeviceName = name
            remoteScreenPeekImageData = data
            remoteScreenPeekStatus = "已更新 \(name) 画面"
            return .success(RemoteScreenSnapshotResult(imageData: data, mimeType: resolvedMime, deviceId: sender, deviceName: name, savedPath: saved, relayId: response.relayId))
        } catch DesktopCloudError.notFound {
            guard activeCloudClient === client else { return .failure(DesktopCloudError.notFound) }
            cloudFeatureAvailability.screenPeekSupported = false
            remoteScreenPeekStatus = nil
            return .failure(DesktopCloudError.notFound)
        } catch {
            guard activeCloudClient === client else { return .failure(error) }
            if !handleWave2Error(error, for: client) {
                remoteScreenPeekStatus = "暂时无法获取屏幕画面，请稍后重试"
            }
            return .failure(error)
        }
    }

    func requestAndroidScreenPeek(deviceId: String? = nil) async {
        _ = await requestRemoteScreenSnapshot(deviceId: deviceId)
    }

    /// §2.4 Poll `/v2/cross-device/inbox?since=...` once; handles 404 silently.
    @discardableResult
    func pollCrossDeviceInboxOnce() async -> Bool {
        guard let client = activeCloudClient, let connection else { return false }
        guard cloudFeatureAvailability.crossDeviceInboxSupported, !crossDeviceInboxPollInFlight else { return false }
        crossDeviceInboxPollInFlight = true
        defer { crossDeviceInboxPollInFlight = false }
        await recoverDeliveries()
        try? await syncCollabCenter()
        guard activeCloudClient === client else { return false }
        let approvalGeneration = approvalRefreshGeneration
        let handoffGeneration = handoffRefreshGeneration
        do {
            let response = try await client.fetchCrossDeviceInbox(since: lastCrossDeviceInboxCursorMs)
            guard activeCloudClient === client, !Task.isCancelled else { return false }
            for receipt in response.callReceipts {
                if let tool = receipt.tool {
                    CrossDeviceScreenRelay.recordCallResult(receipt.result, tool: tool, defaults: defaults, deviceId: connection.deviceId)
                }
            }
            cloudFeatureAvailability.crossDeviceInboxSupported = true
            guard let inserter = activeCrossDeviceCardInserter else { return false }
            var cardsSaved = true
            var cardHistory = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: connection.deviceId, now: response.now)
            let resetVisibleApprovals = approvalRefreshGeneration == approvalGeneration
            let resetVisibleHandoffs = handoffRefreshGeneration == handoffGeneration

            if resetVisibleApprovals {
                pendingCrossDeviceApprovals = CrossDeviceInboxDeduplicator.mergeByID(
                    incoming: response.approvals.filter { !isLocalApproval($0) },
                    existing: [],
                    isRetained: { ($0.expiresAtMs ?? .max) > response.now },
                    orderBy: { $0.createdAtMs > $1.createdAtMs }
                )
            }
            unifiedIncomingHandoffs = CrossDeviceInboxDeduplicator.mergeByID(
                incoming: response.handoffs.filter { permitsDelivery($0) },
                existing: unifiedIncomingHandoffs,
                isRetained: { $0.expiresAtMs > response.now },
                orderBy: { $0.createdAtMs > $1.createdAtMs }
            )
            let quickTransfers = response.relayItems
            relayInboxItems = CrossDeviceInboxDeduplicator.mergeByKey(
                incoming: quickTransfers,
                existing: relayInboxItems,
                key: \.id,
                isRetained: { $0.expiresAtMs > response.now },
                orderBy: { $0.createdAtMs > $1.createdAtMs }
            )
            let receipts = response.callReceipts.compactMap { entry -> CrossDeviceInboxCallReceipt? in
                var receipt = entry
                receipt.status = entry.desktopStatus
                if receipt.status == "pending", recentCallReceipts.contains(where: { $0.callId == entry.callId && $0.status != "pending" }) {
                    return nil
                }
                return receipt
            }
            recentCallReceipts = Array(
                CrossDeviceInboxDeduplicator.mergeByID(
                    incoming: receipts,
                    existing: recentCallReceipts,
                    orderBy: { ($0.createdAtMs ?? 0) > ($1.createdAtMs ?? 0) }
                ).prefix(20)
            )

            do {
                for item in pendingCrossDeviceApprovals where resetVisibleApprovals && !item.isAskUser {
                    let cardId = "approval:\(item.id)"
                    guard cardHistory[cardId] == nil else { continue }
                    guard approvalRefreshGeneration == approvalGeneration, (item.expiresAtMs ?? .max) > response.now else { continue }
                    if await inserter(makeApprovalCard(item), item.conversationId) {
                        guard activeCloudClient === client, !Task.isCancelled else { return false }
                        cardHistory[cardId] = item.expiresAtMs ?? (response.now + 900_000)
                    } else {
                        cardsSaved = false
                    }
                }
                let orderedHandoffs = response.handoffs.sorted { $0.createdAtMs < $1.createdAtMs }
                for item in orderedHandoffs where resetVisibleHandoffs {
                    guard permitsDelivery(item) else { continue }
                    if item.isReturnResult {
                        if !(await receiveReturnResultHandoff(item)) {
                            cardsSaved = false
                        }
                        continue
                    }
                    let cardId = item.isUnifiedRoundtrip ? "roundtrip:in:\(item.roundtripKey)" : "handoff:in:\(item.id)"
                    if !item.isUnifiedRoundtrip, cardHistory[cardId] != nil { continue }
                    if await autoAcceptIncomingHandoff(item) {
                        guard activeCloudClient === client, !Task.isCancelled else { return false }
                        cardHistory[cardId] = item.expiresAtMs
                        incomingHandoffs.removeAll { $0.id == item.id }
                        unifiedIncomingHandoffs.removeAll { $0.id == item.id }
                    } else if activeIncomingHandoffAutoAcceptor != nil {
                        cardsSaved = false
                    }
                }
                for item in quickTransfers where item.kind == "file" || item.kind == "image" {
                    let cardId = "file:in:\(item.id)"
                    let latestHistory = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: connection.deviceId, now: response.now)
                    guard cardHistory[cardId] == nil, latestHistory[cardId] == nil,
                          !CrossDeviceScreenRelay.isCapture(id: item.id, mimeType: item.mimeType, filename: item.filename,
                                                           textPreview: item.textPreview, history: latestHistory) else { continue }
                    if isPeekingRemoteScreen, item.filename == nil, item.kind == "image" {
                        cardsSaved = false
                        continue
                    }
                    let card = CrossDeviceCard(
                        kind: .file,
                        cardId: cardId,
                        sourceDeviceId: item.sourceDeviceId,
                        sourceDeviceName: item.sourceDeviceName,
                        title: item.filename ?? "跨设备文件",
                        status: .done,
                        createdAt: item.createdAtMs,
                        payload: CrossDeviceCardPayload(
                            name: item.filename ?? "未命名文件",
                            mimeType: item.mimeType,
                            sizeBytes: item.byteSize,
                            relayId: item.id
                        )
                    )
                    if await inserter(card, nil) {
                        guard activeCloudClient === client, !Task.isCancelled else { return false }
                        cardHistory[cardId] = item.expiresAtMs
                    } else {
                        cardsSaved = false
                    }
                }
            }
            var processedCallIds = Set<String>()
            for receipt in receipts + recentCallReceipts
            where receipt.status != "pending" && processedCallIds.insert(receipt.callId).inserted {
                let calls = CrossDevicePendingCall.load(from: defaults, deviceId: connection.deviceId)
                guard let owner = calls[receipt.callId] else { continue }
                if await insertDeviceCallReceipt(receipt, owner: owner, now: response.now) {
                    guard activeCloudClient === client, !Task.isCancelled else { return false }
                    var updated = CrossDevicePendingCall.load(from: defaults, deviceId: connection.deviceId)
                    updated.removeValue(forKey: receipt.callId)
                    CrossDevicePendingCall.save(updated, to: defaults, deviceId: connection.deviceId)
                } else {
                    cardsSaved = false
                }
            }
            let latestHistory = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: connection.deviceId, now: response.now)
            cardHistory.merge(latestHistory, uniquingKeysWith: max)
            CrossDeviceInboxCardHistory.save(cardHistory, defaults: defaults, deviceId: connection.deviceId)
            if cardsSaved {
                lastCrossDeviceInboxCursorMs = max(lastCrossDeviceInboxCursorMs, response.now)
            }
            return cardsSaved
        } catch DesktopCloudError.notFound {
            guard activeCloudClient === client else { return false }
            cloudFeatureAvailability.crossDeviceInboxSupported = false
            return false
        } catch {
            guard activeCloudClient === client else { return false }
            _ = handleWave2Error(error, for: client)
            return false
        }
    }

    func startForegroundCrossDeviceInboxPolling() {
        // §2.2: When SSE is connected, stop redundant 10s inbox polling.
        if sseState == .connected && deviceEventsSupported {
            stopForegroundCrossDeviceInboxPolling()
            return
        }
        guard crossDeviceInboxPollingTask == nil else { return }
        crossDeviceInboxPollingTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                if self.sseState != .connected {
                    await self.pollDelegatedResults()
                    if self.cloudFeatureAvailability.crossDeviceInboxSupported {
                        _ = await self.pollCrossDeviceInboxOnce()
                    } else {
                        await self.refreshPendingCrossDeviceApprovals()
                    }
                }
                if !self.deviceEventsSupported || !self.cloudFeatureAvailability.crossDeviceInboxSupported {
                    await self.refreshIncomingHandoffs()
                }
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    func stopForegroundCrossDeviceInboxPolling() {
        crossDeviceInboxPollingTask?.cancel()
        crossDeviceInboxPollingTask = nil
    }

    // MARK: - Plan A Phase 1: Unified Real-Time Device Events & Passive Session Checkpoints

    func startDeviceEventConsumer() {
        guard deviceEventsSupported, let client = activeCloudClient, deviceEventLoopTask == nil else { return }
        deviceEventLoopTask = Task { @MainActor [weak self] in
            var attempt = 0
            while let cursor = self?.deviceEventSeq, !Task.isCancelled,
                  self?.activeCloudClient === client, self?.deviceEventsSupported == true {
                do {
                    let response = try await client.fetchDeviceEvents(sinceSeq: cursor, wait: DeviceEventHub.defaultWaitSeconds)
                    guard let self, self.activeCloudClient === client, !Task.isCancelled else { break }
                    attempt = 0
                    await self.handleDeviceEventsResponse(response)
                    if await client.supportsCollabCenter {
                        await self.recoverDeliveries()
                        try? await self.syncCollabCenter()
                    }
                } catch is CancellationError {
                    break
                } catch DesktopCloudError.notFound {
                    guard let self, self.activeCloudClient === client, !Task.isCancelled else { break }
                    self.deviceEventsSupported = false
                    if NSApp?.isActive == true {
                        self.startForegroundCrossDeviceInboxPolling()
                    }
                    break
                } catch {
                    guard let self, self.activeCloudClient === client, !Task.isCancelled else { break }
                    if self.handleWave2Error(error, for: client) { break }
                    let delay = DesktopSSEParser.backoffSeconds(attempt: attempt)
                    attempt += 1
                    try? await Task.sleep(for: .seconds(delay))
                }
            }
            if let self, self.activeCloudClient === client, !Task.isCancelled {
                self.deviceEventLoopTask = nil
            }
        }
    }

    func stopDeviceEventConsumer() {
        deviceEventLoopTask?.cancel()
        deviceEventLoopTask = nil
    }

    func handleDeviceEventsResponse(_ response: DeviceEventsResponse) async {
        let previousSeq = deviceEventSeq
        let reset = response.latestSeq < previousSeq
        let fresh = response.events.filter { $0.seq > (reset ? 0 : previousSeq) }
        deviceEventSeq = max(response.latestSeq, fresh.map(\.seq).max() ?? 0)
        let client = activeCloudClient
        let seenTypes = Set(fresh.map(\.type))
        if sseState != .connected {
            if reset || seenTypes.contains("chat.sync") { chatSync.schedule(self) }
            if cloudFullMemorySyncEnabled && (reset || seenTypes.contains("memory.sync")) { await syncMemoryNow() }
            guard !Task.isCancelled, activeCloudClient === client else { return }
        }
        if reset || seenTypes.contains(DeviceEventType.handoffCreated) {
            await refreshIncomingHandoffs()
        }
        guard !Task.isCancelled, activeCloudClient === client else { return }
        if reset || seenTypes.contains(DeviceEventType.handoffCheckpoint) {
            await refreshPeerSessionCheckpoints()
        }
        guard !Task.isCancelled, activeCloudClient === client else { return }
        if reset || seenTypes.contains(DeviceEventType.relayCreated) {
            await refreshRelayInbox()
        }
        guard !Task.isCancelled, activeCloudClient === client else { return }
        if cloudFeatureAvailability.crossDeviceInboxSupported,
           reset || seenTypes.contains(DeviceEventType.handoffCreated) || seenTypes.contains(DeviceEventType.relayCreated) {
            _ = await pollCrossDeviceInboxOnce()
        }
        guard !Task.isCancelled, activeCloudClient === client else { return }
        if reset || seenTypes.contains(DeviceEventType.approvalPending) || seenTypes.contains(DeviceEventType.approvalResolved) {
            await refreshPendingCrossDeviceApprovals()
        }
        guard !Task.isCancelled, activeCloudClient === client else { return }
        if reset || seenTypes.contains(DeviceEventType.proactiveWhisper) {
            await refreshProactiveSummary()
        }
    }

    func refreshPeerSessionCheckpoints() async {
        guard deviceCheckpointsSupported, let client = activeCloudClient else { return }
        do {
            let response = try await client.fetchDeviceCheckpoints()
            guard activeCloudClient === client else { return }
            let nowMs = response.serverTimeMs > 0 ? response.serverTimeMs : Int64(Date().timeIntervalSince1970 * 1_000)
            let selfId = connection?.deviceId
            peerSessionCheckpoints = response.checkpoints
                .filter { $0.expiresAtMs > nowMs && $0.deviceId != selfId }
                .sorted { $0.updatedAtMs > $1.updatedAtMs }
            dismissedCheckpointKeys.formIntersection(peerSessionCheckpoints.map(Self.checkpointDismissKey))
        } catch DesktopCloudError.notFound {
            guard activeCloudClient === client else { return }
            deviceCheckpointsSupported = false
        } catch {
            _ = handleWave2Error(error, for: client)
        }
    }

    static func checkpointDismissKey(for checkpoint: DeviceSessionCheckpoint) -> String {
        "\(checkpoint.deviceId):\(checkpoint.updatedAtMs)"
    }

    var activeVisiblePeerCheckpoint: DeviceSessionCheckpoint? {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        return peerSessionCheckpoints.first { cp in
            cp.expiresAtMs > nowMs && !dismissedCheckpointKeys.contains(Self.checkpointDismissKey(for: cp))
        }
    }

    func dismissPeerSessionCheckpoint(_ checkpoint: DeviceSessionCheckpoint) {
        dismissedCheckpointKeys.insert(Self.checkpointDismissKey(for: checkpoint))
    }

    @discardableResult
    func uploadPassiveSessionCheckpoint(_ request: DeviceSessionCheckpointPutRequest) async -> Bool {
        guard deviceCheckpointsSupported, let client = activeCloudClient else { return false }
        if let uploaded = lastUploadedCheckpoint, uploaded.request == request,
           uploaded.expiresAtMs > Int64(Date().timeIntervalSince1970 * 1_000) {
            return true
        }
        do {
            let saved = try await client.putDeviceCheckpoint(request)
            guard activeCloudClient === client, !Task.isCancelled else { return false }
            lastUploadedCheckpoint = (request, saved.expiresAtMs)
            return true
        } catch is CancellationError {
            return false
        } catch DesktopCloudError.notFound {
            guard activeCloudClient === client else { return false }
            deviceCheckpointsSupported = false
            return false
        } catch {
            _ = handleWave2Error(error, for: client)
            return false
        }
    }

    func schedulePassiveSessionCheckpoint(
        _ request: DeviceSessionCheckpointPutRequest,
        debounceSeconds: TimeInterval = 2.0
    ) {
        guard deviceCheckpointsSupported, activeCloudClient != nil else { return }
        checkpointUploadTask?.cancel()
        let delay = max(0, debounceSeconds)
        checkpointUploadTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
            }
            guard let self, !Task.isCancelled else { return }
            _ = await self.uploadPassiveSessionCheckpoint(request)
        }
    }

    nonisolated static func crossDeviceFileReference(name: String, path: String) -> String {
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let mediaRoot = base.appendingPathComponent("AmberMacCrossDeviceMedia", isDirectory: true).resolvingSymlinksInPath()
        let label = IOSCredentialRedactor.redactCredentials(name)
            .components(separatedBy: .newlines).joined(separator: " ")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
        guard file.path.hasPrefix(mediaRoot.path + "/") else { return "📎 \(label)" }
        return "📎 [\(label)](<\(file.absoluteString)>)"
    }

    nonisolated static func persistCrossDeviceMedia(data: Data, mimeType: String, preferredName: String) -> String {
        let sanitized = preferredName
            .split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .last
            .map(String.init)
            .flatMap { $0 == "." || $0 == ".." || $0.isEmpty ? nil : $0 } ?? "cross-device-item"
        let hasExt = !(sanitized as NSString).pathExtension.isEmpty
        let finalName: String
        if hasExt {
            finalName = sanitized
        } else {
            let ext: String
            switch mimeType.lowercased() {
            case let m where m.contains("png"): ext = "png"
            case let m where m.contains("jpeg"), let m where m.contains("jpg"): ext = "jpg"
            case let m where m.contains("webp"): ext = "webp"
            case let m where m.contains("mp4"), let m where m.contains("video"): ext = "mp4"
            case let m where m.contains("pdf"): ext = "pdf"
            case let m where m.contains("wordprocessingml"): ext = "docx"
            case let m where m.contains("plain"): ext = "txt"
            default: ext = "bin"
            }
            finalName = "\(sanitized).\(ext)"
        }
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = baseDir
            .appendingPathComponent("AmberMacCrossDeviceMedia", isDirectory: true)
            .appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        let target = dir.appendingPathComponent(finalName)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: target, options: .atomic)
            return target.path
        } catch {
            return ""
        }
    }
}

// MARK: - macOS SwiftUI Wave 2 Components

struct DesktopCrossDeviceApprovalsBanner: View {
    let store: DesktopCloudSelfStore
    @State private var answerTextById: [String: String] = [:]

    var body: some View {
        if !store.pendingCrossDeviceApprovals.isEmpty {
            VStack(spacing: 8) {
                ForEach(store.pendingCrossDeviceApprovals.prefix(2)) { item in
                    card(item)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
    }

    @ViewBuilder
    private func card(_ item: DesktopPendingApprovalItem) -> some View {
        let busy = store.busyCrossDeviceApprovalIds.contains(item.id)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: item.isAskUser ? "questionmark.circle.fill" : (item.isHighRiskOrL3 ? "exclamationmark.shield.fill" : "checkmark.shield.fill"))
                    .foregroundStyle(item.isHighRiskOrL3 ? Color.orange : DesktopTheme.accent)
                Text(item.isAskUser ? "跨端待你回答" : "跨端待你确认")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(DesktopTheme.ink)
                Spacer()
                if let platform = item.sourcePlatform {
                    Text(CrossDeviceCapabilityDisplay.platformName(platform))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
            }
            Text(DesktopToolHumanDetailFormatter.sanitizeApprovalText(
                item.question ?? item.detail,
                fallbackTitle: DesktopToolHumanDetailFormatter.humanTitle(for: item.toolName, arguments: "{}")
            ))
                .font(.system(size: 11.5))
                .foregroundStyle(DesktopTheme.inkSecondary)
                .lineLimit(2)

            if item.isAskUser {
                HStack(spacing: 6) {
                    if let options = item.options, !options.isEmpty {
                        ForEach(options.prefix(4), id: \.self) { opt in
                            Button(opt) {
                                Task { _ = await store.resolveCrossDeviceApproval(item: item, decision: "answer", answer: opt) }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(busy)
                        }
                    }
                    TextField("输入回复…", text: Binding(
                        get: { answerTextById[item.id] ?? "" },
                        set: { answerTextById[item.id] = $0 }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5))
                    .frame(maxWidth: 220)
                    Button("发送") {
                        let text = (answerTextById[item.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { return }
                        Task {
                            if await store.resolveCrossDeviceApproval(item: item, decision: "answer", answer: text) {
                                answerTextById.removeValue(forKey: item.id)
                            }
                        }
                    }
                    .controlSize(.small)
                    .disabled(busy || (answerTextById[item.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("忽略") {
                        Task { _ = await store.resolveCrossDeviceApproval(item: item, decision: "deny") }
                    }
                    .controlSize(.small)
                    .disabled(busy)
                }
            } else {
                HStack(spacing: 8) {
                    Button("批准") {
                        Task { _ = await store.resolveCrossDeviceApproval(item: item, decision: "approve") }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(busy)
                    Button("拒绝") {
                        Task { _ = await store.resolveCrossDeviceApproval(item: item, decision: "deny") }
                    }
                    .controlSize(.small)
                    .disabled(busy)
                }
            }
        }
        .padding(10)
        .background(DesktopTheme.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(DesktopTheme.hairline, lineWidth: 1)
        )
    }
}

struct DesktopIncomingHandoffBanner: View {
    let store: DesktopCloudSelfStore
    let onAccept: (HandoffItem) -> Void
    var onAcceptCheckpoint: ((DeviceSessionCheckpoint) -> Void)? = nil

    var body: some View {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        if let latest = store.incomingHandoffs.first(where: { $0.expiresAtMs > nowMs }) {
            let continuity = latest.continuity ?? store.unifiedIncomingHandoffs.first(where: { $0.id == latest.id })?.continuity
            continuityCard(
                sourceDeviceName: latest.sourceDeviceName,
                sourcePlatform: latest.sourcePlatform,
                headline: "来自 \(latest.sourceDeviceName) 的接力",
                subtitle: (continuity?.whatJustHappened.isEmpty == false ? continuity?.whatJustHappened : nil) ?? latest.title ?? latest.summary,
                continuity: continuity,
                messageCount: latest.recentMessages.count,
                primaryTitle: "接续",
                onPrimary: { onAccept(latest) },
                onDismiss: { Task { await store.dismissIncomingHandoff(latest) } }
            )
        } else if let checkpoint = store.activeVisiblePeerCheckpoint, let onAcceptCheckpoint {
            continuityCard(
                sourceDeviceName: checkpoint.deviceName,
                sourcePlatform: checkpoint.platform,
                headline: "\(checkpoint.deviceName) 刚刚在做",
                subtitle: (checkpoint.continuity?.whatJustHappened.isEmpty == false ? checkpoint.continuity?.whatJustHappened : nil) ?? checkpoint.title ?? checkpoint.summary,
                continuity: checkpoint.continuity,
                messageCount: checkpoint.recentMessages.count,
                primaryTitle: "接续",
                onPrimary: { onAcceptCheckpoint(checkpoint) },
                onDismiss: { store.dismissPeerSessionCheckpoint(checkpoint) }
            )
        }
    }

    @ViewBuilder
    private func continuityCard(
        sourceDeviceName: String,
        sourcePlatform: String,
        headline: String,
        subtitle: String,
        continuity: HandoffContinuityPacket?,
        messageCount: Int,
        primaryTitle: String,
        onPrimary: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) -> some View {
        let pills = metadataPills(continuity: continuity, messageCount: messageCount)
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(DesktopTheme.accent)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(headline)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                    if !sourcePlatform.isEmpty {
                        Text(CrossDeviceCapabilityDisplay.platformName(sourcePlatform))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(DesktopTheme.paperDeep, in: Capsule())
                    }
                    if let status = continuity?.activeTaskStatus, status != "idle" {
                        Text(status == "waiting_approval" ? "待确认" : "进行中")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(DesktopTheme.accent)
                    }
                }
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .lineLimit(1)
                if !pills.isEmpty {
                    Text(pills.joined(separator: " · "))
                        .font(.system(size: 10.5))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Button(primaryTitle, action: onPrimary)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            Button("忽略", action: onDismiss)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(DesktopTheme.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(DesktopTheme.accent.opacity(0.32), lineWidth: 1)
        )
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    private func metadataPills(continuity: HandoffContinuityPacket?, messageCount: Int) -> [String] {
        var result: [String] = []
        if messageCount > 0 { result.append("\(messageCount) 条对话") }
        if let memories = continuity?.workingMemories.count, memories > 0 { result.append("记忆 \(memories)") }
        if let artifacts = continuity?.artifactRefs.count, artifacts > 0 { result.append("产物 \(artifacts)") }
        if let tools = continuity?.toolSummaries.count, tools > 0 { result.append("工具 \(tools)") }
        if let loops = continuity?.openLoops.count, loops > 0 { result.append("待办 \(loops)") }
        return result
    }
}

struct DesktopRemoteScreenPeekSheet: View {
    let store: DesktopCloudSelfStore
    var targetDeviceId: String? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text(store.remoteScreenPeekDeviceName ?? "远程看屏")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button(store.isPeekingRemoteScreen ? "刷新中…" : CrossDeviceCard.refreshScreenTitle) {
                    Task { _ = await store.requestRemoteScreenSnapshot(deviceId: targetDeviceId) }
                }
                    .buttonStyle(.desktopActionPill)
                    .disabled(store.isPeekingRemoteScreen)
                if let data = store.remoteScreenPeekImageData {
                    Button("发到对话") {
                        let saved = DesktopCloudSelfStore.persistCrossDeviceMedia(
                            data: data,
                            mimeType: "image/jpeg",
                            preferredName: "screen-\((targetDeviceId ?? "remote").prefix(8))"
                        )
                        let card = CrossDeviceCard(
                            kind: .screen,
                            cardId: "screen:\(UUID().uuidString.lowercased())",
                            sourceDeviceId: store.remoteScreenPeekDeviceID ?? targetDeviceId ?? "",
                            sourceDeviceName: store.remoteScreenPeekDeviceName ?? "其他设备",
                            title: "\(store.remoteScreenPeekDeviceName ?? "其他设备") 屏幕画面",
                            status: .done,
                            createdAt: Int64(Date().timeIntervalSince1970 * 1_000),
                            payload: CrossDeviceCardPayload(imageRef: saved)
                        )
                        Task {
                            if await store.activeCrossDeviceCardInserter?(card, nil) == true {
                                store.activeRemoteScreenCardID = card.cardId
                            }
                            dismiss()
                        }
                    }
                    .buttonStyle(.desktopProminent)
                }
                Button("关闭") { dismiss() }
                    .buttonStyle(.desktopActionPill)
            }
            if let data = store.remoteScreenPeekImageData, let image = NSImage(data: data) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 420, maxHeight: 540)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DesktopTheme.hairline))
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "display")
                        .font(.system(size: 28))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                    Text(store.remoteScreenPeekStatus ?? "点击「刷新画面」查看在线设备的屏幕")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .multilineTextAlignment(.center)
                }
                .frame(width: 340, height: 240)
            }
            if let status = store.remoteScreenPeekStatus, store.remoteScreenPeekImageData != nil {
                Text(status)
                    .font(.system(size: 11))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }
        }
        .padding(18)
        .frame(minWidth: 420)
        .task(id: targetDeviceId) {
            _ = await store.requestRemoteScreenSnapshot(deviceId: targetDeviceId)
        }
    }
}

import Foundation
import ImageIO
import Network
import SwiftUI
import UIKit

// MARK: - Wave 2 Locked Wire DTOs (#3 Approvals, #5 Todos, #7 Handoff & Screen Peek)

struct IOSPendingApprovalItem: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var kind: String
    var callId: String? = nil
    var roundtripId: String? = nil
    var originDeviceId: String? = nil
    var originConversationId: String? = nil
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
    var endpointRole: MacGatewayEndpointRole = .cloud
    var pairingDeviceId: String? = nil

    private enum CodingKeys: String, CodingKey {
        case id, kind, callId, roundtripId, originDeviceId, originConversationId, sessionId, conversationId, workItemId, toolCallId, toolName, detail, highRisk, riskLevel, requiresLocalApproval
        case sourceDeviceId, sourcePlatform, question, options, createdAtMs, expiresAtMs
    }

    var displayToolName: String {
        let trimmed = toolName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "跨设备操作" }
        if trimmed == "screen.record" || trimmed == CrossDeviceToolNames.deviceScreenRecord {
            return "录制屏幕"
        }
        if trimmed == "screen.snapshot" || trimmed == CrossDeviceToolNames.deviceScreenSnapshot {
            return "查看屏幕"
        }
        let mapped = CrossDeviceCapabilityDisplay.humanLabel(for: trimmed)
        if mapped != trimmed {
            return mapped
        }
        let friendly = ChatToolStepModel.friendlyToolTitle(trimmed, executed: false)
        if !friendly.hasPrefix("调用 ") {
            return friendly
        }
        return "跨设备操作"
    }

    var displayDetail: String {
        if let question = question?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty {
            return question
        }
        let raw = toolName == "screen.record"
            ? (detail.components(separatedBy: " · ").first ?? detail)
            : detail
        return Self.humanizedApprovalDetail(raw, toolName: toolName)
    }

    var approvalActionSummary: String {
        let value = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        return IOSCredentialRedactor.redactCredentials(value.isEmpty ? displayDetail : value)
    }

    private static func humanizedApprovalDetail(_ raw: String, toolName: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "请求执行一项跨设备操作，请确认是否批准。" }
        if (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")),
           let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["summary", "reason", "task", "message", "command", "path", "url", "title"] {
                if let val = obj[key] as? String, !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return String(val.trimmingCharacters(in: .whitespacesAndNewlines).prefix(220))
                }
            }
            return "请求执行一项跨设备操作，请确认是否批准。"
        }
        let stripped = trimmed
            .replacingOccurrences(of: "\(toolName):", with: "")
            .replacingOccurrences(of: "\(toolName) ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? "请求执行一项跨设备操作，请确认是否批准。" : stripped
    }
    var isAskUser: Bool { kind == "ask_user" }
    var isHighRiskOrL3: Bool { highRisk || riskLevel.uppercased() == "L3" }
    var sourceKey: String { "\(endpointRole.rawValue):\(pairingDeviceId ?? ""):\(id)" }
}

struct IOSPendingApprovalsResponse: Codable, Equatable, Sendable {
    var items: [IOSPendingApprovalItem]
    var serverTimeMs: Int64
}

typealias IOSApprovalResolveRequest = CrossDeviceApprovalResolveRequest
typealias IOSApprovalResolveResponse = CrossDeviceApprovalResolveResponse
typealias IOSSyncTodoItem = CrossDeviceSyncTodoItem
typealias IOSTodoListResponse = CrossDeviceTodoListResponse
typealias IOSTodoBatchRequest = CrossDeviceTodoBatchRequest
typealias IOSTodoBatchResponse = CrossDeviceTodoBatchResponse
typealias IOSRemoteScreenPeekResponse = CrossDeviceRemoteScreenPeekResponse

struct IOSHandoffCreateRequest: Codable, Equatable, Sendable {
    var conversationId: String? = nil
    var workItemId: String? = nil
    var host: String = "cloud"
    var roundtripId: String? = nil
    var autoReturn: Bool = false
    var title: String? = nil
    var summary: String
    var recentMessages: [IOSHandoffRecentMessage]? = nil
    var targetDeviceId: String? = nil
    var targetPlatform: String? = nil
    var continuity: IOSHandoffContinuityPacket? = nil
}

struct IOSHandoffItem: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var deliveryId: String?
    var resultVersion: Int32?
    var scope: String?
    var messageKind: String?
    var phase: String?
    var requiredFeature: String?
    var requiredVersion: Int?
    var kind: String? = nil
    var roundtripId: String? = nil
    var autoReturn: Bool = false
    var conversationId: String? = nil
    var sourceConversationId: String? = nil
    var targetConversationId: String? = nil
    var workItemId: String? = nil
    var host: String = "cloud"
    var title: String? = nil
    var summary: String
    var recentMessages: [IOSHandoffRecentMessage] = []
    var messages: [CrossDeviceHandoffMessage]? = nil
    var pendingTask: String? = nil
    var sourceDeviceId: String
    var sourceDeviceName: String
    var sourcePlatform: String
    var targetDeviceId: String? = nil
    var targetPlatform: String? = nil
    var createdAtMs: Int64
    var expiresAtMs: Int64
    var continuity: IOSHandoffContinuityPacket? = nil
    var endpointRole: MacGatewayEndpointRole = .cloud
    var pairingDeviceId: String? = nil

    private enum CodingKeys: String, CodingKey {
        case deliveryId, resultVersion, scope, messageKind, phase, requiredFeature, requiredVersion
        case id, kind, roundtripId, autoReturn, conversationId, sourceConversationId, targetConversationId, workItemId, host, title, summary
        case recentMessages, messages, pendingTask, sourceDeviceId, sourceDeviceName
        case sourcePlatform, targetDeviceId, targetPlatform, createdAtMs, expiresAtMs, continuity
    }

    init(
        id: String,
        kind: String? = nil,
        roundtripId: String? = nil,
        autoReturn: Bool = false,
        conversationId: String? = nil,
        sourceConversationId: String? = nil,
        targetConversationId: String? = nil,
        workItemId: String? = nil,
        host: String = "cloud",
        title: String? = nil,
        summary: String,
        recentMessages: [IOSHandoffRecentMessage] = [],
        messages: [CrossDeviceHandoffMessage]? = nil,
        pendingTask: String? = nil,
        sourceDeviceId: String,
        sourceDeviceName: String,
        sourcePlatform: String,
        targetDeviceId: String? = nil,
        targetPlatform: String? = nil,
        createdAtMs: Int64,
        expiresAtMs: Int64,
        continuity: IOSHandoffContinuityPacket? = nil,
        endpointRole: MacGatewayEndpointRole = .cloud,
        pairingDeviceId: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.roundtripId = roundtripId
        self.autoReturn = autoReturn
        self.conversationId = conversationId
        self.sourceConversationId = sourceConversationId
        self.targetConversationId = targetConversationId
        self.workItemId = workItemId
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
        self.targetPlatform = targetPlatform
        self.createdAtMs = createdAtMs
        self.expiresAtMs = expiresAtMs
        self.continuity = continuity
        self.endpointRole = endpointRole
        self.pairingDeviceId = pairingDeviceId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        deliveryId = try c.decodeIfPresent(String.self, forKey: .deliveryId)
        resultVersion = try c.decodeIfPresent(Int32.self, forKey: .resultVersion)
        scope = try c.decodeIfPresent(String.self, forKey: .scope)
        messageKind = try c.decodeIfPresent(String.self, forKey: .messageKind)
        phase = try c.decodeIfPresent(String.self, forKey: .phase)
        requiredFeature = try c.decodeIfPresent(String.self, forKey: .requiredFeature)
        requiredVersion = try c.decodeIfPresent(Int.self, forKey: .requiredVersion)
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
        roundtripId = try c.decodeIfPresent(String.self, forKey: .roundtripId)
        autoReturn = try c.decodeIfPresent(Bool.self, forKey: .autoReturn) ?? false
        conversationId = try c.decodeIfPresent(String.self, forKey: .conversationId)
        sourceConversationId = try c.decodeIfPresent(String.self, forKey: .sourceConversationId)
        targetConversationId = try c.decodeIfPresent(String.self, forKey: .targetConversationId)
        workItemId = try c.decodeIfPresent(String.self, forKey: .workItemId)
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? "cloud"
        title = try c.decodeIfPresent(String.self, forKey: .title)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        recentMessages = try c.decodeIfPresent([IOSHandoffRecentMessage].self, forKey: .recentMessages) ?? []
        messages = try c.decodeIfPresent([CrossDeviceHandoffMessage].self, forKey: .messages)
        pendingTask = try c.decodeIfPresent(String.self, forKey: .pendingTask)
        sourceDeviceId = try c.decodeIfPresent(String.self, forKey: .sourceDeviceId) ?? ""
        sourceDeviceName = try c.decodeIfPresent(String.self, forKey: .sourceDeviceName) ?? "另一台设备"
        sourcePlatform = try c.decodeIfPresent(String.self, forKey: .sourcePlatform) ?? ""
        targetDeviceId = try c.decodeIfPresent(String.self, forKey: .targetDeviceId)
        targetPlatform = try c.decodeIfPresent(String.self, forKey: .targetPlatform)
        createdAtMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtMs) ?? Int64(Date().timeIntervalSince1970 * 1_000)
        expiresAtMs = try c.decodeIfPresent(Int64.self, forKey: .expiresAtMs) ?? (createdAtMs + 15 * 60 * 1_000)
        continuity = try c.decodeIfPresent(IOSHandoffContinuityPacket.self, forKey: .continuity)
    }

    var isReturnResult: Bool {
        kind?.lowercased() == "return_result"
    }

    var isUnifiedRoundtripRequest: Bool {
        !isReturnResult && autoReturn
    }

    var resolvedRoundtripKey: String {
        let trimmed = roundtripId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? id : trimmed
    }

    /// §3.2 incoming message extraction priority: last `user` message text -> `pendingTask` -> `summary`.
    var extractedIncomingRoundtripMessage: String {
        if let userText = resolvedMessages.last(where: {
            $0.role.lowercased() == "user" && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        })?.text.trimmingCharacters(in: .whitespacesAndNewlines) {
            return userText
        }
        if let pending = pendingTask?.trimmingCharacters(in: .whitespacesAndNewlines), !pending.isEmpty {
            return pending
        }
        return summary.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when the sender explicitly passed `includeContext: true` (carrying continuity or prior turns).
    var hasExplicitContextPayload: Bool {
        continuity != nil || resolvedMessages.count > 1
    }

    var resolvedMessages: [CrossDeviceHandoffMessage] {
        if let messages, !messages.isEmpty {
            return messages
        }
        return recentMessages.map { CrossDeviceHandoffMessage(role: $0.role, text: $0.text) }
    }

    var resolvedConversationId: String? {
        sourceConversationId ?? conversationId
    }
}

// MARK: - §4.2 Persistent Pending Roundtrip Reply State Machine (Zero DB Migration)

struct IOSPendingRoundtripReply: Codable, Equatable, Sendable {
    enum State: String, Codable, Equatable, Sendable {
        case persisting
        case pendingReply = "pending_reply"
        case replying = "replying"
        case pendingReturn = "pending_return"
        case returned = "returned"
        case failed = "failed"

        var isTerminal: Bool {
            self == .returned || self == .failed
        }
    }

    var roundtripId: String
    var handoffId: String
    var conversationId: String
    var anchorMessageId: String
    var sourceDeviceId: String
    var sourceDeviceName: String
    var sourceConversationId: String
    var endpointRole: MacGatewayEndpointRole = .cloud
    var pairingDeviceId: String
    var state: State
    var replyText: String? = nil
    var replyAttachmentPaths: [String] = []
    var returnAttempts: Int = 0
    var createdAtMs: Int64
    var expiresAtMs: Int64
    var terminalAtMs: Int64? = nil
    var isFailureNotice: Bool? = nil
    var terminalPhase: String?
    var deliveryId: String?
    var continuity: PendingCrossDeviceContinuityContext? = nil
}

final class IOSPendingRoundtripReplyStore: @unchecked Sendable {
    static let shared = IOSPendingRoundtripReplyStore()
    static let terminalRetentionMs: Int64 = 24 * 60 * 60 * 1_000
    private static let storageKey = "crossDevice.pendingRoundtripReplies.v1"

    private let lock = NSLock()
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func normalizedKey(_ roundtripId: String) -> String {
        roundtripId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func currentNowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000)
    }

    private func loadAndPruneLocked(nowMs: Int64) -> [String: IOSPendingRoundtripReply] {
        guard let data = defaults.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode([String: IOSPendingRoundtripReply].self, from: data) else {
            return [:]
        }
        var pruned: [String: IOSPendingRoundtripReply] = [:]
        var changed = false
        for (k, record) in decoded {
            let anchor = record.state.isTerminal
                ? (record.terminalAtMs ?? record.createdAtMs)
                : record.expiresAtMs
            if nowMs - anchor > Self.terminalRetentionMs {
                changed = true
                continue
            }
            pruned[k] = record
        }
        if changed {
            saveLocked(pruned)
        }
        return pruned
    }

    private func saveLocked(_ map: [String: IOSPendingRoundtripReply]) {
        var trimmed = map
        if trimmed.count > 200 {
            let sortedKeys = trimmed.sorted { $0.value.createdAtMs < $1.value.createdAtMs }.map(\.key)
            for key in sortedKeys.prefix(trimmed.count - 200) {
                trimmed.removeValue(forKey: key)
            }
        }
        if let data = try? JSONEncoder().encode(trimmed) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    func record(for roundtripId: String, nowMs: Int64? = nil) -> IOSPendingRoundtripReply? {
        let key = normalizedKey(roundtripId)
        guard !key.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return loadAndPruneLocked(nowMs: nowMs ?? currentNowMs())[key]
    }

    func allRecords(nowMs: Int64? = nil) -> [IOSPendingRoundtripReply] {
        lock.lock()
        defer { lock.unlock() }
        return Array(loadAndPruneLocked(nowMs: nowMs ?? currentNowMs()).values)
            .sorted { $0.createdAtMs < $1.createdAtMs }
    }

    func pendingReplies(nowMs: Int64? = nil) -> [IOSPendingRoundtripReply] {
        let now = nowMs ?? currentNowMs()
        return allRecords(nowMs: now).filter { $0.state == .pendingReply && $0.expiresAtMs > now }
    }

    func pendingReturns(nowMs: Int64? = nil) -> [IOSPendingRoundtripReply] {
        let now = nowMs ?? currentNowMs()
        return allRecords(nowMs: now).filter { $0.state == .pendingReturn && $0.expiresAtMs > now }
    }

    @discardableResult
    func insertIfAbsent(_ record: IOSPendingRoundtripReply, nowMs: Int64? = nil) -> Bool {
        let key = normalizedKey(record.roundtripId)
        guard !key.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        var map = loadAndPruneLocked(nowMs: nowMs ?? currentNowMs())
        if map[key] != nil {
            return false
        }
        map[key] = record
        saveLocked(map)
        return true
    }

    func upsert(_ record: IOSPendingRoundtripReply, nowMs: Int64? = nil) {
        let key = normalizedKey(record.roundtripId)
        guard !key.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var map = loadAndPruneLocked(nowMs: nowMs ?? currentNowMs())
        map[key] = record
        saveLocked(map)
    }

    @discardableResult
    func transition(
        roundtripId: String,
        expectedStates: Set<IOSPendingRoundtripReply.State>? = nil,
        nowMs: Int64? = nil,
        mutate: (inout IOSPendingRoundtripReply) -> Void
    ) -> IOSPendingRoundtripReply? {
        let key = normalizedKey(roundtripId)
        guard !key.isEmpty else { return nil }
        let now = nowMs ?? currentNowMs()
        lock.lock()
        defer { lock.unlock() }
        var map = loadAndPruneLocked(nowMs: now)
        guard var current = map[key] else { return nil }
        if let expectedStates, !expectedStates.contains(current.state) {
            return nil
        }
        mutate(&current)
        if current.state == .pendingReturn { current.continuity = nil }
        if current.state.isTerminal && current.terminalAtMs == nil {
            current.terminalAtMs = now
        }
        map[key] = current
        saveLocked(map)
        return current
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        defaults.removeObject(forKey: Self.storageKey)
    }
}

struct IOSHandoffListResponse: Codable, Equatable, Sendable {
    var items: [IOSHandoffItem]
    var serverTimeMs: Int64
}

struct IOSHandoffDeleteResponse: Codable, Equatable, Sendable {
    var deleted: Bool
    var id: String
}

// MARK: - MacGatewayClient Wave 2 Transport Extensions

extension MacGatewayClient {
    private static func encodeWave2JSON<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private func sendWave2JSON<Response: Decodable>(
        _ method: String,
        _ path: String,
        bodyData: Data? = nil,
        headers: [String: String] = [:],
        slow: Bool = false,
        requestTimeout: TimeInterval? = nil,
        retryAddresses: Bool = true,
        negotiatedDispatch: Bool = false,
        map404: Bool = true,
        forbiddenMessage: String? = nil,
        fallbackError: String? = nil
    ) async throws -> Response {
        let response = try await requestData(method, path, bodyData: bodyData, headers: headers, slow: slow, requestTimeout: requestTimeout, retryAddresses: retryAddresses)
        if negotiatedDispatch, (400..<500).contains(response.status), response.status != 408 {
            throw IOSCollabDispatchRejection(reason: response.status == 404 ? .notFound : Self.mappedHTTPError(from: response))
        }
        switch response.status {
        case 200..<300:
            return try JSONDecoder().decode(Response.self, from: response.data)
        case 401:
            throw MacGatewayError.unauthorized
        case 403 where forbiddenMessage != nil:
            throw MacGatewayError.forbidden(forbiddenMessage!)
        case 404 where map404:
            throw MacGatewayError.notFound
        default:
            let message = fallbackError.map { Self.extractErrorMessage(from: response.data) ?? $0 }
                ?? (Self.extractErrorMessage(from: response.data) ?? response.errorCode ?? "HTTP \(response.status)")
            throw MacGatewayError.server(message)
        }
    }

    func fetchPendingApprovals() async throws -> IOSPendingApprovalsResponse {
        let data = try await sendData("GET", "/v2/approvals/pending")
        return try JSONDecoder().decode(IOSPendingApprovalsResponse.self, from: data)
    }

    func resolveApproval(
        id: String,
        request: IOSApprovalResolveRequest,
        trustContext: MacGatewayDecisionTrustContext = .unverifiedForegroundApp
    ) async throws -> IOSApprovalResolveResponse {
        let encodedId = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        let response = try await requestData(
            "POST",
            "/v2/approvals/\(encodedId)/resolve",
            bodyData: try Self.encodeWave2JSON(request),
            headers: trustContext.httpHeaders,
            slow: false
        )
        switch response.status {
        case 200..<300: return try JSONDecoder().decode(IOSApprovalResolveResponse.self, from: response.data)
        case 401: throw MacGatewayError.unauthorized
        case 403:
            throw Self.mappedHTTPError(from: response)
        case 404: throw MacGatewayError.notFound
        default: throw MacGatewayError.server(macGatewayL("暂时无法提交确认，请重试"))
        }
    }

    func fetchSyncedTodos(since: Int64 = 0) async throws -> IOSTodoListResponse {
        let data = try await sendData("GET", "/v2/todos?since=\(max(0, since))")
        return try JSONDecoder().decode(IOSTodoListResponse.self, from: data)
    }

    func pushSyncedTodosBatch(_ items: [IOSSyncTodoItem]) async throws -> IOSTodoBatchResponse {
        try await sendWave2JSON(
            "POST",
            "/v2/todos/batch",
            bodyData: try Self.encodeWave2JSON(IOSTodoBatchRequest(items: items)),
            map404: false
        )
    }

    func createHandoff(_ request: IOSHandoffCreateRequest) async throws -> IOSHandoffItem {
        try await sendWave2JSON(
            "POST",
            "/v2/handoff",
            bodyData: try Self.encodeWave2JSON(request),
            fallbackError: "暂时无法发起对话接力，请稍后重试"
        )
    }

    func createUnifiedHandoff(_ request: CrossDeviceHandoffCreateRequest,
                              delivery: IOSCollabDelivery? = nil, returningDeliveryID: String? = nil) async throws -> IOSHandoffItem {
        let data: Data
        if let id = returningDeliveryID, let task = request.roundtripId, request.kind == "return_result" {
            // Send only fields the executor can verify. Keep the business ID stable across retries.
            var fields = try JSONDecoder().decode([String: CrossDeviceJSONValue].self, from: Self.encodeWave2JSON(request))
            fields["taskId"] = .string(task)
            fields["eventId"] = .string("return:" + id)
            fields["deliveryId"] = .string(id)
            fields["messageKind"] = .string("raw_result")
            data = try Self.encodeWave2JSON(fields)
        } else {
            data = try delivery?.encoding(request) ?? Self.encodeWave2JSON(request)
        }
        return try await sendWave2JSON(
            "POST",
            "/v2/handoff",
            bodyData: data,
            headers: delivery == nil && returningDeliveryID == nil ? [:] : IOSCollabDelivery.headers,
            negotiatedDispatch: delivery != nil,
            fallbackError: "暂时无法发起对话接力，请稍后重试"
        )
    }

    func fetchLatestHandoffs(since: Int64 = 0) async throws -> IOSHandoffListResponse {
        try await sendWave2JSON(
            "GET",
            "/v2/handoff/latest?since=\(max(0, since))",
            headers: supportsCollabDelivery ? IOSCollabDelivery.headers : [:],
            fallbackError: "暂时无法获取接力记录，请重试"
        )
    }

    func deleteHandoff(id: String) async throws -> IOSHandoffDeleteResponse {
        let encodedId = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        let data = try await sendData("DELETE", "/v2/handoff/\(encodedId)")
        return try JSONDecoder().decode(IOSHandoffDeleteResponse.self, from: data)
    }

    func requestRemoteScreenPeek(
        deviceId: String? = nil,
        maxEdgePx: Int = 1280,
        uploadToRelay: Bool = true
    ) async throws -> IOSRemoteScreenPeekResponse {
        var payload: [String: Any] = ["maxEdgePx": maxEdgePx, "uploadToRelay": uploadToRelay]
        if let deviceId, !deviceId.isEmpty { payload["deviceId"] = deviceId }
        return try await sendWave2JSON(
            "POST",
            "/v2/devices/screen-peek",
            bodyData: try JSONSerialization.data(withJSONObject: payload),
            slow: true,
            fallbackError: "暂时无法获取屏幕画面，请重试"
        )
    }

    /// §2.1 Client-initiated cross-device tool call.
    func invokeDeviceCall(
        targetDeviceId: String,
        request: CrossDeviceCallRequest,
        delivery: IOSCollabDelivery? = nil
    ) async throws -> CrossDeviceCallResponse {
        let encodedDeviceId = targetDeviceId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? targetDeviceId
        return try await sendWave2JSON(
            "POST",
            "/v2/devices/\(encodedDeviceId)/calls",
            bodyData: try delivery?.encoding(request) ?? Self.encodeWave2JSON(request),
            headers: delivery == nil ? [:] : IOSCollabDelivery.headers,
            slow: true,
            // Allow the full 25s long poll plus delivery of the pending receipt.
            requestTimeout: request.tool == IOSWatchVideo.rpc ? 30 : nil,
            retryAddresses: request.tool != IOSWatchVideo.rpc,
            negotiatedDispatch: delivery != nil,
            fallbackError: "暂时无法调用目标设备，请重试"
        )
    }

    func fetchActiveCrossDeviceTasks() async throws -> IOSActiveCrossDeviceTasks {
        try await sendWave2JSON("GET", "/v2/cross-device/tasks/active",
                                headers: supportsCollabDelivery ? IOSCollabDelivery.headers : [:])
    }

    /// A completed call can win the race with Stop. Never retry or replace its result.
    @discardableResult
    func cancelVideoCall(callId: String) async throws -> Bool {
        guard !callId.isEmpty, let id = callId.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { throw MacGatewayError.invalidResponse }
        let response = try await requestData("POST", "/v2/devices/calls/\(id)/cancel", retryAddresses: false)
        if response.status == 409 { return false }
        guard response.status == 200 else { throw Self.mappedHTTPError(from: response) }
        let reply = try JSONDecoder().decode(CrossDeviceCallResponse.self, from: response.data)
        guard reply.callId == callId, reply.isCallCancelled else { throw MacGatewayError.invalidResponse }
        return true
    }

    /// §2.1 Poll client-initiated cross-device tool call status.
    func fetchDeviceCall(callId: String) async throws -> CrossDeviceCallResponse {
        let encodedCallId = callId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? callId
        return try await sendWave2JSON(
            "GET",
            "/v2/devices/calls/\(encodedCallId)",
            fallbackError: "暂时无法查询调用进度，请重试"
        )
    }

    /// §2.4 Aggregated cross-device inbox polled every 10s while chat is in foreground.
    func fetchCrossDeviceInbox(
        since: Int64
    ) async throws -> CrossDeviceInboxResponse<IOSPendingApprovalItem, IOSHandoffItem, IOSRelayItemMetadata> {
        try await sendWave2JSON(
            "GET",
            "/v2/cross-device/inbox?since=\(max(0, since))",
            headers: supportsCollabDelivery ? IOSCollabDelivery.headers : [:],
            fallbackError: "暂时无法刷新跨设备消息，请重试"
        )
    }
}

// MARK: - Lightweight Network Type Probe

final class IOSNetworkTypeProbe: @unchecked Sendable {
    static let shared = IOSNetworkTypeProbe()
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "app.amber.ios.networkProbe")
    private let lock = NSLock()
    private var currentType: String = "wifi"

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let detected: String
            if path.status != .satisfied {
                detected = "offline"
            } else if path.usesInterfaceType(.wifi) {
                detected = "wifi"
            } else if path.usesInterfaceType(.cellular) {
                detected = "cellular"
            } else if path.usesInterfaceType(.wiredEthernet) {
                detected = "ethernet"
            } else {
                detected = "wifi"
            }
            self?.lock.lock()
            self?.currentType = detected
            self?.lock.unlock()
        }
        monitor.start(queue: queue)
    }

    func snapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        return currentType
    }
}

// MARK: - MacGatewayStore Wave 2 Behaviors (#3, #5, #7)

struct CrossDeviceApprovalResolutionResult: Equatable, Sendable {
    let resolved: Bool
    let errorMessage: String?
    let ignoredAsDuplicate: Bool

    init(resolved: Bool, errorMessage: String? = nil, ignoredAsDuplicate: Bool = false) {
        self.resolved = resolved
        self.errorMessage = errorMessage
        self.ignoredAsDuplicate = ignoredAsDuplicate
    }
}

@MainActor
final class CrossDeviceRefreshSingleFlight {
    enum Operation: Hashable {
        case approvals
        case handoffs
        case checkpoints
        case relayInbox
        case roundtrips(ObjectIdentifier)
    }

    static let shared = CrossDeviceRefreshSingleFlight()
    static let defaultCooldownSeconds: TimeInterval = 3.0

    var cooldownSeconds: TimeInterval = CrossDeviceRefreshSingleFlight.defaultCooldownSeconds
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    private final class StoreState {
        weak var store: MacGatewayStore?
        var clientID: ObjectIdentifier?
        var lastCompletedAt: [Operation: TimeInterval] = [:]
        var inFlightVoid: [Operation: Task<Bool, Never>] = [:]
        var inFlightHandoffs: (task: Task<(succeeded: Bool, changed: Bool), Never>, allowAutoReply: Bool)?
        var lastHandoffAllowedAutoReply = false

        init(store: MacGatewayStore, clientID: ObjectIdentifier?) {
            self.store = store
            self.clientID = clientID
        }

        func reset(clientID: ObjectIdentifier?) {
            self.clientID = clientID
            lastCompletedAt.removeAll()
            inFlightVoid.removeAll()
            inFlightHandoffs = nil
            lastHandoffAllowedAutoReply = false
        }
    }

    private var statesByStoreID: [ObjectIdentifier: StoreState] = [:]

    private func state(for store: MacGatewayStore) -> StoreState {
        if statesByStoreID.count > 16 {
            statesByStoreID = statesByStoreID.filter { $0.value.store != nil }
        }
        let storeID = ObjectIdentifier(store)
        let currentClientID = store.client.map(ObjectIdentifier.init)
        if let existing = statesByStoreID[storeID] {
            if existing.store !== store || existing.clientID != currentClientID {
                existing.store = store
                existing.reset(clientID: currentClientID)
            }
            return existing
        }
        let created = StoreState(store: store, clientID: currentClientID)
        statesByStoreID[storeID] = created
        return created
    }

    func reset(for store: MacGatewayStore? = nil) {
        if let store {
            statesByStoreID.removeValue(forKey: ObjectIdentifier(store))
        } else {
            statesByStoreID.removeAll()
        }
    }

    func recordExternalCompletion(
        _ op: Operation,
        for store: MacGatewayStore,
        allowedAutoReply: Bool = true
    ) {
        let storeState = state(for: store)
        storeState.lastCompletedAt[op] = clock()
        if op == .handoffs {
            storeState.lastHandoffAllowedAutoReply = storeState.lastHandoffAllowedAutoReply || allowedAutoReply
        }
    }

    func hasRecentCompletion(_ op: Operation, for store: MacGatewayStore) -> Bool {
        let storeState = state(for: store)
        if op == .handoffs, storeState.inFlightHandoffs != nil {
            return true
        }
        if storeState.inFlightVoid[op] != nil {
            return true
        }
        guard let last = storeState.lastCompletedAt[op] else { return false }
        return clock() - last < cooldownSeconds
    }

    func runVoid(
        _ op: Operation,
        for store: MacGatewayStore,
        force: Bool,
        work: @escaping @MainActor () async -> Bool
    ) async {
        let storeState = state(for: store)
        let expectedClientID = storeState.clientID
        if !force {
            if let existing = storeState.inFlightVoid[op] {
                _ = await existing.value
                return
            }
            if let last = storeState.lastCompletedAt[op],
               clock() - last < cooldownSeconds {
                return
            }
        }
        if force { storeState.inFlightVoid[op]?.cancel() }
        let task = Task<Bool, Never> { @MainActor in
            guard !Task.isCancelled else { return false }
            return await work()
        }
        storeState.inFlightVoid[op] = task
        let succeeded = await task.value
        let currentState = state(for: store)
        guard currentState.inFlightVoid[op] == task else { return }
        currentState.inFlightVoid.removeValue(forKey: op)
        if succeeded && currentState.clientID == expectedClientID {
            currentState.lastCompletedAt[op] = clock()
        }
    }

    func runHandoffs(
        for store: MacGatewayStore,
        allowAutoReply: Bool,
        force: Bool,
        work: @escaping @MainActor () async -> (succeeded: Bool, changed: Bool),
        onSkippedNetwork: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        let storeState = state(for: store)
        let expectedClientID = storeState.clientID
        if !force {
            if let existing = storeState.inFlightHandoffs {
                let result = await existing.task.value
                if allowAutoReply && !existing.allowAutoReply {
                    let accepted = await onSkippedNetwork()
                    return result.changed || accepted
                }
                return result.changed
            }
            if let last = storeState.lastCompletedAt[.handoffs],
               clock() - last < cooldownSeconds {
                let accepted = await onSkippedNetwork()
                if allowAutoReply {
                    storeState.lastHandoffAllowedAutoReply = true
                }
                return accepted
            }
        }
        if force { storeState.inFlightHandoffs?.task.cancel() }
        let task = Task<(succeeded: Bool, changed: Bool), Never> { @MainActor in
            guard !Task.isCancelled else { return (false, false) }
            return await work()
        }
        storeState.inFlightHandoffs = (task: task, allowAutoReply: allowAutoReply)
        let result = await task.value
        let currentState = state(for: store)
        guard currentState.inFlightHandoffs?.task == task else { return result.changed }
        currentState.inFlightHandoffs = nil
        if result.succeeded && currentState.clientID == expectedClientID {
            currentState.lastCompletedAt[.handoffs] = clock()
            currentState.lastHandoffAllowedAutoReply = allowAutoReply
        }
        return result.changed
    }
}

extension CrossDeviceInboxCallReceipt {
    var returnsOnlyToTool: Bool { originToolOnly == true || tool == IOSWatchVideo.rpc }
}

extension MacGatewayStore {
    static let shareLiveDevicePresenceKey = "macGateway.deviceContext.shareLivePresence.v1"

    /// Combined pending approvals from Cloud and Mac slots.
    var allPendingCrossDeviceApprovals: [IOSPendingApprovalItem] {
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        return (pendingCrossDeviceApprovals + (macSlot?.pendingCrossDeviceApprovals ?? []))
            .filter { ($0.expiresAtMs ?? .max) > now }.sorted { $0.createdAtMs > $1.createdAtMs }
    }

    func crossDeviceApprovalError(for item: IOSPendingApprovalItem) -> String? {
        if item.endpointRole != endpointRole, let owner = macSlot, owner.endpointRole == item.endpointRole {
            return owner.crossDeviceApprovalErrorsBySourceKey[item.sourceKey]
        }
        return crossDeviceApprovalErrorsBySourceKey[item.sourceKey]
    }

    /// Combined incoming conversation handoffs from Cloud and Mac slots.
    var allIncomingHandoffs: [IOSHandoffItem] {
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        return (incomingHandoffs + (macSlot?.incomingHandoffs ?? []))
            .filter { $0.expiresAtMs > now }.sorted { $0.createdAtMs > $1.createdAtMs }
    }

    func refreshPendingCrossDeviceApprovals(force: Bool = false) async {
        guard !Task.isCancelled, client != nil, connection != nil else { return }
        await CrossDeviceRefreshSingleFlight.shared.runVoid(.approvals, for: self, force: force) { [weak self] in
            guard let self, !Task.isCancelled, let client = self.client, let connection = self.connection else {
                return false
            }
            self.approvalRefreshGeneration += 1
            let generation = self.approvalRefreshGeneration
            do {
                let response = try await client.fetchPendingApprovals()
                guard !Task.isCancelled, self.client === client, self.approvalRefreshGeneration == generation else {
                    return false
                }
                self.pendingCrossDeviceApprovals = response.items.map { item in
                    var scoped = item
                    scoped.endpointRole = self.endpointRole
                    scoped.pairingDeviceId = connection.deviceId
                    return scoped
                }
                return true
            } catch {
                _ = self.forgetIfRevoked(error, for: client)
                return false
            }
        }
    }

    @discardableResult
    func resolveCrossDeviceApproval(
        item: IOSPendingApprovalItem,
        decision: String,
        answer: String? = nil,
        reason: String? = nil,
        allowBiometricPrompt: Bool = true,
        targetConversationId: String? = nil
    ) async -> Bool {
        await resolveCrossDeviceApprovalDetailed(
            item: item,
            decision: decision,
            answer: answer,
            reason: reason,
            allowBiometricPrompt: allowBiometricPrompt,
            targetConversationId: targetConversationId
        ).resolved
    }

    @discardableResult
    func resolveCrossDeviceApprovalDetailed(
        item: IOSPendingApprovalItem,
        decision: String,
        answer: String? = nil,
        reason: String? = nil,
        allowBiometricPrompt: Bool = true,
        targetConversationId: String? = nil,
        taskID: String? = nil
    ) async -> CrossDeviceApprovalResolutionResult {
        func fail(_ message: String) -> CrossDeviceApprovalResolutionResult {
            let localizedMessage = localized(message)
            notice = Notice(text: localizedMessage, isError: true)
            if isStillPending(), crossDeviceApprovalErrorsBySourceKey[item.sourceKey] != localizedMessage {
                crossDeviceApprovalErrorsBySourceKey[item.sourceKey] = localizedMessage
            }
            return CrossDeviceApprovalResolutionResult(resolved: false, errorMessage: localizedMessage)
        }

        if item.endpointRole != endpointRole {
            guard taskID == nil, let owner = macSlot, owner.endpointRole == item.endpointRole else {
                return fail("当前未连接到对应设备，无法提交审批")
            }
            return await owner.resolveCrossDeviceApprovalDetailed(
                item: item,
                decision: decision,
                answer: answer,
                reason: reason,
                allowBiometricPrompt: allowBiometricPrompt,
                targetConversationId: targetConversationId
            )
        }
        guard let client, let connection, connection.deviceId == item.pairingDeviceId else {
            return fail("当前设备连接已断开，请检查跨端连接后重试")
        }
        func isStillPending() -> Bool {
            if let taskID {
                guard let task = crossDeviceTasks[taskID], taskApproval(task) == item else { return false }
            }
            let now = Int64(Date().timeIntervalSince1970 * 1_000)
            return pendingCrossDeviceApprovals.contains { pending in
                guard (pending.expiresAtMs ?? .max) > now else { return false }
                var comparable = pending
                // The event envelope can supply a conversation ID absent from the polls.
                if comparable.conversationId == nil || item.conversationId == nil {
                    comparable.conversationId = item.conversationId
                }
                return comparable == item
            }
        }
        guard isStillPending() else {
            return fail("该确认已失效或已在其他端处理")
        }
        guard !busyCrossDeviceApprovalIds.contains(item.id) else {
            return CrossDeviceApprovalResolutionResult(resolved: false, errorMessage: nil, ignoredAsDuplicate: true)
        }
        if crossDeviceApprovalErrorsBySourceKey[item.sourceKey] != nil {
            crossDeviceApprovalErrorsBySourceKey.removeValue(forKey: item.sourceKey)
        }
        busyCrossDeviceApprovalIds.insert(item.id)
        defer { if self.client === client { busyCrossDeviceApprovalIds.remove(item.id) } }

        var biometricVerified = false
        // Phase 2 D6: Mac L3 (`requiresLocalApproval`) and high-risk approvals can be remotely approved
        // when paired native App + foreground unlocked + biometric verification all hold.
        if decision == "approve" && (taskID != nil || item.isHighRiskOrL3 || item.requiresLocalApproval) {
            let verification = await performSerializedBiometricForegroundVerification(
                reason: localized("允许 \(approvalTarget(for: item)) 执行「\(item.displayToolName)」吗？\(item.approvalActionSummary.prefix(100))"),
                allowBiometricPrompt: allowBiometricPrompt,
                beforePrompt: {
                    self.client === client && isStillPending() && !Task.isCancelled
                }
            )
            guard self.client === client else {
                return CrossDeviceApprovalResolutionResult(resolved: false, errorMessage: localized("当前设备连接已变化，请重试"))
            }
            switch verification {
            case .verified:
                biometricVerified = true
            case .requiresForeground:
                return fail("高风险审批需在前台完成面容或触控 ID 验证")
            case .biometricFailed:
                return fail("未通过生物识别验证，已取消批准")
            case .foregroundNotRestored:
                return fail("请回到 App 前台重新验证")
            case .preconditionFailed:
                return fail("该确认已失效或连接已变化，请重试")
            }
        }

        guard self.client === client,
              isStillPending(),
              !Task.isCancelled else {
            return fail("该确认已失效或连接已变化，请重试")
        }
        let trustContext: MacGatewayDecisionTrustContext = biometricVerified ? .verifiedForegroundApp() : .unverifiedForegroundApp
        let req = IOSApprovalResolveRequest(
            decision: decision,
            answer: answer,
            reason: reason,
            actorDeviceId: connection.deviceId,
            actorPlatform: "ios",
            trustedForeground: trustContext.trustedForeground,
            biometricVerified: trustContext.biometricVerified
        )
        let expectedStatus = switch decision {
        case "approve": "approved"
        case "deny": "denied"
        case "answer": "answered"
        default: ""
        }
        let conversationId = approvalOwner(item) ?? targetConversationId
        do {
            let res = try await client.resolveApproval(
                id: item.id,
                request: req,
                trustContext: trustContext
            )
            guard self.client === client else {
                return CrossDeviceApprovalResolutionResult(resolved: false, errorMessage: localized("当前设备连接已变化，请重试"))
            }
            guard res.resolved, res.id == item.id else {
                return fail("审批响应无法确认，请刷新后重试")
            }
            let cardStatus: CrossDeviceCard.Status
            let resolvedStatus = res.status == "rejected" ? "denied" : res.status
            switch resolvedStatus {
            case "approved", "answered": cardStatus = .done
            case "denied": cardStatus = .failed
            case "expired": cardStatus = .expired
            case "already_resolved":
                approvalRefreshGeneration += 1
                pendingCrossDeviceApprovals.removeAll { $0.id == item.id }
                return fail("该确认已在其他端处理")
            default:
                return fail("审批响应无法确认，请刷新后重试")
            }
            approvalRefreshGeneration += 1
            recordTaskDecision(resolvedStatus, item: item)
            pendingCrossDeviceApprovals.removeAll { $0.id == item.id }
            await activeCrossDeviceCardStatusUpdater?("approval:\(item.id)", cardStatus, conversationId)
            guard self.client === client else {
                return CrossDeviceApprovalResolutionResult(resolved: false, errorMessage: localized("当前设备连接已变化，请重试"))
            }
            guard resolvedStatus == expectedStatus else {
                return fail("该确认已失效或已在其他端处理")
            }
            let feedback: String
            switch resolvedStatus {
            case "approved": feedback = localized("已跨端批准「\(item.displayToolName)」")
            case "denied": feedback = localized("已拒绝「\(item.displayToolName)」")
            case "answered": feedback = localized("已提交回复")
            default: feedback = localized("该确认已在其他端处理")
            }
            notice = Notice(text: feedback, isError: false)
            return CrossDeviceApprovalResolutionResult(resolved: true)
        } catch {
            guard self.client === client else {
                return CrossDeviceApprovalResolutionResult(resolved: false, errorMessage: localized("当前设备连接已变化，请重试"))
            }
            if !forgetIfRevoked(error, for: client) {
                if case MacGatewayError.notFound = error {
                    approvalRefreshGeneration += 1
                    pendingCrossDeviceApprovals.removeAll { $0.id == item.id }
                    await activeCrossDeviceCardStatusUpdater?("approval:\(item.id)", .expired, conversationId)
                    guard self.client === client else {
                        return CrossDeviceApprovalResolutionResult(resolved: false, errorMessage: localized("当前设备连接已变化，请重试"))
                    }
                    return fail("审批项不存在或已过期")
                } else {
                    return fail(error.localizedDescription)
                }
            }
            return CrossDeviceApprovalResolutionResult(resolved: false, errorMessage: localized("当前设备连接已断开，请重新配对后重试"))
        }
    }

    func syncCloudTodos(todoStore: PersonalTodoStore = .shared) async -> Bool {
        guard endpointRole == .cloud, let client, let connection else { return false }
        if let todoSyncTask { return await todoSyncTask.value }
        let operation = Task { @MainActor in
            defer { if self.client === client { todoSyncTask = nil } }
            do {
                let remote = try await client.fetchSyncedTodos()
                guard self.client === client else { return false }
                let known = Dictionary(remote.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                var synced = remote.items
                let changes = todoStore.exportSyncItems(deviceId: connection.deviceId).filter { item in
                    guard let current = known[item.id] else { return true }
                    let localTime = max(item.updatedAtMs, item.deletedAtMs ?? 0)
                    let remoteTime = max(current.updatedAtMs, current.deletedAtMs ?? 0)
                    return localTime > remoteTime
                        || (localTime == remoteTime && item.deletedAtMs != nil && current.deletedAtMs == nil)
                        || (localTime == remoteTime && item.dueAtMs != current.dueAtMs && item.dueAtMs != nil)
                        || (localTime == remoteTime && item.remindAtMs != current.remindAtMs && item.remindAtMs != nil)
                }
                for offset in stride(from: 0, to: changes.count, by: 40) {
                    let batch = Array(changes[offset..<min(offset + 40, changes.count)])
                    let result = try await client.pushSyncedTodosBatch(batch)
                    guard self.client === client else { return false }
                    synced = result.items
                }
                try todoStore.mergeSyncedItems(synced)
                return true
            } catch {
                _ = forgetIfRevoked(error, for: client)
                return false
            }
        }
        todoSyncTask = operation
        return await operation.value
    }

    func syncAllCrossDeviceData(todoStore: PersonalTodoStore = .shared) async {
        guard endpointRole == .cloud, let client, !isSyncingUnifiedData else { return }
        isSyncingUnifiedData = true
        defer { isSyncingUnifiedData = false }

        let todosOK = await syncCloudTodos(todoStore: todoStore)
        guard self.client === client else { return }
        let memoryEnabled = isCloudMemorySyncEnabled || cloudFullMemorySyncEnabled
        if memoryEnabled { await syncCloudMemoryIfNeeded(trigger: .manualRefresh, observedRev: nil) }
        guard self.client === client else { return }
        await boundRuleStore.syncFromGateway(syncClient: client, accept: { self.client === client })
        guard self.client === client else { return }
        await reconcileCloudSoul(trigger: .manualRefresh, soulStore: boundSoulStore ?? .shared)
        guard self.client === client else { return }

        var pending: [String] = []
        if !todosOK { pending.append(localized("待办")) }
        if memoryEnabled && IOSCloudMemorySyncCoordinator.forStore(self).lastSyncError != nil { pending.append(localized("记忆")) }
        if boundRuleStore.lastSyncError != nil || boundRuleStore.isCloudRulesUnsupported || boundRuleStore.isSyncing {
            pending.append(localized("规则"))
        }
        if crossDeviceSoulSyncError != nil { pending.append(localized("人设")) }
        lastUnifiedSyncAt = Date()
        let synced = memoryEnabled ? localized("待办、记忆、规则与人设已同步") : localized("待办、规则与人设已同步，记忆同步已关闭")
        let summary = pending.isEmpty ? synced : localized("以下内容暂未同步：\(pending.joined(separator: "、"))")
        lastUnifiedSyncSummary = summary
        notice = Notice(text: summary, isError: !pending.isEmpty)
    }

    @discardableResult
    func refreshIncomingHandoffs(allowAutoReply: Bool = true, force: Bool = false) async -> Bool {
        guard !Task.isCancelled, client != nil, connection != nil else { return false }
        return await CrossDeviceRefreshSingleFlight.shared.runHandoffs(
            for: self,
            allowAutoReply: allowAutoReply,
            force: force,
            work: { [weak self] in
                guard let self, !Task.isCancelled, let client = self.client, let connection = self.connection else {
                    return (false, false)
                }
                self.handoffRefreshGeneration += 1
                let generation = self.handoffRefreshGeneration
                do {
                    let list = try await client.fetchLatestHandoffs(since: 0)
                    guard !Task.isCancelled, self.client === client, self.handoffRefreshGeneration == generation else {
                        return (false, false)
                    }
                    let scoped = list.items.map { item in
                        var item = item
                        item.endpointRole = self.endpointRole
                        item.pairingDeviceId = connection.deviceId
                        return item
                    }
                    let previous = self.incomingHandoffs
                    self.incomingHandoffs = scoped.filter { !$0.isReturnResult }
                    var appliedResult = false
                    for item in scoped.filter(\.isReturnResult).sorted(by: { $0.createdAtMs < $1.createdAtMs }) {
                        guard self.client === client, !Task.isCancelled else { return (false, appliedResult) }
                        if await self.receiveReturnResultHandoff(item) { appliedResult = true }
                    }
                    let accepted = await self.processAutoAcceptIncomingHandoffsIfNeeded(allowAutoReply: allowAutoReply)
                    return (true, appliedResult || accepted || self.incomingHandoffs != previous)
                } catch {
                    _ = self.forgetIfRevoked(error, for: client)
                    return (false, false)
                }
            },
            onSkippedNetwork: { [weak self] in
                guard let self, !Task.isCancelled, !self.incomingHandoffs.isEmpty else { return false }
                return await self.processAutoAcceptIncomingHandoffsIfNeeded(allowAutoReply: allowAutoReply)
            }
        )
    }

    /// Automatically accepts incoming explicit handoffs and unified roundtrip messages directly into
    /// the active conversation without requiring manual refresh or tap (strict Persist-Before-Ack).
    @discardableResult
    func processAutoAcceptIncomingHandoffsIfNeeded(
        allowAutoReply: Bool = true,
        roundtripStore: IOSPendingRoundtripReplyStore = .shared
    ) async -> Bool {
        let shouldReply = allowAutoReply && isApplicationForeground()
        var accepted = false
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let candidates = incomingHandoffs
            .filter { !$0.isReturnResult && $0.expiresAtMs > nowMs }
            .sorted { $0.createdAtMs < $1.createdAtMs }
        for item in candidates {
            guard !Task.isCancelled else { return accepted }
            guard item.supportedDelivery else { retainUnsupported(item, id: item.id); continue }
            guard item.permitsIntake, autoAcceptingHandoffIds.insert(item.id).inserted else { continue }
            defer { autoAcceptingHandoffIds.remove(item.id) }

            if item.isUnifiedRoundtripRequest {
                let key = item.resolvedRoundtripKey
                if let existing = roundtripStore.record(for: key, nowMs: nowMs),
                   existing.state != .persisting {
                    guard connection?.deviceId == item.pairingDeviceId else { continue }
                    _ = await dismissIncomingHandoff(item)
                    switch existing.state {
                    case .pendingReply where shouldReply && isApplicationForeground():
                        await activePendingRoundtripResumer?()
                    case .pendingReturn:
                        _ = await sendRoundtripReturnResult(for: existing, retryDelaysSeconds: [], roundtripStore: roundtripStore)
                    case .persisting, .pendingReply, .replying, .returned, .failed:
                        break
                    }
                    continue
                }
                if let ingestor = activeRoundtripMessageIngestor {
                    guard await ingestor(item, false) else { continue }
                    accepted = true
                    guard connection?.deviceId == item.pairingDeviceId else { continue }
                    _ = await dismissIncomingHandoff(item)
                    if shouldReply && isApplicationForeground() {
                        await activePendingRoundtripResumer?()
                    }
                }
                continue
            }

            guard let acceptor = activeIncomingHandoffAutoAcceptor else { continue }
            if !CrossDeviceInboxCardHistory.hasAcceptedHandoff(item.id, defaults: defaults, deviceId: item.pairingDeviceId) {
                guard await acceptor(item) else { continue }
                accepted = true
                guard connection?.deviceId == item.pairingDeviceId else { continue }
                CrossDeviceInboxCardHistory.recordAcceptedHandoff(
                    item.id, expiresAtMs: item.expiresAtMs, defaults: defaults, deviceId: item.pairingDeviceId
                )
            }
            _ = await dismissIncomingHandoff(item)
        }
        return accepted
    }

    /// §3.2 Direction 2 & §4.2: Automatically returns B-side final reply (or human-readable failure/cancel note)
    /// back to A's origin conversation via `POST /v2/handoff(kind="return_result", autoReturn=false)` with
    /// exponential backoff retries (`2s / 6s / 15s`).
    @discardableResult
    func sendRoundtripReturnResult(
        for record: IOSPendingRoundtripReply,
        retryDelaysSeconds: [Double] = [2, 6, 15],
        roundtripStore: IOSPendingRoundtripReplyStore = .shared,
        clientOverride: MacGatewayClient? = nil
    ) async -> Bool {
        let key = record.roundtripId.trimmingCharacters(in: .whitespacesAndNewlines)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        guard let record = roundtripStore.record(for: key, nowMs: nowMs),
              record.state == .pendingReturn, record.expiresAtMs > nowMs else { return false }
        let targetSlot = slot(for: record.endpointRole)
        guard let activeClient = clientOverride ?? targetSlot.client,
              clientOverride != nil || targetSlot.connection?.deviceId == record.pairingDeviceId,
              targetSlot.roundtripReturnRetriesInFlight.insert(key).inserted else { return false }
        defer { targetSlot.roundtripReturnRetriesInFlight.remove(key) }

        let targetDeviceId = record.sourceDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetConversationId = record.sourceConversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetDeviceId.isEmpty, !targetConversationId.isEmpty else {
            roundtripStore.transition(roundtripId: key) { $0.state = .failed }
            return false
        }

        let rawReply = (record.replyText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveReply = rawReply.isEmpty ? "已完成处理。" : rawReply
        let maxChunkChars = 4_000
        var textChunks: [String] = []
        var cursor = effectiveReply.startIndex
        while cursor < effectiveReply.endIndex {
            let end = effectiveReply.index(cursor, offsetBy: maxChunkChars, limitedBy: effectiveReply.endIndex) ?? effectiveReply.endIndex
            textChunks.append(String(effectiveReply[cursor..<end]))
            cursor = end
        }
        if textChunks.isEmpty { textChunks = [effectiveReply] }

        // Best-effort upload of non-process-screenshot reply attachments (max 4, <= 8 MiB each).
        var uploadedAttachments: [CrossDeviceHandoffAttachment] = []
        for path in record.replyAttachmentPaths.prefix(4) {
            guard !Task.isCancelled,
                  clientOverride != nil || targetSlot.client === activeClient else { return false }
            let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPath.isEmpty else { continue }
            let url = URL(fileURLWithPath: trimmedPath)
            guard let data = try? Data(contentsOf: url),
                  !data.isEmpty,
                  data.count <= MacGatewayClient.relayMaxDecodedBytes - CrossDeviceRoundtripAttachment.relayText.utf8.count else { continue }
            let filename = url.lastPathComponent.isEmpty ? "attachment" : url.lastPathComponent
            let mimeType = IOSRelayToolService.mimeTypeForFilename(filename)
            let kind = mimeType.lowercased().hasPrefix("image/") ? "image" : "file"
            if let meta = try? await activeClient.createRelayItem(
                IOSRelayItemCreateRequest(
                    kind: kind,
                    targetDeviceId: targetDeviceId,
                    mimeType: mimeType,
                    filename: filename,
                    text: CrossDeviceRoundtripAttachment.relayText,
                    dataBase64: data.base64EncodedString(),
                    ttlSeconds: 900, scope: "collaboration", taskId: key, silent: true
                )
            ) {
                uploadedAttachments.append(
                    CrossDeviceHandoffAttachment(relayId: meta.id, mimeType: mimeType, name: filename)
                )
            }
        }

        var handoffMessages: [CrossDeviceHandoffMessage] = textChunks.enumerated().map { idx, chunk in
            CrossDeviceHandoffMessage(
                role: "assistant",
                text: chunk,
                attachments: (idx == 0 && !uploadedAttachments.isEmpty) ? uploadedAttachments : nil
            )
        }
        if handoffMessages.isEmpty {
            handoffMessages = [CrossDeviceHandoffMessage(role: "assistant", text: effectiveReply, attachments: uploadedAttachments)]
        }

        var request = CrossDeviceHandoffBuilder.buildRequest(
            kind: "return_result",
            roundtripId: key,
            autoReturn: false,
            host: "local",
            targetDeviceId: targetDeviceId,
            targetConversationId: targetConversationId,
            sourceDeviceName: UIDevice.current.name,
            sourceConversationId: record.conversationId,
            title: "来自 \(UIDevice.current.name) 的回复",
            summary: String(effectiveReply.prefix(CrossDeviceHandoffBuilder.maxSummaryCharacters)),
            messages: handoffMessages
        )

        request.phase = record.terminalPhase ?? (record.isFailureNotice == true ? "failed" : "completed")
        let totalAttempts = 1 + retryDelaysSeconds.count
        for attemptIndex in 0..<totalAttempts {
            guard !Task.isCancelled,
                  record.expiresAtMs > Int64(Date().timeIntervalSince1970 * 1_000),
                  clientOverride != nil || targetSlot.client === activeClient,
                  roundtripStore.transition(roundtripId: key, expectedStates: [.pendingReturn], mutate: {
                      $0.returnAttempts += 1
                  }) != nil else { return false }
            do {
                _ = try await activeClient.createUnifiedHandoff(request, returningDeliveryID: record.deliveryId)
                roundtripStore.transition(roundtripId: key, expectedStates: [.pendingReturn]) { item in
                    item.state = item.isFailureNotice == true ? .failed : .returned
                }
                return true
            } catch {
                if clientOverride == nil, targetSlot.forgetIfRevoked(error, for: activeClient) {
                    return false
                }
                if attemptIndex < retryDelaysSeconds.count {
                    let delay = max(0, retryDelaysSeconds[attemptIndex])
                    if delay > 0 {
                        try? await Task.sleep(for: .seconds(delay))
                    }
                }
            }
        }
        return false
    }

    /// §4.2 & §4.3: On foreground resume or reconnect, retry any unexpired `pending_return` uploads
    /// and trigger generation for any background-persisted `pending_reply` records.
    func resumePendingRoundtripsIfNeeded(
        roundtripStore: IOSPendingRoundtripReplyStore = .shared,
        force: Bool = false
    ) async {
        guard isApplicationForeground() else { return }
        let op = CrossDeviceRefreshSingleFlight.Operation.roundtrips(ObjectIdentifier(roundtripStore))
        await CrossDeviceRefreshSingleFlight.shared.runVoid(op, for: self, force: force) { [weak self] in
            guard let self, !Task.isCancelled, self.isApplicationForeground() else { return false }
            await self.activePendingRoundtripResumer?()
            let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
            for pending in roundtripStore.pendingReturns(nowMs: nowMs) {
                guard !Task.isCancelled else { return false }
                _ = await self.sendRoundtripReturnResult(for: pending, retryDelaysSeconds: [], roundtripStore: roundtripStore)
            }
            return !Task.isCancelled
        }
    }

    @discardableResult
    func createConversationHandoff(
        conversationId: String?,
        workItemId: String? = nil,
        host: String,
        title: String?,
        summary: String,
        recentMessages: [IOSHandoffRecentMessage] = [],
        targetDeviceId: String? = nil,
        targetPlatform: String? = nil,
        continuity: IOSHandoffContinuityPacket? = nil
    ) async -> IOSHandoffItem? {
        let targetSlot = client == nil ? (macSlot ?? self) : self
        guard let client = targetSlot.client else {
            notice = Notice(text: localized("请先配对云端或 Mac 端"), isError: true)
            return nil
        }
        let trimmedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSummary.isEmpty else {
            notice = Notice(text: localized("当前对话暂无可接力内容"), isError: true)
            return nil
        }
        do {
            let created = try await client.createHandoff(
                IOSHandoffCreateRequest(
                    conversationId: conversationId,
                    workItemId: workItemId,
                    host: host,
                    title: title,
                    summary: String(trimmedSummary.prefix(2_000)),
                    recentMessages: Array(recentMessages.suffix(10)),
                    targetDeviceId: targetDeviceId,
                    targetPlatform: targetPlatform,
                    continuity: continuity
                )
            )
            guard targetSlot.client === client else { return nil }
            notice = Notice(text: localized("已发起对话接力，15 分钟内可在其他设备一键续聊"), isError: false)
            return created
        } catch {
            guard targetSlot.client === client else { return nil }
            if !targetSlot.forgetIfRevoked(error, for: client) {
                notice = Notice(text: localized("对话接力失败：\(error.localizedDescription)"), isError: true)
            }
            return nil
        }
    }

    @discardableResult
    func dismissIncomingHandoff(_ item: IOSHandoffItem) async -> Bool {
        if item.endpointRole != endpointRole {
            guard let owner = macSlot, owner.endpointRole == item.endpointRole else { return false }
            return await owner.dismissIncomingHandoff(item)
        }
        guard let client, connection?.deviceId == item.pairingDeviceId, incomingHandoffs.contains(where: { $0.id == item.id }),
              item.expiresAtMs > Int64(Date().timeIntervalSince1970 * 1_000) else { return false }
        do {
            let result = try await client.deleteHandoff(id: item.id)
            guard self.client === client, result.deleted, result.id == item.id else { return false }
            handoffRefreshGeneration += 1
            incomingHandoffs.removeAll { $0.id == item.id }
            return true
        } catch {
            guard self.client === client else { return false }
            if !forgetIfRevoked(error, for: client) {
                notice = Notice(text: localized("暂时无法接收对话接力，请重试"), isError: true)
            }
            return false
        }
    }

    var solePairedPeerName: String? {
        let peers = effectivePairedDevicesCapabilities.filter { $0.deviceId != connection?.deviceId }
        guard peers.count == 1 else { return nil }
        return peers.first?.deviceName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
    }

    /// Frozen §3 `device_list` projection of paired devices (unified Cloud + Peer Direct, never forging Cloud live).
    var pairedDeviceListEntries: [CrossDeviceListEntry] {
        effectivePairedDevicesCapabilities.map { item in
            CrossDeviceListEntry(
                deviceId: item.deviceId,
                name: item.deviceName,
                platform: item.platform,
                online: item.live,
                pushReachable: item.pushReachable,
                isDirectConnected: peerDirectReadyDeviceIds.contains(item.deviceId),
                lastActiveAt: item.updatedAtMs,
                capabilities: item.tools,
                toolSpecs: (item.toolSpecs?.isEmpty == false) ? item.toolSpecs : nil
            )
        }
        .sorted(by: CrossDeviceListEntry.sortByPresenceAndActivity)
    }

    /// §1 Recent cross-device activities (max 5 items: approvals, handoffs, relays, device calls).
    var recentCrossDeviceActivities: [CrossDeviceRecentActivityItem] {
        var combined: [CrossDeviceRecentActivityItem] = []
        for item in allPendingCrossDeviceApprovals {
            combined.append(
                CrossDeviceRecentActivityItem(
                    id: "approval:\(item.id)",
                    kind: .approval,
                    title: item.isAskUser ? "跨设备待回答" : "待确认 · \(CrossDeviceCapabilityDisplay.humanLabel(for: item.toolName))",
                    detail: item.displayDetail,
                    sourceDeviceName: item.sourcePlatform.map(CrossDeviceCapabilityDisplay.platformName) ?? "另一台设备",
                    timestampMs: item.createdAtMs,
                    statusLabel: "等待确认"
                )
            )
        }
        for item in allIncomingHandoffs {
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
        for receipt in recentCallReceipts where !receipt.returnsOnlyToTool {
            let accepted = receipt.result?.objectValue?["accepted"] == .bool(true)
            combined.append(
                CrossDeviceRecentActivityItem(
                    id: "call:\(receipt.callId)",
                    kind: .call,
                    title: receipt.tool.map(CrossDeviceCapabilityDisplay.humanLabel(for:)) ?? "跨设备调用",
                    detail: receipt.status == "failed" ? "目标设备未能完成这次操作" : "",
                    sourceDeviceName: receipt.targetDeviceName ?? "其他设备",
                    timestampMs: receipt.createdAtMs ?? Int64(Date().timeIntervalSince1970 * 1_000),
                    statusLabel: accepted ? "已接手" : (receipt.status == "completed" ? "已完成" : (receipt.status == "failed" ? "未完成" : "进行中"))
                )
            )
        }
        return Array(combined.sorted { $0.timestampMs > $1.timestampMs }.prefix(5))
    }

    /// Only explicit async writeback tasks (`orchestration`, `mac_run_task`, `screen.record`)
    /// should register a `CrossDevicePendingCall` for later chat writeback. Ordinary internal
    /// agent `device_call` invocations (such as `device_wake` or virtual-screen actions) return
    /// directly to the agent tool loop and must never leak standalone receipt cards into chat.
    static func shouldRegisterPendingCallWriteback(
        tool: String,
        orchestration: CrossDevicePendingCall.Orchestration?
    ) -> Bool {
        tool != IOSWatchVideo.rpc && (orchestration != nil || tool == "mac_run_task" || tool == "screen.record")
    }

    /// §2.1 & Peer Direct §5.1 Invoke a tool on another paired device (Peer Direct first, transparent Cloud fallback/redelivery).
    func invokeRemoteDeviceCall(
        deviceId: String,
        tool: String,
        arguments: [String: CrossDeviceJSONValue] = [:],
        waitSeconds: Int = 20,
        conversationId: String? = nil,
        orchestration: CrossDevicePendingCall.Orchestration? = nil
    ) async -> Result<CrossDeviceCallResponse, Error> {
        guard tool != IOSWatchVideo.rpc else {
            return .failure(MacGatewayError.server("请直接使用 watch_video 查看视频。"))
        }
        guard endpointRole == .cloud else {
            return .failure(MacGatewayError.server(localized("请先连接 Amber 云端后再调用其他设备")))
        }
        let activeClient = self.client
        let hasDirectCandidate = peerDirectReadyDeviceIds.contains(deviceId)
            || peerDirectTrustedPeers.contains(where: { $0.deviceId == deviceId })
        guard activeClient != nil || hasDirectCandidate else {
            return .failure(MacGatewayError.server(localized("请先连接 Amber 云端后再调用其他设备")))
        }

        if tool == "mac_run_task", let mac = pairedDevicesCapabilities.first(where: { $0.deviceId == deviceId }),
           !mac.supportsMacTask {
            return .failure(MacGatewayError.server(macTaskUnavailableReason))
        }
        let callRequest = CrossDeviceCallRequest(
            tool: tool,
            arguments: arguments,
            waitSeconds: tool == "mac_run_task" ? 0 : waitSeconds,
            conversationId: conversationId
        )
        let deviceName = effectivePairedDevicesCapabilities.first(where: { $0.deviceId == deviceId })?.deviceName

        // Tools with cloud-only semantics (`mac_run_task`, `screen.record`) go straight to Cloud (§1 & §5).
        let directEligible = hasDirectCandidate && tool != "mac_run_task" && tool != "screen.record"
        if directEligible {
            let generation = peerDirectConnectionGeneration
            let invocationId = UUID().uuidString.lowercased()
            let preRegisteredPending: Bool
            if let conversationId,
               let connection,
               Self.shouldRegisterPendingCallWriteback(tool: tool, orchestration: orchestration) {
                // §5.2: Register session ownership by invocationId BEFORE sending so early deferred/SSE completions never miss.
                var calls = CrossDevicePendingCall.load(from: defaults, deviceId: connection.deviceId)
                calls[invocationId] = CrossDevicePendingCall(
                    conversationId: conversationId,
                    deviceId: deviceId,
                    deviceName: deviceName ?? "其他设备",
                    tool: tool,
                    orchestration: orchestration,
                    invocationId: invocationId
                )
                CrossDevicePendingCall.save(calls, to: defaults, deviceId: connection.deviceId)
                preRegisteredPending = true
            } else {
                preRegisteredPending = false
            }
            let routed = await peerDirectRouter.invokeDeviceCall(
                targetDeviceId: deviceId,
                request: callRequest,
                invocationId: invocationId,
                onProgress: { [weak self] progress in
                    guard let self,
                          tool == "android_virtual_screen_run", arguments["action"]?.stringValue?.lowercased() != "stop",
                          let runId = progress.runId, !runId.isEmpty,
                          let convId = conversationId, !convId.isEmpty else { return }
                    await MainActor.run {
                        guard self.peerDirectConnectionGeneration == generation else { return }
                        let supportsScreen = self.peerDirectReadyPeersById[deviceId]?.features.contains(.screen) == true
                        Task {
                            await self.peerScreenPreviewController.attachRemoteRun(
                                conversationId: convId,
                                targetDeviceId: deviceId,
                                targetDeviceName: deviceName ?? "远程设备",
                                runId: runId,
                                invocationId: progress.invocationId,
                                peerSupportsScreen: supportsScreen
                            )
                        }
                    }
                },
                onDeferredResult: { [weak self] result in
                    await self?.finishDeferredPeerCall(result, generation: generation, deviceId: deviceId,
                                                       deviceName: deviceName, tool: tool)
                },
                legacyCloudInvoke: { req in
                    guard let activeClient else {
                        throw MacGatewayError.server("当前离线且无法建立设备直连")
                    }
                    return try await activeClient.invokeDeviceCall(targetDeviceId: deviceId, request: req)
                },
                cloudRedeliveryInvoke: { invId, deadlineAt, peerReq in
                    guard let activeClient else {
                        throw MacGatewayError.unreachable
                    }
                    return try await activeClient.invokeDeviceCallRedelivery(
                        targetDeviceId: deviceId,
                        invocationId: invId,
                        deadlineAt: deadlineAt,
                        peerRequest: peerReq
                    )
                }
            )
            guard generation == peerDirectConnectionGeneration else { return .failure(MacGatewayError.unauthorized) }
            let response = routed.response
            if response.originToolOnly == true {
                if preRegisteredPending, let connection {
                    var calls = CrossDevicePendingCall.load(from: defaults, deviceId: connection.deviceId)
                    calls.removeValue(forKey: invocationId)
                    CrossDevicePendingCall.save(calls, to: defaults, deviceId: connection.deviceId)
                }
                return .success(response)
            }
            if tool == "android_virtual_screen_run",
               response.status == "completed",
               let convId = conversationId, !convId.isEmpty,
               let runId = response.result?.objectValue?["runId"]?.stringValue, !runId.isEmpty {
                let action = arguments["action"]?.stringValue?.lowercased()
                if action == "stop" {
                    if peerScreenPreviewController.binding?.runId == runId {
                        peerScreenPreviewController.clearAndRemoveBinding()
                    }
                } else if peerDirectReadyPeersById[deviceId]?.features.contains(.screen) == true {
                    await peerScreenPreviewController.attachRemoteRun(
                        conversationId: convId,
                        targetDeviceId: deviceId,
                        targetDeviceName: deviceName ?? "远程设备",
                        runId: runId,
                        invocationId: routed.invocationId,
                        peerSupportsScreen: true
                    )
                }
            }
            if !routed.usedDirect {
                CrossDeviceScreenRelay.recordCallResult(response.result, tool: tool, defaults: defaults, deviceId: connection?.deviceId)
            }
            if preRegisteredPending, let connection {
                if response.status != "pending" {
                    var calls = CrossDevicePendingCall.load(from: defaults, deviceId: connection.deviceId)
                    if calls.removeValue(forKey: invocationId) != nil {
                        CrossDevicePendingCall.save(calls, to: defaults, deviceId: connection.deviceId)
                    }
                } else if !response.callId.isEmpty {
                    if response.callId != invocationId {
                        var calls = CrossDevicePendingCall.load(from: defaults, deviceId: connection.deviceId)
                        if let owner = calls.removeValue(forKey: invocationId) {
                            calls[response.callId] = owner
                            CrossDevicePendingCall.save(calls, to: defaults, deviceId: connection.deviceId)
                        }
                    }
                    if let settled = recentCallReceipts.first(where: { $0.callId == response.callId && $0.status != "pending" }) {
                        _ = await writeBackCrossDeviceCall(settled, now: settled.createdAtMs ?? Int64(Date().timeIntervalSince1970 * 1_000))
                        return .success(response)
                    }
                }
            }
            if response.status == "pending", recentCallReceipts.contains(where: { $0.callId == response.callId && $0.status != "pending" }) {
                return .success(response)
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
        }

        guard let client = activeClient else {
            return .failure(MacGatewayError.server(localized("请先连接 Amber 云端后再调用其他设备")))
        }
        do {
            var delivery: IOSCollabDelivery?
            if tool == "mac_run_task", orchestration == nil, let conversationId, let connection {
                delivery = try await startDelivery(task: UUID().uuidString.lowercased(), target: deviceId,
                                                  conversation: conversationId, call: true, client: client,
                                                  title: arguments["task"]?.stringValue ?? "跨端任务")
                if let delivery {
                    var pending = CrossDevicePendingCall.load(from: defaults, deviceId: connection.deviceId)
                    pending[delivery.taskId] = CrossDevicePendingCall(conversationId: conversationId, deviceId: deviceId,
                        deviceName: deviceName ?? "其他设备", tool: tool, negotiatedDelivery: true, centerOnly: delivery.deliveryMode != "raw")
                    CrossDevicePendingCall.save(pending, to: defaults, deviceId: connection.deviceId)
                    watchCollabResults()
                }
            }
            let response: CrossDeviceCallResponse
            do {
                response = try await client.invokeDeviceCall(targetDeviceId: deviceId, request: callRequest, delivery: delivery)
            } catch let rejection as IOSCollabDispatchRejection {
                if let delivery, self.client === client { await rejectDelivery(delivery) }
                throw rejection.reason
            }
            if let delivery, response.callId != delivery.taskId {
                if response.callId.isEmpty, response.status == "failed", self.client === client {
                    await rejectDelivery(delivery)
                    return .success(response)
                }
                throw MacGatewayError.invalidResponse
            }
            guard self.client === client else { return .failure(MacGatewayError.unauthorized) }
            cloudFeatureAvailability.deviceCallsSupported = true
            if response.originToolOnly == true { return .success(response) }
            CrossDeviceScreenRelay.recordCallResult(response.result, tool: tool, defaults: defaults, deviceId: connection?.deviceId)
            if let conversationId,
               !response.callId.isEmpty,
               response.status == "pending" || (tool == "mac_run_task" && ["completed", "ok"].contains(response.status)
                    && response.result?.objectValue?["accepted"] == .bool(true)),
               let connection,
               Self.shouldRegisterPendingCallWriteback(tool: tool, orchestration: orchestration) {
                var calls = CrossDevicePendingCall.load(from: defaults, deviceId: connection.deviceId)
                if delivery != nil, calls[response.callId] == nil { return .success(response) }
                calls[response.callId] = CrossDevicePendingCall(conversationId: conversationId,
                    deviceId: deviceId, deviceName: deviceName ?? "其他设备", tool: tool, orchestration: orchestration,
                    negotiatedDelivery: delivery != nil, centerOnly: delivery.map { $0.deliveryMode != "raw" })
                CrossDevicePendingCall.save(calls, to: defaults, deviceId: connection.deviceId)
                if tool == "mac_run_task" {
                    registerOutgoingTask(callId: response.callId, conversationId: conversationId,
                                         target: deviceId, name: deviceName, progress: response.progress)
                }
                // A completion may reach SSE before the POST response registers this call.
                if let settled = recentCallReceipts.first(where: { $0.callId == response.callId && $0.status != "pending" }) {
                    _ = await writeBackCrossDeviceCall(settled, now: settled.createdAtMs ?? Int64(Date().timeIntervalSince1970 * 1_000))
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
        } catch MacGatewayError.notFound {
            guard self.client === client else { return .failure(MacGatewayError.notFound) }
            cloudFeatureAvailability.deviceCallsSupported = false
            return .failure(MacGatewayError.notFound)
        } catch {
            guard self.client === client else { return .failure(error) }
            _ = forgetIfRevoked(error, for: client)
            return .failure(error)
        }
    }

    private func finishDeferredPeerCall(
        _ result: PeerDirectRoutedCallResult, generation: UInt64, deviceId: String, deviceName: String?, tool: String
    ) async {
        guard generation == peerDirectConnectionGeneration, let connection else { return }
        let response = result.response
        guard response.originToolOnly != true, tool != IOSWatchVideo.rpc else { return }
        let id = response.callId.isEmpty ? result.invocationId : response.callId
        if id != result.invocationId {
            var calls = CrossDevicePendingCall.load(from: defaults, deviceId: connection.deviceId)
            if let owner = calls.removeValue(forKey: result.invocationId) {
                calls[id] = owner
                CrossDevicePendingCall.save(calls, to: defaults, deviceId: connection.deviceId)
            }
        }
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let receipt = recentCallReceipts.first(where: { $0.callId == id && $0.status != "pending" })
            ?? CrossDeviceInboxCallReceipt(callId: id, targetDeviceId: deviceId, targetDeviceName: deviceName,
                                           tool: tool, status: response.status, summary: response.error?.message,
                                           error: response.error, result: response.result, createdAtMs: now)
        recentCallReceipts.removeAll { $0.callId == id || $0.callId == result.invocationId }
        recentCallReceipts.insert(receipt, at: 0)
        if recentCallReceipts.count > 20 { recentCallReceipts.removeLast() }
        _ = await writeBackCrossDeviceCall(receipt, now: now)
    }

    @discardableResult
    func writeBackCrossDeviceCall(_ incoming: CrossDeviceInboxCallReceipt, now: Int64) async -> Bool {
        var receipt = incoming
        guard !receipt.returnsOnlyToTool, receipt.status != "pending", let connection else { return true }
        guard let owner = CrossDevicePendingCall.load(from: defaults, deviceId: connection.deviceId)[receipt.callId] else {
            // An early SSE result is retained in recentCallReceipts until POST registers the owner.
            if crossDeviceTasks[receipt.callId]?.isSettled == true { duplicateSuppressedCount += 1 }
            return true
        }
        guard receipt.targetDeviceId == nil || receipt.targetDeviceId == owner.deviceId else { return false }
        let client = self.client
        guard callWritebacksInFlight.insert(receipt.callId).inserted else { return false }
        defer { callWritebacksInFlight.remove(receipt.callId) }

        let key = "device-call:\(receipt.callId)"
        let isMacTask = owner.tool == "mac_run_task" && owner.orchestration == nil
        func settleCall() {
            var remaining = CrossDevicePendingCall.load(from: defaults, deviceId: connection.deviceId)
            remaining.removeValue(forKey: receipt.callId)
            CrossDevicePendingCall.save(remaining, to: defaults, deviceId: connection.deviceId)
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        if isMacTask, CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: connection.deviceId, now: nowMs)[key] != nil {
            settleCall()
            finishOutgoingTask(id: receipt.callId, status: receipt.status, at: now)
            duplicateSuppressedCount += 1
            return true
        }
        var ledger: IOSCollabDelivery?
        var inserted = true
        if isMacTask, collabModel != nil {
            do {
                let negotiated = owner.negotiatedDelivery == true
                let row = try await resolveDelivery(task: receipt.callId, type: "call_id", source: owner.deviceId,
                    conversation: owner.conversationId, event: "result:\(receipt.callId)", negotiated: negotiated,
                    recovery: negotiated ? nil : try IOSCollabDelivery.recoveryRef(receipt))
                if negotiated {
                    guard let payload = row.result else { return false }
                    receipt = try JSONDecoder().decode(CrossDeviceInboxCallReceipt.self, from: JSONEncoder().encode(payload))
                    guard receipt.callId == incoming.callId,
                          receipt.targetDeviceId == nil || receipt.targetDeviceId == owner.deviceId else { return false }
                }
                ledger = row
            } catch { return false }
        } else if owner.negotiatedDelivery == true { return false }
        let attachments = CrossDeviceCardAttachment.deviceCallAttachments(from: receipt.result?.objectValue) ?? []
        let delivery = CrossDeviceDelivery.resolve(status: receipt.status, result: receipt.result,
            hasAttachments: !attachments.isEmpty, error: receipt.resolvedErrorMessage ?? receipt.summary)
        if delivery.status == .running && (owner.tool == "mac_run_task" || receipt.status != "completed") {
            // Neither an acceptance nor transport-only metadata owns the final message.
            guard isMacTask, let inserter = activeCrossDeviceCardInserter else { return true }
            var card = owner.card(for: receipt, now: now)
            card.status = .running
            card.payload.summary = delivery.text
            card.payload.detailText = nil
            return await inserter(card, owner.conversationId)
        }
        let response = CrossDeviceCallResponse(callId: receipt.callId, status: receipt.status, result: receipt.result, error: receipt.error)
        if owner.tool == "screen.record", receipt.status == "completed" {
            guard let client, let inserter = activeCrossDeviceCardInserter,
                  let video = await IOSRelayToolService.screenRecordingCard(
                    response: response, deviceId: owner.deviceId, deviceName: owner.deviceName, client: client
                  ), self.client === client, !Task.isCancelled,
                  await inserter(video, owner.conversationId) else { return false }
        }
        if let step = owner.orchestration, let taskId = step.card.payload.taskId {
            guard let inserter = activeCrossDeviceCardInserter,
                  let card = IOSCrossDeviceOrchestrationTracker.shared.finishStep(
                    taskId: taskId, stepId: step.stepId, response: response, errorMessage: receipt.resolvedErrorMessage,
                    isFinalStep: step.isFinalStep, finalSummary: step.finalSummary, restoring: step.card
                  ), await inserter(card, owner.conversationId) else { return false }
        } else if owner.tool != "screen.record" || receipt.status != "completed" {
            let formatted = await Self.formatCrossDeviceCallAssistantMessage(
                text: delivery.text, attachments: attachments, client: client
            )
            guard self.client === client, !Task.isCancelled else { return false }
            if var ledger {
                guard formatted.files.count + formatted.imageDataURLs.count == attachments.count else {
                    if formatted.missing { ledger.missingAttachment = true }
                    if let state = try? await collabModel?.conversationStore?.receiveDelivery(ledger, realm: collabRealm,
                        device: connection.deviceId, source: owner.deviceId, conversation: owner.conversationId),
                       self.client === client, state.status == "received" || state.status == "orphaned" {
                        collabBoardRevision &+= 1
                    }
                    return false
                }
                if !attachments.isEmpty { ledger.missingAttachment = false }
                guard let projection = try? await commitDelivery(ledger, key: key, source: owner.deviceId,
                        conversation: owner.conversationId, text: formatted.text, label: owner.deviceName,
                        images: formatted.imageDataURLs, files: formatted.files, status: delivery.status) else { return false }
                inserted = projection.inserted == true
            } else if let assistantInserter = activeCrossDeviceAssistantMessageInserter {
                guard await assistantInserter(
                    key,
                    formatted.text,
                    owner.deviceName,
                    formatted.imageDataURLs,
                    formatted.files,
                    owner.conversationId
                ) else { return false }
            } else if let inserter = activeCrossDeviceCardInserter {
                var card = owner.card(for: receipt, now: now)
                card.status = delivery.status
                card.payload.detailText = IOSCredentialRedactor.redactCredentials(delivery.text)
                card.payload.summary = card.payload.detailText.map { String($0.prefix(160)) }
                guard await inserter(card, owner.conversationId) else { return false }
            } else {
                return false
            }
        }
        guard self.client === client, !Task.isCancelled else { return false }
        let wroteMacAnswer = isMacTask && delivery.status != .running
        if wroteMacAnswer {
            var history = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: connection.deviceId, now: nowMs)
            history[key] = nowMs + 86_400_000
            CrossDeviceInboxCardHistory.save(history, defaults: defaults, deviceId: connection.deviceId)
            if inserted { finalVisibleInsertCount += 1 } else { duplicateSuppressedCount += 1 }
        }
        settleCall()
        let succeeded = delivery.status != .failed
        finishOutgoingTask(id: receipt.callId, status: receipt.status == "cancelled" ? "cancelled" : (succeeded ? "completed" : "failed"), at: now)
        // Raw answers and explicit failures both end the writeback. Only the active voice channel can take over.
        let reply = wroteMacAnswer
            ? CrossDeviceReply(key: key, conversationId: owner.conversationId,
                               source: owner.deviceName, succeeded: succeeded, body: delivery.text)
            : CrossDeviceReply(call: receipt, owner: owner)
        guard inserted else { return true }
        if VoiceCallSession.appSession.receiveDeviceReply(reply) {
            collabModel?.conversationStore?.storage.recordCollabActivity(name: "speak")
        } else {
            RingReadout.shared.relay(id: receipt.callId, status: receipt.status, result: receipt.result, on: self)
        }
        return true
    }

    static func isStructuredCrossDeviceResult(_ text: String) -> Bool {
        (text.first == "{" && text.last == "}") || (text.first == "[" && text.last == "]")
    }

    static func readableCrossDeviceAnswer(_ result: CrossDeviceJSONValue?) -> String? {
        func readable(_ value: String?) -> String? {
            guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, !isStructuredCrossDeviceResult(text) else { return nil }
            return text
        }
        guard let fields = result?.objectValue else { return readable(result?.stringValue) }
        for key in ["detailText", "reply", "answer", "text", "output", "summary", "message"] {
            if let text = readable(fields[key]?.stringValue) { return text }
        }
        return nil
    }

    private static func formatCrossDeviceCallAssistantMessage(
        text: String,
        attachments: [CrossDeviceCardAttachment],
        client: MacGatewayClient?
    ) async -> (text: String, imageDataURLs: [String], files: [CrossDeviceCardAttachment], missing: Bool) {
        var missing = false
        var textLines = text.isEmpty ? [] : [text]
        var imageDataURLs: [String] = []
        var files: [CrossDeviceCardAttachment] = []
        for var att in attachments {
            if att.mimeType.lowercased().hasPrefix("image/") {
                if let path = att.localPath, !path.isEmpty,
                   let data = try? Data(contentsOf: URL(fileURLWithPath: path)), !data.isEmpty {
                    imageDataURLs.append("data:\(att.mimeType);base64,\(data.base64EncodedString())")
                    continue
                }
            }
            if (att.localPath?.isEmpty ?? true), let relayId = att.relayId, !relayId.isEmpty, let client {
                do {
                    let full = try await client.getRelayItem(id: relayId)
                    guard full.id == relayId, let data = full.attachmentData else { continue }
                    if att.mimeType.lowercased().hasPrefix("image/") {
                        let mime = full.mimeType.isEmpty ? att.mimeType : full.mimeType
                        imageDataURLs.append("data:\(mime);base64,\(data.base64EncodedString())")
                        continue
                    }
                    att.localPath = Self.persistCrossDeviceMedia(data: data, mimeType: att.mimeType, preferredName: att.name)
                } catch MacGatewayError.notFound {
                    missing = true
                } catch {
                    // Transient transport failure: retain the receipt without marking the relay expired.
                }
            }
            if let path = att.localPath, !path.isEmpty {
                files.append(att)
                textLines.append("[附带文件：\(att.name)（\(path)）]")
            } else {
                textLines.append("[附带文件：\(att.name)]")
            }
        }
        return (IOSCredentialRedactor.redactCredentials(textLines.joined(separator: "\n\n")), imageDataURLs, files, missing)
    }

    /// §2.3 Create a full-context conversation handoff. Handles HTTP 404 gracefully.
    @discardableResult
    func createUnifiedConversationHandoff(_ request: CrossDeviceHandoffCreateRequest) async -> IOSHandoffItem? {
        guard endpointRole == .cloud, let client else {
            notice = Notice(text: localized("请先连接 Amber 云端后再发起接力"), isError: true)
            return nil
        }
        do {
            var delivery: IOSCollabDelivery?
            if request.autoReturn, request.kind == "continue", let task = request.roundtripId, let target = request.targetDeviceId {
                delivery = try await startDelivery(task: task, target: target, conversation: request.sourceConversationId,
                                                   call: false, client: client, title: request.title)
                if let delivery {
                    PendingDeviceReply.track(.init(conversationId: request.sourceConversationId,
                        target: target, negotiatedDelivery: true, centerOnly: delivery.deliveryMode != "raw"), id: task, defaults: defaults)
                    watchCollabResults()
                }
            }
            let created: IOSHandoffItem
            do {
                created = try await client.createUnifiedHandoff(request, delivery: delivery)
            } catch let rejection as IOSCollabDispatchRejection {
                if let delivery, self.client === client { await rejectDelivery(delivery) }
                throw rejection.reason
            }
            guard created.supportedDelivery else { retainUnsupported(created, id: created.id); return nil }
            if let delivery {
                guard created.deliveryId != nil, created.roundtripId == delivery.taskId,
                      created.targetDeviceId == delivery.executor else { throw MacGatewayError.invalidResponse }
            }
            guard self.client === client else { return nil }
            if request.kind == "return_result",
               !created.isReturnResult || created.targetConversationId != request.targetConversationId ||
                created.targetDeviceId != request.targetDeviceId {
                notice = Notice(text: localized("当前云端不支持将结果带回原对话"), isError: true)
                return nil
            }
            guard delivery != nil || created.messages != nil || !created.recentMessages.isEmpty || created.continuity != nil else {
                cloudFeatureAvailability.handoffSupported = false
                return nil
            }
            cloudFeatureAvailability.handoffSupported = true
            if !request.autoReturn && request.kind != "return_result" {
                notice = Notice(text: localized("已发起对话接力，15 分钟内可在目标设备继续"), isError: false)
            }
            return created
        } catch MacGatewayError.notFound {
            guard self.client === client else { return nil }
            self.cloudFeatureAvailability.handoffSupported = false
            return nil
        } catch {
            guard self.client === client else { return nil }
            if !self.forgetIfRevoked(error, for: client) {
                notice = Notice(text: localized("暂时无法发起对话接力，请重试"), isError: true)
            }
            return nil
        }
    }

    /// §2.2 Remote Screen Snapshot: supports any online device declaring `screen.snapshot` or `android_virtual_screen_screenshot`.
    struct RemoteScreenSnapshotResult: Sendable {
        let imageData: Data
        let mimeType: String
        let deviceId: String
        let deviceName: String
        let savedPath: String
        var relayId: String? = nil
    }

    func requestRemoteScreenSnapshot(deviceId: String? = nil) async -> Result<RemoteScreenSnapshotResult, Error> {
        guard endpointRole == .cloud else {
            let message = localized("请先连接 Amber 云端后再查看其他设备的屏幕")
            remoteScreenPeekStatus = message
            return .failure(MacGatewayError.server(message))
        }
        guard !isPeekingRemoteScreen else {
            return .failure(MacGatewayError.server(localized("正在获取屏幕画面，请稍候")))
        }
        isPeekingRemoteScreen = true
        remoteScreenPeekStatus = localized("正在获取屏幕画面…")
        defer { isPeekingRemoteScreen = false }

        // Peer Direct §5.1: Try Peer Direct binary screenshot BEFORE requiring Cloud client or legacy 1.5s LAN ticket probe.
        let resolvedDirectTargetId: String? = {
            if let deviceId, !deviceId.isEmpty {
                let isDirectPeer = peerDirectReadyDeviceIds.contains(deviceId)
                    || peerDirectTrustedPeers.contains(where: { $0.deviceId == deviceId })
                return isDirectPeer ? deviceId : nil
            }
            return peerDirectReadyDeviceIds.first { id in
                let tools = peerDirectReadyPeersById[id]?.tools ?? []
                return CrossDeviceCapabilityDisplay.supportsScreenSnapshot(tools)
            }
        }()

        if let directTargetId = resolvedDirectTargetId {
            let targetSnapshot = effectivePairedDevicesCapabilities.first(where: { $0.deviceId == directTargetId })
            let directTools = peerDirectReadyPeersById[directTargetId]?.tools ?? targetSnapshot?.tools ?? []
            let targetPlatform = (peerDirectReadyPeersById[directTargetId]?.platform.rawValue ?? targetSnapshot?.platform ?? "").lowercased()
            let snapshotTool: String = if directTools.contains("screen.snapshot") || targetPlatform == "ios" {
                "screen.snapshot"
            } else if directTools.contains("android_virtual_screen_screenshot") {
                "android_virtual_screen_screenshot"
            } else {
                "screen.snapshot"
            }
            // Do not pass uploadToRelay=false so remote Cloud fallback can upload full-res JPEG via Relay;
            // Direct binary transfer and legacy android_virtual_screen_screenshot normalization remain unaffected.
            let callRes = await invokeRemoteDeviceCall(
                deviceId: directTargetId,
                tool: snapshotTool,
                arguments: ["maxEdgePx": .int(1280)],
                waitSeconds: 20
            )
            if case .success(let resp) = callRes, resp.status == "completed" {
                let receiver = connection?.deviceId
                var localPath = resp.localScreenshotPath
                if localPath == nil {
                    _ = await CrossDeviceScreenRelay.materializeToolScreenshot(
                        resp, tool: snapshotTool, defaults: defaults, deviceId: receiver,
                        fetch: { [client] id in
                            guard let full = try? await client?.getRelayItem(id: id), full.id == id,
                                  full.kind == "image", full.sourceDeviceId == directTargetId,
                                  full.targetDeviceId == receiver, let data = full.dataBase64 else { return nil }
                            return (data, full.mimeType, full.filename)
                        },
                        persist: { data, mime, name in
                            let path = Self.persistCrossDeviceMedia(data: data, mimeType: mime, preferredName: name)
                            localPath = path
                            return path
                        }
                    )
                }
                if let localPath, !localPath.isEmpty, connection?.deviceId == receiver,
                   let data = try? Data(contentsOf: URL(fileURLWithPath: localPath), options: .mappedIfSafe),
                   let source = CGImageSourceCreateWithData(data as CFData, nil),
                   CGImageSourceGetCount(source) > 0 {
                    let name = effectivePairedDevicesCapabilities.first(where: { $0.deviceId == directTargetId })?.deviceName ?? "远程设备"
                    remoteScreenPeekDeviceID = directTargetId
                    remoteScreenPeekDeviceName = name
                    remoteScreenPeekImageData = data
                    remoteScreenPeekStatus = localized("已更新 \(name) 画面")
                    return .success(
                        RemoteScreenSnapshotResult(
                            imageData: data,
                            mimeType: "image/jpeg",
                            deviceId: directTargetId,
                            deviceName: name,
                            savedPath: localPath
                        )
                    )
                }
            }
            // This RPC already owns fallback. Never take a second snapshot after a denial or lost receipt.
            let message = (try? callRes.get())?.error?.message ?? localized("暂时无法确认画面，请稍后重试")
            remoteScreenPeekStatus = message
            return .failure(MacGatewayError.server(message))
        }

        guard let client, let connection else {
            let message = localized("请先连接 Amber 云端后再查看其他设备的屏幕")
            remoteScreenPeekStatus = message
            return .failure(MacGatewayError.server(message))
        }

        // Phase 2 §3.3: Only try legacy 1.5s LAN ticket probe for non-Peer-Direct devices (§5.1: never chain 1.5s probe after Peer Direct).
        if let lanFrame = await tryLanAcceleratedScreenPeek(deviceId: deviceId, maxEdgePx: 1280),
           let source = CGImageSourceCreateWithData(lanFrame.data as CFData, nil),
           CGImageSourceGetCount(source) >= 1 {
            let savedPath = Self.persistCrossDeviceMedia(
                data: lanFrame.data,
                mimeType: "image/jpeg",
                preferredName: "screen-\(lanFrame.deviceId.prefix(8))"
            )
            if !savedPath.isEmpty {
                remoteScreenPeekDeviceID = lanFrame.deviceId
                remoteScreenPeekDeviceName = lanFrame.deviceName
                remoteScreenPeekImageData = lanFrame.data
                remoteScreenPeekStatus = localized("已更新 \(lanFrame.deviceName) 画面")
                return .success(
                    RemoteScreenSnapshotResult(
                        imageData: lanFrame.data,
                        mimeType: "image/jpeg",
                        deviceId: lanFrame.deviceId,
                        deviceName: lanFrame.deviceName,
                        savedPath: savedPath
                    )
                )
            }
        }

        do {
            let response = try await client.requestRemoteScreenPeek(
                deviceId: deviceId,
                maxEdgePx: 1280,
                uploadToRelay: true
            )
            guard self.client === client else { return .failure(MacGatewayError.unauthorized) }
            cloudFeatureAvailability.screenPeekSupported = true
            if response.status != "ok" {
                let message = response.message ?? localized("当前没有支持看屏的在线设备，请在目标设备保持在线后重试")
                remoteScreenPeekStatus = message
                return .failure(MacGatewayError.server(message))
            }
            guard let sender = response.deviceId, deviceId == nil || deviceId == sender else {
                throw MacGatewayError.invalidResponse
            }
            let base64: String?
            var resolvedMimeType = response.mimeType ?? "image/jpeg"
            if let relayId = response.relayId {
                let full = try await client.getRelayItem(id: relayId)
                guard self.client === client else { return .failure(MacGatewayError.unauthorized) }
                guard full.id == relayId,
                      full.sourceDeviceId == sender,
                      full.kind == "image",
                      full.targetDeviceId == nil || full.targetDeviceId == connection.deviceId,
                      full.byteSize > 0 && full.byteSize <= MacGatewayClient.relayMaxDecodedBytes else {
                    throw MacGatewayError.invalidResponse
                }
                CrossDeviceInboxCardHistory.recordScreenRelay(
                    relayId, defaults: defaults, deviceId: connection.deviceId, expiresAt: full.expiresAtMs
                )
                base64 = full.dataBase64
                if !full.mimeType.isEmpty { resolvedMimeType = full.mimeType }
            } else {
                base64 = response.dataBase64
            }
            guard let base64,
                  base64.utf8.count <= ((MacGatewayClient.relayMaxDecodedBytes + 2) / 3) * 4,
                  let data = Data(base64Encoded: base64),
                  data.count <= MacGatewayClient.relayMaxDecodedBytes,
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetCount(source) >= 1,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...4_096).contains(width),
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...4_096).contains(height) else {
                throw MacGatewayError.invalidResponse
            }
            let name = response.deviceName
                ?? pairedDevicesCapabilities.first(where: { $0.deviceId == sender })?.deviceName
                ?? "远程设备"
            let savedPath = Self.persistCrossDeviceMedia(data: data, mimeType: resolvedMimeType, preferredName: "screen-\(sender.prefix(8))")
            guard !savedPath.isEmpty else { throw MacGatewayError.invalidResponse }
            remoteScreenPeekDeviceID = sender
            remoteScreenPeekDeviceName = name
            remoteScreenPeekImageData = data
            remoteScreenPeekStatus = localized("已更新 \(name) 画面")
            return .success(
                RemoteScreenSnapshotResult(
                    imageData: data,
                    mimeType: resolvedMimeType,
                    deviceId: sender,
                    deviceName: name,
                    savedPath: savedPath,
                    relayId: response.relayId
                )
            )
        } catch MacGatewayError.notFound {
            guard self.client === client else { return .failure(MacGatewayError.notFound) }
            cloudFeatureAvailability.screenPeekSupported = false
            remoteScreenPeekStatus = nil
            return .failure(MacGatewayError.notFound)
        } catch {
            guard self.client === client else { return .failure(error) }
            if !forgetIfRevoked(error, for: client) {
                remoteScreenPeekStatus = localized("暂时无法获取屏幕画面，请稍后重试")
            }
            return .failure(error)
        }
    }

    func requestAndroidScreenPeek(deviceId: String? = nil) async {
        _ = await requestRemoteScreenSnapshot(deviceId: deviceId)
    }

    /// §2.4 Poll `/v2/cross-device/inbox?since=...` once and project newly arrived approvals/handoffs/files into chat.
    @discardableResult
    func pollCrossDeviceInboxOnce() async -> Bool {
        guard endpointRole == .cloud, let client, let connection else { return false }
        guard cloudFeatureAvailability.crossDeviceInboxSupported, !crossDeviceInboxPollInFlight else { return false }
        crossDeviceInboxPollInFlight = true
        defer { crossDeviceInboxPollInFlight = false }
        let approvalGeneration = approvalRefreshGeneration
        let handoffGeneration = handoffRefreshGeneration
        do {
            var response = try await client.fetchCrossDeviceInbox(since: lastCrossDeviceInboxCursorMs)
            guard self.client === client, !Task.isCancelled else { return false }
            response.callReceipts.removeAll(where: \.returnsOnlyToTool)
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

            let scopedApprovals = response.approvals.map { item -> IOSPendingApprovalItem in
                var scoped = item
                scoped.endpointRole = endpointRole
                scoped.pairingDeviceId = connection.deviceId
                return scoped
            }
            if resetVisibleApprovals {
                pendingCrossDeviceApprovals = CrossDeviceInboxDeduplicator.mergeByID(
                    incoming: scopedApprovals,
                    existing: [],
                    isRetained: { ($0.expiresAtMs ?? .max) > response.now },
                    orderBy: { $0.createdAtMs > $1.createdAtMs }
                )
            }

            let scopedHandoffs = response.handoffs.map { item -> IOSHandoffItem in
                var scoped = item
                scoped.endpointRole = endpointRole
                scoped.pairingDeviceId = connection.deviceId
                return scoped
            }
            let returnResultHandoffs = scopedHandoffs.filter(\.isReturnResult).sorted { $0.createdAtMs < $1.createdAtMs }
            let continueHandoffs = scopedHandoffs.filter { !$0.isReturnResult }
            for item in returnResultHandoffs {
                if !(await receiveReturnResultHandoff(item)) {
                    cardsSaved = false
                }
            }
            if resetVisibleHandoffs && handoffRefreshGeneration == handoffGeneration {
                incomingHandoffs = CrossDeviceInboxDeduplicator.mergeByID(
                    incoming: continueHandoffs,
                    existing: incomingHandoffs,
                    isRetained: { $0.expiresAtMs > response.now },
                    orderBy: { $0.createdAtMs > $1.createdAtMs }
                )
            }
            guard self.client === client, !Task.isCancelled else { return false }
            await processAutoAcceptIncomingHandoffsIfNeeded()
            guard self.client === client, !Task.isCancelled else { return false }
            if resetVisibleApprovals {
                CrossDeviceRefreshSingleFlight.shared.recordExternalCompletion(.approvals, for: self)
            }
            if resetVisibleHandoffs {
                CrossDeviceRefreshSingleFlight.shared.recordExternalCompletion(.handoffs, for: self, allowedAutoReply: true)
            }

            let quickTransfers = response.relayItems.filter { !$0.isTaskAttachment }
            relayInboxItems = CrossDeviceInboxDeduplicator.mergeByID(
                incoming: quickTransfers,
                existing: relayInboxItems,
                isRetained: { $0.expiresAtMs > response.now },
                orderBy: { $0.createdAtMs > $1.createdAtMs }
            )

            recentCallReceipts = Array(
                CrossDeviceInboxDeduplicator.mergeByID(
                    incoming: response.callReceipts,
                    existing: recentCallReceipts.filter { !$0.returnsOnlyToTool },
                    orderBy: { ($0.createdAtMs ?? 0) > ($1.createdAtMs ?? 0) }
                ).prefix(20)
            )

            // Surface newly arrived approvals, handoffs, and relay files as crossDeviceCards in the active chat.
            do {
                for item in scopedApprovals where resetVisibleApprovals && !item.isAskUser {
                    let cardId = "approval:\(item.id)"
                    guard cardHistory[cardId] == nil, let owner = await inlineApprovalOwner(item),
                          self.client === client, !Task.isCancelled else { continue }
                    let card = makeApprovalCard(for: item, cardId: cardId)
                    guard approvalRefreshGeneration == approvalGeneration, (item.expiresAtMs ?? .max) > response.now else { continue }
                    if await inserter(card, owner) {
                        guard self.client === client, !Task.isCancelled else { return false }
                        cardHistory[cardId] = item.expiresAtMs ?? (response.now + 900_000)
                    } else {
                        cardsSaved = false
                    }
                }
                // Incoming explicit handoffs are auto-continued directly into the active conversation
                // (or surfaced via the top-bar dynamic dock); do not project legacy pending handoff cards.
                for item in quickTransfers where item.kind == "file" || item.kind == "image" || item.mimeType.lowercased().hasPrefix("video/") {
                    let cardId = "file:in:\(item.id)"
                    let latestHistory = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: connection.deviceId, now: response.now)
                    guard cardHistory[cardId] == nil, latestHistory[cardId] == nil,
                          !CrossDeviceScreenRelay.isCapture(id: item.id, mimeType: item.mimeType, filename: item.filename,
                                                           textPreview: item.textPreview, history: latestHistory) else { continue }
                    // The cloud peek endpoint can place its unnamed image in the inbox before returning its relay ID.
                    if isPeekingRemoteScreen, item.filename == nil, item.kind == "image" {
                        cardsSaved = false
                        continue
                    }
                    if await inserter(Self.makeIncomingRelayCard(for: item, cardId: cardId), nil) {
                        guard self.client === client, !Task.isCancelled else { return false }
                        cardHistory[cardId] = item.expiresAtMs
                    } else {
                        cardsSaved = false
                    }
                }
            }
            var processedCallIds = Set<String>()
            for receipt in response.callReceipts + recentCallReceipts where processedCallIds.insert(receipt.callId).inserted {
                if !(await writeBackCrossDeviceCall(receipt, now: response.now)) {
                    cardsSaved = false
                }
            }
            guard self.client === client, !Task.isCancelled else { return false }
            let latestHistory = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: connection.deviceId, now: response.now)
            cardHistory.merge(latestHistory, uniquingKeysWith: max)
            CrossDeviceInboxCardHistory.save(cardHistory, defaults: defaults, deviceId: connection.deviceId)
            if cardsSaved {
                lastCrossDeviceInboxCursorMs = max(lastCrossDeviceInboxCursorMs, response.now)
            }
            return cardsSaved
        } catch MacGatewayError.notFound {
            guard self.client === client else { return false }
            cloudFeatureAvailability.crossDeviceInboxSupported = false
            return false
        } catch {
            guard self.client === client else { return false }
            _ = forgetIfRevoked(error, for: client)
            return false
        }
    }

    /// Starts the 10-second foreground inbox polling loop on the chat page.
    func startForegroundCrossDeviceInboxPolling() {
        guard endpointRole == .cloud else { return }
        guard crossDeviceInboxPollingTask == nil,
              !isCrossDeviceEventStreamConnected || !deviceEventsPollSupported else { return }
        crossDeviceInboxPollingTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                for slot in [self, self.mac] {
                    for event in slot.retryDelegatedResults.values {
                        slot.writeBackUnifiedDelegatedResultIfNeeded(for: event)
                    }
                }
                if self.client != nil {
                    if !self.isCrossDeviceEventStreamConnected {
                        if self.cloudFeatureAvailability.crossDeviceInboxSupported {
                            _ = await self.pollCrossDeviceInboxOnce()
                        } else {
                            await self.refreshPendingCrossDeviceApprovals()
                        }
                    }
                    if !self.deviceEventsPollSupported || !self.cloudFeatureAvailability.crossDeviceInboxSupported {
                        await self.refreshIncomingHandoffs()
                    }
                }
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    func stopForegroundCrossDeviceInboxPolling() {
        crossDeviceInboxPollingTask?.cancel()
        crossDeviceInboxPollingTask = nil
    }

    func approvalTarget(for item: IOSPendingApprovalItem) -> String {
        // The approval comes from the device that will execute the action.
        guard let id = item.sourceDeviceId?.nilIfBlank else { return connection?.name ?? resolvedSourceDeviceName(for: item) }
        return pairedDevicesCapabilities.first(where: { $0.deviceId == id })?.deviceName.nilIfBlank ?? id
    }

    func resolvedSourceDeviceName(for item: IOSPendingApprovalItem) -> String {
        if let deviceId = item.sourceDeviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !deviceId.isEmpty,
           let matched = pairedDevicesCapabilities.first(where: { $0.deviceId == deviceId })?.deviceName.trimmingCharacters(in: .whitespacesAndNewlines),
           !matched.isEmpty {
            return matched
        }
        return item.sourcePlatform.map(CrossDeviceCapabilityDisplay.platformName) ?? "其他设备"
    }

    func makeApprovalCard(for item: IOSPendingApprovalItem, cardId: String) -> CrossDeviceCard {
        Self.makeApprovalCard(
            for: item,
            cardId: cardId,
            sourceDeviceNameOverride: resolvedSourceDeviceName(for: item)
        )
    }

    static func makeApprovalCard(
        for item: IOSPendingApprovalItem,
        cardId: String,
        sourceDeviceNameOverride: String? = nil
    ) -> CrossDeviceCard {
        let resolvedName = sourceDeviceNameOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        return CrossDeviceCard(
            kind: .approval,
            cardId: cardId,
            sourceDeviceId: item.sourceDeviceId ?? "",
            sourceDeviceName: (resolvedName?.isEmpty == false ? resolvedName! : nil)
                ?? item.sourcePlatform.map(CrossDeviceCapabilityDisplay.platformName)
                ?? "其他设备",
            title: "待你确认",
            status: .pending,
            createdAt: item.createdAtMs,
            payload: CrossDeviceCardPayload(
                requestId: item.id,
                actionSummary: item.displayDetail,
                riskLevel: item.riskLevel,
                expiresAt: item.expiresAtMs,
                requiresLocalApproval: item.requiresLocalApproval
            )
        )
    }

    static func makeIncomingHandoffCard(for item: IOSHandoffItem, cardId: String) -> CrossDeviceCard {
        CrossDeviceCard(
            kind: .handoff,
            cardId: cardId,
            sourceDeviceId: item.sourceDeviceId,
            sourceDeviceName: item.sourceDeviceName,
            title: item.title?.isEmpty == false ? item.title! : "来自 \(item.sourceDeviceName) 的对话",
            status: .pending,
            createdAt: item.createdAtMs,
            payload: CrossDeviceCardPayload(
                summary: item.summary,
                handoffId: item.id,
                direction: "in",
                messageCount: item.resolvedMessages.count,
                pendingTask: item.pendingTask
            )
        )
    }

    static func makeIncomingRelayCard(for item: IOSRelayItemMetadata, cardId: String) -> CrossDeviceCard {
        if item.mimeType.lowercased().hasPrefix("video/") {
            return CrossDeviceCard(
                kind: .screen,
                cardId: cardId,
                sourceDeviceId: item.sourceDeviceId,
                sourceDeviceName: item.sourceDeviceName,
                title: item.filename ?? "\(item.sourceDeviceName) 录屏",
                status: .done,
                createdAt: item.createdAtMs,
                payload: CrossDeviceCardPayload(videoRef: item.id)
            )
        }
        return CrossDeviceCard(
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
    }

    /// Saves received cross-device binary files / screenshots under Application Support so cards survive restarts.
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
            case let m where m.contains("mp4"): ext = "mp4"
            case let m where m.contains("quicktime"): ext = "mov"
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
            .appendingPathComponent("AmberCrossDeviceMedia", isDirectory: true)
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

// MARK: - SwiftUI Components (Approve Anywhere, Conversation Handoff, Remote Screen Peek)

struct IOSCrossDeviceApprovalsBanner: View {
    let store: MacGatewayStore
    /// 当前对话页时间线中已展示的跨端审批 `requestId` 集合，用于抑制顶部重复悬浮横幅。
    var suppressedRequestIds: Set<String> = []
    @State private var answerTextById: [String: String] = [:]

    static func visibleItems(
        allPending: [IOSPendingApprovalItem],
        suppressedRequestIds: Set<String>
    ) -> [IOSPendingApprovalItem] {
        let countByID = Dictionary(grouping: allPending, by: \.id).mapValues(\.count)
        return allPending.filter { item in
            item.isAskUser || countByID[item.id] != 1 || !suppressedRequestIds.contains(item.id)
        }
    }

    var body: some View {
        let items = Self.visibleItems(
            allPending: store.allPendingCrossDeviceApprovals,
            suppressedRequestIds: suppressedRequestIds
        )
        if !items.isEmpty {
            VStack(spacing: 8) {
                ForEach(items.prefix(2), id: \.sourceKey) { item in
                    approvalCard(item)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 6)
        }
    }

    @ViewBuilder
    private func approvalCard(_ item: IOSPendingApprovalItem) -> some View {
        let busy = store.slot(for: item.endpointRole).busyCrossDeviceApprovalIds.contains(item.id)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: item.isAskUser ? "questionmark.circle.fill" : (item.isHighRiskOrL3 ? "exclamationmark.shield.fill" : "checkmark.shield.fill"))
                    .foregroundStyle(AmberTheme.accent)
                    .font(.subheadline)
                Text(item.isAskUser ? "跨端待你回答" : "跨端待你确认")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if item.sourceDeviceId != nil || item.sourcePlatform != nil {
                    Text(store.resolvedSourceDeviceName(for: item))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AmberTheme.muted)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(AmberTheme.surfaceElevated, in: Capsule())
                }
            }

            Text(item.displayDetail)
                .font(.footnote)
                .foregroundStyle(AmberTheme.muted)
                .lineLimit(3)

            if item.isAskUser {
                if let options = item.options, !options.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(options, id: \.self) { opt in
                                Button(opt) {
                                    submitBannerDecision(item: item, decision: "answer", answer: opt)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(AmberTheme.accent)
                                .controlSize(.small)
                                .disabled(busy)
                            }
                        }
                    }
                }
                HStack(spacing: 8) {
                    TextField("输入回复…", text: Binding(
                        get: { answerTextById[item.sourceKey] ?? "" },
                        set: { answerTextById[item.sourceKey] = $0 }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.footnote)
                    Button(busy ? "提交中…" : "发送") {
                        let text = (answerTextById[item.sourceKey] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { return }
                        submitBannerDecision(item: item, decision: "answer", answer: text)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AmberTheme.accent)
                    .controlSize(.small)
                    .disabled(busy || (answerTextById[item.sourceKey] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("忽略", role: .destructive) {
                        submitBannerDecision(item: item, decision: "deny")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(busy)
                }
            } else {
                HStack(spacing: 8) {
                    Button(busy ? "处理中…" : ((item.isHighRiskOrL3 || item.requiresLocalApproval) ? "验证并批准" : "批准")) {
                        submitBannerDecision(item: item, decision: "approve")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AmberTheme.accent)
                    .controlSize(.small)
                    .disabled(busy)
                    Button("拒绝", role: .destructive) {
                        submitBannerDecision(item: item, decision: "deny")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(busy)
                    Spacer()
                }
            }
            if let errorText = store.crossDeviceApprovalError(for: item), !errorText.isEmpty {
                Text(verbatim: errorText)
                    .font(.caption)
                    .foregroundStyle(MacDelegationSemanticInk.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(AmberTheme.border.opacity(0.6), lineWidth: 0.75)
        )
    }

    private func submitBannerDecision(item: IOSPendingApprovalItem, decision: String, answer: String? = nil) {
        guard !store.slot(for: item.endpointRole).busyCrossDeviceApprovalIds.contains(item.id) else { return }
        Task {
            let ok = await store.resolveCrossDeviceApproval(item: item, decision: decision, answer: answer)
            if ok {
                answerTextById.removeValue(forKey: item.sourceKey)
            }
        }
    }
}

struct IOSIncomingHandoffBanner: View {
    let store: MacGatewayStore
    let onAccept: (IOSHandoffItem) -> Void

    var body: some View {
        if let latest = store.allIncomingHandoffs.first(where: { !$0.isUnifiedRoundtripRequest }) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AmberTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("继续来自 \(latest.sourceDeviceName) 的对话")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(1)
                    Text(latest.title ?? latest.summary)
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button("续聊") {
                    onAccept(latest)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button {
                    Task { await store.dismissIncomingHandoff(latest) }
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AmberTheme.muted)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(AmberTheme.accent.opacity(0.35), lineWidth: 0.75)
            )
            .padding(.horizontal, 14)
            .padding(.top, 4)
        }
    }
}

struct IOSRemoteScreenPeekSheet: View {
    let store: MacGatewayStore
    var targetDeviceId: String? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let data = store.remoteScreenPeekImageData, let image = UIImage(data: data) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                        .padding(.horizontal, 16)
                } else {
                    ContentUnavailableView(
                        store.isPeekingRemoteScreen ? "正在获取屏幕画面…" : "远程看屏",
                        systemImage: "display",
                        description: Text(store.remoteScreenPeekStatus ?? "点击刷新查看在线设备的实时画面")
                    )
                }
                if let status = store.remoteScreenPeekStatus, store.remoteScreenPeekImageData != nil {
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(AmberTheme.muted)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                }
                HStack(spacing: 12) {
                    Button {
                        Task { _ = await store.requestRemoteScreenSnapshot(deviceId: targetDeviceId) }
                    } label: {
                        Label(store.isPeekingRemoteScreen ? "刷新中…" : CrossDeviceCard.refreshScreenTitle, systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isPeekingRemoteScreen)

                    if let data = store.remoteScreenPeekImageData {
                        Button {
                            let savedPath = MacGatewayStore.persistCrossDeviceMedia(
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
                                payload: CrossDeviceCardPayload(imageRef: savedPath)
                            )
                            Task {
                                if await store.activeCrossDeviceCardInserter?(card, nil) == true {
                                    store.activeRemoteScreenCardID = card.cardId
                                }
                                dismiss()
                            }
                        } label: {
                            Label("发到对话", systemImage: "bubble.left.and.text.bubble.right")
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.horizontal, 20)
            }
            .padding(.vertical, 16)
            .navigationTitle(store.remoteScreenPeekDeviceName ?? "远程看屏")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .task(id: targetDeviceId) {
                _ = await store.requestRemoteScreenSnapshot(deviceId: targetDeviceId)
            }
        }
    }
}

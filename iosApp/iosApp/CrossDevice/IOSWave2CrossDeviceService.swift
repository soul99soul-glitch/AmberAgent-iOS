import Foundation
import ImageIO
import Network
import SwiftUI
import UIKit

// MARK: - Wave 2 Locked Wire DTOs (#3 Approvals, #5 Todos, #7 Handoff & Screen Peek)

struct IOSPendingApprovalItem: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var kind: String
    var sessionId: String? = nil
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
        case id, kind, sessionId, workItemId, toolCallId, toolName, detail, highRisk, riskLevel, requiresLocalApproval
        case sourceDeviceId, sourcePlatform, question, options, createdAtMs, expiresAtMs
    }

    var isAskUser: Bool { kind == "ask_user" }
    var isHighRiskOrL3: Bool { highRisk || riskLevel.uppercased() == "L3" }
    var sourceKey: String { "\(endpointRole.rawValue):\(pairingDeviceId ?? ""):\(id)" }
}

struct IOSPendingApprovalsResponse: Codable, Equatable, Sendable {
    var items: [IOSPendingApprovalItem]
    var serverTimeMs: Int64
}

struct IOSApprovalResolveRequest: Codable, Equatable, Sendable {
    var decision: String
    var answer: String? = nil
    var reason: String? = nil
    var actorDeviceId: String? = nil
    var actorPlatform: String? = nil
    var trustedForeground: Bool? = nil
    var biometricVerified: Bool? = nil
}

struct IOSApprovalResolveResponse: Codable, Equatable, Sendable {
    var resolved: Bool
    var id: String
    var status: String
}

struct IOSSyncTodoItem: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var title: String
    var notes: String? = nil
    var status: String = "open"
    var dueAtMs: Int64? = nil
    var priority: Int? = nil
    var sourceDeviceId: String? = nil
    var updatedAtMs: Int64
    var deletedAtMs: Int64? = nil
}

struct IOSTodoListResponse: Codable, Equatable, Sendable {
    var items: [IOSSyncTodoItem]
    var serverTimeMs: Int64
}

struct IOSTodoBatchRequest: Codable, Equatable, Sendable {
    var items: [IOSSyncTodoItem]
}

struct IOSTodoBatchResponse: Codable, Equatable, Sendable {
    var items: [IOSSyncTodoItem]
    var mergedCount: Int
    var serverTimeMs: Int64
}

struct IOSHandoffRecentMessage: Codable, Equatable, Sendable {
    var role: String
    var text: String
}

struct IOSHandoffCreateRequest: Codable, Equatable, Sendable {
    var conversationId: String? = nil
    var workItemId: String? = nil
    var host: String = "cloud"
    var title: String? = nil
    var summary: String
    var recentMessages: [IOSHandoffRecentMessage]? = nil
    var targetDeviceId: String? = nil
    var targetPlatform: String? = nil
}

struct IOSHandoffItem: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var conversationId: String? = nil
    var workItemId: String? = nil
    var host: String
    var title: String? = nil
    var summary: String
    var recentMessages: [IOSHandoffRecentMessage] = []
    var sourceDeviceId: String
    var sourceDeviceName: String
    var sourcePlatform: String
    var targetDeviceId: String? = nil
    var targetPlatform: String? = nil
    var createdAtMs: Int64
    var expiresAtMs: Int64
    var endpointRole: MacGatewayEndpointRole = .cloud
    var pairingDeviceId: String? = nil

    private enum CodingKeys: String, CodingKey {
        case id, conversationId, workItemId, host, title, summary, recentMessages, sourceDeviceId, sourceDeviceName
        case sourcePlatform, targetDeviceId, targetPlatform, createdAtMs, expiresAtMs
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

struct IOSRemoteScreenPeekResponse: Decodable, Equatable, Sendable {
    var status: String
    var deviceId: String? = nil
    var deviceName: String? = nil
    var relayId: String? = nil
    var mimeType: String? = nil
    var dataBase64: String? = nil
    var message: String? = nil
}

// MARK: - MacGatewayClient Wave 2 Transport Extensions

extension MacGatewayClient {
    func fetchPendingApprovals() async throws -> IOSPendingApprovalsResponse {
        let data = try await sendData("GET", "/v2/approvals/pending")
        return try JSONDecoder().decode(IOSPendingApprovalsResponse.self, from: data)
    }

    func resolveApproval(
        id: String,
        request: IOSApprovalResolveRequest,
        trustedForeground: Bool = false,
        biometricVerified: Bool = false
    ) async throws -> IOSApprovalResolveResponse {
        let encodedId = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let bodyData = try encoder.encode(request)
        var headers: [String: String] = [:]
        if trustedForeground {
            headers["X-Amber-Trusted-Foreground"] = "true"
        }
        if biometricVerified {
            headers["X-Amber-Biometric-Verified"] = "true"
        }
        let response = try await requestData(
            "POST",
            "/v2/approvals/\(encodedId)/resolve",
            bodyData: bodyData,
            headers: headers,
            slow: false
        )
        switch response.status {
        case 200..<300:
            return try JSONDecoder().decode(IOSApprovalResolveResponse.self, from: response.data)
        case 401:
            throw MacGatewayError.unauthorized
        case 403:
            let message = Self.extractErrorMessage(from: response.data) ?? "该操作需在目标设备本机确认"
            throw MacGatewayError.forbidden(message)
        case 404:
            throw MacGatewayError.server("审批项不存在或已过期")
        default:
            let message = Self.extractErrorMessage(from: response.data) ?? response.errorCode ?? "HTTP \(response.status)"
            throw MacGatewayError.server(message)
        }
    }

    func fetchSyncedTodos(since: Int64 = 0) async throws -> IOSTodoListResponse {
        let data = try await sendData("GET", "/v2/todos?since=\(max(0, since))")
        return try JSONDecoder().decode(IOSTodoListResponse.self, from: data)
    }

    func pushSyncedTodosBatch(_ items: [IOSSyncTodoItem]) async throws -> IOSTodoBatchResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(IOSTodoBatchRequest(items: items))
        let response = try await requestData("POST", "/v2/todos/batch", bodyData: body, slow: false)
        switch response.status {
        case 200..<300:
            return try JSONDecoder().decode(IOSTodoBatchResponse.self, from: response.data)
        case 401:
            throw MacGatewayError.unauthorized
        default:
            let message = Self.extractErrorMessage(from: response.data) ?? response.errorCode ?? "HTTP \(response.status)"
            throw MacGatewayError.server(message)
        }
    }

    func createHandoff(_ request: IOSHandoffCreateRequest) async throws -> IOSHandoffItem {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(request)
        let response = try await requestData("POST", "/v2/handoff", bodyData: body, slow: false)
        switch response.status {
        case 200..<300:
            return try JSONDecoder().decode(IOSHandoffItem.self, from: response.data)
        case 401:
            throw MacGatewayError.unauthorized
        default:
            let message = Self.extractErrorMessage(from: response.data) ?? response.errorCode ?? "HTTP \(response.status)"
            throw MacGatewayError.server(message)
        }
    }

    func fetchLatestHandoffs(since: Int64 = 0) async throws -> IOSHandoffListResponse {
        let data = try await sendData("GET", "/v2/handoff/latest?since=\(max(0, since))")
        return try JSONDecoder().decode(IOSHandoffListResponse.self, from: data)
    }

    func deleteHandoff(id: String) async throws -> IOSHandoffDeleteResponse {
        let encodedId = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        let data = try await sendData("DELETE", "/v2/handoff/\(encodedId)")
        return try JSONDecoder().decode(IOSHandoffDeleteResponse.self, from: data)
    }

    func requestRemoteScreenPeek(deviceId: String? = nil, maxEdgePx: Int = 1280) async throws -> IOSRemoteScreenPeekResponse {
        var payload: [String: Any] = ["maxEdgePx": maxEdgePx]
        if let deviceId, !deviceId.isEmpty {
            payload["deviceId"] = deviceId
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let response = try await requestData("POST", "/v2/devices/screen-peek", bodyData: body, slow: true)
        switch response.status {
        case 200..<300:
            return try JSONDecoder().decode(IOSRemoteScreenPeekResponse.self, from: response.data)
        case 401:
            throw MacGatewayError.unauthorized
        default:
            let message = Self.extractErrorMessage(from: response.data) ?? response.errorCode ?? "HTTP \(response.status)"
            throw MacGatewayError.server(message)
        }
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

extension MacGatewayStore {
    static let shareLiveDevicePresenceKey = "macGateway.deviceContext.shareLivePresence.v1"

    /// Combined pending approvals from Cloud and Mac slots.
    var allPendingCrossDeviceApprovals: [IOSPendingApprovalItem] {
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        return (pendingCrossDeviceApprovals + (macSlot?.pendingCrossDeviceApprovals ?? []))
            .filter { ($0.expiresAtMs ?? .max) > now }.sorted { $0.createdAtMs > $1.createdAtMs }
    }

    /// Combined incoming conversation handoffs from Cloud and Mac slots.
    var allIncomingHandoffs: [IOSHandoffItem] {
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        return (incomingHandoffs + (macSlot?.incomingHandoffs ?? []))
            .filter { $0.expiresAtMs > now }.sorted { $0.createdAtMs > $1.createdAtMs }
    }

    func refreshPendingCrossDeviceApprovals() async {
        guard let client, let connection else { return }
        approvalRefreshGeneration += 1
        let generation = approvalRefreshGeneration
        do {
            let response = try await client.fetchPendingApprovals()
            guard self.client === client, approvalRefreshGeneration == generation else { return }
            pendingCrossDeviceApprovals = response.items.map { item in
                var scoped = item
                scoped.endpointRole = endpointRole
                scoped.pairingDeviceId = connection.deviceId
                return scoped
            }
        } catch {
            if forgetIfRevoked(error, for: client) { return }
        }
    }

    @discardableResult
    func resolveCrossDeviceApproval(
        item: IOSPendingApprovalItem,
        decision: String,
        answer: String? = nil,
        reason: String? = nil,
        allowBiometricPrompt: Bool = true
    ) async -> Bool {
        if item.endpointRole != endpointRole {
            guard let owner = macSlot, owner.endpointRole == item.endpointRole else { return false }
            return await owner.resolveCrossDeviceApproval(
                item: item,
                decision: decision,
                answer: answer,
                reason: reason,
                allowBiometricPrompt: allowBiometricPrompt
            )
        }
        guard let client, let connection, connection.deviceId == item.pairingDeviceId,
              pendingCrossDeviceApprovals.contains(item) else { return false }
        if decision == "approve" && item.requiresLocalApproval {
            notice = Notice(text: localized("该高风险操作需在目标设备本机核对后批准"), isError: true)
            return false
        }
        guard !busyCrossDeviceApprovalIds.contains(item.id) else { return false }
        busyCrossDeviceApprovalIds.insert(item.id)
        defer { if self.client === client { busyCrossDeviceApprovalIds.remove(item.id) } }

        var biometricVerified = false
        if decision == "approve" && item.isHighRiskOrL3 {
            guard isApplicationForeground(), allowBiometricPrompt else {
                notice = Notice(text: localized("高风险审批需在前台完成面容或触控 ID 验证"), isError: true)
                return false
            }
            biometricVerified = await verifyBiometricForCrossDeviceApproval(
                reason: localized("确认批准跨端操作「\(item.toolName)」")
            )
            guard biometricVerified else {
                notice = Notice(text: localized("未通过生物识别验证，已取消批准"), isError: true)
                return false
            }
        }

        guard self.client === client, pendingCrossDeviceApprovals.contains(item) else { return false }
        let isForeground = isApplicationForeground()
        if biometricVerified && !isForeground { return false }
        let req = IOSApprovalResolveRequest(
            decision: decision,
            answer: answer,
            reason: reason,
            actorDeviceId: connection.deviceId,
            actorPlatform: "ios",
            trustedForeground: isForeground,
            biometricVerified: biometricVerified
        )
        do {
            let res = try await client.resolveApproval(
                id: item.id,
                request: req,
                trustedForeground: isForeground,
                biometricVerified: biometricVerified
            )
            guard self.client === client, res.resolved, res.id == item.id else { return false }
            approvalRefreshGeneration += 1
            pendingCrossDeviceApprovals.removeAll { $0.id == item.id }
            let feedback: String
            switch res.status {
            case "approved": feedback = localized("已跨端批准「\(item.toolName)」")
            case "denied": feedback = localized("已拒绝「\(item.toolName)」")
            case "answered": feedback = localized("已提交回复")
            default: feedback = localized("该确认已在其他端处理")
            }
            notice = Notice(text: feedback, isError: false)
            return true
        } catch {
            guard self.client === client else { return false }
            if !forgetIfRevoked(error, for: client) {
                notice = Notice(text: error.localizedDescription, isError: true)
            }
            return false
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
                    return localTime > remoteTime || (localTime == remoteTime && item.deletedAtMs != nil && current.deletedAtMs == nil)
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
        let memoryEnabled = isCloudMemorySyncEnabled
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

    func refreshIncomingHandoffs() async {
        guard let client, let connection else { return }
        handoffRefreshGeneration += 1
        let generation = handoffRefreshGeneration
        do {
            let list = try await client.fetchLatestHandoffs(since: 0)
            guard self.client === client, handoffRefreshGeneration == generation else { return }
            incomingHandoffs = list.items.map { item in
                var scoped = item
                scoped.endpointRole = endpointRole
                scoped.pairingDeviceId = connection.deviceId
                return scoped
            }
        } catch {
            _ = forgetIfRevoked(error, for: client)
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
        targetPlatform: String? = nil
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
                    recentMessages: Array(recentMessages.suffix(8)),
                    targetDeviceId: targetDeviceId,
                    targetPlatform: targetPlatform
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
        guard let client, connection?.deviceId == item.pairingDeviceId, incomingHandoffs.contains(item),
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

    /// #7 Remote Screen Peek: invokes Wave 1 `android_virtual_screen_screenshot` + `/v2/relay/items`.
    func requestAndroidScreenPeek(deviceId: String? = nil) async {
        guard endpointRole == .cloud, let client, let connection else {
            remoteScreenPeekStatus = localized("请先配对云端节点后再查看 Android 虚拟屏")
            return
        }
        guard !isPeekingRemoteScreen else { return }
        isPeekingRemoteScreen = true
        remoteScreenPeekStatus = localized("正在连接 Android 虚拟屏…")
        defer { if self.client === client { isPeekingRemoteScreen = false } }

        do {
            let response = try await client.requestRemoteScreenPeek(deviceId: deviceId, maxEdgePx: 1280)
            guard self.client === client else { return }
            if response.status != "ok" {
                remoteScreenPeekStatus = response.message ?? localized("当前没有在线的 Android 虚拟屏设备，请在 Android 端保持连线后重试")
                return
            }
            guard let sender = response.deviceId, deviceId == nil || deviceId == sender else { throw MacGatewayError.invalidResponse }
            let base64: String?
            if let relayId = response.relayId {
                let full = try await client.getRelayItem(id: relayId)
                guard self.client === client else { return }
                guard full.id == relayId, full.sourceDeviceId == sender, full.sourcePlatform == "android",
                      full.kind == "image", full.targetDeviceId == connection.deviceId,
                      full.byteSize > 0 && full.byteSize <= 2 * 1_024 * 1_024 else { throw MacGatewayError.invalidResponse }
                base64 = full.dataBase64
            } else {
                base64 = response.dataBase64
            }
            guard let base64, base64.utf8.count <= ((2 * 1_024 * 1_024 + 2) / 3) * 4,
                  let data = Data(base64Encoded: base64), data.count <= 2 * 1_024 * 1_024,
                  let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) == 1,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...2_048).contains(width),
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...2_048).contains(height) else {
                throw MacGatewayError.invalidResponse
            }
            let name = response.deviceName ?? "Android 虚拟屏"
            remoteScreenPeekDeviceName = name
            remoteScreenPeekImageData = data
            remoteScreenPeekStatus = localized("已更新 \(name) 画面")
        } catch {
            guard self.client === client else { return }
            if !forgetIfRevoked(error, for: client) {
                remoteScreenPeekStatus = localized("暂时无法获取虚拟屏画面：\(error.localizedDescription)")
            }
        }
    }
}

// MARK: - SwiftUI Components (Approve Anywhere, Conversation Handoff, Remote Screen Peek)

struct IOSCrossDeviceApprovalsBanner: View {
    let store: MacGatewayStore
    @State private var answerTextById: [String: String] = [:]

    var body: some View {
        let items = store.allPendingCrossDeviceApprovals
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
                    .foregroundStyle(item.isHighRiskOrL3 ? Color.orange : AmberTheme.accent)
                    .font(.subheadline)
                Text(item.isAskUser ? "跨端待你回答" : "跨端待你确认 · \(item.toolName)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let platform = item.sourcePlatform {
                    Text(platform.uppercased())
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AmberTheme.muted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(AmberTheme.surfaceElevated, in: Capsule())
                }
            }

            Text(item.question ?? item.detail)
                .font(.footnote)
                .foregroundStyle(AmberTheme.muted)
                .lineLimit(3)

            if item.isAskUser {
                if let options = item.options, !options.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(options, id: \.self) { opt in
                                Button(opt) {
                                    Task { _ = await store.resolveCrossDeviceApproval(item: item, decision: "answer", answer: opt) }
                                }
                                .buttonStyle(.borderedProminent)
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
                    Button("发送") {
                        let text = (answerTextById[item.sourceKey] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { return }
                        Task {
                            if await store.resolveCrossDeviceApproval(item: item, decision: "answer", answer: text) {
                                answerTextById.removeValue(forKey: item.sourceKey)
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(busy || (answerTextById[item.sourceKey] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("忽略", role: .destructive) {
                        Task { _ = await store.resolveCrossDeviceApproval(item: item, decision: "deny") }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(busy)
                }
            } else {
                HStack(spacing: 8) {
                    if item.requiresLocalApproval {
                        Label("需在目标设备本机批准", systemImage: "lock.shield")
                            .font(.caption)
                            .foregroundStyle(AmberTheme.muted)
                    } else {
                        Button(item.isHighRiskOrL3 ? "验证并批准" : "批准") {
                            Task { _ = await store.resolveCrossDeviceApproval(item: item, decision: "approve") }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(busy)
                    }
                    Button("拒绝", role: .destructive) {
                        Task { _ = await store.resolveCrossDeviceApproval(item: item, decision: "deny") }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(busy)
                    Spacer()
                }
            }
        }
        .padding(12)
        .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(AmberTheme.border.opacity(0.6), lineWidth: 0.75)
        )
    }
}

struct IOSIncomingHandoffBanner: View {
    let store: MacGatewayStore
    let onAccept: (IOSHandoffItem) -> Void

    var body: some View {
        if let latest = store.allIncomingHandoffs.first {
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
                        store.isPeekingRemoteScreen ? "正在获取虚拟屏画面…" : "远程看屏",
                        systemImage: "iphone.and.arrow.forward.outward",
                        description: Text(store.remoteScreenPeekStatus ?? "点击刷新查看在线 Android 虚拟屏实时画面")
                    )
                }
                if let status = store.remoteScreenPeekStatus {
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(AmberTheme.muted)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                }
                Button {
                    Task { await store.requestAndroidScreenPeek() }
                } label: {
                    Label(store.isPeekingRemoteScreen ? "刷新中…" : "刷新画面", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.isPeekingRemoteScreen)
                .padding(.horizontal, 20)
            }
            .padding(.vertical, 16)
            .navigationTitle(store.remoteScreenPeekDeviceName ?? "Android 虚拟屏预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                if store.remoteScreenPeekImageData == nil {
                    await store.requestAndroidScreenPeek()
                }
            }
        }
    }
}

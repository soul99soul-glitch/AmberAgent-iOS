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

struct DesktopApprovalResolveRequest: Codable, Equatable, Sendable {
    var decision: String
    var answer: String? = nil
    var reason: String? = nil
    var actorDeviceId: String? = nil
    var actorPlatform: String? = nil
    var trustedForeground: Bool? = nil
    var biometricVerified: Bool? = nil
}

struct DesktopApprovalResolveResponse: Codable, Equatable, Sendable {
    var resolved: Bool
    var id: String
    var status: String
}

struct DesktopSyncTodoItem: Codable, Equatable, Sendable, Identifiable {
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

struct DesktopTodoListResponse: Codable, Equatable, Sendable {
    var items: [DesktopSyncTodoItem]
    var serverTimeMs: Int64
}

struct DesktopTodoBatchRequest: Codable, Equatable, Sendable {
    var items: [DesktopSyncTodoItem]
}

struct DesktopTodoBatchResponse: Codable, Equatable, Sendable {
    var items: [DesktopSyncTodoItem]
    var mergedCount: Int
    var serverTimeMs: Int64
}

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

struct DesktopRemoteScreenPeekResponse: Decodable, Equatable, Sendable {
    var status: String
    var deviceId: String? = nil
    var deviceName: String? = nil
    var relayId: String? = nil
    var mimeType: String? = nil
    var dataBase64: String? = nil
    var message: String? = nil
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
        var headers: [String: String] = [:]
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

    func fetchLatestHandoffs(since: Int64 = 0) async throws -> HandoffListResponse {
        try decode(await send("GET", "/v2/handoff/latest?since=\(max(0, since))"))
    }

    func deleteHandoff(id: String) async throws -> HandoffDeleteResponse {
        let encodedId = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        return try decode(await send("DELETE", "/v2/handoff/\(encodedId)"))
    }

    func requestRemoteScreenPeek(deviceId: String? = nil, maxEdgePx: Int = 1280) async throws -> DesktopRemoteScreenPeekResponse {
        var payload: [String: Any] = ["maxEdgePx": maxEdgePx]
        if let deviceId, !deviceId.isEmpty { payload["deviceId"] = deviceId }
        return try decode(await send("POST", "/v2/devices/screen-peek", body: payload, slow: true))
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

    func refreshPendingCrossDeviceApprovals() async {
        guard let client = activeCloudClient else { return }
        approvalRefreshGeneration += 1
        let generation = approvalRefreshGeneration
        do {
            let res = try await client.fetchPendingApprovals()
            guard activeCloudClient === client, approvalRefreshGeneration == generation else { return }
            pendingCrossDeviceApprovals = res.items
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
        guard let client = activeCloudClient, let connection, pendingCrossDeviceApprovals.contains(item) else { return false }
        if decision == "approve" && item.requiresLocalApproval {
            notice = .init(text: "该高风险操作需在目标设备本机核对后批准", isError: true)
            return false
        }
        guard !busyCrossDeviceApprovalIds.contains(item.id) else { return false }
        busyCrossDeviceApprovalIds.insert(item.id)
        defer { if activeCloudClient === client { busyCrossDeviceApprovalIds.remove(item.id) } }

        var biometricVerified = false
        if decision == "approve", item.isHighRiskOrL3 {
            guard NSApp.isActive else { return false }
            let context = LAContext()
            biometricVerified = (try? await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                localizedReason: "确认批准跨端操作「\(item.toolName)」")) == true
            guard activeCloudClient === client else { return false }
            guard biometricVerified, NSApp.isActive else {
                notice = .init(text: "高风险审批需在 App 前台完成生物识别验证", isError: true)
                return false
            }
        }
        guard activeCloudClient === client, pendingCrossDeviceApprovals.contains(item) else { return false }
        let isActive = NSApp.isActive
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
            let msg: String
            switch res.status {
            case "approved": msg = "已跨端批准「\(item.toolName)」"
            case "denied": msg = "已拒绝「\(item.toolName)」"
            case "answered": msg = "已提交回复"
            default: msg = "该确认已在其他端处理"
            }
            notice = .init(text: msg, isError: false)
            return true
        } catch {
            guard activeCloudClient === client else { return false }
            if !handleWave2Error(error, for: client) {
                notice = .init(text: error.localizedDescription, isError: true)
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
        let todosOK = await syncCloudTodos()
        guard activeCloudClient === client else { return }
        if isMemorySyncEnabled { await syncMemoryNow() }
        guard activeCloudClient === client else { return }
        await refreshRules()
        guard activeCloudClient === client else { return }
        await syncSoulNow()
        guard activeCloudClient === client else { return }

        var pending: [String] = []
        if !todosOK { pending.append("待办") }
        if isMemorySyncEnabled && lastMemorySyncError != nil { pending.append("记忆") }
        if rulesError != nil || isRefreshingRules || isMutatingRule { pending.append("规则") }
        if lastSoulSyncError != nil { pending.append("人设") }
        lastUnifiedSyncAt = Date()
        let synced = isMemorySyncEnabled ? "待办、记忆、规则与人设已同步" : "待办、规则与人设已同步，记忆同步已关闭"
        let summary = pending.isEmpty ? synced : "以下内容暂未同步：\(pending.joined(separator: "、"))"
        lastUnifiedSyncSummary = summary
        notice = .init(text: summary, isError: !pending.isEmpty)
    }

    func refreshIncomingHandoffs() async {
        guard let client = activeCloudClient else { return }
        handoffRefreshGeneration += 1
        let generation = handoffRefreshGeneration
        do {
            let list = try await client.fetchLatestHandoffs(since: 0)
            guard activeCloudClient === client, handoffRefreshGeneration == generation else { return }
            incomingHandoffs = list.items
        } catch {
            _ = handleWave2Error(error, for: client)
        }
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

    func requestAndroidScreenPeek(deviceId: String? = nil) async {
        guard let client = activeCloudClient, let connection else {
            remoteScreenPeekStatus = "请先配对云端节点后再查看 Android 虚拟屏"
            return
        }
        guard !isPeekingRemoteScreen else { return }
        isPeekingRemoteScreen = true
        remoteScreenPeekStatus = "正在连接 Android 虚拟屏…"
        defer { if activeCloudClient === client { isPeekingRemoteScreen = false } }
        do {
            let response = try await client.requestRemoteScreenPeek(deviceId: deviceId, maxEdgePx: 1280)
            guard activeCloudClient === client else { return }
            if response.status != "ok" {
                remoteScreenPeekStatus = response.message ?? "当前没有在线的 Android 虚拟屏设备，请在 Android 端保持连线后重试"
                return
            }
            guard let sender = response.deviceId, deviceId == nil || deviceId == sender else { throw DesktopCloudError.invalidResponse }
            let base64: String?
            if let relayId = response.relayId {
                let full = try await client.getRelayItem(id: relayId)
                guard activeCloudClient === client else { return }
                guard full.id == relayId, full.sourceDeviceId == sender, full.sourcePlatform == "android",
                      full.kind == "image", full.targetDeviceId == connection.deviceId,
                      full.byteSize > 0 && full.byteSize <= 2 * 1_024 * 1_024 else { throw DesktopCloudError.invalidResponse }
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
                throw DesktopCloudError.invalidResponse
            }
            let name = response.deviceName ?? "Android 虚拟屏"
            remoteScreenPeekDeviceName = name
            remoteScreenPeekImageData = data
            remoteScreenPeekStatus = "已更新 \(name) 画面"
        } catch {
            guard activeCloudClient === client else { return }
            if !handleWave2Error(error, for: client) {
                remoteScreenPeekStatus = "暂时无法获取虚拟屏画面：\(error.localizedDescription)"
            }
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
                Text(item.isAskUser ? "跨端待你回答" : "跨端待你确认 · \(item.toolName)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(DesktopTheme.ink)
                Spacer()
                if let platform = item.sourcePlatform {
                    Text(platform.uppercased())
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
            }
            Text(item.question ?? item.detail)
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
                    if item.requiresLocalApproval {
                        Text("需在目标设备本机批准")
                            .font(.system(size: 11))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    } else {
                        Button("批准") {
                            Task { _ = await store.resolveCrossDeviceApproval(item: item, decision: "approve") }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(busy)
                    }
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

    var body: some View {
        if let latest = store.incomingHandoffs.first(where: { $0.expiresAtMs > Int64(Date().timeIntervalSince1970 * 1_000) }) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.branch")
                    .foregroundStyle(DesktopTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("继续来自 \(latest.sourceDeviceName) 的对话")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                    Text(latest.title ?? latest.summary)
                        .font(.system(size: 11))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("续聊") { onAccept(latest) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                Button("忽略") {
                    Task { await store.dismissIncomingHandoff(latest) }
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(DesktopTheme.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(DesktopTheme.accent.opacity(0.35), lineWidth: 1)
            )
            .padding(.horizontal, 16)
            .padding(.top, 4)
        }
    }
}

struct DesktopRemoteScreenPeekSheet: View {
    let store: DesktopCloudSelfStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text(store.remoteScreenPeekDeviceName ?? "Android 虚拟屏预览")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button("刷新") { Task { await store.requestAndroidScreenPeek() } }
                    .disabled(store.isPeekingRemoteScreen)
                Button("关闭") { dismiss() }
            }
            if let data = store.remoteScreenPeekImageData, let image = NSImage(data: data) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 420, maxHeight: 540)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "iphone.and.arrow.forward.outward")
                        .font(.system(size: 28))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                    Text(store.remoteScreenPeekStatus ?? "点击刷新查看在线 Android 虚拟屏画面")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .multilineTextAlignment(.center)
                }
                .frame(width: 340, height: 240)
            }
            if let status = store.remoteScreenPeekStatus {
                Text(status)
                    .font(.system(size: 11))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }
        }
        .padding(18)
        .frame(minWidth: 380)
        .task {
            if store.remoteScreenPeekImageData == nil {
                await store.requestAndroidScreenPeek()
            }
        }
    }
}

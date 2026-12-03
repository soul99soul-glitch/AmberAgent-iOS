import Foundation

public struct HandoffRecentMessage: Codable, Equatable, Sendable {
    public var role: String
    public var text: String

    public init(role: String, text: String) {
        self.role = role
        self.text = text
    }
}

public struct HandoffCreateRequest: Codable, Equatable, Sendable {
    public var conversationId: String?
    public var workItemId: String?
    public var host: String
    public var title: String?
    public var summary: String
    public var recentMessages: [HandoffRecentMessage]?
    public var targetDeviceId: String?
    public var targetPlatform: String?

    public init(
        conversationId: String? = nil,
        workItemId: String? = nil,
        host: String = "mac",
        title: String? = nil,
        summary: String,
        recentMessages: [HandoffRecentMessage]? = nil,
        targetDeviceId: String? = nil,
        targetPlatform: String? = nil
    ) {
        self.conversationId = conversationId
        self.workItemId = workItemId
        self.host = host
        self.title = title
        self.summary = summary
        self.recentMessages = recentMessages
        self.targetDeviceId = targetDeviceId
        self.targetPlatform = targetPlatform
    }
}

public struct HandoffItem: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var conversationId: String?
    public var workItemId: String?
    public var host: String
    public var title: String?
    public var summary: String
    public var recentMessages: [HandoffRecentMessage]
    public var sourceDeviceId: String
    public var sourceDeviceName: String
    public var sourcePlatform: String
    public var targetDeviceId: String?
    public var targetPlatform: String?
    public var createdAtMs: Int64
    public var expiresAtMs: Int64

    public init(
        id: String,
        conversationId: String? = nil,
        workItemId: String? = nil,
        host: String,
        title: String? = nil,
        summary: String,
        recentMessages: [HandoffRecentMessage] = [],
        sourceDeviceId: String,
        sourceDeviceName: String,
        sourcePlatform: String,
        targetDeviceId: String? = nil,
        targetPlatform: String? = nil,
        createdAtMs: Int64,
        expiresAtMs: Int64
    ) {
        self.id = id
        self.conversationId = conversationId
        self.workItemId = workItemId
        self.host = host
        self.title = title
        self.summary = summary
        self.recentMessages = recentMessages
        self.sourceDeviceId = sourceDeviceId
        self.sourceDeviceName = sourceDeviceName
        self.sourcePlatform = sourcePlatform
        self.targetDeviceId = targetDeviceId
        self.targetPlatform = targetPlatform
        self.createdAtMs = createdAtMs
        self.expiresAtMs = expiresAtMs
    }
}

public struct HandoffListResponse: Codable, Equatable, Sendable {
    public var items: [HandoffItem]
    public var serverTimeMs: Int64

    public init(items: [HandoffItem], serverTimeMs: Int64) {
        self.items = items
        self.serverTimeMs = serverTimeMs
    }
}

public struct HandoffDeleteResponse: Codable, Equatable, Sendable {
    public var deleted: Bool
    public var id: String

    public init(deleted: Bool, id: String) {
        self.deleted = deleted
        self.id = id
    }
}

public enum HandoffCreateOutcome: Equatable, Sendable {
    case created(HandoffItem)
    case invalid(status: Int, error: String)
}

/// Bounded in-memory TTL store for cross-device conversation handoff (`/v2/handoff`).
/// Wire-identical to `cloud-daemon` `HandoffStore.kt`.
public final class HandoffStore: @unchecked Sendable {
    public static let ttlSeconds: Int64 = 900
    public static let maxItems: Int = 32
    public static let maxTitleChars: Int = 160
    public static let maxSummaryChars: Int = 2_000
    public static let maxRecentMessages: Int = 12
    public static let maxMessageTextChars: Int = 1_000

    public static let allowedHosts: Set<String> = ["cloud", "mac", "local"]
    public static let allowedPlatforms: Set<String> = ["ios", "macos", "android", "harmony"]
    public static let allowedMessageRoles: Set<String> = ["user", "assistant", "system"]

    private let lock = NSLock()
    private let clockMs: () -> Int64
    private let maxItems: Int
    private let ttlSeconds: Int64
    private var order: [String] = []
    private var itemsById: [String: HandoffItem] = [:]

    public init(
        clockMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) },
        maxItems: Int = HandoffStore.maxItems,
        ttlSeconds: Int64 = HandoffStore.ttlSeconds
    ) {
        self.clockMs = clockMs
        self.maxItems = maxItems
        self.ttlSeconds = ttlSeconds
    }

    public func create(
        sourceDeviceId: String,
        sourceDeviceName: String,
        sourcePlatform: String,
        request: HandoffCreateRequest
    ) -> HandoffCreateOutcome {
        let host = request.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.allowedHosts.contains(host) else {
            return .invalid(status: 400, error: "invalid_handoff_host")
        }
        let summary = String(request.summary.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxSummaryChars))
        guard !summary.isEmpty else {
            return .invalid(status: 400, error: "empty_handoff_summary")
        }
        let targetDeviceId = request.targetDeviceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedTargetDeviceId = (targetDeviceId?.isEmpty == false) ? targetDeviceId : nil
        if let target = normalizedTargetDeviceId, target.count > 128 || target.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            return .invalid(status: 400, error: "invalid_target_device")
        }
        let targetPlatform = request.targetPlatform?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedTargetPlatform = (targetPlatform?.isEmpty == false) ? targetPlatform : nil
        if let tp = normalizedTargetPlatform, !Self.allowedPlatforms.contains(tp) {
            return .invalid(status: 400, error: "invalid_target_platform")
        }
        let conversationId = request.conversationId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyHandoff.map { String($0.prefix(128)) }
        let workItemId = request.workItemId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyHandoff.map { String($0.prefix(128)) }
        let title = request.title?
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmptyHandoff
            .map { String($0.prefix(Self.maxTitleChars)) }

        let rawMessages = request.recentMessages ?? []
        guard rawMessages.count <= Self.maxRecentMessages else {
            return .invalid(status: 400, error: "too_many_recent_messages")
        }
        var cleanMessages: [HandoffRecentMessage] = []
        for msg in rawMessages {
            let role = msg.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard Self.allowedMessageRoles.contains(role) else {
                return .invalid(status: 400, error: "invalid_message_role")
            }
            let text = String(msg.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxMessageTextChars))
            if !text.isEmpty {
                cleanMessages.append(HandoffRecentMessage(role: role, text: text))
            }
        }

        let now = clockMs()
        let item = HandoffItem(
            id: "hnd_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(24))",
            conversationId: conversationId,
            workItemId: workItemId,
            host: host,
            title: title,
            summary: summary,
            recentMessages: cleanMessages,
            sourceDeviceId: sourceDeviceId,
            sourceDeviceName: String(sourceDeviceName.prefix(64)),
            sourcePlatform: sourcePlatform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmptyHandoff ?? "ios",
            targetDeviceId: normalizedTargetDeviceId,
            targetPlatform: normalizedTargetPlatform,
            createdAtMs: now,
            expiresAtMs: now + ttlSeconds * 1_000
        )

        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked(now: now)
        while order.count >= maxItems, let oldest = order.first {
            order.removeFirst()
            itemsById.removeValue(forKey: oldest)
        }
        order.append(item.id)
        itemsById[item.id] = item
        return .created(item)
    }

    public func listLatestForTarget(deviceId: String, platform: String, sinceMs: Int64 = 0) -> HandoffListResponse {
        lock.lock()
        defer { lock.unlock() }
        let now = clockMs()
        pruneExpiredLocked(now: now)
        let normPlatform = platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matched = order.compactMap { itemsById[$0] }
            .filter { $0.createdAtMs > sinceMs }
            .filter { Self.isTarget($0, deviceId: deviceId, platform: normPlatform) }
            .sorted { $0.createdAtMs > $1.createdAtMs }
        return HandoffListResponse(items: matched, serverTimeMs: now)
    }

    public func delete(id: String, deviceId: String, platform: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = clockMs()
        pruneExpiredLocked(now: now)
        let cleanId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let item = itemsById[cleanId] else { return false }
        let normPlatform = platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.canAccess(item, deviceId: deviceId, platform: normPlatform) else { return false }
        itemsById.removeValue(forKey: cleanId)
        order.removeAll { $0 == cleanId }
        return true
    }

    public func delete(id: String, device: PairedDevice) -> Bool {
        delete(id: id, deviceId: device.id, platform: device.platform.rawValue)
    }

    private static func isTarget(_ item: HandoffItem, deviceId: String, platform: String) -> Bool {
        if let targetId = item.targetDeviceId {
            return targetId == deviceId
        }
        if let targetPlatform = item.targetPlatform {
            return targetPlatform == platform && item.sourceDeviceId != deviceId
        }
        return item.sourceDeviceId != deviceId
    }

    private static func canAccess(_ item: HandoffItem, deviceId: String, platform: String) -> Bool {
        item.sourceDeviceId == deviceId || isTarget(item, deviceId: deviceId, platform: platform)
    }

    private func pruneExpiredLocked(now: Int64) {
        var remaining: [String] = []
        remaining.reserveCapacity(order.count)
        for id in order {
            if let item = itemsById[id], now < item.expiresAtMs {
                remaining.append(id)
            } else {
                itemsById.removeValue(forKey: id)
            }
        }
        order = remaining
    }
}

private extension String {
    var nilIfEmptyHandoff: String? { isEmpty ? nil : self }
}

import Foundation

public struct RelayItemCreateRequest: Codable, Equatable, Sendable {
    public var kind: String
    public var targetDeviceId: String?
    public var targetPlatform: String?
    public var mimeType: String
    public var filename: String?
    public var text: String?
    public var dataBase64: String?
    public var ttlSeconds: Int?

    public init(
        kind: String,
        targetDeviceId: String? = nil,
        targetPlatform: String? = nil,
        mimeType: String,
        filename: String? = nil,
        text: String? = nil,
        dataBase64: String? = nil,
        ttlSeconds: Int? = nil
    ) {
        self.kind = kind
        self.targetDeviceId = targetDeviceId
        self.targetPlatform = targetPlatform
        self.mimeType = mimeType
        self.filename = filename
        self.text = text
        self.dataBase64 = dataBase64
        self.ttlSeconds = ttlSeconds
    }
}

public struct RelayItemMetadata: Codable, Equatable, Sendable {
    public var id: String
    public var kind: String
    public var sourceDeviceId: String
    public var sourceDeviceName: String
    public var sourcePlatform: String
    public var targetDeviceId: String?
    public var targetPlatform: String?
    public var mimeType: String
    public var filename: String?
    public var byteSize: Int64
    public var textPreview: String?
    public var createdAtMs: Int64
    public var expiresAtMs: Int64

    public init(
        id: String,
        kind: String,
        sourceDeviceId: String,
        sourceDeviceName: String,
        sourcePlatform: String,
        targetDeviceId: String? = nil,
        targetPlatform: String? = nil,
        mimeType: String,
        filename: String? = nil,
        byteSize: Int64,
        textPreview: String? = nil,
        createdAtMs: Int64,
        expiresAtMs: Int64
    ) {
        self.id = id
        self.kind = kind
        self.sourceDeviceId = sourceDeviceId
        self.sourceDeviceName = sourceDeviceName
        self.sourcePlatform = sourcePlatform
        self.targetDeviceId = targetDeviceId
        self.targetPlatform = targetPlatform
        self.mimeType = mimeType
        self.filename = filename
        self.byteSize = byteSize
        self.textPreview = textPreview
        self.createdAtMs = createdAtMs
        self.expiresAtMs = expiresAtMs
    }
}

public struct RelayItemFull: Codable, Equatable, Sendable {
    public var id: String
    public var kind: String
    public var sourceDeviceId: String
    public var sourceDeviceName: String
    public var sourcePlatform: String
    public var targetDeviceId: String?
    public var targetPlatform: String?
    public var mimeType: String
    public var filename: String?
    public var byteSize: Int64
    public var textPreview: String?
    public var createdAtMs: Int64
    public var expiresAtMs: Int64
    public var text: String?
    public var dataBase64: String?

    public init(metadata: RelayItemMetadata, text: String?, dataBase64: String?) {
        self.id = metadata.id
        self.kind = metadata.kind
        self.sourceDeviceId = metadata.sourceDeviceId
        self.sourceDeviceName = metadata.sourceDeviceName
        self.sourcePlatform = metadata.sourcePlatform
        self.targetDeviceId = metadata.targetDeviceId
        self.targetPlatform = metadata.targetPlatform
        self.mimeType = metadata.mimeType
        self.filename = metadata.filename
        self.byteSize = metadata.byteSize
        self.textPreview = metadata.textPreview
        self.createdAtMs = metadata.createdAtMs
        self.expiresAtMs = metadata.expiresAtMs
        self.text = text
        self.dataBase64 = dataBase64
    }
}

public struct RelayItemListResponse: Codable, Equatable, Sendable {
    public var items: [RelayItemMetadata]
    public var serverTimeMs: Int64

    public init(items: [RelayItemMetadata], serverTimeMs: Int64) {
        self.items = items
        self.serverTimeMs = serverTimeMs
    }
}

public struct RelayItemDeleteResponse: Codable, Equatable, Sendable {
    public var deleted: Bool
    public var id: String

    public init(deleted: Bool, id: String) {
        self.deleted = deleted
        self.id = id
    }
}

public enum RelayCreateResult: Equatable, Sendable {
    case created(RelayItemMetadata)
    case invalid(status: Int, error: String)
}

/// Bounded in-memory TTL store for Amber Drop (`/v2/relay/items`), matching `cloud-daemon`'s `RelayStore.kt`.
public final class RelayStore: @unchecked Sendable {
    public static let maxItemBytes: Int64 = 8 * 1024 * 1024
    public static let maxTotalBytes: Int64 = 32 * 1024 * 1024
    public static let maxItems: Int = 64
    public static let minTTLSeconds: Int = 1
    public static let defaultTTLSeconds: Int = 900
    public static let maxTTLSeconds: Int = 3600
    public static let allowedKinds: Set<String> = ["clipboard", "image", "file"]
    public static let allowedPlatforms: Set<String> = ["ios", "macos", "android", "harmony"]

    private struct StoredItem {
        let metadata: RelayItemMetadata
        let text: String?
        let dataBase64: String?
    }

    private let lock = NSLock()
    private let clockMs: @Sendable () -> Int64
    private let maxItemBytes: Int64
    private let maxTotalBytes: Int64
    private let maxItems: Int

    private var order: [String] = []
    private var items: [String: StoredItem] = [:]
    private var totalBytes: Int64 = 0

    public init(
        clockMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        maxItemBytes: Int64 = RelayStore.maxItemBytes,
        maxTotalBytes: Int64 = RelayStore.maxTotalBytes,
        maxItems: Int = RelayStore.maxItems
    ) {
        self.clockMs = clockMs
        self.maxItemBytes = maxItemBytes
        self.maxTotalBytes = maxTotalBytes
        self.maxItems = maxItems
    }

    public func create(
        sourceDeviceId: String,
        sourceDeviceName: String,
        sourcePlatform: String,
        request: RelayItemCreateRequest
    ) -> RelayCreateResult {
        let kind = request.kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.allowedKinds.contains(kind) else {
            return .invalid(status: 400, error: "invalid_relay_kind")
        }
        let mimeType = request.mimeType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidMimeType(mimeType) else {
            return .invalid(status: 400, error: "invalid_mime_type")
        }
        let targetDeviceId = request.targetDeviceId?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        if let targetDeviceId, targetDeviceId.utf16.count > 128 {
            return .invalid(status: 400, error: "invalid_target_device")
        }
        let targetPlatform = request.targetPlatform?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nonEmpty
        if let targetPlatform, !Self.allowedPlatforms.contains(targetPlatform) {
            return .invalid(status: 400, error: "invalid_target_platform")
        }
        let filename = request.filename.flatMap {
            String($0.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.prefix(200))
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .nonEmpty
        }

        let text = request.text
        let rawBase64 = request.dataBase64?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        guard text != nil || rawBase64 != nil else {
            return .invalid(status: 400, error: "empty_relay_payload")
        }

        if let rawBase64, rawBase64.utf8.count > ((maxItemBytes + 2) / 3) * 4 {
            return .invalid(status: 413, error: "relay_payload_too_large")
        }
        guard let byteSize = Self.payloadByteSize(text: text, base64: rawBase64) else {
            return .invalid(status: 400, error: "invalid_base64")
        }
        if byteSize > maxItemBytes {
            return .invalid(status: 413, error: "relay_payload_too_large")
        }

        let rawTTL = request.ttlSeconds ?? Self.defaultTTLSeconds
        let ttlSec = min(max(rawTTL, Self.minTTLSeconds), Self.maxTTLSeconds)
        let now = clockMs()
        let expiresAtMs = now + Int64(ttlSec) * 1000
        let preview = (kind == "clipboard" ? nil : text.map { String($0.unicodeScalars.prefix(160)) })?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .prefix(160)
            .description
            .nonEmpty

        let id = generateId()
        let metadata = RelayItemMetadata(
            id: id,
            kind: kind,
            sourceDeviceId: sourceDeviceId,
            sourceDeviceName: sourceDeviceName,
            sourcePlatform: sourcePlatform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nonEmpty ?? "ios",
            targetDeviceId: targetDeviceId,
            targetPlatform: targetPlatform,
            mimeType: mimeType,
            filename: filename,
            byteSize: byteSize,
            textPreview: preview,
            createdAtMs: now,
            expiresAtMs: expiresAtMs
        )
        let stored = StoredItem(metadata: metadata, text: text, dataBase64: rawBase64)

        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked(now: now)
        guard byteSize <= maxTotalBytes, maxItems > 0 else {
            return .invalid(status: 413, error: "relay_capacity_exceeded")
        }
        while !order.isEmpty && (items.count >= maxItems || totalBytes + byteSize > maxTotalBytes) {
            let oldestId = order.removeFirst()
            if let removed = items.removeValue(forKey: oldestId) {
                totalBytes = max(0, totalBytes - removed.metadata.byteSize)
            }
        }
        order.append(id)
        items[id] = stored
        totalBytes += byteSize
        return .created(metadata)
    }

    public func list(
        deviceId: String,
        platform: String,
        sinceMs: Int64 = 0,
        targetSelf: Bool = false
    ) -> RelayItemListResponse {
        lock.lock()
        defer { lock.unlock() }
        let now = clockMs()
        pruneExpiredLocked(now: now)
        let matched = items.values
            .map(\.metadata)
            .filter { $0.createdAtMs > sinceMs }
            .filter { meta in
                targetSelf ? meta.isTarget(deviceId: deviceId, platform: platform) : meta.canAccess(deviceId: deviceId, platform: platform)
            }
            .sorted { $0.createdAtMs > $1.createdAtMs }
        return RelayItemListResponse(items: matched, serverTimeMs: now)
    }

    public func get(id: String, device: PairedDevice) -> RelayItemFull? {
        lock.lock()
        defer { lock.unlock() }
        let now = clockMs()
        pruneExpiredLocked(now: now)
        let cleanId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let stored = items[cleanId],
              stored.metadata.canAccess(deviceId: device.id, platform: device.platform.rawValue) else { return nil }
        return RelayItemFull(metadata: stored.metadata, text: stored.text, dataBase64: stored.dataBase64)
    }

    @discardableResult
    public func delete(id: String, device: PairedDevice) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = clockMs()
        pruneExpiredLocked(now: now)
        let cleanId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let removed = items[cleanId],
              removed.metadata.canAccess(deviceId: device.id, platform: device.platform.rawValue) else { return false }
        items.removeValue(forKey: cleanId)
        order.removeAll { $0 == cleanId }
        totalBytes = max(0, totalBytes - removed.metadata.byteSize)
        return true
    }

    private func pruneExpiredLocked(now: Int64) {
        var remaining: [String] = []
        remaining.reserveCapacity(order.count)
        for id in order {
            guard let item = items[id] else { continue }
            if now >= item.metadata.expiresAtMs {
                items.removeValue(forKey: id)
                totalBytes = max(0, totalBytes - item.metadata.byteSize)
            } else {
                remaining.append(id)
            }
        }
        order = remaining
    }

    private func generateId() -> String {
        "rly_" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(24))
    }

    public static func isValidMimeType(_ value: String) -> Bool {
        let base = value.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces)
        return value.utf16.count <= 128 &&
            !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) &&
            base.range(of: #"^[A-Za-z0-9!#$&^_.+\-]+/[A-Za-z0-9!#$&^_.+\-]+$"#, options: .regularExpression) != nil
    }

    public static func payloadByteSize(text: String? = nil, base64: String?) -> Int64? {
        let textBytes = Int64(text?.utf8.count ?? 0)
        guard let base64 else { return textBytes }
        guard let data = Data(base64Encoded: base64) else { return nil }
        return textBytes + Int64(data.count)
    }
}

private extension RelayItemMetadata {
    func isTarget(deviceId: String, platform: String) -> Bool {
        if let targetDeviceId { return targetDeviceId == deviceId }
        if let targetPlatform { return targetPlatform == platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return sourceDeviceId != deviceId
    }

    func canAccess(deviceId: String, platform: String) -> Bool {
        sourceDeviceId == deviceId || isTarget(deviceId: deviceId, platform: platform)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

import Foundation

// MARK: - Lightweight JSON Value for DeviceEvent Payloads

public enum JSONValue: Codable, Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSONValue")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let v): try container.encode(v)
        case .int(let v): try container.encode(v)
        case .double(let v): try container.encode(v)
        case .string(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var int64Value: Int64? {
        if case .int(let value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }
}

// MARK: - Structured Continuity Packet (Plan A Phase 1)

public struct HandoffToolSummary: Codable, Equatable, Hashable, Sendable {
    public var toolName: String
    public var status: String
    public var summary: String
    public var timestampMs: Int64

    private enum CodingKeys: String, CodingKey { case toolName, status, summary, timestampMs }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            toolName: try c.decode(String.self, forKey: .toolName),
            status: try c.decode(String.self, forKey: .status),
            summary: try c.decode(String.self, forKey: .summary),
            timestampMs: try c.decodeIfPresent(Int64.self, forKey: .timestampMs) ?? 0
        )
    }

    public init(toolName: String, status: String, summary: String, timestampMs: Int64) {
        self.toolName = toolName
        self.status = status
        self.summary = summary
        self.timestampMs = timestampMs
    }
}

public struct HandoffArtifactRef: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var kind: String
    public var title: String
    public var relayId: String?
    public var mimeType: String?
    public var previewText: String?

    public init(
        id: String,
        kind: String,
        title: String,
        relayId: String? = nil,
        mimeType: String? = nil,
        previewText: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.relayId = relayId
        self.mimeType = mimeType
        self.previewText = previewText
    }
}

public struct HandoffContinuityPacket: Codable, Equatable, Hashable, Sendable {
    public var mode: String
    public var topicTitle: String?
    public var whatJustHappened: String
    public var toolSummaries: [HandoffToolSummary]
    public var artifactRefs: [HandoffArtifactRef]
    public var workingMemories: [String]
    public var openLoops: [String]
    public var memoryRev: Int64?
    public var soulRev: Int64?
    public var activeTaskStatus: String?
    public var activeTaskLabel: String?

    private enum CodingKeys: String, CodingKey {
        case mode, topicTitle, whatJustHappened, toolSummaries, artifactRefs
        case workingMemories, openLoops, memoryRev, soulRev, activeTaskStatus, activeTaskLabel
    }

    public init(
        mode: String = "explicit_handoff",
        topicTitle: String? = nil,
        whatJustHappened: String = "",
        toolSummaries: [HandoffToolSummary] = [],
        artifactRefs: [HandoffArtifactRef] = [],
        workingMemories: [String] = [],
        openLoops: [String] = [],
        memoryRev: Int64? = nil,
        soulRev: Int64? = nil,
        activeTaskStatus: String? = nil,
        activeTaskLabel: String? = nil
    ) {
        self.mode = mode
        self.topicTitle = topicTitle
        self.whatJustHappened = whatJustHappened
        self.toolSummaries = toolSummaries
        self.artifactRefs = artifactRefs
        self.workingMemories = workingMemories
        self.openLoops = openLoops
        self.memoryRev = memoryRev
        self.soulRev = soulRev
        self.activeTaskStatus = activeTaskStatus
        self.activeTaskLabel = activeTaskLabel
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "explicit_handoff"
        topicTitle = try c.decodeIfPresent(String.self, forKey: .topicTitle)
        whatJustHappened = try c.decodeIfPresent(String.self, forKey: .whatJustHappened) ?? ""
        toolSummaries = try c.decodeIfPresent([HandoffToolSummary].self, forKey: .toolSummaries) ?? []
        artifactRefs = try c.decodeIfPresent([HandoffArtifactRef].self, forKey: .artifactRefs) ?? []
        workingMemories = try c.decodeIfPresent([String].self, forKey: .workingMemories) ?? []
        openLoops = try c.decodeIfPresent([String].self, forKey: .openLoops) ?? []
        memoryRev = try c.decodeIfPresent(Int64.self, forKey: .memoryRev)
        soulRev = try c.decodeIfPresent(Int64.self, forKey: .soulRev)
        activeTaskStatus = try c.decodeIfPresent(String.self, forKey: .activeTaskStatus)
        activeTaskLabel = try c.decodeIfPresent(String.self, forKey: .activeTaskLabel)
    }
}

public struct HandoffRecentMessage: Codable, Equatable, Hashable, Sendable {
    public var role: String
    public var text: String

    public init(role: String, text: String) {
        self.role = role
        self.text = text
    }
}

public struct HandoffAttachment: Codable, Equatable, Sendable {
    public var relayId: String
    public var mimeType: String
    public var name: String

    public init(relayId: String, mimeType: String, name: String) {
        self.relayId = relayId
        self.mimeType = mimeType
        self.name = name
    }
}

public struct HandoffMessage: Codable, Equatable, Sendable {
    public var role: String
    public var text: String
    public var attachments: [HandoffAttachment]?

    private enum CodingKeys: String, CodingKey { case role, text, attachments }

    public init(role: String, text: String = "", attachments: [HandoffAttachment]? = nil) {
        self.role = role
        self.text = text
        self.attachments = attachments?.isEmpty == true ? nil : attachments
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            role: try c.decode(String.self, forKey: .role),
            text: try c.decodeIfPresent(String.self, forKey: .text) ?? "",
            attachments: try c.decodeIfPresent([HandoffAttachment].self, forKey: .attachments)
        )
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
    public var continuity: HandoffContinuityPacket?
    public var kind: String?
    public var sourceConversationId: String?
    public var targetConversationId: String?
    public var messages: [HandoffMessage]?
    public var pendingTask: String?
    public var sourceDeviceName: String?

    private enum CodingKeys: String, CodingKey {
        case conversationId, workItemId, host, title, summary
        case recentMessages, targetDeviceId, targetPlatform, continuity
        case kind, sourceConversationId, targetConversationId, messages, pendingTask, sourceDeviceName
    }

    public init(
        conversationId: String? = nil,
        workItemId: String? = nil,
        host: String = "mac",
        title: String? = nil,
        summary: String,
        recentMessages: [HandoffRecentMessage]? = nil,
        targetDeviceId: String? = nil,
        targetPlatform: String? = nil,
        continuity: HandoffContinuityPacket? = nil,
        kind: String? = nil,
        sourceConversationId: String? = nil,
        targetConversationId: String? = nil,
        messages: [HandoffMessage]? = nil,
        pendingTask: String? = nil,
        sourceDeviceName: String? = nil
    ) {
        self.conversationId = conversationId
        self.workItemId = workItemId
        self.host = host
        self.title = title
        self.summary = summary
        self.recentMessages = recentMessages
        self.targetDeviceId = targetDeviceId
        self.targetPlatform = targetPlatform
        self.continuity = continuity
        self.kind = kind
        self.sourceConversationId = sourceConversationId
        self.targetConversationId = targetConversationId
        self.messages = messages
        self.pendingTask = pendingTask
        self.sourceDeviceName = sourceDeviceName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        conversationId = try c.decodeIfPresent(String.self, forKey: .conversationId)
        workItemId = try c.decodeIfPresent(String.self, forKey: .workItemId)
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? "mac"
        title = try c.decodeIfPresent(String.self, forKey: .title)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        recentMessages = try c.decodeIfPresent([HandoffRecentMessage].self, forKey: .recentMessages)
        targetDeviceId = try c.decodeIfPresent(String.self, forKey: .targetDeviceId)
        targetPlatform = try c.decodeIfPresent(String.self, forKey: .targetPlatform)
        continuity = try c.decodeIfPresent(HandoffContinuityPacket.self, forKey: .continuity)
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
        sourceConversationId = try c.decodeIfPresent(String.self, forKey: .sourceConversationId)
        targetConversationId = try c.decodeIfPresent(String.self, forKey: .targetConversationId)
        messages = try c.decodeIfPresent([HandoffMessage].self, forKey: .messages)
        pendingTask = try c.decodeIfPresent(String.self, forKey: .pendingTask)
        sourceDeviceName = try c.decodeIfPresent(String.self, forKey: .sourceDeviceName)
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
    public var continuity: HandoffContinuityPacket?
    public var kind: String?
    public var sourceConversationId: String?
    public var targetConversationId: String?
    public var messages: [HandoffMessage]?
    public var pendingTask: String?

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
        expiresAtMs: Int64,
        continuity: HandoffContinuityPacket? = nil,
        kind: String? = nil,
        sourceConversationId: String? = nil,
        targetConversationId: String? = nil,
        messages: [HandoffMessage]? = nil,
        pendingTask: String? = nil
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
        self.continuity = continuity
        self.kind = kind
        self.sourceConversationId = sourceConversationId
        self.targetConversationId = targetConversationId
        self.messages = messages
        self.pendingTask = pendingTask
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
    public static let maxHttpBodyBytes = 256 * 1024
    public static let maxTitleChars: Int = 160
    public static let maxSummaryChars: Int = 2_000
    public static let maxRecentMessages: Int = 12
    public static let maxMessageTextChars: Int = 1_000
    public static let maxWhatJustHappenedChars: Int = 600
    public static let maxToolSummaries: Int = 6
    public static let maxArtifactRefs: Int = 6
    public static let maxWorkingMemories: Int = 6
    public static let maxOpenLoops: Int = 5

    public static let allowedHosts: Set<String> = ["cloud", "mac", "local"]
    public static let allowedPlatforms: Set<String> = ["ios", "macos", "android", "harmony"]
    public static let allowedMessageRoles: Set<String> = ["user", "assistant", "system"]
    public static let allowedContinuityModes: Set<String> = ["explicit_handoff", "passive_checkpoint"]
    public static let allowedActiveTaskStatuses: Set<String> = ["idle", "running", "waiting_approval"]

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
        let summary = Self.sanitizeText(request.summary, maxChars: Self.maxSummaryChars)
        guard !summary.isEmpty else {
            return .invalid(status: 400, error: "empty_handoff_summary")
        }
        let kind = request.kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmptyHandoff
        if let kind, kind != "continue", kind != "return_result" {
            return .invalid(status: 400, error: "invalid_handoff_kind")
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
        let targetConversation = request.targetConversationId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let targetConversation, targetConversation.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            return .invalid(status: 400, error: "invalid_target_conversation")
        }
        let targetConversationId = targetConversation.flatMap { Self.sanitizeText($0, maxChars: 128).nilIfEmptyHandoff }
        if kind == "return_result", normalizedTargetDeviceId == nil || targetConversationId == nil {
            return .invalid(status: 400, error: "missing_return_result_target")
        }

        let legacyConversationId = request.conversationId.flatMap { Self.sanitizeText($0, maxChars: 128).nilIfEmptyHandoff }
        let explicitSourceConversationId = request.sourceConversationId.flatMap { Self.sanitizeText($0, maxChars: 128).nilIfEmptyHandoff }
        let conversationId = legacyConversationId ?? explicitSourceConversationId
        let sourceConversationId = explicitSourceConversationId ?? legacyConversationId
        let pendingTask = request.pendingTask.flatMap { Self.sanitizeText($0, maxChars: 600).nilIfEmptyHandoff }
        let workItemId = request.workItemId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyHandoff.map { String($0.prefix(128)) }
        let title = request.title.flatMap { Self.sanitizeSingleLine($0, maxChars: Self.maxTitleChars).nilIfEmptyHandoff }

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
            let text = Self.sanitizeText(msg.text, maxChars: Self.maxMessageTextChars)
            if !text.isEmpty {
                cleanMessages.append(HandoffRecentMessage(role: role, text: text))
            }
        }
        let richMessages = request.messages ?? []
        guard richMessages.count <= 30 else {
            return .invalid(status: 400, error: "too_many_messages")
        }
        var cleanRichMessages: [HandoffMessage] = []
        for message in richMessages {
            let role = message.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard role == "user" || role == "assistant" else {
                return .invalid(status: 400, error: "invalid_message_role")
            }
            let attachments = message.attachments ?? []
            guard attachments.count <= 8 else {
                return .invalid(status: 400, error: "too_many_attachments")
            }
            var cleanAttachments: [HandoffAttachment] = []
            for attachment in attachments {
                let relayId = attachment.relayId.trimmingCharacters(in: .whitespacesAndNewlines)
                let mimeType = attachment.mimeType.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = Self.sanitizeSingleLine(attachment.name, maxChars: 255)
                guard (1...128).contains(relayId.utf16.count),
                      !relayId.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                      (1...128).contains(mimeType.utf16.count), !name.isEmpty else {
                    return .invalid(status: 400, error: "invalid_attachment")
                }
                cleanAttachments.append(HandoffAttachment(relayId: relayId, mimeType: mimeType, name: name))
            }
            let text = Self.sanitizeText(message.text, maxChars: 4_000)
            if !text.isEmpty || !cleanAttachments.isEmpty {
                cleanRichMessages.append(HandoffMessage(role: role, text: text, attachments: cleanAttachments))
            }
        }
        if cleanMessages.isEmpty {
            cleanMessages = cleanRichMessages.filter { !$0.text.isEmpty }.suffix(10).map {
                HandoffRecentMessage(role: $0.role, text: String($0.text.prefix(Self.maxMessageTextChars)))
            }
        }
        let cleanContinuity = request.continuity.map { Self.sanitizeContinuity($0, defaultMode: "explicit_handoff") }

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
            sourceDeviceName: Self.sanitizeSingleLine(sourceDeviceName, maxChars: 64).nilIfEmptyHandoff ?? sourceDeviceId,
            sourcePlatform: sourcePlatform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmptyHandoff ?? "ios",
            targetDeviceId: normalizedTargetDeviceId,
            targetPlatform: normalizedTargetPlatform,
            createdAtMs: now,
            expiresAtMs: now + ttlSeconds * 1_000,
            continuity: cleanContinuity,
            kind: kind,
            sourceConversationId: sourceConversationId,
            targetConversationId: targetConversationId,
            messages: request.messages.map { _ in cleanRichMessages },
            pendingTask: pendingTask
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

    public static func sanitizeContinuity(
        _ packet: HandoffContinuityPacket,
        defaultMode: String = "explicit_handoff"
    ) -> HandoffContinuityPacket {
        let rawMode = packet.mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mode = allowedContinuityModes.contains(rawMode) ? rawMode : defaultMode
        let topicTitle = packet.topicTitle.flatMap { sanitizeSingleLine($0, maxChars: maxTitleChars).nilIfEmptyHandoff }
        let whatJustHappened = sanitizeText(packet.whatJustHappened, maxChars: maxWhatJustHappenedChars)

        let toolSummaries: [HandoffToolSummary] = packet.toolSummaries.prefix(maxToolSummaries).compactMap { entry in
            let toolName = sanitizeSingleLine(entry.toolName, maxChars: 64)
            let summary = sanitizeSingleLine(entry.summary, maxChars: 240)
            guard !toolName.isEmpty else { return nil }
            let status = sanitizeSingleLine(entry.status, maxChars: 32).lowercased().nilIfEmptyHandoff ?? "completed"
            return HandoffToolSummary(
                toolName: toolName,
                status: status,
                summary: summary,
                timestampMs: max(0, entry.timestampMs)
            )
        }

        let artifactRefs: [HandoffArtifactRef] = packet.artifactRefs.prefix(maxArtifactRefs).compactMap { ref in
            let id = sanitizeSingleLine(ref.id, maxChars: 128)
            let title = sanitizeSingleLine(ref.title, maxChars: 160)
            guard !id.isEmpty, !title.isEmpty else { return nil }
            let kind = sanitizeSingleLine(ref.kind, maxChars: 32).lowercased().nilIfEmptyHandoff ?? "file"
            let relayId = ref.relayId.flatMap { sanitizeSingleLine($0, maxChars: 128).nilIfEmptyHandoff }
            let mimeType = ref.mimeType.flatMap { sanitizeSingleLine($0, maxChars: 128).nilIfEmptyHandoff }
            let previewText = ref.previewText.flatMap { sanitizeText($0, maxChars: 240).nilIfEmptyHandoff }
            return HandoffArtifactRef(
                id: id,
                kind: kind,
                title: title,
                relayId: relayId,
                mimeType: mimeType,
                previewText: previewText
            )
        }

        let workingMemories = packet.workingMemories
            .map { sanitizeSingleLine($0, maxChars: 220) }
            .filter { !$0.isEmpty }
            .prefix(maxWorkingMemories)

        let openLoops = packet.openLoops
            .map { sanitizeSingleLine($0, maxChars: 200) }
            .filter { !$0.isEmpty }
            .prefix(maxOpenLoops)

        let normalizedTaskStatus = packet.activeTaskStatus?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .nilIfEmptyHandoff
            .flatMap { allowedActiveTaskStatuses.contains($0) ? $0 : nil }
        let activeTaskLabel = packet.activeTaskLabel.flatMap { sanitizeSingleLine($0, maxChars: 120).nilIfEmptyHandoff }

        return HandoffContinuityPacket(
            mode: mode,
            topicTitle: topicTitle,
            whatJustHappened: whatJustHappened,
            toolSummaries: toolSummaries,
            artifactRefs: artifactRefs,
            workingMemories: Array(workingMemories),
            openLoops: Array(openLoops),
            memoryRev: packet.memoryRev.map { max(0, $0) },
            soulRev: packet.soulRev.map { max(0, $0) },
            activeTaskStatus: normalizedTaskStatus,
            activeTaskLabel: activeTaskLabel
        )
    }

    public static func sanitizeText(_ text: String, maxChars: Int) -> String {
        let redacted = redactSecrets(text)
        let trimmed = redacted.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(maxChars))
    }

    public static func sanitizeSingleLine(_ text: String, maxChars: Int) -> String {
        let cleaned = redactSecrets(text)
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.prefix(maxChars))
    }

    private static let secretPatterns: [NSRegularExpression] = [
        #"Bearer\s+[A-Za-z0-9\-._~+/]+=*"#,
        #"sk-(?:proj-|ant-)?[A-Za-z0-9\-_]{16,}"#,
        #"gh[pousr]_[A-Za-z0-9]{20,}"#,
        #"xox[baprs]-[A-Za-z0-9\-]{16,}"#,
        #"AKIA[0-9A-Z]{16}"#,
        #"AIza[0-9A-Za-z\-_]{20,}"#,
        #"(?i)(?:api[_-]?key|secret|token|password)\s*[:=]\s*["']?[A-Za-z0-9\-._~+/]{12,}["']?"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: []) }

    public static func redactSecrets(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        var output = input
        for regex in secretPatterns {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: "[REDACTED]")
        }
        return output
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

// MARK: - Passive Device Session Checkpoints (`/v2/devices/self/checkpoint`, `/v2/devices/checkpoints`)

public struct DeviceSessionCheckpointPutRequest: Codable, Equatable, Sendable {
    public var conversationId: String?
    public var title: String?
    public var summary: String
    public var recentMessages: [HandoffRecentMessage]?
    public var continuity: HandoffContinuityPacket?

    private enum CodingKeys: String, CodingKey { case conversationId, title, summary, recentMessages, continuity }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            conversationId: try c.decodeIfPresent(String.self, forKey: .conversationId),
            title: try c.decodeIfPresent(String.self, forKey: .title),
            summary: try c.decodeIfPresent(String.self, forKey: .summary) ?? "",
            recentMessages: try c.decodeIfPresent([HandoffRecentMessage].self, forKey: .recentMessages),
            continuity: try c.decodeIfPresent(HandoffContinuityPacket.self, forKey: .continuity)
        )
    }

    public init(
        conversationId: String? = nil,
        title: String? = nil,
        summary: String,
        recentMessages: [HandoffRecentMessage]? = nil,
        continuity: HandoffContinuityPacket? = nil
    ) {
        self.conversationId = conversationId
        self.title = title
        self.summary = summary
        self.recentMessages = recentMessages
        self.continuity = continuity
    }
}

public struct DeviceSessionCheckpoint: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var deviceId: String
    public var deviceName: String
    public var platform: String
    public var conversationId: String?
    public var title: String?
    public var summary: String
    public var recentMessages: [HandoffRecentMessage]
    public var continuity: HandoffContinuityPacket?
    public var updatedAtMs: Int64
    public var expiresAtMs: Int64

    public var id: String { deviceId }

    public init(
        deviceId: String,
        deviceName: String,
        platform: String,
        conversationId: String? = nil,
        title: String? = nil,
        summary: String,
        recentMessages: [HandoffRecentMessage] = [],
        continuity: HandoffContinuityPacket? = nil,
        updatedAtMs: Int64,
        expiresAtMs: Int64
    ) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.platform = platform
        self.conversationId = conversationId
        self.title = title
        self.summary = summary
        self.recentMessages = recentMessages
        self.continuity = continuity
        self.updatedAtMs = updatedAtMs
        self.expiresAtMs = expiresAtMs
    }
}

public struct DeviceSessionCheckpointListResponse: Codable, Equatable, Sendable {
    public var checkpoints: [DeviceSessionCheckpoint]
    public var serverTimeMs: Int64

    public init(checkpoints: [DeviceSessionCheckpoint], serverTimeMs: Int64) {
        self.checkpoints = checkpoints
        self.serverTimeMs = serverTimeMs
    }
}

public enum DeviceCheckpointUpsertOutcome: Equatable, Sendable {
    case saved(DeviceSessionCheckpoint)
    case invalid(status: Int, error: String)
}

/// Keeps at most 1 latest active session snapshot per device with 30-minute TTL.
public final class DeviceCheckpointStore: @unchecked Sendable {
    public static let ttlSeconds: Int64 = 1_800
    public static let maxRecentMessages: Int = 6
    public static let maxHttpBodyBytes = 64 * 1024

    private let lock = NSLock()
    private let clockMs: () -> Int64
    private let ttlSeconds: Int64
    private var byDeviceId: [String: DeviceSessionCheckpoint] = [:]

    public init(
        clockMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) },
        ttlSeconds: Int64 = DeviceCheckpointStore.ttlSeconds
    ) {
        self.clockMs = clockMs
        self.ttlSeconds = ttlSeconds
    }

    public func upsert(
        deviceId: String,
        deviceName: String,
        platform: String,
        request: DeviceSessionCheckpointPutRequest
    ) -> DeviceCheckpointUpsertOutcome {
        let summary = HandoffStore.sanitizeText(request.summary, maxChars: HandoffStore.maxSummaryChars)
        let continuityWhat = request.continuity.map { HandoffStore.sanitizeText($0.whatJustHappened, maxChars: HandoffStore.maxWhatJustHappenedChars) } ?? ""
        let effectiveSummary = summary.isEmpty ? continuityWhat : summary
        guard !effectiveSummary.isEmpty else {
            return .invalid(status: 400, error: "empty_checkpoint_summary")
        }

        let rawMessages = request.recentMessages ?? []
        var cleanMessages: [HandoffRecentMessage] = []
        for msg in rawMessages.suffix(Self.maxRecentMessages) {
            let role = msg.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard HandoffStore.allowedMessageRoles.contains(role) else {
                return .invalid(status: 400, error: "invalid_message_role")
            }
            let text = HandoffStore.sanitizeText(msg.text, maxChars: HandoffStore.maxMessageTextChars)
            if !text.isEmpty {
                cleanMessages.append(HandoffRecentMessage(role: role, text: text))
            }
        }

        let conversationId = request.conversationId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyHandoff.map { String($0.prefix(128)) }
        let title = request.title.flatMap { HandoffStore.sanitizeSingleLine($0, maxChars: HandoffStore.maxTitleChars).nilIfEmptyHandoff }
        let cleanContinuity = request.continuity.map { HandoffStore.sanitizeContinuity($0, defaultMode: "passive_checkpoint") }

        lock.lock()
        defer { lock.unlock() }
        let now = clockMs()
        let checkpoint = DeviceSessionCheckpoint(
            deviceId: deviceId,
            deviceName: HandoffStore.sanitizeSingleLine(deviceName, maxChars: 64).nilIfEmptyHandoff ?? deviceId,
            platform: platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmptyHandoff ?? "ios",
            conversationId: conversationId,
            title: title ?? cleanContinuity?.topicTitle,
            summary: effectiveSummary,
            recentMessages: cleanMessages,
            continuity: cleanContinuity,
            updatedAtMs: now,
            expiresAtMs: now + ttlSeconds * 1_000
        )

        pruneExpiredLocked(now: now)
        byDeviceId[deviceId] = checkpoint
        return .saved(checkpoint)
    }

    public func listOthers(excludingDeviceId: String) -> DeviceSessionCheckpointListResponse {
        lock.lock()
        defer { lock.unlock() }
        let now = clockMs()
        pruneExpiredLocked(now: now)
        let list = byDeviceId.values
            .filter { $0.deviceId != excludingDeviceId }
            .sorted { $0.updatedAtMs > $1.updatedAtMs }
        return DeviceSessionCheckpointListResponse(checkpoints: list, serverTimeMs: now)
    }

    private func pruneExpiredLocked(now: Int64) {
        byDeviceId = byDeviceId.filter { now < $0.value.expiresAtMs }
    }
}

// MARK: - Unified Real-Time Device Event Hub (`/v2/devices/self/events`)

public enum DeviceEventType {
    public static let handoffCreated = "handoff.created"
    public static let handoffCheckpoint = "handoff.checkpoint"
    public static let relayCreated = "relay.created"
    public static let approvalPending = "approval.pending"
    public static let approvalResolved = "approval.resolved"
    public static let proactiveWhisper = "proactive.whisper"
}

public struct DeviceEvent: Codable, Equatable, Sendable {
    public var seq: Int64
    public var type: String
    public var sourceDeviceId: String
    public var sourceDeviceName: String
    public var sourcePlatform: String
    public var targetDeviceId: String?
    public var targetPlatform: String?
    public var entityId: String?
    public var createdAtMs: Int64
    public var payload: [String: JSONValue]?

    public init(
        seq: Int64,
        type: String,
        sourceDeviceId: String,
        sourceDeviceName: String,
        sourcePlatform: String,
        targetDeviceId: String? = nil,
        targetPlatform: String? = nil,
        entityId: String? = nil,
        createdAtMs: Int64,
        payload: [String: JSONValue]? = nil
    ) {
        self.seq = seq
        self.type = type
        self.sourceDeviceId = sourceDeviceId
        self.sourceDeviceName = sourceDeviceName
        self.sourcePlatform = sourcePlatform
        self.targetDeviceId = targetDeviceId
        self.targetPlatform = targetPlatform
        self.entityId = entityId
        self.createdAtMs = createdAtMs
        self.payload = payload
    }
}

public struct DeviceEventsResponse: Codable, Equatable, Sendable {
    public var events: [DeviceEvent]
    public var latestSeq: Int64
    public var serverTimeMs: Int64

    public init(events: [DeviceEvent], latestSeq: Int64, serverTimeMs: Int64) {
        self.events = events
        self.latestSeq = latestSeq
        self.serverTimeMs = serverTimeMs
    }
}

/// Bounded 256-entry / 10-minute TTL ring buffer with immediate broadcast wakeup for long-poll waiters.
public final class DeviceEventHub: @unchecked Sendable {
    public static let maxEvents: Int = 256
    public static let ttlSeconds: Int64 = 600
    public static let maxWaitSeconds: Int = 25
    public static let defaultWaitSeconds: Int = 25

    private final class Waiter {
        let id = UUID()
        let deviceId: String
        let platform: String
        let sinceSeq: Int64
        let queue: DispatchQueue
        var timer: DispatchWorkItem?
        var completed = false
        let completion: (DeviceEventsResponse) -> Void

        init(
            deviceId: String,
            platform: String,
            sinceSeq: Int64,
            queue: DispatchQueue,
            completion: @escaping (DeviceEventsResponse) -> Void
        ) {
            self.deviceId = deviceId
            self.platform = platform
            self.sinceSeq = sinceSeq
            self.queue = queue
            self.completion = completion
        }
    }

    private let lock = NSLock()
    private let clockMs: () -> Int64
    private let maxEvents: Int
    private let ttlMs: Int64
    private var nextSeq: Int64 = 0
    private var ring: [DeviceEvent] = []
    private var waiters: [UUID: Waiter] = [:]

    public init(
        clockMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) },
        maxEvents: Int = DeviceEventHub.maxEvents,
        ttlSeconds: Int64 = DeviceEventHub.ttlSeconds
    ) {
        self.clockMs = clockMs
        self.maxEvents = maxEvents
        self.ttlMs = ttlSeconds * 1_000
    }

    @discardableResult
    public func publish(
        type: String,
        sourceDeviceId: String,
        sourceDeviceName: String,
        sourcePlatform: String,
        targetDeviceId: String? = nil,
        targetPlatform: String? = nil,
        entityId: String? = nil,
        payload: [String: JSONValue]? = nil
    ) -> DeviceEvent {
        let toWake: [(Waiter, DeviceEventsResponse)]
        let created: DeviceEvent

        lock.lock()
        let now = clockMs()
        pruneExpiredLocked(now: now)
        nextSeq += 1
        created = DeviceEvent(
            seq: nextSeq,
            type: type,
            sourceDeviceId: sourceDeviceId,
            sourceDeviceName: HandoffStore.sanitizeSingleLine(sourceDeviceName, maxChars: 64).nilIfEmptyHandoff ?? sourceDeviceId,
            sourcePlatform: sourcePlatform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmptyHandoff ?? "cloud",
            targetDeviceId: targetDeviceId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyHandoff,
            targetPlatform: targetPlatform?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmptyHandoff,
            entityId: entityId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyHandoff,
            createdAtMs: now,
            payload: payload
        )
        ring.append(created)
        if ring.count > maxEvents {
            ring.removeFirst(ring.count - maxEvents)
        }

        var waking: [(Waiter, DeviceEventsResponse)] = []
        for (id, waiter) in waiters {
            guard !waiter.completed else { continue }
            if Self.matches(created, deviceId: waiter.deviceId, platform: waiter.platform), created.seq > waiter.sinceSeq {
                waiter.completed = true
                waiter.timer?.cancel()
                waiter.timer = nil
                waiters.removeValue(forKey: id)
                let matched = ring.filter { $0.seq > waiter.sinceSeq && Self.matches($0, deviceId: waiter.deviceId, platform: waiter.platform) }
                waking.append((waiter, DeviceEventsResponse(events: matched, latestSeq: nextSeq, serverTimeMs: now)))
            }
        }
        toWake = waking
        lock.unlock()

        for (waiter, response) in toWake {
            waiter.queue.async {
                waiter.completion(response)
            }
        }
        return created
    }

    public func poll(deviceId: String, platform: String, sinceSeq: Int64 = 0) -> DeviceEventsResponse {
        lock.lock()
        defer { lock.unlock() }
        let now = clockMs()
        pruneExpiredLocked(now: now)
        let normPlatform = platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matched = ring.filter { $0.seq > sinceSeq && Self.matches($0, deviceId: deviceId, platform: normPlatform) }
        return DeviceEventsResponse(events: matched, latestSeq: nextSeq, serverTimeMs: now)
    }

    public func waitForEvents(
        deviceId: String,
        platform: String,
        sinceSeq: Int64 = 0,
        waitSeconds: Int = DeviceEventHub.defaultWaitSeconds,
        callbackQueue: DispatchQueue = .global(qos: .userInitiated),
        completion: @escaping @Sendable (DeviceEventsResponse) -> Void
    ) {
        let clampedWait = min(Self.maxWaitSeconds, max(0, waitSeconds))
        let normPlatform = platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        lock.lock()
        let now = clockMs()
        pruneExpiredLocked(now: now)
        let immediate = ring.filter { $0.seq > sinceSeq && Self.matches($0, deviceId: deviceId, platform: normPlatform) }
        if !immediate.isEmpty || clampedWait == 0 || sinceSeq > nextSeq {
            let response = DeviceEventsResponse(events: immediate, latestSeq: nextSeq, serverTimeMs: now)
            lock.unlock()
            callbackQueue.async { completion(response) }
            return
        }

        let waiter = Waiter(
            deviceId: deviceId,
            platform: normPlatform,
            sinceSeq: sinceSeq,
            queue: callbackQueue,
            completion: completion
        )
        let work = DispatchWorkItem { [weak self, id = waiter.id] in
            guard let self else { return }
            self.lock.lock()
            guard let active = self.waiters.removeValue(forKey: id), !active.completed else {
                self.lock.unlock()
                return
            }
            active.completed = true
            active.timer = nil
            let nowMs = self.clockMs()
            self.pruneExpiredLocked(now: nowMs)
            let matched = self.ring.filter {
                $0.seq > active.sinceSeq && Self.matches($0, deviceId: active.deviceId, platform: active.platform)
            }
            let response = DeviceEventsResponse(events: matched, latestSeq: self.nextSeq, serverTimeMs: nowMs)
            self.lock.unlock()
            active.queue.async { active.completion(response) }
        }
        waiter.timer = work
        waiters[waiter.id] = waiter
        lock.unlock()

        callbackQueue.asyncAfter(deadline: .now() + .seconds(clampedWait), execute: work)
    }

    public func waitForEvents(
        deviceId: String,
        platform: String,
        sinceSeq: Int64 = 0,
        waitSeconds: Int = DeviceEventHub.defaultWaitSeconds
    ) async -> DeviceEventsResponse {
        await withCheckedContinuation { continuation in
            waitForEvents(
                deviceId: deviceId,
                platform: platform,
                sinceSeq: sinceSeq,
                waitSeconds: waitSeconds
            ) { response in
                continuation.resume(returning: response)
            }
        }
    }

    public static func formatSSE(_ response: DeviceEventsResponse) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        if response.events.isEmpty {
            return Data(": ping\n\n".utf8)
        }
        var chunks = ""
        for event in response.events {
            let dataString = (try? encoder.encode(event)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            chunks += "id: \(event.seq)\nevent: \(event.type)\ndata: \(dataString)\n\n"
        }
        return Data(chunks.utf8)
    }

    private static func matches(_ event: DeviceEvent, deviceId: String, platform: String) -> Bool {
        if let targetId = event.targetDeviceId {
            return targetId == deviceId
        }
        if let targetPlatform = event.targetPlatform {
            return targetPlatform == platform && event.sourceDeviceId != deviceId
        }
        return event.sourceDeviceId != deviceId
    }

    private func pruneExpiredLocked(now: Int64) {
        let cutoff = now - ttlMs
        ring.removeAll { $0.createdAtMs <= cutoff }
    }
}

private extension String {
    var nilIfEmptyHandoff: String? { isEmpty ? nil : self }
}

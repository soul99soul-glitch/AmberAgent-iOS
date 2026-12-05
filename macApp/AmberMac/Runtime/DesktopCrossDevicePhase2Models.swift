import Foundation
@preconcurrency import GatewayCore

// MARK: - Phase 2 Cross-Device Contract Models (macOS-local extensions; iosApp untouched)

enum DesktopCrossDevicePhase2ToolNames {
    static let deviceScreenRecord = "device_screen_record"

    static let phase2UnifiedToolNames: Set<String> = [
        deviceScreenRecord,
    ]

    static func isCrossDeviceTool(_ name: String) -> Bool {
        CrossDeviceToolNames.allToolNames.contains(name) || phase2UnifiedToolNames.contains(name)
    }

    static func requiresSingleApproval(_ name: String, arguments: String) -> Bool {
        if CrossDeviceToolNames.requiresSingleApproval(name, arguments: arguments) {
            return true
        }
        if name == deviceScreenRecord {
            return true
        }
        if name == CrossDeviceToolNames.deviceCall,
           let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any],
           let tool = (args["tool"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           tool == "screen.record" {
            return true
        }
        return false
    }
}

// MARK: - D-lite Tool Specs

struct DesktopDeviceToolSpec: Codable, Equatable, Hashable, Sendable {
    var name: String
    var description: String
    var parameters: CrossDeviceJSONValue
}

// MARK: - §3.3 LAN Acceleration Descriptor & Tickets

struct DesktopLanAccelDescriptor: Codable, Equatable, Hashable, Sendable {
    var enabled: Bool
    var addresses: [String]
    var port: Int
    var spkiFingerprint: String
}

struct DesktopLanTicketRequest: Codable, Equatable, Sendable {
    var scope: String
    var sizeBytes: Int64? = nil
    var mimeType: String? = nil
    var filename: String? = nil
}

struct DesktopLanTicketResponse: Codable, Equatable, Sendable {
    var ticketId: String
    var secret: String
    var expiresAtMs: Int64
    var lanAccel: DesktopLanAccelDescriptor
}

struct DesktopLanTicketIssuedEvent: Codable, Equatable, Sendable {
    var ticketId: String
    var secretHash: String
    var requesterDeviceId: String
    var scope: String
    var expiresAtMs: Int64
    var filename: String? = nil
    var mimeType: String? = nil
    var sizeBytes: Int64? = nil
}

// MARK: - §3.2 Mac -> Cloud Reporting DTOs

struct DesktopMacApprovalReportRequest: Codable, Equatable, Sendable {
    var id: String
    var kind: String
    var conversationId: String? = nil
    var workItemId: String? = nil
    var toolCallId: String
    var toolName: String
    var detail: String
    var riskLevel: String
    var highRisk: Bool
    var requiresLocalApproval: Bool
    var targetSummary: String? = nil
    var diffPreview: String? = nil
    var question: String? = nil
    var options: [String]? = nil
}

struct DesktopMacApprovalReportResponse: Codable, Equatable, Sendable {
    var id: String
    var status: String
    var createdAtMs: Int64? = nil
}

struct DesktopMacScheduleSnapshotItem: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var rule: String
    var enabled: Bool
    var running: Bool
    var paused: Bool
    var nextRunAt: Double? = nil
    var lastStatus: String? = nil
    var lastRunAt: Double? = nil
    var autoApprovesHighRisk: Bool
    var executionHost: String = "mac"
}

struct DesktopMacRunSnapshotItem: Codable, Equatable, Sendable {
    var id: String
    var kind: String
    var column: String
    var title: String
    var detail: String
    var updatedAt: Double
    var scheduleId: String? = nil
    var conversationId: String? = nil
    var nextRunAt: Double? = nil
    var waitingForReply: Bool = false
    var failed: Bool = false
    var executionHost: String = "mac"
}

struct DesktopMacTasksSnapshotRequest: Codable, Equatable, Sendable {
    var schedules: [DesktopMacScheduleSnapshotItem]
    var runs: [DesktopMacRunSnapshotItem]
    var sampledAtMs: Int64
}

struct DesktopMacTasksSnapshotResponse: Codable, Equatable, Sendable {
    var accepted: Bool
    var updatedAtMs: Int64? = nil
}

struct DesktopMacExternalSessionItem: Codable, Equatable, Sendable {
    var agent: String
    var key: String
    var subject: String
    var summary: String? = nil
    var state: String
    var waitReason: String? = nil
    var abnormal: Bool
    var monitored: Bool
    var updatedAt: Double
}

struct DesktopMacExternalSessionsRequest: Codable, Equatable, Sendable {
    var sessions: [DesktopMacExternalSessionItem]
}

struct DesktopMacExternalSessionsResponse: Codable, Equatable, Sendable {
    var accepted: Bool
    var count: Int? = nil
}

// MARK: - §1 Phase 2 Handoff Extension (kind + targetConversationId + Source Pointer)

enum DesktopHandoffKind: String, Codable, Equatable, Sendable {
    case `continue`
    case returnResult = "return_result"
}

struct DesktopPhase2HandoffCreateRequest: Codable, Equatable, Sendable {
    var kind: String? = "continue"
    var targetDeviceId: String? = nil
    var targetConversationId: String? = nil
    var sourceDeviceName: String
    var sourceConversationId: String
    var conversationId: String?
    var title: String
    var summary: String
    var messages: [CrossDeviceHandoffMessage]
    var recentMessages: [HandoffRecentMessage]? = nil
    var pendingTask: String? = nil
    var continuity: HandoffContinuityPacket? = nil

    init(
        kind: DesktopHandoffKind = .continue,
        targetDeviceId: String? = nil,
        targetConversationId: String? = nil,
        sourceDeviceName: String,
        sourceConversationId: String,
        title: String,
        summary: String,
        messages: [CrossDeviceHandoffMessage],
        recentMessages: [HandoffRecentMessage]? = nil,
        pendingTask: String? = nil,
        continuity: HandoffContinuityPacket? = nil
    ) {
        self.kind = kind.rawValue
        self.targetDeviceId = targetDeviceId
        self.targetConversationId = targetConversationId
        self.sourceDeviceName = sourceDeviceName
        self.sourceConversationId = sourceConversationId
        self.conversationId = sourceConversationId
        self.title = title
        self.summary = summary
        self.messages = messages
        self.recentMessages = recentMessages ?? messages.suffix(10).map {
            HandoffRecentMessage(role: $0.role, text: HandoffStore.sanitizeText($0.text, maxChars: HandoffStore.maxMessageTextChars))
        }
        self.pendingTask = pendingTask
        self.continuity = continuity
    }

    init(
        from base: CrossDeviceHandoffCreateRequest,
        kind: DesktopHandoffKind = .continue,
        targetConversationId: String? = nil,
        continuity: HandoffContinuityPacket? = nil
    ) {
        self.kind = kind.rawValue
        self.targetDeviceId = base.targetDeviceId
        self.targetConversationId = targetConversationId
        self.sourceDeviceName = base.sourceDeviceName
        self.sourceConversationId = base.sourceConversationId
        self.conversationId = base.sourceConversationId
        self.title = base.title
        self.summary = base.summary
        self.messages = base.messages
        self.recentMessages = base.messages.suffix(10).map {
            HandoffRecentMessage(role: $0.role, text: HandoffStore.sanitizeText($0.text, maxChars: HandoffStore.maxMessageTextChars))
        }
        self.pendingTask = base.pendingTask
        self.continuity = continuity
    }
}

/// Persisted continuity metadata for a local conversation resumed from a peer handoff or active checkpoint.
/// Drives the collapsible source bar and one-shot bounded `<cross-device-continuity>` prompt injection.
struct DesktopContinuityContextRecord: Codable, Equatable, Sendable {
    var sourceDeviceId: String
    var sourceDeviceName: String
    var sourcePlatform: String
    var mode: String
    var title: String?
    var summary: String
    var continuity: HandoffContinuityPacket?
    var recentMessages: [HandoffRecentMessage]
    var acceptedAtMs: Int64
    var injectedIntoModel: Bool = false

    private static let storageKey = "desktop.crossDevice.continuityContexts.v1"

    static func loadAll(from defaults: UserDefaults = .standard) -> [String: DesktopContinuityContextRecord] {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String: DesktopContinuityContextRecord].self, from: data) else {
            return [:]
        }
        return decoded
    }

    static func record(for conversationID: UUID, defaults: UserDefaults = .standard) -> DesktopContinuityContextRecord? {
        loadAll(from: defaults)[conversationID.uuidString.lowercased()]
    }

    static func save(_ record: DesktopContinuityContextRecord, for conversationID: UUID, defaults: UserDefaults = .standard) {
        var all = loadAll(from: defaults)
        all[conversationID.uuidString.lowercased()] = record
        if all.count > 200 {
            let sorted = all.sorted { $0.value.acceptedAtMs > $1.value.acceptedAtMs }
            all = Dictionary(uniqueKeysWithValues: sorted.prefix(200).map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: storageKey)
        }
    }

    static func markInjected(for conversationID: UUID, defaults: UserDefaults = .standard) {
        var all = loadAll(from: defaults)
        let key = conversationID.uuidString.lowercased()
        guard var current = all[key], !current.injectedIntoModel else { return }
        current.injectedIntoModel = true
        all[key] = current
        if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: storageKey)
        }
    }

    static func remove(for conversationID: UUID, defaults: UserDefaults = .standard) {
        var all = loadAll(from: defaults)
        all.removeValue(forKey: conversationID.uuidString.lowercased())
        if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

enum DesktopContinuityPromptBuilder {
    static let maxBlockChars = 2_400

    static func renderContextBlock(record: DesktopContinuityContextRecord, maxChars: Int = maxBlockChars) -> String {
        let packet = record.continuity.map { HandoffStore.sanitizeContinuity($0, defaultMode: record.mode) }
        var lines: [String] = []
        let deviceLabel = HandoffStore.sanitizeSingleLine(record.sourceDeviceName, maxChars: 64)
        let platformLabel = HandoffStore.sanitizeSingleLine(record.sourcePlatform, maxChars: 24)
        lines.append("source_device: \(deviceLabel.isEmpty ? "另一台设备" : deviceLabel)\(platformLabel.isEmpty ? "" : " (\(platformLabel))")")
        lines.append("mode: \(packet?.mode ?? record.mode)")

        let topic = packet?.topicTitle ?? record.title
        if let topic, !topic.isEmpty {
            lines.append("topic: \(HandoffStore.sanitizeSingleLine(topic, maxChars: 140))")
        }

        let whatHappened = {
            let fromPacket = packet?.whatJustHappened.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !fromPacket.isEmpty { return fromPacket }
            return HandoffStore.sanitizeText(record.summary, maxChars: HandoffStore.maxWhatJustHappenedChars)
        }()
        if !whatHappened.isEmpty {
            lines.append("what_just_happened: \(whatHappened)")
        }

        if let taskStatus = packet?.activeTaskStatus, !taskStatus.isEmpty {
            let label = packet?.activeTaskLabel.flatMap { $0.isEmpty ? nil : " - \($0)" } ?? ""
            lines.append("active_task: \(taskStatus)\(label)")
        }

        if let tools = packet?.toolSummaries, !tools.isEmpty {
            lines.append("recent_tools:")
            for tool in tools.prefix(HandoffStore.maxToolSummaries) {
                let detail = tool.summary.isEmpty ? "" : ": \(tool.summary)"
                lines.append("- \(tool.toolName) [\(tool.status)]\(detail)")
            }
        }

        if let artifacts = packet?.artifactRefs, !artifacts.isEmpty {
            lines.append("artifacts:")
            for ref in artifacts.prefix(HandoffStore.maxArtifactRefs) {
                var desc = "- [\(ref.kind)] \(ref.title)"
                if let relayId = ref.relayId, !relayId.isEmpty { desc += " (relayId=\(relayId))" }
                if let preview = ref.previewText, !preview.isEmpty { desc += ": \(preview)" }
                lines.append(desc)
            }
        }

        if let memories = packet?.workingMemories, !memories.isEmpty {
            lines.append("working_memories:")
            for memory in memories.prefix(HandoffStore.maxWorkingMemories) {
                lines.append("- \(memory)")
            }
        }

        if let loops = packet?.openLoops, !loops.isEmpty {
            lines.append("open_loops:")
            for loop in loops.prefix(HandoffStore.maxOpenLoops) {
                lines.append("- \(loop)")
            }
        }

        var revParts: [String] = []
        if let memRev = packet?.memoryRev { revParts.append("memoryRev=\(memRev)") }
        if let soulRev = packet?.soulRev { revParts.append("soulRev=\(soulRev)") }
        if !revParts.isEmpty {
            lines.append("revisions: \(revParts.joined(separator: ", "))")
        }

        let openTag = "<cross-device-continuity>\n"
        let closeTag = "\n</cross-device-continuity>"
        let budget = max(120, maxChars - openTag.count - closeTag.count)
        let joined = lines.joined(separator: "\n")
        let boundedBody = joined.count <= budget ? joined : String(joined.prefix(max(0, budget - 1))) + "…"
        return openTag + boundedBody + closeTag
    }
}

/// Source pointer attached to a local conversation created by accepting an incoming handoff,
/// enabling one-click `return_result` back to the originating device and conversation.
struct DesktopHandoffSourcePointer: Codable, Equatable, Sendable {
    var sourceDeviceId: String
    var sourceDeviceName: String
    var sourceConversationId: String
    var handoffId: String
    var acceptedAtMs: Int64
    var importedThroughMessageId: UUID? = nil

    func resultMessages(in messages: [DesktopMessage]) -> [DesktopMessage] {
        let boundary: Int
        if let importedThroughMessageId {
            guard let index = messages.firstIndex(where: { $0.id == importedThroughMessageId }) else { return [] }
            boundary = index + 1
        } else {
            guard let index = messages.firstIndex(where: { $0.crossDeviceCard?.cardId == "handoff:accepted:\(handoffId)" }),
                  let payload = messages[index].crossDeviceCard?.payload, let count = payload.messageCount,
                  (0...messages.count).contains(count) else { return [] }
            boundary = index + 1 + count + (payload.pendingTask == nil ? 0 : 1)
        }
        return Array(messages.dropFirst(boundary).filter { $0.role == .assistant && $0.crossDeviceCard == nil }.suffix(3))
    }

    private static let storageKey = "desktop.crossDevice.handoffSources.v1"

    static func loadAll(from defaults: UserDefaults = .standard) -> [String: DesktopHandoffSourcePointer] {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String: DesktopHandoffSourcePointer].self, from: data) else {
            return [:]
        }
        return decoded
    }

    static func pointer(for conversationID: UUID, defaults: UserDefaults = .standard) -> DesktopHandoffSourcePointer? {
        loadAll(from: defaults)[conversationID.uuidString.lowercased()]
    }

    static func save(_ pointer: DesktopHandoffSourcePointer, for conversationID: UUID, defaults: UserDefaults = .standard) {
        var all = loadAll(from: defaults)
        all[conversationID.uuidString.lowercased()] = pointer
        // Keep bounded to the most recent 200 handed-off conversations.
        if all.count > 200 {
            let sorted = all.sorted { $0.value.acceptedAtMs > $1.value.acceptedAtMs }
            all = Dictionary(uniqueKeysWithValues: sorted.prefix(200).map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: storageKey)
        }
    }

    static func remove(for conversationID: UUID, defaults: UserDefaults = .standard) {
        var all = loadAll(from: defaults)
        all.removeValue(forKey: conversationID.uuidString.lowercased())
        if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

// MARK: - §2.2 Phase 2 SSE Event Models & Availability

struct DesktopCloudSSEFrame: Equatable, Sendable {
    var id: String?
    var event: String
    var data: String
}

struct DesktopCloudSSEEnvelopeHeader: Decodable, Equatable, Sendable {
    var eventSeq: Int64
    var eventId: String? = nil
    var type: String
    var occurredAtMs: Int64? = nil
    var conversationId: String? = nil
}

struct DesktopSSEApprovalResolvedPayload: Codable, Equatable, Sendable {
    var id: String
    var status: String
    var actorDeviceId: String? = nil
    var conversationId: String? = nil
    var toolCallId: String? = nil
    var answer: String? = nil
    /// H-03: Server marks Mac's own local-sync echo as status-only so it collapses inbox cards without waking local execution.
    var statusOnly: Bool? = nil
    var localSync: Bool? = nil
    var origin: String? = nil

    var isStatusOnlySync: Bool {
        if statusOnly == true || localSync == true { return true }
        let normalizedOrigin = origin?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalizedOrigin == "owner_local_sync" || normalizedOrigin == "status_only"
    }
}

struct DesktopSSEIdPayload: Codable, Equatable, Sendable {
    var id: String
}

struct DesktopSSEDialogueProcessPayload: Codable, Equatable, Sendable {
    var conversationId: String? = nil
    var workItemId: String? = nil
    var host: String? = nil
    var statusText: String
    var updatedAtMs: Int64? = nil
}

struct DesktopSSESyncHintPayload: Codable, Equatable, Sendable {
    var domain: String
    var revision: Int64? = nil
}

struct DesktopSSEStreamResetPayload: Codable, Equatable, Sendable {
    var reason: String
    var latestEventSeq: Int64
}

struct DesktopCloudPhase2FeatureAvailability: Equatable, Sendable {
    var sseSupported: Bool = true
    var macApprovalsSupported: Bool = true
    var tasksSnapshotSupported: Bool = true
    var externalSessionsSupported: Bool = true
    var lanTicketSupported: Bool = true

    mutating func reset() {
        sseSupported = true
        macApprovalsSupported = true
        tasksSnapshotSupported = true
        externalSessionsSupported = true
        lanTicketSupported = true
    }
}

// MARK: - §4 Orchestration Card (`crossDeviceCard` with `kind = "orchestration"`)

enum DesktopOrchestrationStepStatus: String, Codable, Equatable, Hashable, Sendable {
    case pending
    case running
    case waitingApproval = "waiting_approval"
    case done
    case failed
    case skipped

    var displayText: String {
        switch self {
        case .pending: "排队中"
        case .running: "执行中"
        case .waitingApproval: "等你确认"
        case .done: "已完成"
        case .failed: "未完成"
        case .skipped: "已跳过"
        }
    }
}

struct DesktopOrchestrationStep: Codable, Equatable, Hashable, Identifiable, Sendable {
    var stepId: String
    var title: String
    var targetDeviceId: String
    var targetDeviceName: String
    var tool: String
    var status: DesktopOrchestrationStepStatus
    var callId: String? = nil
    var outputSummary: String? = nil
    var relayId: String? = nil

    var id: String { stepId }
}

struct DesktopOrchestrationFinalResult: Codable, Equatable, Hashable, Sendable {
    var summary: String
    var attachments: [CrossDeviceHandoffAttachment]? = nil
}

struct DesktopOrchestrationPayload: Codable, Equatable, Hashable, Sendable {
    var taskId: String
    var currentStepIndex: Int
    var steps: [DesktopOrchestrationStep]
    var finalResult: DesktopOrchestrationFinalResult? = nil
}

struct DesktopOrchestrationCard: Codable, Equatable, Hashable, Identifiable, Sendable {
    static let kindValue = "orchestration"

    var kind: String = DesktopOrchestrationCard.kindValue
    var cardId: String
    var sourceDeviceId: String
    var sourceDeviceName: String
    var title: String
    var status: CrossDeviceCard.Status
    var createdAt: Int64
    var payload: DesktopOrchestrationPayload

    var id: String { cardId }

    func attributedAuthorName(baseName: String) -> String {
        let trimmedBase = baseName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedBase = trimmedBase.isEmpty ? "Amber" : trimmedBase
        let suffix = sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !suffix.isEmpty, suffix != resolvedBase else { return resolvedBase }
        return "\(resolvedBase)·\(suffix)"
    }

    var statusDisplayText: String {
        switch status {
        case .pending: "等待处理"
        case .running: "进行中"
        case .done: "已完成"
        case .failed: "未完成"
        case .expired: "已过期"
        }
    }

    func agentReadableText() -> String {
        var lines = ["[跨设备编排 · \(statusDisplayText)] \(title)"]
        for (idx, step) in payload.steps.enumerated() {
            var row = "\(idx + 1). \(step.title)（\(step.targetDeviceName)）— \(step.status.displayText)"
            if let summary = step.outputSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                row += "：\(summary)"
            }
            lines.append(row)
        }
        if let finalResult = payload.finalResult {
            let summary = finalResult.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            if !summary.isEmpty {
                lines.append("结论：\(summary)")
            }
            if let attachments = finalResult.attachments, !attachments.isEmpty {
                let attLines = attachments.map { "- \($0.name) (\($0.mimeType)) [中转编号: \($0.relayId)]" }
                lines.append("附件：\n" + attLines.joined(separator: "\n"))
            }
        }
        return lines.joined(separator: "\n")
    }

    func encodedJSONString() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode(fromJSONString json: String) -> DesktopOrchestrationCard? {
        guard let data = json.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj["kind"] as? String == kindValue else {
            return nil
        }
        return try? JSONDecoder().decode(DesktopOrchestrationCard.self, from: data)
    }
}

// MARK: - F-lite Screen Card Video Payload Extension

struct DesktopScreenCardVideoPayload: Codable, Equatable, Hashable, Sendable {
    var videoRef: String? = nil
    var durationMs: Int? = nil
    var posterRef: String? = nil

    var hasVideo: Bool {
        guard let videoRef else { return false }
        return !videoRef.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func decode(fromCardJSON json: String) -> DesktopScreenCardVideoPayload? {
        guard let data = json.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              root["kind"] as? String == CrossDeviceCard.Kind.screen.rawValue,
              let payload = root["payload"] as? [String: Any] else {
            return nil
        }
        let videoRef = payload["videoRef"] as? String
        let durationMs = (payload["durationMs"] as? NSNumber)?.intValue
        let posterRef = payload["posterRef"] as? String
        guard videoRef != nil || durationMs != nil || posterRef != nil else {
            return nil
        }
        return DesktopScreenCardVideoPayload(videoRef: videoRef, durationMs: durationMs, posterRef: posterRef)
    }

    static func encodeMergedScreenCardJSON(
        card: CrossDeviceCard,
        video: DesktopScreenCardVideoPayload
    ) -> String? {
        guard let baseJSON = card.encodedJSONString(),
              let baseData = baseJSON.data(using: .utf8),
              var root = (try? JSONSerialization.jsonObject(with: baseData)) as? [String: Any] else {
            return card.encodedJSONString()
        }
        var payload = (root["payload"] as? [String: Any]) ?? [:]
        if let videoRef = video.videoRef, !videoRef.isEmpty { payload["videoRef"] = videoRef }
        if let durationMs = video.durationMs { payload["durationMs"] = durationMs }
        if let posterRef = video.posterRef, !posterRef.isEmpty { payload["posterRef"] = posterRef }
        root["payload"] = payload
        guard let merged = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return baseJSON
        }
        return String(data: merged, encoding: .utf8)
    }
}

// MARK: - D-lite Enhanced Device List Entry

struct DesktopDeviceListEntryWithSpecs: Codable, Equatable, Sendable {
    var deviceId: String
    var name: String
    var platform: String
    var online: Bool
    var lastActiveAt: Int64
    var capabilities: [String]
    var toolSpecs: [DesktopDeviceToolSpec]? = nil
    var lanAccel: DesktopLanAccelDescriptor? = nil
}

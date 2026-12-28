import Foundation
import os
import SwiftUI

// MARK: - Cloud Dialogue v1 Contract (/v2/dialogue/* & /v2/work-items/{id}/inputs|stop)

/// Request body for `POST /v2/dialogue/messages` and `POST /v2/work-items/{id}/inputs`.
/// Encodes `requestId`, `text`, optional `conversationId`, and optional canonical 3-ID `replyTo`
/// (never uploads quoted raw text).
struct MacGatewayCloudDialogueInputRequest: Codable, Equatable, Sendable {
    var requestId: String
    var text: String
    var turnContext: String? = nil
    var conversationId: String?
    var replyTo: MacGatewayCloudDialogueReplyRefInput? = nil
    var attachments: [MacGatewayDialogueAttachmentInput]? = nil

    init(
        requestId: String = UUID().uuidString.lowercased(),
        text: String,
        conversationId: String? = nil,
        replyTo: MacGatewayCloudDialogueReplyRefInput? = nil,
        attachments: [MacGatewayDialogueAttachmentInput]? = nil
    ) {
        self.requestId = requestId
        self.text = text
        let trimmedConversationId = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.conversationId = (trimmedConversationId?.isEmpty == false) ? trimmedConversationId : nil
        self.replyTo = replyTo
        self.attachments = (attachments?.isEmpty == false) ? attachments : nil
    }

    var validationError: String? {
        guard MacGatewayCloudTaskRequest.isValidRequestId(requestId) else {
            return IOSAppLocalization.string("请求 ID 格式无效", defaultValue: "请求 ID 格式无效")
        }
        if let conversationId, conversationId.utf16.count > 128 {
            return IOSAppLocalization.string("会话 ID 格式无效", defaultValue: "会话 ID 格式无效")
        }
        if let replyTo, !replyTo.isValid { return macGatewayL("原消息不可用") }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasAttachments = !(attachments ?? []).isEmpty
        guard !trimmedText.isEmpty || hasAttachments else {
            return IOSAppLocalization.string("消息内容不能为空", defaultValue: "消息内容不能为空")
        }
        guard text.utf16.count <= 24_000 else {
            return IOSAppLocalization.string("消息内容不能超过 24000 个字符", defaultValue: "消息内容不能超过 24000 个字符")
        }
        return nil
    }
}

/// Request body for `POST /v2/work-items/{id}/stop`.
/// Encodes `requestId` and optional `conversationId` (omitted when `nil` for legacy server compatibility).
struct MacGatewayCloudDialogueStopRequest: Codable, Equatable, Sendable {
    var requestId: String
    var conversationId: String?

    init(
        requestId: String = UUID().uuidString.lowercased(),
        conversationId: String? = nil
    ) {
        self.requestId = requestId
        let trimmedConversationId = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.conversationId = (trimmedConversationId?.isEmpty == false) ? trimmedConversationId : nil
    }

    var validationError: String? {
        guard MacGatewayCloudTaskRequest.isValidRequestId(requestId) else {
            return IOSAppLocalization.string("请求 ID 格式无效", defaultValue: "请求 ID 格式无效")
        }
        if let conversationId, conversationId.utf16.count > 128 {
            return IOSAppLocalization.string("会话 ID 格式无效", defaultValue: "会话 ID 格式无效")
        }
        return nil
    }
}

enum MacGatewayCloudDialogueReceiptState: String, Codable, Equatable, CaseIterable, Sendable {
    case received
    case consumed
    case cancelled

    /// Only `.consumed` means the follow-up was actually consumed at a model reasoning boundary.
    /// `.cancelled` (or `.received`) must never be displayed as executed.
    var isExecuted: Bool {
        self == .consumed
    }

    var displayBadgeText: String {
        switch self {
        case .received:
            IOSAppLocalization.string("已送达 · 待推理边界消费", defaultValue: "已送达 · 待推理边界消费")
        case .consumed:
            IOSAppLocalization.string("已消费", defaultValue: "已消费")
        case .cancelled:
            IOSAppLocalization.string("已取消（未执行）", defaultValue: "已取消（未执行）")
        }
    }
}

/// Unified receipt returned by `POST /v2/dialogue/messages`, `POST /v2/work-items/{id}/inputs`,
/// `POST /v2/work-items/{id}/stop`, and `GET /v2/dialogue/receipts/{requestId}`.
struct MacGatewayCloudDialogueReceipt: Codable, Equatable, Sendable {
    var eventId: String
    var requestId: String
    var topicId: String
    var workItemIds: [String]
    var state: MacGatewayCloudDialogueReceiptState
    var replayed: Bool
    var soulRevision: Int64?
    var conversationId: String? = nil
    var causedByInputId: String? = nil
    var causedByRequestId: String? = nil
    var parentRunId: String? = nil
    var executorKind: String? = nil
    var executorId: String? = nil
    var epoch: Int64? = nil
    var observedSeq: Int64? = nil
    var ledgerId: String? = nil
    var originLedgerId: String? = nil
    var replyTo: MacGatewayCloudDialogueReplyTo? = nil
    var outcomeUnknown: Bool? = nil

    init(
        eventId: String,
        requestId: String,
        topicId: String,
        workItemIds: [String],
        state: MacGatewayCloudDialogueReceiptState,
        replayed: Bool,
        soulRevision: Int64? = nil,
        conversationId: String? = nil,
        causedByInputId: String? = nil,
        causedByRequestId: String? = nil,
        parentRunId: String? = nil,
        executorKind: String? = nil,
        executorId: String? = nil,
        epoch: Int64? = nil,
        observedSeq: Int64? = nil,
        ledgerId: String? = nil,
        originLedgerId: String? = nil,
        replyTo: MacGatewayCloudDialogueReplyTo? = nil,
        outcomeUnknown: Bool? = nil
    ) {
        self.eventId = eventId
        self.requestId = requestId
        self.topicId = topicId
        self.workItemIds = workItemIds
        self.state = state
        self.replayed = replayed
        self.soulRevision = soulRevision
        self.conversationId = conversationId
        self.causedByInputId = causedByInputId
        self.causedByRequestId = causedByRequestId
        self.parentRunId = parentRunId
        self.executorKind = executorKind
        self.executorId = executorId
        self.epoch = epoch
        self.observedSeq = observedSeq
        self.ledgerId = ledgerId
        self.originLedgerId = originLedgerId
        self.replyTo = replyTo
        self.outcomeUnknown = outcomeUnknown
    }
}

enum MacGatewayCloudDialogueEventKind: String, Codable, Equatable, CaseIterable, Sendable {
    case userMessage = "user_message"
    case followup = "followup"
    case stopRequested = "stop_requested"
    case stopTooLate = "stop_too_late"
    case assistantReply = "assistant_reply"
    case inputConsumed = "input_consumed"
    case inputCancelled = "input_cancelled"
    case processEvent = "process_event"
    case taskResult = "task_result"
    case proactiveMessage = "proactive_message"
    case messageReaction = "message_reaction"
    case unknown

    init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: rawValue) ?? .unknown
    }
}

struct MacGatewayCloudProactiveMeta: Codable, Equatable, Sendable {
    var signalId: String
    var topicKey: String
    var category: String
    var title: String
    var urgency: String = "normal"
    var silent: Bool = false
    var sourceLabel: String = ""
    var actions: [String] = ["act", "snooze", "mute"]
    var checkPrompt: String? = nil
    var wakeupId: String? = nil
    var originSignalId: String? = nil
    var expiresAtMs: Int64? = nil

    init(
        signalId: String,
        topicKey: String,
        category: String,
        title: String,
        urgency: String = "normal",
        silent: Bool = false,
        sourceLabel: String = "",
        actions: [String] = ["act", "snooze", "mute"],
        checkPrompt: String? = nil,
        wakeupId: String? = nil,
        originSignalId: String? = nil,
        expiresAtMs: Int64? = nil
    ) {
        self.signalId = signalId
        self.topicKey = topicKey
        self.category = category
        self.title = title
        self.urgency = urgency
        self.silent = silent
        self.sourceLabel = sourceLabel
        self.actions = actions
        self.checkPrompt = checkPrompt
        self.wakeupId = wakeupId
        self.originSignalId = originSignalId
        self.expiresAtMs = expiresAtMs
    }

    private enum CodingKeys: String, CodingKey {
        case signalId, topicKey, category, title
        case urgency, silent, sourceLabel, actions
        case checkPrompt, wakeupId, originSignalId, expiresAtMs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        signalId = try container.decode(String.self, forKey: .signalId)
        topicKey = try container.decode(String.self, forKey: .topicKey)
        category = try container.decode(String.self, forKey: .category)
        title = try container.decode(String.self, forKey: .title)
        urgency = try container.decodeIfPresent(String.self, forKey: .urgency) ?? "normal"
        silent = try container.decodeIfPresent(Bool.self, forKey: .silent) ?? false
        sourceLabel = try container.decodeIfPresent(String.self, forKey: .sourceLabel) ?? ""
        actions = try container.decodeIfPresent([String].self, forKey: .actions) ?? ["act", "snooze", "mute"]
        checkPrompt = try container.decodeIfPresent(String.self, forKey: .checkPrompt)
        wakeupId = try container.decodeIfPresent(String.self, forKey: .wakeupId)
        originSignalId = try container.decodeIfPresent(String.self, forKey: .originSignalId)
        expiresAtMs = try container.decodeIfPresent(Int64.self, forKey: .expiresAtMs)
    }
}

enum MacGatewayCloudDialogueOutcome: String, Codable, Equatable, CaseIterable, Sendable {
    case completed
    case blocked
    case failed
    case cancelled
    case unknown

    init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: rawValue) ?? .unknown
    }

    var isTerminal: Bool { self != .unknown }

    var displayTitle: String {
        switch self {
        case .completed:
            IOSAppLocalization.string("已完成", defaultValue: "已完成")
        case .blocked:
            IOSAppLocalization.string("受阻", defaultValue: "受阻")
        case .failed:
            IOSAppLocalization.string("执行失败", defaultValue: "执行失败")
        case .cancelled:
            IOSAppLocalization.string("已停止", defaultValue: "已停止")
        case .unknown:
            IOSAppLocalization.string("未知状态", defaultValue: "未知状态")
        }
    }
}


struct MacGatewayCloudDialogueEvent: Codable, Equatable, Identifiable, Sendable {
    // Keep receipts for settlement and deduplication even when there is no bubble to show.
    var isEmptyAssistantReply: Bool {
        (kind == .assistantReply || kind == .taskResult) && text.isEmpty &&
            voiceMessage == nil && attachments?.isEmpty != false && replyTo == nil &&
            displaySourceAnnotations.isEmpty && outcomeUnknown != true && outcome != .blocked
    }

    var seq: Int64
    var id: String
    var kind: MacGatewayCloudDialogueEventKind
    var role: String
    var text: String
    var topicId: String
    var workItemId: String?
    var outcome: MacGatewayCloudDialogueOutcome?
    var soulRevision: Int64?
    var conversationId: String? = nil
    var causedByInputId: String? = nil
    var causedByRequestId: String? = nil
    var parentRunId: String? = nil
    var executorKind: String? = nil
    var executorId: String? = nil
    var epoch: Int64? = nil
    var observedSeq: Int64? = nil
    var ledgerId: String? = nil
    var originLedgerId: String? = nil
    var outcomeUnknown: Bool? = nil
    var sourceRefs: [String]? = nil
    var sourcePaths: [String]? = nil
    var proactive: MacGatewayCloudProactiveMeta? = nil
    var replyTo: MacGatewayCloudDialogueReplyTo? = nil
    var voiceMessage: DialogueVoiceMessage? = nil
    var omitOriginSuffix: Bool? = nil
    var sourceKind: String? = nil
    var localDeviceId: String? = nil
    var localConversationId: String? = nil
    var localAnchorMessageId: String? = nil
    var attachments: [MacGatewayDialogueAttachmentMeta]? = nil
    var target: MacGatewayMessageOriginRef? = nil
    var targetConversationId: String? = nil
    var targetOriginLedgerId: String? = nil
    var targetEventId: String? = nil
    var approvalId: String? = nil
    // Approval decisions aren't task outcomes. Preserve a denial through cached ledger replays.
    var approvalDenied: Bool? = nil
    var actor: String? = nil
    var emoji: String? = nil
    var createdAtMs: Int64? = nil
    var updatedAtMs: Int64? = nil
    var deliveryId: String?
    var resultVersion: Int32?
    var requiredVersion: Int?
    var requiredFeature: String?
    var privateAudienceOnly = false
    var audienceOwnerId: String? = nil

    private enum CodingKeys: String, CodingKey {
        case deliveryId, resultVersion, requiredVersion, requiredFeature
        case seq, id, kind, role, text, topicId, privateAudienceOnly, audienceOwnerId
        case workItemId, outcome, soulRevision, conversationId
        case causedByInputId, causedByRequestId, parentRunId
        case executorKind, executorId, epoch, observedSeq, ledgerId, originLedgerId, outcomeUnknown
        case sourceRefs, sourcePaths, proactive, replyTo, attachments, voiceMessage
        case omitOriginSuffix, sourceKind, localDeviceId, localConversationId, localAnchorMessageId
        case target, targetConversationId, targetOriginLedgerId, targetEventId, actor, emoji, createdAtMs, updatedAtMs
        case approvalId, approvalDenied
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deliveryId = try container.decodeIfPresent(String.self, forKey: .deliveryId)
        resultVersion = try container.decodeIfPresent(Int32.self, forKey: .resultVersion)
        requiredVersion = try container.decodeIfPresent(Int.self, forKey: .requiredVersion)
        requiredFeature = try container.decodeIfPresent(String.self, forKey: .requiredFeature)
        audienceOwnerId = try container.decodeIfPresent(String.self, forKey: .audienceOwnerId)
        privateAudienceOnly = try container.decodeIfPresent(Bool.self, forKey: .privateAudienceOnly) ?? false
        seq = try container.decode(Int64.self, forKey: .seq)
        id = try container.decode(String.self, forKey: .id)
        kind = try container.decode(MacGatewayCloudDialogueEventKind.self, forKey: .kind)
        role = try container.decodeIfPresent(String.self, forKey: .role) ?? "system"
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        topicId = try container.decodeIfPresent(String.self, forKey: .topicId) ?? ""
        workItemId = try container.decodeIfPresent(String.self, forKey: .workItemId)
        let rawOutcome = try container.decodeIfPresent(String.self, forKey: .outcome)
        outcome = rawOutcome.map { MacGatewayCloudDialogueOutcome(rawValue: $0) ?? .unknown }
        if kind == .processEvent && id.hasPrefix("approval-resolved:") {
            approvalDenied = rawOutcome == "approval_denied" ? true :
                try container.decodeIfPresent(Bool.self, forKey: .approvalDenied)
        }
        soulRevision = try container.decodeIfPresent(Int64.self, forKey: .soulRevision)
        conversationId = try container.decodeIfPresent(String.self, forKey: .conversationId)
        causedByInputId = try container.decodeIfPresent(String.self, forKey: .causedByInputId)
        causedByRequestId = try container.decodeIfPresent(String.self, forKey: .causedByRequestId)
        parentRunId = try container.decodeIfPresent(String.self, forKey: .parentRunId)
        executorKind = try container.decodeIfPresent(String.self, forKey: .executorKind)
        executorId = try container.decodeIfPresent(String.self, forKey: .executorId)
        epoch = try container.decodeIfPresent(Int64.self, forKey: .epoch)
        observedSeq = try container.decodeIfPresent(Int64.self, forKey: .observedSeq)
        ledgerId = try container.decodeIfPresent(String.self, forKey: .ledgerId)
        originLedgerId = try container.decodeIfPresent(String.self, forKey: .originLedgerId)
        outcomeUnknown = try container.decodeIfPresent(Bool.self, forKey: .outcomeUnknown)
        sourceRefs = try container.decodeIfPresent([String].self, forKey: .sourceRefs)
        sourcePaths = try container.decodeIfPresent([String].self, forKey: .sourcePaths)
        proactive = try container.decodeIfPresent(MacGatewayCloudProactiveMeta.self, forKey: .proactive)
        replyTo = try container.decodeIfPresent(MacGatewayCloudDialogueReplyTo.self, forKey: .replyTo)
        omitOriginSuffix = try container.decodeIfPresent(Bool.self, forKey: .omitOriginSuffix)
        sourceKind = try container.decodeIfPresent(String.self, forKey: .sourceKind)
        localDeviceId = try container.decodeIfPresent(String.self, forKey: .localDeviceId)
        localConversationId = try container.decodeIfPresent(String.self, forKey: .localConversationId)
        localAnchorMessageId = try container.decodeIfPresent(String.self, forKey: .localAnchorMessageId)
        if let voice = try? container.decode(DialogueVoiceMessage.self, forKey: .voiceMessage),
           voice.supported, role == "assistant" || kind == .proactiveMessage {
            voiceMessage = voice
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { text = voice.transcript }
        }
        attachments = try container.decodeIfPresent([MacGatewayDialogueAttachmentMeta].self, forKey: .attachments)
        target = try container.decodeIfPresent(MacGatewayMessageOriginRef.self, forKey: .target)
        targetConversationId = try container.decodeIfPresent(String.self, forKey: .targetConversationId)
        targetOriginLedgerId = try container.decodeIfPresent(String.self, forKey: .targetOriginLedgerId)
        targetEventId = try container.decodeIfPresent(String.self, forKey: .targetEventId)
        approvalId = try container.decodeIfPresent(String.self, forKey: .approvalId)
        actor = try container.decodeIfPresent(String.self, forKey: .actor)
        emoji = try container.decodeIfPresent(String.self, forKey: .emoji)
        createdAtMs = try container.decodeIfPresent(Int64.self, forKey: .createdAtMs)
        updatedAtMs = try container.decodeIfPresent(Int64.self, forKey: .updatedAtMs)
    }

    init(
        seq: Int64,
        id: String,
        kind: MacGatewayCloudDialogueEventKind,
        role: String,
        text: String,
        topicId: String,
        workItemId: String? = nil,
        outcome: MacGatewayCloudDialogueOutcome? = nil,
        soulRevision: Int64? = nil,
        conversationId: String? = nil,
        causedByInputId: String? = nil,
        causedByRequestId: String? = nil,
        parentRunId: String? = nil,
        executorKind: String? = nil,
        executorId: String? = nil,
        epoch: Int64? = nil,
        observedSeq: Int64? = nil,
        ledgerId: String? = nil,
        originLedgerId: String? = nil,
        outcomeUnknown: Bool? = nil,
        sourceRefs: [String]? = nil,
        sourcePaths: [String]? = nil,
        proactive: MacGatewayCloudProactiveMeta? = nil,
        replyTo: MacGatewayCloudDialogueReplyTo? = nil,
        attachments: [MacGatewayDialogueAttachmentMeta]? = nil,
        target: MacGatewayMessageOriginRef? = nil,
        targetConversationId: String? = nil,
        targetOriginLedgerId: String? = nil,
        targetEventId: String? = nil,
        actor: String? = nil,
        emoji: String? = nil,
        createdAtMs: Int64? = nil,
        updatedAtMs: Int64? = nil,
        privateAudienceOnly: Bool = false,
        audienceOwnerId: String? = nil
    ) {
        self.seq = seq
        self.id = id
        self.kind = kind
        self.role = role
        self.text = text
        self.topicId = topicId
        self.workItemId = workItemId
        self.outcome = outcome
        self.soulRevision = soulRevision
        self.conversationId = conversationId
        self.causedByInputId = causedByInputId
        self.causedByRequestId = causedByRequestId
        self.parentRunId = parentRunId
        self.executorKind = executorKind
        self.executorId = executorId
        self.epoch = epoch
        self.observedSeq = observedSeq
        self.ledgerId = ledgerId
        self.originLedgerId = originLedgerId
        self.outcomeUnknown = outcomeUnknown
        self.sourceRefs = sourceRefs
        self.sourcePaths = sourcePaths
        self.proactive = proactive
        self.replyTo = replyTo
        self.attachments = attachments
        self.target = target
        self.targetConversationId = targetConversationId
        self.targetOriginLedgerId = targetOriginLedgerId
        self.targetEventId = targetEventId
        self.actor = actor
        self.emoji = emoji
        self.audienceOwnerId = audienceOwnerId
        self.privateAudienceOnly = privateAudienceOnly
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
    }

    var timelineDate: Date? {
        if let ms = createdAtMs, ms > 0 {
            return Date(timeIntervalSince1970: Double(ms) / 1_000)
        }
        if let ms = updatedAtMs, ms > 0 {
            return Date(timeIntervalSince1970: Double(ms) / 1_000)
        }
        return nil
    }

    var requiresConversationScope: Bool {
        privateAudienceOnly || (kind == .proactiveMessage && ["OPEN_LOOP", "MAIL_WATCH"].contains(proactive?.category ?? ""))
    }

    var assistantSourceSuffix: String? {
        if kind == .proactiveMessage,
           omitOriginSuffix == true || sourceKind == "open_loop_storyline" || sourceKind == "spontaneous_checkin" {
            return nil
        }
        return MacGatewayEndpointRole.cloud.assistantSourceSuffix
    }

    var isLegacySilentNote: Bool {
        kind == .proactiveMessage && !privateAudienceOnly && proactive?.category == "OPEN_LOOP"
            && proactive?.urgency.lowercased() == "digest" && proactive?.silent == true
    }

    var isWallEligibleFollowup: Bool {
        kind == .proactiveMessage && proactive?.category == "OPEN_LOOP" && !privateAudienceOnly && !isLegacySilentNote
    }

    var timelineOrigin: MacGatewayMessageOriginRef { resolvedOriginRef() }

    var supportsMessageInteraction: Bool {
        !isLegacySilentNote && [.userMessage, .followup, .assistantReply, .taskResult, .proactiveMessage].contains(kind)
    }

    func resolvedOriginRef(
        defaultConversationId: String = MacGatewayMessageReactionConstants.primaryConversationId,
        defaultLedgerId: String = MacGatewayMessageReactionConstants.defaultCloudOriginLedgerId
    ) -> MacGatewayMessageOriginRef {
        let conv = (conversationId?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? defaultConversationId
        let ledger = (originLedgerId?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? (ledgerId?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? defaultLedgerId
        return MacGatewayMessageOriginRef(conversationId: conv, originLedgerId: ledger, eventId: id)
    }

    func resolvedReactionTarget(
        defaultConversationId: String = MacGatewayMessageReactionConstants.primaryConversationId,
        defaultLedgerId: String = MacGatewayMessageReactionConstants.defaultCloudOriginLedgerId
    ) -> MacGatewayMessageOriginRef? {
        if let target, target.isValid { return target }
        let conv = (targetConversationId ?? conversationId)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? defaultConversationId
        let ledger = (targetOriginLedgerId ?? originLedgerId ?? ledgerId)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLedger = (ledger?.isEmpty == false) ? ledger! : defaultLedgerId
        let evt = targetEventId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let candidate = MacGatewayMessageOriginRef(conversationId: conv, originLedgerId: resolvedLedger, eventId: evt)
        return candidate.isValid ? candidate : nil
    }

    var displaySourceAnnotations: [String] {
        Self.mergedSourceAnnotations(sourceRefs: sourceRefs, sourcePaths: sourcePaths)
    }

    static func mergedSourceAnnotations(sourceRefs: [String]?, sourcePaths: [String]?) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in (sourceRefs ?? []) + (sourcePaths ?? []) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    /// Parses deterministic server causal event IDs (`consumed:<inputId>` / `cancelled:<inputId>`).
    var deterministicCausalInputId: String? {
        let prefix: String
        switch kind {
        case .inputConsumed:
            prefix = "consumed:"
        case .inputCancelled:
            prefix = "cancelled:"
        default:
            return nil
        }
        guard id.hasPrefix(prefix) else { return nil }
        let suffix = String(id.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return suffix.isEmpty ? nil : suffix
    }

    var isUnifiedDelegationTerminal: Bool {
        guard outcomeUnknown != true, outcome != .unknown else { return false }
        return kind == .taskResult || (kind == .assistantReply && workItemId == nil && !isUpfrontAcknowledgement)
    }

    var isSuccessfulReplyCompletion: Bool {
        guard role == "assistant", !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              outcomeUnknown != true,
              !isUpfrontAcknowledgement, !ChatTaskCommentaryCoalescer.isZeroInformationWaitingText(text) else { return false }
        return (kind == .taskResult && outcome == .completed) ||
            (kind == .assistantReply && (outcome == nil || outcome == .completed))
    }

    var completionFeedbackID: String { "cloud:\(topicId):\(id)" }

    /// True when the event is an upfront handoff acknowledgement emitted before Router planning completes
    /// (`ack:<inputId>` or `"收到，我来处理…"` without a terminal outcome or `workItemId`).
    /// Upfront acknowledgements confirm receipt of the turn but do not end routing or reply waiting.
    var isUpfrontAcknowledgement: Bool {
        guard kind == .assistantReply, outcome == nil else { return false }
        if id.hasPrefix("ack:") || id.hasPrefix("ack-") {
            return true
        }
        guard workItemId == nil else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("收到，我来处理")
            || trimmed.hasPrefix("收到，正在处理")
            || trimmed.hasPrefix("正在处理，请稍候")
    }
}

struct MacGatewayCloudDialogueEventsPage: Codable, Equatable, Sendable {
    var items: [MacGatewayCloudDialogueEvent]
    var nextCursor: Int64
    var soulRevision: Int64?
    var memoryRev: Int64? = nil
    var conversationId: String? = nil
    var epoch: Int64? = nil
    var observedSeq: Int64? = nil
    var dismissedProactiveSignalIds: [String]? = nil

    init(
        items: [MacGatewayCloudDialogueEvent],
        nextCursor: Int64,
        soulRevision: Int64? = nil,
        memoryRev: Int64? = nil,
        conversationId: String? = nil,
        epoch: Int64? = nil,
        observedSeq: Int64? = nil,
        dismissedProactiveSignalIds: [String]? = nil
    ) {
        self.items = items
        self.nextCursor = nextCursor
        self.soulRevision = soulRevision
        self.memoryRev = memoryRev
        self.conversationId = conversationId
        self.epoch = epoch
        self.observedSeq = observedSeq
        self.dismissedProactiveSignalIds = dismissedProactiveSignalIds
    }
}

enum UnifiedDelegationResultKey {
    static func make(role: MacGatewayEndpointRole, conversationId: String, requestId: String, workItemId: String?) -> String {
        let requestKey = "result:\(role.rawValue):\(requestId)"
        guard let workItemId, !workItemId.isEmpty else { return requestKey }
        return "\(requestKey)#\(conversationId.lowercased())#\(workItemId)"
    }

    /// '#' is excluded by the dialogue request ID contract. Only an unclaimed
    /// request-level result may be upgraded to a work-item key on replay.
    static func legacyKey(for key: String) -> String? {
        guard key.hasPrefix("result:"), let delimiter = key.firstIndex(of: "#") else { return nil }
        return String(key[..<delimiter])
    }
}

enum MacGatewayCloudDialogueOutcomeUnknownResolution: String, Codable, Equatable, Sendable {
    case rechecked
    case retried
    case abandoned
}

/// Tracks a single in-place dynamic progress line for a cloud `workItemId`.
/// `process_event` updates `statusLine` in place rather than appending multiple tool cards.
struct MacGatewayCloudDialogueWorkItemProgress: Codable, Equatable, Identifiable, Sendable {
    var id: String { workItemId }
    var workItemId: String
    var topicId: String
    var statusLine: String
    var processEventCount: Int
    var lastEventSeq: Int64
    // Lightweight dialogue.process frames have no row in the retained event ledger.
    var lastStreamActivityAt: Date?
    var outcome: MacGatewayCloudDialogueOutcome?
    var isStopRequested: Bool = false
    /// Only the local request that set the optimistic flag may roll it back.
    var optimisticStopRequestId: String?
    var isStopTooLate: Bool = false
    var isOutcomeUnknown: Bool = false
    var outcomeUnknownResolution: MacGatewayCloudDialogueOutcomeUnknownResolution? = nil
    var conversationId: String? = nil
    var parentRunId: String? = nil
    var executorKind: String? = nil
    var executorId: String? = nil
    var epoch: Int64? = nil
    var observedSeq: Int64? = nil
    var ledgerId: String? = nil
    var sourceRefs: [String]? = nil
    var sourcePaths: [String]? = nil

    init(
        workItemId: String,
        topicId: String,
        statusLine: String,
        processEventCount: Int,
        lastEventSeq: Int64,
        outcome: MacGatewayCloudDialogueOutcome?,
        isStopRequested: Bool = false,
        isStopTooLate: Bool = false,
        isOutcomeUnknown: Bool = false,
        outcomeUnknownResolution: MacGatewayCloudDialogueOutcomeUnknownResolution? = nil,
        conversationId: String? = nil,
        parentRunId: String? = nil,
        executorKind: String? = nil,
        executorId: String? = nil,
        epoch: Int64? = nil,
        observedSeq: Int64? = nil,
        ledgerId: String? = nil,
        sourceRefs: [String]? = nil,
        sourcePaths: [String]? = nil
    ) {
        self.workItemId = workItemId
        self.topicId = topicId
        self.statusLine = statusLine
        self.processEventCount = processEventCount
        self.lastEventSeq = lastEventSeq
        self.outcome = outcome
        self.isStopRequested = isStopRequested
        self.isStopTooLate = isStopTooLate
        self.isOutcomeUnknown = isOutcomeUnknown
        self.outcomeUnknownResolution = outcomeUnknownResolution
        self.conversationId = conversationId
        self.parentRunId = parentRunId
        self.executorKind = executorKind
        self.executorId = executorId
        self.epoch = epoch
        self.observedSeq = observedSeq
        self.ledgerId = ledgerId
        self.sourceRefs = sourceRefs
        self.sourcePaths = sourcePaths
    }

    private enum CodingKeys: String, CodingKey {
        case workItemId, topicId, statusLine, processEventCount, lastEventSeq, lastStreamActivityAt, outcome
        case isStopRequested, isStopTooLate, isOutcomeUnknown, outcomeUnknownResolution
        case conversationId, parentRunId, executorKind, executorId, epoch, observedSeq, ledgerId
        case sourceRefs, sourcePaths
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        workItemId = try c.decode(String.self, forKey: .workItemId)
        topicId = try c.decode(String.self, forKey: .topicId)
        statusLine = try c.decode(String.self, forKey: .statusLine)
        processEventCount = try c.decode(Int.self, forKey: .processEventCount)
        lastEventSeq = try c.decode(Int64.self, forKey: .lastEventSeq)
        lastStreamActivityAt = try c.decodeIfPresent(Date.self, forKey: .lastStreamActivityAt)
        outcome = try c.decodeIfPresent(MacGatewayCloudDialogueOutcome.self, forKey: .outcome)
        isStopRequested = try c.decodeIfPresent(Bool.self, forKey: .isStopRequested) ?? false
        isStopTooLate = try c.decodeIfPresent(Bool.self, forKey: .isStopTooLate) ?? false
        isOutcomeUnknown = try c.decodeIfPresent(Bool.self, forKey: .isOutcomeUnknown) ?? false
        outcomeUnknownResolution = try c.decodeIfPresent(
            MacGatewayCloudDialogueOutcomeUnknownResolution.self,
            forKey: .outcomeUnknownResolution
        )
        conversationId = try c.decodeIfPresent(String.self, forKey: .conversationId)
        parentRunId = try c.decodeIfPresent(String.self, forKey: .parentRunId)
        executorKind = try c.decodeIfPresent(String.self, forKey: .executorKind)
        executorId = try c.decodeIfPresent(String.self, forKey: .executorId)
        epoch = try c.decodeIfPresent(Int64.self, forKey: .epoch)
        observedSeq = try c.decodeIfPresent(Int64.self, forKey: .observedSeq)
        ledgerId = try c.decodeIfPresent(String.self, forKey: .ledgerId)
        sourceRefs = try c.decodeIfPresent([String].self, forKey: .sourceRefs)
        sourcePaths = try c.decodeIfPresent([String].self, forKey: .sourcePaths)
    }

    var displaySourceAnnotations: [String] {
        MacGatewayCloudDialogueEvent.mergedSourceAnnotations(sourceRefs: sourceRefs, sourcePaths: sourcePaths)
    }

    var canRecordUnknownOutcome: Bool {
        outcome?.isTerminal != true && outcomeUnknownResolution == nil
    }

    /// True while the user can recheck, retry or abandon an uncertain outcome.
    var needsOutcomeUnknownAction: Bool {
        isOutcomeUnknown && outcomeUnknownResolution == nil
    }

    var isLive: Bool {
        if outcomeUnknownResolution == .abandoned || outcomeUnknownResolution == .retried {
            return false
        }
        return outcome == nil || outcome == .unknown
    }

    var displaySingleLine: String {
        if needsOutcomeUnknownAction {
            let prefix = IOSAppLocalization.string("结果待确认", defaultValue: "结果待确认")
            let trimmed = statusLine.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed.isEmpty || trimmed == prefix) ? prefix : "\(prefix) · \(trimmed)"
        }
        if outcomeUnknownResolution == .abandoned {
            return IOSAppLocalization.string("已放弃（结果未确认）", defaultValue: "已放弃（结果未确认）")
        }
        if outcomeUnknownResolution == .retried && (outcome == nil || outcome == .unknown) {
            return IOSAppLocalization.string("已发起重试（原任务结果未确认）", defaultValue: "已发起重试（原任务结果未确认）")
        }
        if let outcome, outcome != .unknown {
            let trimmed = statusLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if isStopTooLate && outcome == .completed {
                let stopLabel = IOSAppLocalization.string("已请求停止", defaultValue: "已请求停止")
                if trimmed.isEmpty || trimmed == outcome.displayTitle || trimmed == stopLabel {
                    let suffix = IOSAppLocalization.string("停止前已完成", defaultValue: "停止前已完成")
                    return "\(outcome.displayTitle) · \(suffix)"
                }
            }
            return (trimmed.isEmpty || trimmed == outcome.displayTitle) ? outcome.displayTitle : "\(outcome.displayTitle) · \(trimmed)"
        }
        return isStopRequested ? IOSAppLocalization.string("已请求停止", defaultValue: "已请求停止") : statusLine
    }
}

/// Tracks a follow-up (`POST /v2/work-items/{id}/inputs`) and its truthful consumption state.
struct MacGatewayCloudDialogueFollowupRecord: Codable, Equatable, Identifiable, Sendable {
    var id: String { requestId }
    var requestId: String
    var eventId: String?
    var workItemId: String
    var topicId: String?
    var text: String
    var state: MacGatewayCloudDialogueReceiptState
    var lastError: String?
    var needsReceiptReconciliation: Bool = false
    var isOutcomeUnknown: Bool = false
    var conversationId: String? = nil
    var ledgerId: String? = nil

    /// Semantic alias for the server-assigned input/event ID matched against `causedByInputId`.
    var inputId: String? { eventId }

    init(
        requestId: String,
        eventId: String?,
        workItemId: String,
        topicId: String?,
        text: String,
        state: MacGatewayCloudDialogueReceiptState,
        lastError: String?,
        needsReceiptReconciliation: Bool = false,
        isOutcomeUnknown: Bool = false,
        conversationId: String? = nil,
        ledgerId: String? = nil
    ) {
        self.requestId = requestId
        self.eventId = eventId
        self.workItemId = workItemId
        self.topicId = topicId
        self.text = text
        self.state = state
        self.lastError = lastError
        self.needsReceiptReconciliation = needsReceiptReconciliation
        self.isOutcomeUnknown = isOutcomeUnknown
        self.conversationId = conversationId
        self.ledgerId = ledgerId
    }

    private enum CodingKeys: String, CodingKey {
        case requestId, eventId, workItemId, topicId, text, state, lastError
        case needsReceiptReconciliation, isOutcomeUnknown, conversationId, ledgerId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestId = try c.decode(String.self, forKey: .requestId)
        eventId = try c.decodeIfPresent(String.self, forKey: .eventId)
        workItemId = try c.decode(String.self, forKey: .workItemId)
        topicId = try c.decodeIfPresent(String.self, forKey: .topicId)
        text = try c.decode(String.self, forKey: .text)
        state = try c.decode(MacGatewayCloudDialogueReceiptState.self, forKey: .state)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        needsReceiptReconciliation = try c.decodeIfPresent(Bool.self, forKey: .needsReceiptReconciliation) ?? false
        isOutcomeUnknown = try c.decodeIfPresent(Bool.self, forKey: .isOutcomeUnknown) ?? false
        conversationId = try c.decodeIfPresent(String.self, forKey: .conversationId)
        ledgerId = try c.decodeIfPresent(String.self, forKey: .ledgerId)
    }

    /// True ONLY when consumed at the worker's next model reasoning boundary.
    /// Unconsumed follow-ups cancelled by stopping the task return `false`.
    var isShownAsExecuted: Bool { state == .consumed && !isOutcomeUnknown }

    func deliveryStatus(isSending: Bool) -> String {
        if isOutcomeUnknown {
            return IOSAppLocalization.string("结果待确认（可重查/重试/放弃）", defaultValue: "结果待确认（可重查/重试/放弃）")
        }
        if needsReceiptReconciliation && state == .received {
            return IOSAppLocalization.string("已送达 · 待按原请求核对回执", defaultValue: "已送达 · 待按原请求核对回执")
        }
        if eventId != nil || state != .received { return state.displayBadgeText }
        if isSending { return "发送中…" }
        if let lastError {
            return lastError.contains("task_terminal")
                ? "发送失败：原任务已结束，请填写重试说明"
                : "发送未确认：\(lastError)"
        }
        return "发送未确认"
    }

}

struct MacGatewayCloudDialoguePersistedSubmission: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Equatable, Sendable {
        case mainMessage, followupInput, stopWorkItem
    }

    var id: String { requestId }
    var gatewayId: String
    var deviceId: String
    var kind: Kind
    var requestId: String
    var workItemId: String?
    var text: String?
    var receipt: MacGatewayCloudDialogueReceipt?
    var lastError: String?
    var createdAt: Date?
    var updatedAt: Date
    var isConfirmedNotExecuted: Bool = false
    /// The conversationId on the original POST, including an omitted value.
    var conversationId: String? = nil
    var retryOfWorkItemId: String? = nil
    var isOutcomeUnknown: Bool = false
    var isAbandoned: Bool = false
    var isUnifiedDelegation: Bool = false
    var replyTo: MacGatewayCloudDialogueReplyTo? = nil
    var hasAttachments = false

    init(
        gatewayId: String,
        deviceId: String,
        kind: Kind,
        requestId: String,
        workItemId: String?,
        text: String?,
        receipt: MacGatewayCloudDialogueReceipt?,
        lastError: String?,
        updatedAt: Date,
        isConfirmedNotExecuted: Bool = false,
        conversationId: String? = nil,
        isOutcomeUnknown: Bool = false,
        isAbandoned: Bool = false,
        retryOfWorkItemId: String? = nil,
        isUnifiedDelegation: Bool = false,
        replyTo: MacGatewayCloudDialogueReplyTo? = nil,
        hasAttachments: Bool = false
    ) {
        self.gatewayId = gatewayId
        self.deviceId = deviceId
        self.kind = kind
        self.requestId = requestId
        self.workItemId = workItemId
        self.text = text
        self.receipt = receipt
        self.lastError = lastError
        self.createdAt = updatedAt
        self.updatedAt = updatedAt
        self.isConfirmedNotExecuted = isConfirmedNotExecuted
        self.conversationId = conversationId
        self.isOutcomeUnknown = isOutcomeUnknown
        self.isUnifiedDelegation = isUnifiedDelegation
        self.isAbandoned = isAbandoned
        self.retryOfWorkItemId = retryOfWorkItemId
        self.replyTo = replyTo
        self.hasAttachments = hasAttachments
    }

    private enum CodingKeys: String, CodingKey {
        case gatewayId, deviceId, kind, requestId, workItemId, text, receipt, lastError, createdAt, updatedAt
        case isConfirmedNotExecuted, conversationId, isOutcomeUnknown, isAbandoned, retryOfWorkItemId, isUnifiedDelegation, replyTo
        case hasAttachments
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        gatewayId = try c.decode(String.self, forKey: .gatewayId)
        deviceId = try c.decode(String.self, forKey: .deviceId)
        kind = try c.decode(Kind.self, forKey: .kind)
        requestId = try c.decode(String.self, forKey: .requestId)
        workItemId = try c.decodeIfPresent(String.self, forKey: .workItemId)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        receipt = try c.decodeIfPresent(MacGatewayCloudDialogueReceipt.self, forKey: .receipt)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt)
        isConfirmedNotExecuted = try c.decodeIfPresent(Bool.self, forKey: .isConfirmedNotExecuted) ?? false
        conversationId = try c.decodeIfPresent(String.self, forKey: .conversationId)
        isOutcomeUnknown = try c.decodeIfPresent(Bool.self, forKey: .isOutcomeUnknown) ?? false
        retryOfWorkItemId = try c.decodeIfPresent(String.self, forKey: .retryOfWorkItemId)
        isUnifiedDelegation = try c.decodeIfPresent(Bool.self, forKey: .isUnifiedDelegation) ?? false
        isAbandoned = try c.decodeIfPresent(Bool.self, forKey: .isAbandoned) ?? false
        replyTo = try c.decodeIfPresent(MacGatewayCloudDialogueReplyTo.self, forKey: .replyTo)
        hasAttachments = try c.decodeIfPresent(Bool.self, forKey: .hasAttachments) ?? false
    }

    /// True ONLY when there is no trusted execution receipt yet and the request has not been deterministically rejected.
    var isAwaitingReceiptConfirmation: Bool {
        receipt == nil && !isConfirmedNotExecuted && !isAbandoned
    }
}

struct MacGatewayCloudDialogueHomeProjection: Equatable, Sendable {
    var title: String
    var summary: String
    var activeWorkCount: Int
    var hasUnread: Bool
    var latestSeq: Int64
    var isOnline: Bool
}

struct MacGatewayCloudDialoguePersistedEnvelope: Codable, Equatable, Sendable {
    var gatewayId: String
    var deviceId: String
    var isCloudMainDialogueSelected: Bool
    var cursor: Int64
    var events: [MacGatewayCloudDialogueEvent]
    var receipts: [String: MacGatewayCloudDialogueReceipt]
    var followups: [MacGatewayCloudDialogueFollowupRecord]
    var progressByWorkItem: [String: MacGatewayCloudDialogueWorkItemProgress]
    var submissions: [MacGatewayCloudDialoguePersistedSubmission]
    var conversationId: String? = nil
    var dismissedUnifiedMacRunIds: [String]? = nil
    var trimmedInputEventIds: Set<String>? = nil
    var journalID: UUID? = nil
    var interactionHistoryCursor: Int64? = nil
    var reactionLedger: MacGatewayReactionFoldingLedger? = nil
    var wallFollowups: [MacGatewayCloudDialogueEvent]? = nil
}

/// Transport state of the `/v2/dialogue/*` session channel on the paired gateway.
enum MacGatewayCloudDialogueTransportState: Equatable, Sendable {
    case unknown
    case healthy
    case unsupportedEndpoint
    case failed(String)
}

/// Composite health of the cloud main dialogue session across all four layers:
/// 1) pairing & `/v1/status` reachability
/// 2) `/v2/dialogue/events` session transport & heartbeat
/// 3) `/v2/configuration` Agent & model key readiness
/// 4) pending message enqueue / execution / response status
enum MacGatewayCloudDialogueSessionHealth: Equatable, Sendable {
    case unpaired
    case checking
    case ready(modelSummary: String?)
    case actionRequired(reason: String)
    case unavailable(reason: String)

    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    var statusText: String {
        switch self {
        case .unpaired:
            return IOSAppLocalization.string("尚未配对 Amber · 云端", defaultValue: "尚未配对 Amber · 云端")
        case .checking:
            return IOSAppLocalization.string("正在连接云端对话通道…", defaultValue: "正在连接云端对话通道…")
        case .ready(let modelSummary):
            if let modelSummary, !modelSummary.isEmpty {
                return IOSAppLocalization.string("云端对话就绪 · \(modelSummary)", defaultValue: "云端对话就绪 · \(modelSummary)")
            }
            return IOSAppLocalization.string("云端对话就绪", defaultValue: "云端对话就绪")
        case .actionRequired(let reason):
            return reason
        case .unavailable(let reason):
            return reason
        }
    }
}

// MARK: - Client Endpoints


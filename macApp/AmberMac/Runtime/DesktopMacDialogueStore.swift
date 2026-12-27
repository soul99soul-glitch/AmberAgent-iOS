import CryptoKit
import Foundation
@preconcurrency import GatewayCore

// MARK: - Dialogue Event Contract v1 (Mac Local Executor)

enum DesktopDialogueContract {
    static let schemaVersion: Int = 1
    static let executorKind: String = "mac"
    static let maxTextLength: Int = 24_000
    static let maxRequestIdLength: Int = 128
    static let maxConversationIdLength: Int = 128
    static let maxLimit: Int = 100

    static let legacyVisibleKinds: Set<String> = [
        "user_message", "followup", "stop_requested", "assistant_reply",
        "input_consumed", "input_cancelled", "process_event", "task_result"
    ]
}

/// Self-reported labels are for display only. They never confer permissions.
typealias DesktopExternalAgent = AmberControl.ExternalAgent

extension AmberControl.ExternalAgent {
    var requestsAnswer: Bool { (intent ?? .ask) == .ask && expect_reply != false }
    var atLimit: Bool { (hop ?? 0) >= min(max_hops ?? 1, 2) }
    var answer: Self {
        Self(sender: "Amber", sender_id: "amber", sender_name: "Amber", intent: .ack,
             expect_reply: false, reply_mode: "inline_only", trace_id: trace_id,
             hop: (hop ?? 0) + 1, max_hops: min(max_hops ?? 1, 2))
    }

    @MainActor func validated(peer: String?) throws -> Self {
        let name = (sender_name ?? sender ?? "外部 CLI").trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...64).contains(name.count), name.rangeOfCharacter(from: .controlCharacters) == nil,
              [sender_id, trace_id].compactMap({ $0 }).allSatisfy({ $0.wholeMatch(of: #/[a-zA-Z0-9_.:-]{1,128}/#) != nil }),
              reply_mode == nil || reply_mode == "inline_only",
              (0...65535).contains(hop ?? 0), (1...65535).contains(max_hops ?? 1) else {
            throw DesktopDialogueError.invalidRequest
        }
        var value = self
        value.sender = DesktopMacDialogueCoordinator.redact(name)
        value.sender_name = value.sender
        value.sender_id = (peer ?? "local") + ":" + Secrets.sha256(sender_id ?? "cli")
        value.reply_mode = "inline_only"
        return value
    }
}

struct DesktopExternalLetter: Identifiable, Equatable {
    let id: String
    let sender: String
    let senderID: String
    let text: String
    let reply: String?
    let pending: Bool
    let date: Date?
    let isRead: Bool
    var resolved = false
    var archived = false
}

struct DesktopDialogueSubmitRequest: Codable, Equatable, Sendable {
    var requestId: String
    var text: String?
    var conversationId: String?
    var executorKind: String?
    var executorId: String?
    var epoch: Int64?
    var parentRunId: String?
    var observedSeq: Int64?
    var ledgerId: String?
    var attachments: [DesktopDialogueAttachmentInput]?
    var external_agent: DesktopExternalAgent?
}

enum DesktopDialogueReceiptState: String, Codable, Equatable, Sendable {
    case received
    case consumed
    case cancelled
}

struct DesktopDialogueReceipt: Codable, Equatable, Sendable {
    var eventId: String
    var requestId: String
    var topicId: String
    var workItemIds: [String]
    var state: DesktopDialogueReceiptState
    var replayed: Bool
    var soulRevision: Int64
    var conversationId: String?
    var executorKind: String?
    var executorId: String?
    var epoch: Int64?
    var causedByInputId: String?
    var causedByRequestId: String?
    var parentRunId: String?
    var observedSeq: Int64?
    var ledgerId: String?
    var outcomeUnknown: Bool
    var schemaVersion: Int

    init(
        eventId: String,
        requestId: String,
        topicId: String,
        workItemIds: [String],
        state: DesktopDialogueReceiptState,
        replayed: Bool = false,
        soulRevision: Int64 = 0,
        conversationId: String? = nil,
        executorKind: String? = DesktopDialogueContract.executorKind,
        executorId: String? = nil,
        epoch: Int64? = nil,
        causedByInputId: String? = nil,
        causedByRequestId: String? = nil,
        parentRunId: String? = nil,
        observedSeq: Int64? = nil,
        ledgerId: String? = nil,
        outcomeUnknown: Bool = false,
        schemaVersion: Int = DesktopDialogueContract.schemaVersion
    ) {
        self.eventId = eventId
        self.requestId = requestId
        self.topicId = topicId
        self.workItemIds = workItemIds
        self.state = state
        self.replayed = replayed
        self.soulRevision = soulRevision
        self.conversationId = conversationId
        self.executorKind = executorKind
        self.executorId = executorId
        self.epoch = epoch
        self.causedByInputId = causedByInputId
        self.causedByRequestId = causedByRequestId
        self.parentRunId = parentRunId
        self.observedSeq = observedSeq
        self.ledgerId = ledgerId
        self.outcomeUnknown = outcomeUnknown
        self.schemaVersion = schemaVersion
    }
}

struct DesktopDialogueEvent: Codable, Equatable, Sendable {
    var seq: Int64
    var id: String
    var kind: String
    var role: String
    var text: String
    var topicId: String
    var workItemId: String?
    var outcome: String?
    var soulRevision: Int64?
    var conversationId: String?
    var executorKind: String?
    var executorId: String?
    var epoch: Int64?
    var causedByInputId: String?
    var causedByRequestId: String?
    var parentRunId: String?
    var observedSeq: Int64?
    var ledgerId: String?
    var outcomeUnknown: Bool
    var schemaVersion: Int
    var external_agent: DesktopExternalAgent?
    var riskLevel: String?
    var targetDevice: String?
    var targetSummary: String?
    var diffPreview: String?
    var requiresLocalApproval: Bool?
    var sourceRefs: [String]?
    var sourcePaths: [String]?
    var attachments: [DesktopDialogueAttachmentMeta]?

    init(
        seq: Int64 = 0,
        id: String,
        kind: String,
        role: String,
        text: String,
        topicId: String,
        workItemId: String? = nil,
        outcome: String? = nil,
        soulRevision: Int64? = nil,
        conversationId: String? = nil,
        executorKind: String? = DesktopDialogueContract.executorKind,
        executorId: String? = nil,
        epoch: Int64? = nil,
        causedByInputId: String? = nil,
        causedByRequestId: String? = nil,
        parentRunId: String? = nil,
        observedSeq: Int64? = nil,
        ledgerId: String? = nil,
        outcomeUnknown: Bool = false,
        schemaVersion: Int = DesktopDialogueContract.schemaVersion,
        riskLevel: String? = nil,
        targetDevice: String? = nil,
        targetSummary: String? = nil,
        diffPreview: String? = nil,
        requiresLocalApproval: Bool? = nil,
        sourceRefs: [String]? = nil,
        sourcePaths: [String]? = nil,
        attachments: [DesktopDialogueAttachmentMeta]? = nil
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
        self.executorKind = executorKind
        self.executorId = executorId
        self.epoch = epoch
        self.causedByInputId = causedByInputId
        self.causedByRequestId = causedByRequestId
        self.parentRunId = parentRunId
        self.observedSeq = observedSeq
        self.ledgerId = ledgerId
        self.outcomeUnknown = outcomeUnknown
        self.schemaVersion = schemaVersion
        self.riskLevel = riskLevel
        self.targetDevice = targetDevice
        self.targetSummary = targetSummary
        self.diffPreview = diffPreview
        self.requiresLocalApproval = requiresLocalApproval
        self.sourceRefs = sourceRefs
        self.sourcePaths = sourcePaths
        self.attachments = attachments
    }
}

struct DesktopDialoguePage: Codable, Equatable, Sendable {
    var items: [DesktopDialogueEvent]
    var preview: String?
    var nextCursor: Int64
    var soulRevision: Int64
    var schemaVersion: Int

    init(
        items: [DesktopDialogueEvent],
        nextCursor: Int64,
        soulRevision: Int64 = 0,
        schemaVersion: Int = DesktopDialogueContract.schemaVersion
    ) {
        self.items = items
        self.nextCursor = nextCursor
        self.soulRevision = soulRevision
        self.schemaVersion = schemaVersion
    }
}

enum DesktopDialogueWorkItemLifecycle: String, Codable, Equatable, Sendable {
    case active
    case stopping
    case completed
    case failed
    case cancelled

    var isTerminal: Bool {
        self == .completed || self == .failed || self == .cancelled
    }

    var isStoppingOrTerminal: Bool {
        self == .stopping || isTerminal
    }
}

struct DesktopDialogueInputRecord: Codable, Equatable, Sendable {
    var id: String
    var deviceId: String
    var requestId: String
    var kind: String
    var text: String
    var topicId: String
    var workItemId: String?
    var createdWorkItemId: String?
    var conversationId: String?
    var executorKind: String?
    var executorId: String?
    var epoch: Int64?
    var parentRunId: String?
    var observedSeq: Int64?
    var ledgerId: String?
    var fingerprint: String
    var disposition: DesktopDialogueReceiptState
    var external: DesktopExternalAgent?
    var receivedAt: Date?
    var held: Bool?
    var releasedFrom: String?
    var inboxRead: Bool?
    var inboxArchived: Bool?
    var inboxResolved: Bool?
    var closedOnArrival: Bool
    var attachments: [DesktopDialogueAttachmentMeta]? = nil
}

struct DesktopDialogueWorkItem: Codable, Equatable, Sendable {
    static let deviceToolOrigin = "cloud"

    var isExternal: Bool { deviceId == "amber-cli" }
    var isDeviceToolTask: Bool { deviceId == Self.deviceToolOrigin }

    var workItemId: String
    var topicId: String
    var conversationId: String?
    var deviceId: String
    var sourceInputId: String
    var sourceRequestId: String
    var prompt: String
    var lifecycle: DesktopDialogueWorkItemLifecycle
    var maxEpoch: Int64
    var parentRunId: String?
    var observedSeq: Int64?
    var ledgerId: String?
    var localConversationID: UUID?
    var attachments: [DesktopDialogueAttachmentMeta]? = nil
}

enum DesktopDialogueError: Error, Equatable, Sendable {
    case invalidRequest
    case invalidCursor
    case storageUnavailable
    case taskNotFound
    case receiptNotFound
    case requestIdConflict
    case staleEpoch
    case taskTerminal
    case invalidAttachment
    case attachmentTooLarge
    case attachmentQueueFull

    var httpStatus: Int {
        switch self {
        case .storageUnavailable, .attachmentQueueFull: 503
        case .invalidRequest, .invalidCursor, .invalidAttachment: 400
        case .attachmentTooLarge: 413
        case .taskNotFound, .receiptNotFound: 404
        case .requestIdConflict, .staleEpoch, .taskTerminal: 409
        }
    }

    var code: String {
        switch self {
        case .storageUnavailable: "storage_unavailable"
        case .invalidRequest: "invalid_request"
        case .invalidCursor: "invalid_cursor"
        case .taskNotFound: "task_not_found"
        case .receiptNotFound: "receipt_not_found"
        case .requestIdConflict: "request_id_conflict"
        case .staleEpoch: "stale_epoch"
        case .taskTerminal: "task_terminal"
        case .invalidAttachment: "invalid_attachment"
        case .attachmentTooLarge: "attachment_too_large"
        case .attachmentQueueFull: "attachment_queue_full"
        }
    }
}

// MARK: - Serialized Persistent Coordinator

/// Local Mac coordinator for `/v2/dialogue/*` and `/v2/work-items/{id}/*`.
/// Runs strictly on `@MainActor` so idempotency, epoch checks, terminal protection,
/// event sequencing, and atomic persistence are completely race-free.
@MainActor
final class DesktopMacDialogueCoordinator {
    private struct PersistedState: Codable {
        var lastReadExternalID: String?
        var nextSeq: Int64 = 1
        var inputs: [DesktopDialogueInputRecord] = []
        var workItems: [String: DesktopDialogueWorkItem] = [:]
        var events: [DesktopDialogueEvent] = []
    }

    let fileURL: URL?
    private(set) var executorId: String
    var soulRevisionProvider: @MainActor () -> Int64

    /// Local execution hooks (wired by `DesktopWorkspace.attachMacDialogue`).
    var onExternalChange: (@MainActor () -> Void)?
    var assistantPreview: (@MainActor (String) -> String?)?
    var onStartWorkItem: (@MainActor (DesktopDialogueWorkItem) -> Void)?
    var onFollowupAccepted: (@MainActor (String) -> Void)?
    var onStopWorkItem: (@MainActor (String) -> Void)?
    var onWorkItemSettled: (@MainActor (_ workItemId: String, _ outcome: String, _ text: String, _ artifacts: [DesktopMacTaskOutputArtifact]) -> Void)?

    private var writerLock: FileHandle?
    private var loadFailed = false
    private var needsFlush = false
    private var state = PersistedState()
    private var inputIndexByDeviceRequest: [String: Int] = [:]
    private var inputIndexById: [String: Int] = [:]
    private var eventIds: Set<String> = []
    private var lateStopCauseIds: Set<String> = []
    // Interrupted runs are settled on restart. Keep their unconsumed payloads out of the durable event ledger.
    private var pendingAttachments: [String: (inputs: [DesktopDialogueAttachmentInput], byteSize: Int64)] = [:]
    private let arrivalTime: () -> Date
    private var pendingProgress: [String: String] = [:]
    private var progressFlushes: [String: Task<Void, Never>] = [:]

    init(
        fileURL: URL? = nil,
        executorId: String = "mac-local",
        arrivalTime: @escaping () -> Date = Date.init,
        soulRevisionProvider: @escaping @MainActor () -> Int64 = { 0 }
    ) {
        self.arrivalTime = arrivalTime
        self.fileURL = fileURL
        self.executorId = executorId.isEmpty ? "mac-local" : executorId
        self.soulRevisionProvider = soulRevisionProvider
        load()
    }

    /// Only the live writer binds the control socket. Another app instance may already own active runs.
    func acquireWriter() throws -> Bool {
        guard let fileURL, writerLock == nil else { return true }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(fileURL.appendingPathExtension("lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DesktopDialogueError.storageUnavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return false }
        writerLock = handle
        load()
        recoverInterruptedWorkItems()
        return true
    }

    // MARK: - AmberControl Entry Point

    func handleControl(_ request: AmberControl.Request) -> AmberControl.Response {
        let legacyClient = request.dialogueVersion != String(DesktopDialogueContract.schemaVersion)
        let supportsAttachments = !legacyClient && DesktopDialogueFeatureSupport.parse(request.dialogueFeatures).attachments
        var response = handleControl(request, legacyClient: legacyClient, supportsAttachments: supportsAttachments)
        if supportsAttachments { response.dialogueFeatures = DesktopMessageReactionConstants.featureAttachmentsV1 }
        return response
    }

    private func handleControl(_ request: AmberControl.Request, legacyClient: Bool, supportsAttachments: Bool) -> AmberControl.Response {
        if request.gatewayId != nil && request.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines) == "amber-cli" {
            return .failure(400, "invalid_request")
        }
        if let gatewayId = request.gatewayId { executorId = gatewayId }
        let deviceId = request.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        do {
            try ensureStorageAvailable()
            if let id = request.workItemId, deviceId == "amber-cli",
               let item = state.workItems[id], let index = inputIndexById[item.sourceInputId],
               let sender = state.inputs[index].external?.sender_id,
               !sender.hasPrefix((request.localPeerID ?? "local") + ":") {
                throw DesktopDialogueError.taskNotFound
            }
            switch request.action {
            case .dialogueMessage, .dialogueMessageWithAttachments:
                guard !deviceId.isEmpty else { return .failure(400, DesktopDialogueError.invalidRequest.code) }
                let body = try decodeSubmitRequest(request.rawBody, cli: deviceId == "amber-cli")
                guard supportsAttachments || body.attachments?.isEmpty != false else { return .failure(400, "attachments_not_supported") }
                let result = try submit(
                    deviceId: deviceId,
                    requestId: body.requestId,
                    text: body.text ?? "",
                    kind: "message",
                    workItemId: nil,
                    conversationId: body.conversationId,
                    epoch: body.epoch,
                    parentRunId: body.parentRunId,
                    observedSeq: body.observedSeq,
                    ledgerId: body.ledgerId,
                    attachments: body.attachments,
                    externalAgent: body.external_agent, peer: request.localPeerID,
                    attachmentFingerprint: request.attachmentFingerprint,
                    legacyClient: legacyClient
                )
                return try encodeRawResponse(status: result.status, payload: result.receipt)

            case .dialogueFollowup, .dialogueFollowupWithAttachments:
                guard !deviceId.isEmpty else { return .failure(400, DesktopDialogueError.invalidRequest.code) }
                let body = try decodeSubmitRequest(request.rawBody, cli: deviceId == "amber-cli")
                guard supportsAttachments || body.attachments?.isEmpty != false else { return .failure(400, "attachments_not_supported") }
                let result = try submit(
                    deviceId: deviceId,
                    requestId: body.requestId,
                    text: body.text ?? "",
                    kind: "followup",
                    workItemId: request.workItemId,
                    conversationId: body.conversationId,
                    epoch: body.epoch,
                    parentRunId: body.parentRunId,
                    observedSeq: body.observedSeq,
                    ledgerId: body.ledgerId,
                    attachments: body.attachments,
                    externalAgent: body.external_agent, peer: request.localPeerID,
                    attachmentFingerprint: request.attachmentFingerprint,
                    legacyClient: legacyClient
                )
                return try encodeRawResponse(status: result.status, payload: result.receipt)

            case .dialogueStop:
                guard !deviceId.isEmpty else { return .failure(400, DesktopDialogueError.invalidRequest.code) }
                let body = try decodeSubmitRequest(request.rawBody)
                let result = try submit(
                    deviceId: deviceId,
                    requestId: body.requestId,
                    text: body.text ?? "",
                    kind: "stop",
                    workItemId: request.workItemId,
                    conversationId: body.conversationId,
                    epoch: body.epoch,
                    parentRunId: body.parentRunId,
                    observedSeq: body.observedSeq,
                    ledgerId: body.ledgerId,
                    legacyClient: legacyClient
                )
                return try encodeRawResponse(status: result.status, payload: result.receipt)

            case .dialogueReceipt:
                guard !deviceId.isEmpty, let requestId = request.requestId, !requestId.isEmpty else {
                    return .failure(404, DesktopDialogueError.receiptNotFound.code)
                }
                guard let found = receipt(deviceId: deviceId, requestId: requestId, legacyClient: legacyClient) else {
                    return .failure(404, DesktopDialogueError.receiptNotFound.code)
                }
                return try encodeRawResponse(status: 200, payload: found)

            case .dialogueEvents:
                let after = request.after ?? 0
                let limit = request.limit ?? DesktopDialogueContract.maxLimit
                // Only the local CLI requests a scoped page. Phone timelines remain global and durable.
                let scope = request.gatewayId == nil && request.deviceId == "amber-cli" ? request.workItemId : nil
                if let scope, state.workItems[scope]?.isExternal != true { throw DesktopDialogueError.taskNotFound }
                var eventsPage = try page(after: after, limit: limit, legacyClient: legacyClient,
                                          supportsAttachments: supportsAttachments, workItemId: scope, hideExternal: scope == nil)
                if let scope, request.dialogueFeatures == "cli-preview", let text = assistantPreview?(scope) {
                    eventsPage.preview = Self.redact(text)
                }
                return try encodeRawResponse(status: 200, payload: eventsPage)

            default:
                return .failure(400, DesktopDialogueError.invalidRequest.code)
            }
        } catch let error as DesktopDialogueError {
            return .failure(error.httpStatus, error.code)
        } catch {
            return .failure(500, "internal_error")
        }
    }

    // MARK: - Core Contract Operations

    func submit(
        deviceId: String,
        requestId: String,
        text: String,
        kind: String,
        workItemId: String? = nil,
        conversationId: String? = nil,
        epoch: Int64? = nil,
        parentRunId: String? = nil,
        observedSeq: Int64? = nil,
        ledgerId: String? = nil,
        attachments: [DesktopDialogueAttachmentInput]? = nil,
        externalAgent: DesktopExternalAgent? = nil, peer: String? = nil,
        releasedFrom: String? = nil,
        attachmentFingerprint: String? = nil,
        legacyClient: Bool = false
    ) throws -> (status: Int, receipt: DesktopDialogueReceipt) {
        try ensureStorageAvailable()
        guard Self.isValidRequestId(requestId) else { throw DesktopDialogueError.invalidRequest }
        guard kind == "message" || kind == "followup" || kind == "stop" else { throw DesktopDialogueError.invalidRequest }
        if kind != "message", (workItemId ?? "").isEmpty { throw DesktopDialogueError.invalidRequest }
        let attachmentInputs = attachments ?? []
        let hasAttachments = !attachmentInputs.isEmpty
        guard attachmentInputs.count <= 6, kind != "stop" || !hasAttachments else { throw DesktopDialogueError.invalidAttachment }
        let attachmentMetas = try attachmentInputs.map { att in
            guard RelayStore.isValidMimeType(att.mimeType),
                  att.dataBase64?.isEmpty == false || att.text?.isEmpty == false,
                  let size = RelayStore.payloadByteSize(text: att.text, base64: att.dataBase64) else {
                throw DesktopDialogueError.invalidAttachment
            }
            return DesktopDialogueAttachmentMeta(relayId: att.relayId, mimeType: att.mimeType,
                filename: att.filename, byteSize: size, caption: att.caption)
        }
        let attachmentBytes = attachmentMetas.reduce(0) { $0 + $1.byteSize }
        guard attachmentBytes <= RelayStore.maxItemBytes else { throw DesktopDialogueError.attachmentTooLarge }
        if kind != "stop" {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (!trimmed.isEmpty || hasAttachments), text.utf16.count <= DesktopDialogueContract.maxTextLength else {
                throw DesktopDialogueError.invalidRequest
            }
        }
        if let conversationId {
            let trimmed = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, conversationId.utf16.count <= DesktopDialogueContract.maxConversationIdLength else {
                throw DesktopDialogueError.invalidRequest
            }
        }

        let cli = deviceId == "amber-cli" && kind != "stop"
        guard !cli || !hasAttachments, cli || externalAgent == nil else { throw DesktopDialogueError.invalidRequest }
        var external = cli ? try (externalAgent ?? DesktopExternalAgent()).validated(peer: peer) : nil
        let fingerprintText: String
        if hasAttachments {
            let encoder = GatewayJSON.encoder()
            let digest = try attachmentFingerprint ?? Secrets.sha256(String(decoding: encoder.encode(attachmentInputs), as: UTF8.self))
            fingerprintText = "\(text)\u{0000}att:\(digest)"
        } else {
            if let externalAgent {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                fingerprintText = text + "\u{0}external:" + (try encoder.encode(externalAgent)).base64EncodedString()
            } else {
                fingerprintText = text
            }
        }
        let fp = Self.fingerprint(kind: kind, text: fingerprintText, target: workItemId, conversationId: conversationId, epoch: epoch)
        let dedupeKey = Self.dedupeKey(deviceId: deviceId, requestId: requestId)

        // 1. Idempotency check by (deviceId, requestId)
        if let existingIndex = inputIndexByDeviceRequest[dedupeKey] {
            let existing = state.inputs[existingIndex]
            let owner = conversationId ?? workItemId.flatMap { state.workItems[$0]?.conversationId }
            // Legacy fingerprints delimit fields with NUL. Verify the field boundary for text containing it.
            let containsDelimiter = text.utf8.contains(0) || existing.text.utf8.contains(0)
            if cli, let previousSender = existing.external?.sender_id,
               !previousSender.hasPrefix((peer ?? "local") + ":") {
                throw DesktopDialogueError.requestIdConflict
            }
            if existing.fingerprint != fp || existing.conversationId != owner ||
                (containsDelimiter && existing.text != Self.redact(text)) {
                throw DesktopDialogueError.requestIdConflict
            }
            if legacyClient && isRejectedForLegacy(existing) {
                throw DesktopDialogueError.taskTerminal
            }
            let r = makeReceipt(for: existing, replayed: true)
            return (200, r)
        }

        // 2. Target work item existence & epoch check
        var existingWorkItem: DesktopDialogueWorkItem?
        if let workItemId {
            guard let found = state.workItems[workItemId] else {
                throw DesktopDialogueError.taskNotFound
            }
            guard found.isExternal == (deviceId == "amber-cli") else { throw DesktopDialogueError.taskNotFound }
            // A plain CLI follow-up inherits the original sender and cannot reset its hop budget.
            if kind == "followup", var followup = external,
               let source = inputIndexById[found.sourceInputId], let origin = state.inputs[source].external {
                guard (externalAgent?.sender == nil && externalAgent?.sender_name == nil) || followup.sender == origin.sender,
                      externalAgent?.sender_id == nil || followup.sender_id == origin.sender_id,
                      externalAgent?.trace_id == nil || followup.trace_id == origin.trace_id else {
                    throw DesktopDialogueError.invalidRequest
                }
                followup.sender = origin.sender
                followup.sender_id = origin.sender_id
                followup.sender_name = origin.sender
                followup.trace_id = origin.trace_id
                followup.hop = max(followup.hop ?? 0, origin.hop ?? 0)
                followup.max_hops = min(followup.max_hops ?? origin.max_hops ?? 1, origin.max_hops ?? 1)
                external = followup
            }
            if let epoch, epoch < found.maxEpoch {
                throw DesktopDialogueError.staleEpoch
            }
            existingWorkItem = found
        }

        // 3. Lifecycle transition & arrival disposition
        let lifecycle = existingWorkItem?.lifecycle
        let now = arrivalTime()
        var held = false
        if let original = releasedFrom, let index = inputIndexById[original] {
            external?.sender_id = state.inputs[index].external?.sender_id
        } else if let sender = external?.sender_id, external?.requestsAnswer == true {
            // An accepted follow-up can join its own active task, never start another task on this trace.
            let trace = external?.trace_id
            let repeated = trace != nil && state.inputs.contains {
                $0.external?.trace_id == trace && (kind == "message" || ($0.createdWorkItemId ?? $0.workItemId) != workItemId)
            }
            let recent = state.inputs.filter {
                $0.external?.requestsAnswer == true && $0.held != true && $0.releasedFrom == nil &&
                    ($0.receivedAt ?? .distantPast) > now.addingTimeInterval(-600)
            }
            // A new display name or caller-supplied ID cannot buy another budget on the same launcher.
            let origin = String(sender.prefix { $0 != ":" }) + ":"
            let sameSender = recent.filter { $0.external?.sender_id?.hasPrefix(origin) == true }
            let withinMinute = now.addingTimeInterval(-60)
            held = repeated || external?.atLimit == true || sameSender.count >= 20 ||
                sameSender.filter { ($0.receivedAt ?? .distantPast) > withinMinute }.count >= 5 ||
                recent.filter { ($0.receivedAt ?? .distantPast) > withinMinute }.count >= 12
        }
        if external?.trace_id == nil { external?.trace_id = UUID().uuidString.lowercased() }
        let recordOnly = held || external?.requestsAnswer == false
        let cancelledFollowup = kind == "followup" && (lifecycle?.isStoppingOrTerminal == true || recordOnly)
        let terminalStop = (kind == "stop" && lifecycle?.isTerminal == true)
        let lateStop = (kind == "stop" && lifecycle == .completed)
        let closedOnArrival = cancelledFollowup || terminalStop
        let disposition: DesktopDialogueReceiptState
        if cancelledFollowup || lateStop {
            disposition = .cancelled
        } else if terminalStop {
            // Stopping an already cancelled or failed task is a handled no-op.
            disposition = .consumed
        } else {
            disposition = .received
        }
        if hasAttachments, disposition == .received {
            let pendingBytes = pendingAttachments.values.reduce(0) { $0 + $1.byteSize }
            guard pendingAttachments.count < RelayStore.maxItems, pendingBytes + attachmentBytes <= RelayStore.maxTotalBytes else {
                throw DesktopDialogueError.attachmentQueueFull
            }
        }

        let inputId = UUID().uuidString.lowercased()
        let rawSafeText = Self.redact(text)
        let safeText: String
        if rawSafeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, hasAttachments {
            safeText = "[附件]"
        } else {
            safeText = rawSafeText
        }
        let eventAttachments = hasAttachments ? attachmentMetas : nil
        let topicId = existingWorkItem?.topicId ?? UUID().uuidString.lowercased()
        let resolvedConversationId = conversationId ?? existingWorkItem?.conversationId
        let resolvedEpoch = epoch ?? existingWorkItem?.maxEpoch ?? 1

        let previous = state
        var createdWorkItem: DesktopDialogueWorkItem?
        if kind == "message" {
            let newWorkItemId = "work:mac-\(UUID().uuidString.lowercased())"
            let item = DesktopDialogueWorkItem(
                workItemId: newWorkItemId,
                topicId: topicId,
                conversationId: resolvedConversationId,
                deviceId: deviceId,
                sourceInputId: inputId,
                sourceRequestId: requestId,
                prompt: safeText,
                lifecycle: .active,
                maxEpoch: resolvedEpoch,
                parentRunId: parentRunId,
                observedSeq: observedSeq,
                ledgerId: ledgerId,
                localConversationID: nil,
                attachments: eventAttachments
            )
            state.workItems[newWorkItemId] = item
            createdWorkItem = item
        } else if var target = existingWorkItem {
            if let epoch, epoch > target.maxEpoch {
                target.maxEpoch = epoch
            }
            if kind == "stop" && !terminalStop {
                target.lifecycle = .stopping
            }
            state.workItems[target.workItemId] = target
        }

        let inputRecord = DesktopDialogueInputRecord(
            id: inputId,
            deviceId: deviceId,
            requestId: requestId,
            kind: kind,
            text: safeText,
            topicId: topicId,
            workItemId: workItemId,
            createdWorkItemId: createdWorkItem?.workItemId,
            conversationId: resolvedConversationId,
            executorKind: DesktopDialogueContract.executorKind,
            executorId: executorId,
            epoch: resolvedEpoch,
            parentRunId: parentRunId,
            observedSeq: observedSeq,
            ledgerId: ledgerId,
            fingerprint: fp,
            disposition: disposition,
            external: external,
            receivedAt: cli ? now : nil,
            held: held ? true : nil,
            releasedFrom: releasedFrom,
            closedOnArrival: closedOnArrival,
            attachments: eventAttachments
        )
        let insertedIndex = state.inputs.count
        state.inputs.append(inputRecord)
        inputIndexByDeviceRequest[dedupeKey] = insertedIndex
        inputIndexById[inputId] = insertedIndex

        // 4. Append outward user event
        let userEventKind: String
        switch kind {
        case "message": userEventKind = "user_message"
        case "stop": userEventKind = "stop_requested"
        default: userEventKind = "followup"
        }
        appendEventRaw(
            DesktopDialogueEvent(
                id: inputId,
                kind: userEventKind,
                role: cli ? "external_agent" : "user",
                text: safeText,
                topicId: topicId,
                workItemId: workItemId,
                conversationId: resolvedConversationId,
                executorKind: DesktopDialogueContract.executorKind,
                executorId: executorId,
                epoch: resolvedEpoch,
                causedByRequestId: kind == "followup" ? requestId : nil,
                parentRunId: parentRunId,
                observedSeq: observedSeq,
                ledgerId: ledgerId,
                attachments: eventAttachments
            )
        )

        // 5. Append causal audit event for auto-cancelled followup or late stop
        if cancelledFollowup || lateStop {
            appendEventRaw(
                DesktopDialogueEvent(
                    id: lateStop ? "stop_too_late:\(inputId)" : "cancelled:\(inputId)",
                    kind: lateStop ? "stop_too_late" : "input_cancelled",
                    role: "system",
                    text: lateStop ? "任务已完成，停止请求到达过晚" : "任务已停止，这条补充未执行",
                    topicId: topicId,
                    workItemId: workItemId,
                    conversationId: resolvedConversationId,
                    executorKind: DesktopDialogueContract.executorKind,
                    executorId: executorId,
                    epoch: resolvedEpoch,
                    causedByInputId: inputId,
                    causedByRequestId: requestId,
                    parentRunId: parentRunId,
                    observedSeq: observedSeq,
                    ledgerId: ledgerId
                )
            )
        }

        // 6. For an active stop request, mark stop input consumed once accepted and signal cancellation.
        let shouldDispatchStart = (kind == "message" && disposition == .received && createdWorkItem != nil)
        let shouldDispatchFollowup = (kind == "followup" && disposition == .received && workItemId != nil)
        let shouldDispatchStop = (kind == "stop" && disposition == .received && workItemId != nil)
        if shouldDispatchStop {
            state.inputs[insertedIndex].disposition = .consumed
        }

        guard persist() else {
            state = previous
            rebuildIndexes()
            needsFlush = false
            throw DesktopDialogueError.storageUnavailable
        }

        if legacyClient && isRejectedForLegacy(state.inputs[insertedIndex]) {
            throw DesktopDialogueError.taskTerminal
        }

        let finalInput = state.inputs[insertedIndex]
        let receipt = makeReceipt(for: finalInput, replayed: false)
        let status = (kind == "stop" || receipt.replayed || receipt.state == .cancelled) ? 200 : 202

        // Trigger execution hooks after state is durably saved.
        if hasAttachments, disposition == .received {
            pendingAttachments[inputId] = (attachmentInputs, attachmentBytes)
        }
        if shouldDispatchStart, let item = createdWorkItem {
            if recordOnly {
                settle(workItemId: item.workItemId, outcome: held ? "failed" : "completed",
                    text: held ? "已留在外部收件箱，等待本人放行。" : "已收件，无需回复。")
            } else {
                onStartWorkItem?(item)
            }
        } else if shouldDispatchFollowup, let workItemId {
            onFollowupAccepted?(workItemId)
        } else if shouldDispatchStop, let workItemId {
            onStopWorkItem?(workItemId)
        }

        if cli { onExternalChange?() }
        return (status, receipt)
    }

    func receipt(deviceId: String, requestId: String, legacyClient: Bool = false) -> DesktopDialogueReceipt? {
        guard let index = inputIndexByDeviceRequest[Self.dedupeKey(deviceId: deviceId, requestId: requestId)] else {
            return nil
        }
        let input = state.inputs[index]
        if legacyClient && isRejectedForLegacy(input) {
            return nil
        }
        return makeReceipt(for: input, replayed: true)
    }

    func page(after: Int64, limit: Int, legacyClient: Bool = false, supportsAttachments: Bool = true,
              workItemId: String? = nil, hideExternal: Bool = false) throws -> DesktopDialoguePage {
        guard after >= 0, (1...DesktopDialogueContract.maxLimit).contains(limit) else {
            throw DesktopDialogueError.invalidCursor
        }
        var items: [DesktopDialogueEvent] = []
        items.reserveCapacity(min(limit, state.events.count))
        // The initial user_message predates its new workItemId on the wire.
        let sourceID = workItemId.flatMap { state.workItems[$0]?.sourceInputId }
        for var event in state.events where event.seq > after {
            if let workItemId, event.workItemId != workItemId && event.id != sourceID { continue }
            if hideExternal {
                if let id = event.workItemId, state.workItems[id]?.isExternal == true { continue }
                if let index = inputIndexById[event.id], state.inputs[index].deviceId == "amber-cli" { continue }
            }
            if legacyClient {
                guard DesktopDialogueContract.legacyVisibleKinds.contains(event.kind) else { continue }
                if event.kind == "stop_requested" {
                    if let idx = inputIndexById[event.id], state.inputs[idx].closedOnArrival {
                        continue
                    }
                    if lateStopCauseIds.contains(event.id) {
                        continue
                    }
                }
            }
            if legacyClient || !supportsAttachments {
                event.attachments = nil
            }
            items.append(event)
            if items.count >= limit { break }
        }
        let nextCursor = items.last?.seq ?? after
        return DesktopDialoguePage(
            items: items,
            nextCursor: nextCursor,
            soulRevision: soulRevisionProvider()
        )
    }

    // The existing dialogue journal owns external mail. Never create a chat row to display it.
    var externalConversationIDs: Set<UUID> {
        Set(state.workItems.values.filter(\.isExternal).compactMap(\.localConversationID))
    }

    var externalLetters: [DesktopExternalLetter] { inboxLetters(archived: false) }

    func inboxLetters(archived: Bool, includeAll: Bool = false) -> [DesktopExternalLetter] {
        let marker = state.lastReadExternalID.flatMap { inputIndexById[$0] } ?? -1
        let releases = Dictionary(uniqueKeysWithValues: state.inputs.compactMap { input -> (String, String)? in
            guard let original = input.releasedFrom, let task = input.createdWorkItemId ?? input.workItemId else { return nil }
            return (original, task)
        })
        var results: [String: String] = [:]
        for event in state.events where event.kind == "task_result" {
            if let id = event.workItemId { results[id] = event.text }
        }
        return state.inputs.enumerated().reversed().compactMap { index, input in
            guard input.deviceId == "amber-cli", input.kind != "stop", input.releasedFrom == nil,
                  includeAll || (input.inboxArchived == true) == archived else { return nil }
            let id = releases[input.id] ?? input.createdWorkItemId
            let pending = input.held == true && input.external?.requestsAnswer == true &&
                releases[input.id] == nil && input.inboxResolved != true && input.inboxArchived != true &&
                (input.kind != "followup" || input.workItemId.flatMap { state.workItems[$0] }?.lifecycle.isStoppingOrTerminal == false)
            let sender = input.external?.sender ?? "外部 CLI"
            return DesktopExternalLetter(id: input.id, sender: sender, senderID: input.external?.sender_id ?? "legacy", text: input.text,
                reply: pending || input.external?.requestsAnswer == false ? nil : id.flatMap { results[$0] }, pending: pending,
                date: input.receivedAt, isRead: index <= marker || input.inboxRead == true, resolved: input.inboxResolved == true,
                archived: input.inboxArchived == true)
        }
    }

    /// Resolving a letter never releases a held request or acknowledges an approval.
    func updateInboxLetter(id: String, action: String) throws {
        try ensureStorageAvailable()
        guard let index = inputIndexById[id], state.inputs[index].deviceId == "amber-cli",
              state.inputs[index].kind != "stop", state.inputs[index].releasedFrom == nil else {
            throw DesktopDialogueError.invalidRequest
        }
        let old = state.inputs[index]
        switch action {
        case "mark_read": state.inputs[index].inboxRead = true
        case "archive": state.inputs[index].inboxArchived = true
        case "unarchive": state.inputs[index].inboxArchived = false
        case "resolve": state.inputs[index].inboxResolved = true
        default: throw DesktopDialogueError.invalidRequest
        }
        state.inputs[index].inboxRead = true
        guard persist() else {
            state.inputs[index] = old
            throw DesktopDialogueError.storageUnavailable
        }
        onExternalChange?()
    }

    func markExternalRead() {
        guard let id = externalLetters.first?.id, let index = inputIndexById[id],
              index > (state.lastReadExternalID.flatMap { inputIndexById[$0] } ?? -1) else { return }
        let previous = state.lastReadExternalID
        state.lastReadExternalID = id
        if !persist() { state.lastReadExternalID = previous }
    }

    func releaseExternalLetter(_ id: String) throws {
        guard let idx = inputIndexById[id], state.inputs[idx].held == true, state.inputs[idx].external?.requestsAnswer == true,
              state.inputs[idx].inboxResolved != true, state.inputs[idx].inboxArchived != true,
              !state.inputs.contains(where: { $0.releasedFrom == id }) else { return }
        let input = state.inputs[idx]
        _ = try submit(deviceId: "amber-cli", requestId: UUID().uuidString, text: input.text,
            kind: input.kind, workItemId: input.workItemId, conversationId: input.conversationId,
            externalAgent: DesktopExternalAgent(sender: input.external?.sender), releasedFrom: id)
    }

    func externalHistory(for item: DesktopDialogueWorkItem) -> [DesktopMessage] {
        guard let key = item.conversationId, let index = inputIndexById[item.sourceInputId] else { return [] }
        let sender = state.inputs[index].external?.sender_id
        let prior = state.inputs[..<index].filter {
            $0.deviceId == "amber-cli" && $0.conversationId == key && $0.external?.sender_id == sender &&
            $0.external?.requestsAnswer == true && $0.held != true && $0.createdWorkItemId != nil
        }
        return prior.suffix(6).flatMap { input -> [DesktopMessage] in
            guard let id = input.createdWorkItemId, let result = terminalResult(workItemId: id),
                  result.outcome == "completed" else { return [] }
            return [DesktopMessage(role: .user, text: "[external_agent] " + input.text),
                    DesktopMessage(role: .assistant, text: result.text)]
        }
    }

    func externalInput(_ item: DesktopDialogueWorkItem) -> DesktopExternalAgent? {
        guard item.isExternal, let index = inputIndexById[item.sourceInputId] else { return nil }
        let input = state.inputs[index]
        guard let external = input.external, external.reply_mode == "inline_only", external.requestsAnswer, !external.atLimit, input.held != true else { return nil }
        return external
    }

    // MARK: - Executor Lifecycle Methods

    func workItem(_ workItemId: String) -> DesktopDialogueWorkItem? {
        state.workItems[workItemId]
    }

    func terminalResult(workItemId: String) -> DesktopDialogueEvent? {
        state.events.last { $0.workItemId == workItemId && $0.kind == "task_result" }
    }

    func isStopping(_ workItemId: String) -> Bool {
        state.workItems[workItemId]?.lifecycle == .stopping
    }

    func isStoppingOrTerminal(_ workItemId: String) -> Bool {
        state.workItems[workItemId]?.lifecycle.isStoppingOrTerminal ?? true
    }

    func markRunStarted(
        workItemId: String,
        localConversationID: UUID? = nil,
        statusText: String = "Mac 端已接手任务，正在准备执行…"
    ) -> Bool {
        guard var item = state.workItems[workItemId], item.lifecycle == .active else { return false }
        if let localConversationID {
            item.localConversationID = localConversationID
            state.workItems[workItemId] = item
        }
        if let inputIdx = inputIndexById[item.sourceInputId], state.inputs[inputIdx].disposition == .received {
            state.inputs[inputIdx].disposition = .consumed
        }
        appendEventRaw(
            DesktopDialogueEvent(
                id: "run_started:\(workItemId):\(item.maxEpoch)",
                kind: "run_started",
                role: "system",
                text: "Mac 本地执行器已启动",
                topicId: item.topicId,
                workItemId: workItemId,
                conversationId: item.conversationId,
                executorKind: DesktopDialogueContract.executorKind,
                executorId: executorId,
                epoch: item.maxEpoch,
                causedByInputId: item.sourceInputId,
                causedByRequestId: item.sourceRequestId,
                parentRunId: item.parentRunId,
                observedSeq: item.observedSeq,
                ledgerId: item.ledgerId
            )
        )
        let trimmedStatus = statusText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedStatus.isEmpty {
            appendEventRaw(
                DesktopDialogueEvent(
                    id: "process:\(workItemId):started",
                    kind: "process_event",
                    role: "system",
                    text: Self.redact(trimmedStatus),
                    topicId: item.topicId,
                    workItemId: workItemId,
                    conversationId: item.conversationId,
                    executorKind: DesktopDialogueContract.executorKind,
                    executorId: executorId,
                    epoch: item.maxEpoch,
                    causedByInputId: item.sourceInputId,
                    causedByRequestId: item.sourceRequestId,
                    parentRunId: item.parentRunId,
                    observedSeq: item.observedSeq,
                    ledgerId: item.ledgerId
                )
            )
        }
        return persist()
    }

    /// Coalesce cosmetic updates before allocating a cursor. Approval and terminal events remain immediate.
    func coalesceProgressEvent(workItemId: String, text: String) {
        pendingProgress[workItemId] = text
        guard progressFlushes[workItemId] == nil else { return }
        progressFlushes[workItemId] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            self.progressFlushes[workItemId] = nil
            if let text = self.pendingProgress.removeValue(forKey: workItemId) {
                self.appendProcessEvent(workItemId: workItemId, text: text)
            }
        }
    }

    func appendProcessEvent(
        workItemId: String,
        text: String,
        riskLevel: String? = nil,
        targetDevice: String? = nil,
        targetSummary: String? = nil,
        diffPreview: String? = nil,
        requiresLocalApproval: Bool? = nil
    ) {
        progressFlushes.removeValue(forKey: workItemId)?.cancel()
        pendingProgress[workItemId] = nil
        guard let item = state.workItems[workItemId], !item.lifecycle.isTerminal else { return }
        let safe = Self.redact(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safe.isEmpty else { return }
        appendEventRaw(
            DesktopDialogueEvent(
                id: "process:\(workItemId):\(UUID().uuidString.lowercased())",
                kind: "process_event",
                role: "system",
                text: safe,
                topicId: item.topicId,
                workItemId: workItemId,
                conversationId: item.conversationId,
                executorKind: DesktopDialogueContract.executorKind,
                executorId: executorId,
                epoch: item.maxEpoch,
                causedByInputId: item.sourceInputId,
                causedByRequestId: item.sourceRequestId,
                parentRunId: item.parentRunId,
                observedSeq: item.observedSeq,
                ledgerId: item.ledgerId,
                riskLevel: riskLevel,
                targetDevice: targetDevice,
                targetSummary: targetSummary.map(Self.redact),
                diffPreview: diffPreview.map(Self.redact),
                requiresLocalApproval: requiresLocalApproval
            )
        )
        persist()
    }

    func appendAssistantReply(workItemId: String, id: String? = nil, text: String) {
        guard let item = state.workItems[workItemId], !item.lifecycle.isTerminal else { return }
        let safe = Self.redact(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safe.isEmpty else { return }
        appendEventRaw(
            DesktopDialogueEvent(
                id: id ?? "reply:\(workItemId):\(UUID().uuidString.lowercased())",
                kind: "assistant_reply",
                role: "assistant",
                text: safe,
                topicId: item.topicId,
                workItemId: workItemId,
                conversationId: item.conversationId,
                executorKind: DesktopDialogueContract.executorKind,
                executorId: executorId,
                epoch: item.maxEpoch,
                causedByInputId: item.sourceInputId,
                causedByRequestId: item.sourceRequestId,
                parentRunId: item.parentRunId,
                observedSeq: item.observedSeq,
                ledgerId: item.ledgerId
            )
        )
        persist()
    }

    /// Returns pending follow-up inputs for an active (non-stopping, non-terminal) work item.
    func pendingFollowups(workItemId: String) -> [DesktopDialogueInputRecord] {
        guard let item = state.workItems[workItemId], !item.lifecycle.isStoppingOrTerminal else { return [] }
        return state.inputs.filter {
            $0.kind == "followup" && $0.workItemId == workItemId && $0.disposition == .received
        }
    }

    func attachmentInputs(for inputId: String, count: Int) throws -> [DesktopDialogueAttachmentInput] {
        guard count > 0 else { return [] }
        guard let inputs = pendingAttachments[inputId]?.inputs, inputs.count == count else {
            throw DesktopRuntimeError.message("附件已不可用，请重新发送。")
        }
        return inputs
    }

    func releaseAttachments(for inputId: String) {
        pendingAttachments.removeValue(forKey: inputId)
    }

    /// Atomically marks the supplied follow-up inputs as consumed and writes causal `input_consumed` events.
    func consumeFollowups(_ inputs: [DesktopDialogueInputRecord]) -> Bool {
        guard !inputs.isEmpty else { return true }
        let previous = state
        var changed = false
        for input in inputs {
            guard let index = inputIndexById[input.id], state.inputs[index].disposition == .received else { continue }
            state.inputs[index].disposition = .consumed
            changed = true
            let current = state.inputs[index]
            if current.kind == "followup" {
                appendEventRaw(
                    DesktopDialogueEvent(
                        id: "consumed:\(current.id)",
                        kind: "input_consumed",
                        role: "system",
                        text: "补充已被任务消费",
                        topicId: current.topicId,
                        workItemId: current.workItemId,
                        conversationId: current.conversationId,
                        executorKind: DesktopDialogueContract.executorKind,
                        executorId: executorId,
                        epoch: current.epoch,
                        causedByInputId: current.id,
                        causedByRequestId: current.requestId,
                        parentRunId: current.parentRunId,
                        observedSeq: current.observedSeq,
                        ledgerId: current.ledgerId
                    )
                )
            }
        }
        guard !changed || persist() else {
            state = previous
            rebuildIndexes()
            return false
        }
        for input in inputs { releaseAttachments(for: input.id) }
        return true
    }

    /// Atomically settles a work item to a terminal outcome (`completed`, `failed`, or `cancelled`),
    /// preserving any existing terminal state (especially never overwriting `completed` with `cancelled`).
    func settle(
        workItemId: String,
        outcome: String,
        text: String,
        outcomeUnknown: Bool = false,
        sourceRefs: [String]? = nil,
        sourcePaths: [String]? = nil,
        artifacts: [DesktopMacTaskOutputArtifact] = []
    ) {
        guard var item = state.workItems[workItemId] else { return }
        let normalizedOutcome = outcome.lowercased()
        let nextLifecycle: DesktopDialogueWorkItemLifecycle
        switch normalizedOutcome {
        case "completed": nextLifecycle = .completed
        case "cancelled": nextLifecycle = .cancelled
        default: nextLifecycle = .failed
        }
        // Terminal states are immutable once settled (completed can never be overwritten).
        if item.lifecycle.isTerminal { return }
        item.lifecycle = nextLifecycle
        state.workItems[workItemId] = item
        releaseAttachments(for: item.sourceInputId)

        // Mark source message consumed if not already.
        if let srcIdx = inputIndexById[item.sourceInputId], state.inputs[srcIdx].disposition == .received {
            state.inputs[srcIdx].disposition = .consumed
        }

        // Any unconsumed follow-ups on a finished/stopped/failed task must be explicitly cancelled (never silently executed).
        for idx in state.inputs.indices {
            let input = state.inputs[idx]
            guard input.workItemId == workItemId, input.kind == "followup", input.disposition == .received else { continue }
            releaseAttachments(for: input.id)
            state.inputs[idx].disposition = .cancelled
            appendEventRaw(
                DesktopDialogueEvent(
                    id: "cancelled:\(input.id)",
                    kind: "input_cancelled",
                    role: "system",
                    text: nextLifecycle == .completed ? "任务已完成，这条补充未执行" : "任务已停止，这条补充未执行",
                    topicId: input.topicId,
                    workItemId: workItemId,
                    conversationId: input.conversationId,
                    executorKind: DesktopDialogueContract.executorKind,
                    executorId: executorId,
                    epoch: input.epoch ?? item.maxEpoch,
                    causedByInputId: input.id,
                    causedByRequestId: input.requestId,
                    parentRunId: input.parentRunId,
                    observedSeq: input.observedSeq,
                    ledgerId: input.ledgerId
                )
            )
        }

        let fallbackText: String = switch nextLifecycle {
        case .completed: "任务已完成。"
        case .cancelled: "任务已停止。"
        default: "任务未完成。"
        }
        let safeText = Self.redact(text).trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedText = safeText.isEmpty ? fallbackText : safeText
        let cleanRefs = sourceRefs?.map { Self.redact($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let cleanPaths = sourcePaths?.map { Self.redact($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }

        appendEventRaw(
            DesktopDialogueEvent(
                id: "result:\(workItemId)",
                kind: "task_result",
                role: "assistant",
                text: resolvedText,
                topicId: item.topicId,
                workItemId: workItemId,
                outcome: nextLifecycle.rawValue,
                soulRevision: soulRevisionProvider(),
                conversationId: item.conversationId,
                executorKind: DesktopDialogueContract.executorKind,
                executorId: executorId,
                epoch: item.maxEpoch,
                causedByInputId: item.sourceInputId,
                causedByRequestId: item.sourceRequestId,
                parentRunId: item.parentRunId,
                observedSeq: item.observedSeq,
                ledgerId: item.ledgerId,
                outcomeUnknown: outcomeUnknown,
                sourceRefs: (cleanRefs?.isEmpty == false) ? cleanRefs : nil,
                sourcePaths: (cleanPaths?.isEmpty == false) ? cleanPaths : nil
            )
        )
        appendEventRaw(
            DesktopDialogueEvent(
                id: "run_finished:\(workItemId):\(item.maxEpoch)",
                kind: "run_finished",
                role: "system",
                text: nextLifecycle == .completed ? "Mac 本地执行已完成" : (nextLifecycle == .cancelled ? "Mac 本地执行已停止" : "Mac 本地执行未完成"),
                topicId: item.topicId,
                workItemId: workItemId,
                outcome: nextLifecycle.rawValue,
                soulRevision: soulRevisionProvider(),
                conversationId: item.conversationId,
                executorKind: DesktopDialogueContract.executorKind,
                executorId: executorId,
                epoch: item.maxEpoch,
                causedByInputId: item.sourceInputId,
                causedByRequestId: item.sourceRequestId,
                parentRunId: item.parentRunId,
                observedSeq: item.observedSeq,
                ledgerId: item.ledgerId,
                outcomeUnknown: outcomeUnknown
            )
        )
        persist()
        if item.isExternal { onExternalChange?() }
        else { onWorkItemSettled?(workItemId, nextLifecycle.rawValue, resolvedText, artifacts) }
    }

    /// Called once on live app launch: marks any orphaned active/stopping work items from a previous process
    /// so they never stay permanently stuck.
    func recoverInterruptedWorkItems() {
        let orphaned = state.workItems.values.filter { !$0.lifecycle.isTerminal }
        for item in orphaned {
            if item.lifecycle == .stopping {
                settle(workItemId: item.workItemId, outcome: "cancelled", text: "Amber 已重启，停止中的任务已结束。")
            } else {
                settle(
                    workItemId: item.workItemId,
                    outcome: "failed",
                    text: "Amber 已重启，上次 Mac 端本地任务中断，结果待确认。",
                    outcomeUnknown: true
                )
            }
        }
    }

    // MARK: - Private Helpers

    private func decodeSubmitRequest(_ rawBody: String?, cli: Bool = false) throws -> DesktopDialogueSubmitRequest {
        guard let rawBody, let data = rawBody.data(using: .utf8) else {
            throw DesktopDialogueError.invalidRequest
        }
        guard let decoded = try? JSONDecoder().decode(DesktopDialogueSubmitRequest.self, from: data) else {
            throw DesktopDialogueError.invalidRequest
        }
        // Keep plain amber ask/chat working. Structured callers may pass the envelope on stdin.
        if cli, let text = decoded.text, let bytes = text.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
           object["external_agent"] != nil {
            struct Envelope: Decodable { let external_agent: DesktopExternalAgent; let text: String }
            guard decoded.external_agent == nil, let envelope = try? JSONDecoder().decode(Envelope.self, from: bytes)
            else { throw DesktopDialogueError.invalidRequest }
            var request = decoded
            request.external_agent = envelope.external_agent
            request.text = envelope.text
            return request
        }
        return decoded
    }

    private func encodeRawResponse<T: Encodable>(status: Int, payload: T) throws -> AmberControl.Response {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(payload)
        return AmberControl.Response(status: status, rawJSON: String(decoding: data, as: UTF8.self))
    }

    private func isRejectedForLegacy(_ input: DesktopDialogueInputRecord) -> Bool {
        input.closedOnArrival || (input.kind == "stop" && input.disposition == .cancelled)
    }

    private func makeReceipt(for input: DesktopDialogueInputRecord, replayed: Bool) -> DesktopDialogueReceipt {
        let workItemIds: [String]
        if let target = input.workItemId {
            workItemIds = [target]
        } else if let created = input.createdWorkItemId {
            workItemIds = [created]
        } else {
            workItemIds = []
        }
        return DesktopDialogueReceipt(
            eventId: input.id,
            requestId: input.requestId,
            topicId: input.topicId,
            workItemIds: workItemIds,
            state: input.disposition,
            replayed: replayed,
            soulRevision: soulRevisionProvider(),
            conversationId: input.conversationId,
            executorKind: input.executorKind ?? DesktopDialogueContract.executorKind,
            executorId: input.executorId ?? executorId,
            epoch: input.epoch,
            parentRunId: input.parentRunId,
            observedSeq: input.observedSeq,
            ledgerId: input.ledgerId,
            outcomeUnknown: false
        )
    }

    private func appendEventRaw(_ event: DesktopDialogueEvent) {
        guard !eventIds.contains(event.id) else { return }
        var assigned = event
        if assigned.kind == "task_result", let id = assigned.causedByInputId,
           let index = inputIndexById[id], let external = state.inputs[index].external {
            assigned.external_agent = external.answer
        }
        assigned.seq = state.nextSeq
        state.nextSeq += 1
        state.events.append(assigned)
        eventIds.insert(assigned.id)
        if assigned.kind == "stop_too_late", let cause = assigned.causedByInputId {
            lateStopCauseIds.insert(cause)
        }
    }

    private func load() {
        guard let fileURL else { return }
        loadFailed = false
        do {
            state = try JSONDecoder().decode(PersistedState.self, from: Data(contentsOf: fileURL))
            if let previous = state.inputs.last?.executorId { executorId = previous }
            rebuildIndexes()
        } catch CocoaError.fileReadNoSuchFile {
            // First launch.
        } catch {
            loadFailed = true
        }
    }

    var executionConversationIDs: Set<UUID> {
        Set(state.workItems.values.compactMap(\.localConversationID))
    }

    func lastLocalConversationID(for remoteKey: String) -> UUID? {
        for input in state.inputs.reversed() where input.deviceId != "amber-cli" && (input.conversationId ?? input.topicId) == remoteKey {
            if let id = input.createdWorkItemId, let localID = state.workItems[id]?.localConversationID { return localID }
        }
        return nil
    }

    private func rebuildIndexes() {
        inputIndexByDeviceRequest.removeAll(keepingCapacity: true)
        inputIndexById.removeAll(keepingCapacity: true)
        eventIds.removeAll(keepingCapacity: true)
        lateStopCauseIds.removeAll(keepingCapacity: true)
        for (idx, input) in state.inputs.enumerated() {
            inputIndexByDeviceRequest[Self.dedupeKey(deviceId: input.deviceId, requestId: input.requestId)] = idx
            inputIndexById[input.id] = idx
        }
        for event in state.events {
            eventIds.insert(event.id)
            if event.kind == "stop_too_late", let cause = event.causedByInputId {
                lateStopCauseIds.insert(cause)
            }
        }
        if let maxSeq = state.events.map(\.seq).max(), state.nextSeq <= maxSeq {
            state.nextSeq = maxSeq + 1
        }
    }

    private func ensureStorageAvailable() throws {
        guard !loadFailed, !needsFlush || persist() else { throw DesktopDialogueError.storageUnavailable }
    }

    @discardableResult
    private func persist() -> Bool {
        guard let fileURL else { return true }
        guard !loadFailed else { return false }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(state)
            let temporary = fileURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw DesktopDialogueError.storageUnavailable }
            defer { unlink(temporary.path) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(temporary.path, fileURL.path) == 0 else { throw DesktopDialogueError.storageUnavailable }
            needsFlush = false
            return true
        } catch {
            needsFlush = true
            return false
        }
    }

    static func isValidRequestId(_ value: String) -> Bool {
        let count = value.utf16.count
        guard count >= 1, count <= DesktopDialogueContract.maxRequestIdLength else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "A" && scalar <= "Z")
                || (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "." || scalar == "_" || scalar == ":" || scalar == "-"
        }
    }

    static func fingerprint(kind: String, text: String, target: String?, conversationId: String?, epoch: Int64?) -> String {
        var raw = "\(kind)\u{0}\(target ?? "")\u{0}\(text)"
        if let conversationId { raw += "\u{0}conv:\(conversationId)" }
        if let epoch { raw += "\u{0}epoch:\(epoch)" }
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func dedupeKey(deviceId: String, requestId: String) -> String {
        "\(deviceId)\u{0}\(requestId)"
    }

    nonisolated static func redact(_ text: String) -> String {
        var maskedCredential = false
        let redacted = IOSCredentialRedactor.redact(text) { _, _ in maskedCredential = true }
        return DesktopHistoryRedaction.redact(IOSCredentialRedactor.redactCredentials(maskedCredential ? redacted : text))
    }
}

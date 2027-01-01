import Foundation

struct DesktopQueuedInstruction: Identifiable, Equatable, Sendable {
    enum Status: String, Sendable { case pending, delivering, awaitingSave }
    enum Kind: String, Codable, Sendable {
        case supplement
        case newTask
    }

    struct OriginalDraft: Equatable, Sendable {
        let text: String
        let documents: [DesktopImportedDocument]
        let anchors: [UUID: String]
    }

    let originalDraft: OriginalDraft?
    let id: UUID
    let conversationID: UUID
    let runID: UUID
    var kind: Kind = .supplement
    var targetTitle: String? = nil
    let text: String
    var attachments: [DesktopMessageAttachment] = []
    var replyTo: DesktopReplyTo?
    var status: Status = .pending

    // Quotes and media need the full request builder. Preserve FIFO through the normal continuation.
    var canInjectLive: Bool { kind == .supplement && replyTo == nil && attachments.isEmpty }

    init(
        id: UUID = UUID(),
        conversationID: UUID,
        runID: UUID,
        kind: Kind = .supplement,
        targetTitle: String? = nil,
        text: String,
        attachments: [DesktopMessageAttachment] = [],
        originalDraft: OriginalDraft? = nil,
        replyTo: DesktopReplyTo? = nil,
        status: Status = .pending
    ) {
        self.originalDraft = originalDraft
        self.id = id
        self.conversationID = conversationID
        self.runID = runID
        self.kind = kind
        self.targetTitle = targetTitle
        self.text = text
        self.attachments = attachments
        self.replyTo = replyTo
        self.status = status
    }
}

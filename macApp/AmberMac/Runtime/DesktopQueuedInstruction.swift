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

    let directComposerInput: Bool
    let originalDraft: OriginalDraft?
    let id: UUID
    let conversationID: UUID
    var runID: UUID
    var kind: Kind = .supplement
    var targetTitle: String? = nil
    let text: String
    var attachments: [DesktopMessageAttachment] = []
    var replyTo: DesktopReplyTo?
    var status: Status = .pending
    /// Set when a supplement's target run ends without consuming it (e.g. failed or stopped),
    /// anchoring the unconsumed bubble at its original chronological position in the transcript.
    var stalledAfterMessageID: UUID? = nil

    // Quotes and media need the full request builder. Preserve FIFO through the normal continuation.
    var waitsForPreviousReply = false
    var requiresSeparateRequest: Bool { replyTo != nil || !attachments.isEmpty }
    var canInjectLive: Bool { kind == .supplement && !waitsForPreviousReply && !requiresSeparateRequest }

    init(
        id: UUID = UUID(),
        conversationID: UUID,
        runID: UUID,
        kind: Kind = .supplement,
        targetTitle: String? = nil,
        text: String,
        attachments: [DesktopMessageAttachment] = [],
        directComposerInput: Bool = false,
        originalDraft: OriginalDraft? = nil,
        replyTo: DesktopReplyTo? = nil,
        status: Status = .pending
    ) {
        self.directComposerInput = directComposerInput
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

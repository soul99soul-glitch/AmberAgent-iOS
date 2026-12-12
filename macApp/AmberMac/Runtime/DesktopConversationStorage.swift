import Foundation
@preconcurrency import Shared

actor DesktopKMPConversationStorage: DesktopConversationStorage {
    private let repository: DesktopConversationRepository
    private let interactionSidecar: DesktopMessageInteractionSidecarStore

    init(directory: URL) {
        DesktopConversationBlobResolver.register(directory: directory)
        repository = DesktopConversationRepository(directory: directory.path)
        interactionSidecar = DesktopMessageInteractionSidecarStore(directory: directory)
    }

    func loadAll() async throws -> [DesktopConversation] {
        try DesktopJSON.decode([DesktopConversation].self, from: await repository.loadAll())
            .map { try interactionSidecar.hydrate($0) }
    }

    func listSummaries() async throws -> [DesktopConversationSummary] {
        try DesktopJSON.decode([DesktopConversationSummary].self, from: await repository.listSummaries())
    }

    func search(_ query: String) async throws -> [DesktopConversationSearchResult] {
        try DesktopJSON.decode([DesktopStoredConversationSearchHit].self, from: await repository.search(query: query))
            .map { $0.presentation(query: query) }
    }

    func load(_ id: UUID) async throws -> DesktopConversation? {
        guard let json = try await repository.load(id: id.uuidString) else { return nil }
        let decoded = try DesktopJSON.decode(DesktopConversation.self, from: json)
        return try interactionSidecar.hydrate(decoded)
    }

    func loadHotWindow(_ id: UUID, minTail: Int = 80, hardCap: Int = 400) async throws -> DesktopConversationWindow? {
        guard let json = try await repository.loadHotWindow(
            id: id.uuidString,
            minTail: Int32(minTail),
            hardCap: Int32(hardCap)
        ) else { return nil }
        var decoded = try DesktopJSON.decode(DesktopConversationWindow.self, from: json)
        decoded.conversation = try interactionSidecar.hydrate(decoded.conversation)
        return decoded
    }

    func olderMessageIDs(_ id: UUID, beforeSeq: Int64) async throws -> [UUID] {
        try DesktopJSON.decode([UUID].self, from: await repository.olderMessageIDs(id: id.uuidString, beforeSeq: beforeSeq))
    }

    func loadOlderMessages(_ id: UUID, beforeSeq: Int64, limit: Int = 60) async throws -> DesktopOlderMessagesPage {
        let json = try await repository.loadOlderMessages(
            id: id.uuidString,
            beforeSeq: beforeSeq,
            limit: Int32(limit)
        )
        return try hydrateOlderPage(json: json, conversationID: id)
    }

    func loadOlderMessagesUntil(_ id: UUID, messageID: UUID, beforeSeq: Int64) async throws -> DesktopOlderMessagesPage {
        let json = try await repository.loadOlderMessagesUntil(
            id: id.uuidString,
            messageId: messageID.uuidString,
            beforeSeq: beforeSeq
        )
        return try hydrateOlderPage(json: json, conversationID: id)
    }

    func save(_ conversation: DesktopConversation) async throws -> DesktopConversation {
        try await saveRestored(conversation, interactions: [:])
    }

    func backupInteractions(for conversation: DesktopConversation) async throws -> DesktopMessageInteractions {
        try conversation.interactions(merging: interactionSidecar.metadata(for: conversation.id))
    }

    func saveRestored(_ conversation: DesktopConversation, interactions: DesktopMessageInteractions) async throws -> DesktopConversation {
        _ = try interactionSidecar.metadata(for: conversation.id)
        var projection = conversation
        projection.canonicalJSON = nil
        let saved = try DesktopJSON.decode(DesktopConversation.self,
            from: await repository.saveProjection(json: DesktopJSON.encode(projection), recoveryDocument: conversation.canonicalJSON))
        try interactionSidecar.record(conversation: conversation.hydrated(with: interactions),
            confirmed: saved, replacingAll: true, restored: interactions)
        return try interactionSidecar.hydrate(saved)
    }

    func saveWindow(_ conversation: DesktopConversation, windowStartSeq: Int64) async throws -> DesktopConversationWindow {
        _ = try interactionSidecar.metadata(for: conversation.id)
        var projection = conversation
        projection.canonicalJSON = nil
        let json = try await repository.saveWindowProjection(
            json: DesktopJSON.encode(projection),
            windowStartSeq: windowStartSeq,
            recoveryDocument: conversation.canonicalJSON
        )
        var decoded = try DesktopJSON.decode(DesktopConversationWindow.self, from: json)
        try interactionSidecar.record(conversation: conversation, confirmed: decoded.hasOlder ? nil : decoded.conversation,
            replacingAll: !decoded.hasOlder)
        decoded.conversation = try interactionSidecar.hydrate(decoded.conversation)
        return decoded
    }

    func updateMetadata(_ id: UUID, title: String?, isPinned: Bool?) async throws {
        try await repository.updateMetadata(id: id.uuidString,
            title: title, pinned: isPinned.map { KotlinBoolean(bool: $0) })
    }

    func normalizeImport(_ document: String) async throws -> DesktopConversation {
        try DesktopJSON.decode(DesktopConversation.self, from: await repository.normalizeImport(document: document))
    }

    func remapMemoryCitations(_ conversation: DesktopConversation, mapping: [Int: Int]) async throws -> DesktopConversation {
        let values = Dictionary(uniqueKeysWithValues: mapping.map { (String($0.key), $0.value) })
        return try DesktopJSON.decode(DesktopConversation.self, from: await repository.remapMemoryCitations(
            json: DesktopJSON.encode(conversation), mappingJSON: DesktopJSON.encode(values)))
    }

    func exportDocument(_ conversation: DesktopConversation) async throws -> String {
        try await exportDocumentInWindow(conversation, windowStartSeq: .min)
    }

    func exportDocumentInWindow(_ conversation: DesktopConversation, windowStartSeq: Int64) async throws -> String {
        let document = try await repository.exportDocumentInWindow(
            json: DesktopJSON.encode(conversation),
            windowStartSeq: windowStartSeq
        )
        return try ConversationMediaExport.inliningAttachments(in: document, directory: DesktopDocumentImport.attachmentDirectory)
    }

    func regenerate(_ conversation: DesktopConversation, messageID: UUID, responseID: UUID) async throws -> DesktopConversation {
        _ = try interactionSidecar.metadata(for: conversation.id)
        let updated = try DesktopJSON.decode(DesktopConversation.self, from: await repository.regenerate(
            json: DesktopJSON.encode(conversation), messageId: messageID.uuidString, responseId: responseID.uuidString))
        try interactionSidecar.record(conversation: conversation, confirmed: updated, replacingAll: true)
        return try interactionSidecar.hydrate(updated)
    }

    func regenerateInWindow(_ conversation: DesktopConversation, windowStartSeq: Int64, messageID: UUID, responseID: UUID) async throws -> DesktopConversationWindow {
        _ = try interactionSidecar.metadata(for: conversation.id)
        let json = try await repository.regenerateInWindow(
            json: DesktopJSON.encode(conversation),
            windowStartSeq: windowStartSeq,
            messageId: messageID.uuidString,
            responseId: responseID.uuidString
        )
        var decoded = try DesktopJSON.decode(DesktopConversationWindow.self, from: json)
        try interactionSidecar.record(conversation: conversation, confirmed: decoded.conversation, replacingAll: !decoded.hasOlder)
        decoded.conversation = try interactionSidecar.hydrate(decoded.conversation)
        return decoded
    }

    func editMessage(_ conversation: DesktopConversation, messageID: UUID, textPartIndex: Int, text: String, responseID: UUID) async throws -> DesktopConversation {
        _ = try interactionSidecar.metadata(for: conversation.id)
        let updated = try DesktopJSON.decode(DesktopConversation.self, from: await repository.editMessage(
            json: DesktopJSON.encode(conversation), messageId: messageID.uuidString,
            textPartIndex: Int32(textPartIndex), text: text, responseId: responseID.uuidString))
        try interactionSidecar.record(conversation: conversation, confirmed: updated, replacingAll: true)
        return try interactionSidecar.hydrate(updated)
    }

    func editMessageInWindow(_ conversation: DesktopConversation, windowStartSeq: Int64, messageID: UUID, textPartIndex: Int, text: String, responseID: UUID) async throws -> DesktopConversationWindow {
        _ = try interactionSidecar.metadata(for: conversation.id)
        let json = try await repository.editMessageInWindow(
            json: DesktopJSON.encode(conversation),
            windowStartSeq: windowStartSeq,
            messageId: messageID.uuidString,
            textPartIndex: Int32(textPartIndex),
            text: text,
            responseId: responseID.uuidString
        )
        var decoded = try DesktopJSON.decode(DesktopConversationWindow.self, from: json)
        try interactionSidecar.record(conversation: conversation, confirmed: decoded.conversation, replacingAll: !decoded.hasOlder)
        decoded.conversation = try interactionSidecar.hydrate(decoded.conversation)
        return decoded
    }

    func deleteMessage(_ conversation: DesktopConversation, messageID: UUID) async throws -> DesktopConversation {
        _ = try interactionSidecar.metadata(for: conversation.id)
        let updated = try DesktopJSON.decode(DesktopConversation.self, from: await repository.deleteMessage(
            json: DesktopJSON.encode(conversation), messageId: messageID.uuidString))
        try interactionSidecar.record(conversation: conversation, confirmed: updated, replacingAll: true)
        return try interactionSidecar.hydrate(updated)
    }

    func deleteMessageInWindow(_ conversation: DesktopConversation, windowStartSeq: Int64, messageID: UUID) async throws -> DesktopConversationWindow {
        _ = try interactionSidecar.metadata(for: conversation.id)
        let json = try await repository.deleteMessageInWindow(
            json: DesktopJSON.encode(conversation),
            windowStartSeq: windowStartSeq,
            messageId: messageID.uuidString
        )
        var decoded = try DesktopJSON.decode(DesktopConversationWindow.self, from: json)
        try interactionSidecar.record(conversation: conversation, confirmed: decoded.conversation, replacingAll: !decoded.hasOlder)
        decoded.conversation = try interactionSidecar.hydrate(decoded.conversation)
        return decoded
    }

    func selectVariant(_ conversation: DesktopConversation, messageID: UUID, variantID: UUID) async throws -> DesktopConversation {
        _ = try interactionSidecar.metadata(for: conversation.id)
        let updated = try DesktopJSON.decode(DesktopConversation.self, from: await repository.selectVariant(
            json: DesktopJSON.encode(conversation), messageId: messageID.uuidString, variantId: variantID.uuidString))
        try interactionSidecar.record(conversation: conversation, confirmed: updated, replacingAll: true)
        return try interactionSidecar.hydrate(updated)
    }

    func selectVariantInWindow(_ conversation: DesktopConversation, windowStartSeq: Int64, messageID: UUID, variantID: UUID) async throws -> DesktopConversationWindow {
        _ = try interactionSidecar.metadata(for: conversation.id)
        let json = try await repository.selectVariantInWindow(
            json: DesktopJSON.encode(conversation),
            windowStartSeq: windowStartSeq,
            messageId: messageID.uuidString,
            variantId: variantID.uuidString
        )
        var decoded = try DesktopJSON.decode(DesktopConversationWindow.self, from: json)
        try interactionSidecar.record(conversation: conversation, confirmed: decoded.conversation, replacingAll: !decoded.hasOlder)
        decoded.conversation = try interactionSidecar.hydrate(decoded.conversation)
        return decoded
    }

    func delete(_ id: UUID) async throws {
        try await repository.delete(id: id.uuidString)
        do { try interactionSidecar.removeConversation(id) }
        catch { throw DesktopConversationDeletionError.interactionCleanupFailed }
    }

    func isReadOnlyLegacyFallback() async -> Bool {
        repository.isReadOnlyLegacyFallback()
    }

    private func hydrateOlderPage(json: String, conversationID: UUID) throws -> DesktopOlderMessagesPage {
        var page = try DesktopJSON.decode(DesktopOlderMessagesPage.self, from: json)
        guard !page.messages.isEmpty else { return page }
        let shell = DesktopConversation(id: conversationID, title: "", updatedAt: Date(), messages: page.messages)
        page.messages = try interactionSidecar.hydrate(shell).messages
        return page
    }
}

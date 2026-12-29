import Foundation
import SQLite3
@preconcurrency import Shared

actor DesktopKMPConversationStorage: DesktopConversationStorage {
    private let directory: URL
    private let repository: DesktopConversationRepository
    private let interactionSidecar: DesktopMessageInteractionSidecarStore

    init(directory: URL) {
        self.directory = directory
        DesktopConversationBlobResolver.register(directory: directory)
        repository = DesktopConversationRepository(directory: directory.path)
        interactionSidecar = DesktopMessageInteractionSidecarStore(directory: directory)
    }

    func loadAll() async throws -> [DesktopConversation] {
        try DesktopJSON.decode([DesktopConversation].self, from: await repository.loadAll())
            .map { try interactionSidecar.hydrate($0) }
    }

    // Migration hint only. Don't decode every old conversation (including attachments) at launch.
    func syncedConversationIDs() async -> Set<UUID> {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let file = directory.appendingPathComponent("amber-conversations.db")
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        sqlite3_busy_timeout(db, 1000)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let query = """
            SELECT DISTINCT conversation_id FROM messages
            WHERE instr(node_json, 'chat.sync:') > 0 AND EXISTS (
              SELECT 1 FROM json_each(node_json, '$.messages[' || COALESCE(json_extract(node_json, '$.selectIndex'), 0) || '].parts')
              WHERE json_extract(value, '$.metadata."amber.remote_result_id"') GLOB 'chat.sync:*')
            """
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { return [] }
        var ids = Set<UUID>()
        while sqlite3_step(statement) == SQLITE_ROW {
            if let raw = sqlite3_column_text(statement, 0), let id = UUID(uuidString: String(cString: raw)) {
                ids.insert(id)
            }
        }
        return ids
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

extension DesktopKMPConversationStorage: DesktopCollabStorage {
    func bind(_ alias: DesktopCollabAlias) async throws {
        guard try await repository.bindCollabAlias(json: DesktopJSON.encode(alias)).boolValue
        else { throw DesktopCloudError.invalidResponse }
    }

    func alias(type: String, value: String) async throws -> DesktopCollabAlias? {
        guard let json = try await repository.resolveCollabAlias(realm: "cloud", type: type, value: value) else { return nil }
        return try DesktopJSON.decode(DesktopCollabAlias.self, from: json)
    }

    func projection(task: String, version: Int32) async throws -> DesktopCollabProjection? {
        guard let json = try await repository.collabProjection(realm: "cloud", taskId: task, resultVersion: version) else { return nil }
        return try DesktopJSON.decode(DesktopCollabProjection.self, from: json)
    }

    func receive(_ row: DesktopCollabDelivery, device: String, source: String, conversation: String) async throws -> DesktopCollabProjection {
        let json = try await repository.receiveCollabEvent(json: DesktopJSON.encode(row), verifiedRealm: "cloud",
            verifiedSource: source, localDevice: device, verifiedConversation: conversation)
        return try DesktopJSON.decode(DesktopCollabProjection.self, from: json)
    }

    func project(_ row: DesktopCollabDelivery, message: DesktopMessage?, card: DesktopMessage?,
                 reconcile: Bool = false) async throws -> DesktopCollabProjection {
        let json: String
        if reconcile {
            json = try await repository.reconcileCollabDelivery(json: DesktopJSON.encode(row), verifiedRealm: "cloud",
                verifiedSource: row.executor, localDevice: row.owner, verifiedConversation: row.origin.conversationId)
        } else {
            json = try await repository.projectCollabDelivery(json: DesktopJSON.encode(row), verifiedRealm: "cloud",
                verifiedSource: row.executor, localDevice: row.owner, verifiedConversation: row.origin.conversationId,
                finalMessageJson: message.map(DesktopJSON.encode), cardMessageJson: card.map(DesktopJSON.encode))
        }
        return try DesktopJSON.decode(DesktopCollabProjection.self, from: json)
    }

    func pendingDeliveries() async throws -> [DesktopPendingDelivery] {
        try DesktopJSON.decode([DesktopPendingDelivery].self, from: await repository.pendingCollabDeliveries(realm: "cloud", limit: 200))
    }

    func acknowledge(_ id: String) async throws {
        try await repository.acknowledgeCollabDelivery(realm: "cloud", deliveryId: id)
    }

    func count(_ activity: String) { repository.recordCollabActivity(name: activity) }
    func diagnostics() throws -> [String: Int] {
        try DesktopJSON.decode([String: Int].self, from: repository.collabDiagnostics())
    }
}

extension DesktopKMPConversationStorage {
    func center(_ actor: String) async throws -> [DesktopCollabItem] {
        var result: [DesktopCollabItem] = []
        while true {
            let json = try await repository.collabCenter(realm: "cloud", participantId: actor,
                limit: 200, offset: Int32(result.count))
            let page = try DesktopJSON.decode(DesktopCollabPage.self, from: json)
            result += page.items
            if !page.hasMore || page.items.isEmpty { return result }
        }
    }

    func detail(_ actor: String, task: String, version: Int32) async throws -> DesktopCollabItem? {
        let json = try await repository.collabTaskDetail(realm: "cloud", participantId: actor, taskId: task, resultVersion: version)
        return try json.map { try DesktopJSON.decode(DesktopCollabItem.self, from: $0) }
    }

    func view(_ actor: String, task: String) async throws -> DesktopCollabItem? {
        let json = try await repository.collabViewState(realm: "cloud", participantId: actor, taskId: task)
        return try json.map { try DesktopJSON.decode(DesktopCollabItem.self, from: $0) }
    }

    func changeView(_ actor: String, patch: DesktopCollabViewPatch) async throws -> DesktopCollabItem? {
        let json = try await repository.updateCollabView(realm: "cloud", participantId: actor,
            taskId: patch.taskId, json: DesktopJSON.encode(patch))
        return try json.map { try DesktopJSON.decode(DesktopCollabItem.self, from: $0) }
    }

    func centerCursor(_ actor: String) async throws -> Int64 {
        try await repository.collabSyncCursor(realm: "cloud", participantId: actor, streamKey: "tasks").int64Value
    }

    func advanceCenterCursor(_ actor: String, to next: Int64) async throws {
        _ = try await repository.advanceCollabSyncCursor(realm: "cloud", participantId: actor, streamKey: "tasks", cursorValue: next)
    }

    func consumeInbox(_ item: DesktopCollabItem, actor: String) async throws {
        guard item.realm == "cloud", item.executor == actor, item.owner != actor, item.origin.deviceId == item.owner,
              let branches = item.branches, !branches.isEmpty else { throw DesktopCloudError.invalidResponse }
        for branch in branches {
            let prefix = "inbox:\(item.deliveryId):\(branch.workItemId ?? ""):\(branch.callId ?? "")"
            var row = DesktopCollabDelivery(taskId: item.taskId, eventId: prefix + ":request",
                resultVersion: item.resultVersion, origin: item.origin, owner: item.owner, executor: actor,
                deliveryMode: item.deliveryMode.rawValue, deliveryId: item.deliveryId,
                // Roundtrip aliases bind the executor's own transcript only after actual intake.
                aliases: .init(workItemId: branch.workItemId, callId: branch.callId),
                state: item.state, request: branch.request, phase: item.phase, approvalStatus: item.approvalStatus,
                attachmentRefs: branch.attachmentRefs, missingAttachment: false, summaryFailed: item.summaryFailed,
                createdAtMs: item.createdAtMs)
            func consume(_ receipt: DesktopCollabDelivery) async throws {
                _ = try await repository.receiveCollabInboxEvent(json: DesktopJSON.encode(receipt), verifiedRealm: "cloud",
                    verifiedOrigin: item.owner, localDevice: actor, verifiedConversation: item.origin.conversationId)
            }
            try await consume(row)
            row.request = nil
            for (index, snapshot) in branch.timeline.enumerated() {
                if case .int(let revision) = snapshot.objectValue?["revision"] { row.revision = revision }
                else { row.revision = Int64(index) }
                row.eventId = prefix + ":progress:\(row.revision)"
                row.snapshot = snapshot
                row.messageKind = "progress"
                try await consume(row)
            }
            if let result = branch.result {
                row.eventId = prefix + ":result"
                row.snapshot = nil
                row.revision = 0
                row.result = result
                row.messageKind = item.deliveryMode == .silent ? "receipt" : "raw_result"
                try await consume(row)
            }
        }
    }

    func prune(bodyDays: Int32, expired: [String]) async throws {
        _ = try await repository.pruneCollabHistory(realm: "cloud", bodyDays: bodyDays,
            historyDays: max(90, bodyDays + 1), expiredAttachmentRefsJson: DesktopJSON.encode(expired))
    }

    func recordSummaryClaim(_ row: DesktopCollabDelivery) async throws -> Bool {
        guard let id = row.deliveryId, let epoch = row.claimEpoch, let request = row.claimRequestId,
              let lease = row.leaseUntilMs else { return false }
        return try await repository.recordCollabSummaryClaim(realm: "cloud", taskId: row.taskId, resultVersion: row.resultVersion,
            deliveryId: id, owner: row.owner, claimEpoch: epoch, claimRequestId: request, leaseUntilMs: lease).boolValue
    }

    func failSummary(_ row: DesktopCollabDelivery) async throws -> Bool {
        guard let id = row.deliveryId, let epoch = row.claimEpoch, let request = row.claimRequestId else { return false }
        return try await repository.failCollabSummary(realm: "cloud", taskId: row.taskId, resultVersion: row.resultVersion,
            deliveryId: id, owner: row.owner, claimEpoch: epoch, claimRequestId: request).boolValue
    }

    func candidateURL(_ deliveryID: String) -> URL {
        directory.appendingPathComponent("collab-\(DesktopChatSyncMessage.stableID(deliveryID)).txt")
    }
}

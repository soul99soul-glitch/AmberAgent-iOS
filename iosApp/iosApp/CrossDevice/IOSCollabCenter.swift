import Foundation
@preconcurrency import Shared

enum IOSCollabMode: String, CaseIterable, Codable, Sendable {
    case raw, summary, silent
    static let key = "collab.defaultMode"
    static let bodyKey = "collab.bodyDays"

    var title: String {
        switch self {
        case .raw: "原文直达"
        case .summary: "汇总回复"
        case .silent: "静默交付"
        }
    }

    static func preference(_ defaults: UserDefaults) -> Self {
        Self(rawValue: defaults.string(forKey: key) ?? "") ?? .raw
    }

    static func bodyDays(_ defaults: UserDefaults) -> Int32 {
        let value = defaults.integer(forKey: bodyKey)
        return [7, 30, 90].contains(value) ? Int32(value) : 30
    }
}

struct IOSCollabParticipants: Decodable {
    struct Peer: Decodable {
        let deviceId: String
        let features: [String]?
    }
    let features: [String]?
    let items: [Peer]

    func supports(_ mode: IOSCollabMode, owner: String, target: String, capabilities: [String]?) -> Bool {
        let required = [IOSCollabDelivery.feature, mode == .summary ? "summary" : "collab_center_v1"]
        let sets = [features, capabilities, items.first { $0.deviceId == owner }?.features,
                    items.first { $0.deviceId == target }?.features]
        return sets.allSatisfy { list in required.allSatisfy { list?.contains($0) == true } }
    }
}

struct IOSCollabPage: Decodable, Sendable {
    let items: [IOSCollabItem]
    let hasMore: Bool
    let nextCursor: Int64?
    let streamKey: String?
}

struct IOSCollabItem: Decodable, Identifiable, Equatable, Sendable {
    struct Branch: Decodable, Equatable, Sendable {
        let workItemId, callId, roundtripId: String?
        let request, result: CrossDeviceJSONValue?
        let timeline: [CrossDeviceJSONValue]
        let attachmentRefs: [String]?
        let errorCode, approvalStatus: String?
    }
    let realm, taskId, deliveryId, owner: String
    let executor: String?
    let origin: IOSCollabDelivery.Origin
    let resultVersion: Int32
    let deliveryMode: IOSCollabMode
    var state: String
    let phase: String
    let createdAtMs, updatedAtMs: Int64
    let archivedAtMs, prunedAtMs, cursor: Int64?
    let approvalStatus: String?
    var unread, summaryFailed, aliasConflict, missingAttachment, retryable: Bool
    var buckets: [String]
    var historyOnly: Bool?
    var branches: [Branch]?
    var id: String { deliveryId }
    var archived: Bool { archivedAtMs != nil }
    var remote: Bool { cursor != nil }

    func belongs(to actor: String) -> Bool {
        realm == "cloud" && owner == origin.deviceId && (actor == owner || actor == executor) &&
        !taskId.isEmpty && !deliveryId.isEmpty && resultVersion > 0
    }

    var terminalCardStatus: CrossDeviceCard.Status {
        phase == "failed" || phase == "cancelled" ? .failed : .done
    }

    func merging(local: Self?, actor: String? = nil) -> Self {
        var merged = self
        let inbox = actor.map { $0 != owner } ?? (buckets.contains("inbox") && !buckets.contains("sent"))
        if inbox || state == "acked" {
            merged.missingAttachment = false
            if missingAttachment && !aliasConflict && !summaryFailed && state != "orphaned" &&
                !["failed", "pending", "waiting_approval"].contains(phase) && approvalStatus != "pending" {
                merged.buckets.removeAll { $0 == "pending" }
            }
        }
        if phase == "cancelled" { merged.buckets.removeAll { $0 == "running" } }
        guard let local, local.deliveryId == deliveryId, local.taskId == taskId,
              local.resultVersion == resultVersion, local.owner == owner else { return merged }
        merged.aliasConflict = aliasConflict || local.aliasConflict
        if !inbox, state != "acked" {
            merged.missingAttachment = local.state != "acked" && (missingAttachment || local.missingAttachment)
        }
        merged.summaryFailed = summaryFailed || local.summaryFailed
        merged.retryable = retryable || local.retryable
        merged.historyOnly = local.historyOnly
        if !archived && !merged.buckets.contains("pending") && (local.buckets.contains("pending") ||
            merged.aliasConflict || merged.summaryFailed || merged.missingAttachment || local.state == "orphaned") {
            merged.buckets.append("pending")
        }
        if local.state == "orphaned" {
            merged.state = "orphaned"
            merged.retryable = false
        }
        if merged.summaryFailed || merged.historyOnly == true || merged.state == "orphaned" { merged.buckets.removeAll { $0 == "running" } }
        if prunedAtMs != nil { merged.branches = local.branches }
        return merged
    }
}

extension CrossDeviceJSONValue {
    var collabText: String {
        switch self {
        case .string(let text): return text
        case .array(let list): return list.map(\.collabText).filter { !$0.isEmpty }.joined(separator: "\n\n")
        case .object(let object):
            for key in ["result", "detailText", "messages", "text", "answer", "task", "args", "arguments", "summary", "message"] {
                if let text = object[key]?.collabText, !text.isEmpty { return text }
            }
        case .null: return ""
        default: break
        }
        return (try? IOSCollabDelivery.recoveryRef(self)) ?? ""
    }
}

extension MacGatewayClient {
    func collabMode(_ requested: IOSCollabMode, owner: String, target: String,
                    capabilities: [String]?) async -> IOSCollabMode {
        guard requested != .raw, supportsCollabDelivery, capabilities != nil,
              let data = try? await sendData("GET", "/v2/cross-device/participants", headers: IOSCollabDelivery.headers),
              let peers = try? JSONDecoder().decode(IOSCollabParticipants.self, from: data),
              peers.supports(requested, owner: owner, target: target, capabilities: capabilities) else { return .raw }
        return requested
    }

    func collabPage(after: Int64, sync: Bool) async throws -> IOSCollabPage {
        let path = sync ? "sync?streamKey=tasks&" : "center?"
        let data = try await sendData("GET", "/v2/cross-device/\(path)after=\(after)&limit=100", headers: IOSCollabDelivery.headers)
        let page = try JSONDecoder().decode(IOSCollabPage.self, from: data)
        guard !sync || page.streamKey == "tasks", let next = page.nextCursor,
              page.items.isEmpty ? (!page.hasMore && next == after) : (next > after && page.items.last?.cursor == next)
        else { throw MacGatewayError.invalidResponse }
        return page
    }

    func collabDetail(task: String, actor: String) async throws -> IOSCollabItem {
        guard let key = task.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { throw MacGatewayError.invalidResponse }
        let data = try await sendData("GET", "/v2/cross-device/tasks/detail?taskId=\(key)", headers: IOSCollabDelivery.headers)
        let item = try JSONDecoder().decode(IOSCollabItem.self, from: data)
        guard item.belongs(to: actor), item.taskId == task, item.branches != nil else { throw MacGatewayError.invalidResponse }
        return item
    }
}

extension IOSConversationStore {
    func collabAnchor(_ conversation: String) async throws -> String? {
        guard let id = KotlinUuid.companion.parseOrNull(uuidString: conversation) else { return nil }
        let window = try await storage.loadHotWindow(id: id, minTail: 16, hardCap: 80)
        return window?.conversation.currentMessages.last { $0.role == .user }?.id.toHexDashString()
    }

    func localCollabItems(actor: String) async throws -> [IOSCollabItem] {
        var rows: [IOSCollabItem] = []
        while true {
            let json = try await storage.collabCenter(realm: "cloud", participantId: actor, limit: 100, offset: Int32(rows.count))
            let page = try JSONDecoder().decode(IOSCollabPage.self, from: Data(json.utf8))
            rows += page.items
            if !page.hasMore || page.items.isEmpty { return rows }
        }
    }

    func localCollabDetail(actor: String, task: String, version: Int32) async throws -> IOSCollabItem? {
        guard let json = try await storage.collabTaskDetail(realm: "cloud", participantId: actor,
            taskId: task, resultVersion: version) else { return nil }
        return try JSONDecoder().decode(IOSCollabItem.self, from: Data(json.utf8))
    }

    /// A sync receipt only updates the ledger. Only a live, locally issued request may start delivery.
    func consumeCollab(_ item: IOSCollabItem, actor: String) async throws {
        guard item.belongs(to: actor) else { throw MacGatewayError.invalidResponse }
        guard let source = item.executor, item.cursor != nil else { return }
        let inbox = actor != item.owner
        let branch = item.branches?.last { $0.result != nil } ?? item.branches?.first
        let terminal = inbox && ["committed", "projected", "acked"].contains(item.state)
        let revision = branch?.timeline.last?.objectValue?["revision"]?.intValue.map(Int64.init) ?? 0
        // A read/archive mutation gets a new feed cursor, but no new business event.
        let kind = terminal ? "raw_result" : "progress"
        let eventID = "center:\(actor):\(item.deliveryId):\(kind):\(revision):\(item.phase):\(item.approvalStatus ?? "")"
        let event = IOSCollabDelivery(taskId: item.taskId, eventId: eventID,
            origin: item.origin, executor: source, owner: item.owner,
            aliases: .init(workItemId: branch?.workItemId, callId: branch?.callId, roundtripId: branch?.roundtripId),
            revision: revision, resultVersion: item.resultVersion, messageKind: kind,
            deliveryMode: item.deliveryMode.rawValue, deliveryId: item.deliveryId, state: item.state,
            result: terminal ? branch?.result : nil, createdAtMs: item.createdAtMs,
            request: branch?.request, snapshot: branch?.timeline.last, phase: item.phase,
            approvalStatus: item.approvalStatus, summaryFailed: item.summaryFailed,
            missingAttachment: inbox || item.state == "acked" ? false : (item.missingAttachment ? true : nil),
            attachmentRefs: branch?.attachmentRefs)
        if inbox {
            _ = try await storage.receiveCollabInboxEvent(json: event.json(), verifiedRealm: "cloud",
                verifiedOrigin: item.owner, localDevice: actor, verifiedConversation: item.origin.conversationId)
        } else if UUID(uuidString: item.origin.conversationId) != nil,
                  let binding = try await alias(realm: "cloud", type: branch?.callId == nil ? "roundtrip_id" : "call_id",
                                               value: item.taskId), binding.taskId == item.taskId,
                  binding.originDeviceId == actor, binding.targetConversationId == item.origin.conversationId.lowercased() {
            _ = try await receiveDelivery(event, realm: "cloud", device: actor, source: source,
                                          conversation: item.origin.conversationId)
        }
        let patch = try IOSCollabDelivery.recoveryRef(["unread": item.unread, "archived": item.archived])
        _ = try await storage.updateCollabView(realm: "cloud", participantId: actor, taskId: item.taskId, json: patch)
    }
}

extension MacGatewayStore {
    func syncCollabCenter() async throws {
        guard !syncingCollab, collabEnabled, let client, let actor = connection?.deviceId,
              let store = collabModel?.conversationStore else { return }
        syncingCollab = true
        defer { syncingCollab = false }
        let days = IOSCollabMode.bodyDays(defaults)
        // No relay owner has certified expiration. A missing download is not permission to drop a reference.
        _ = try await store.storage.pruneCollabHistory(realm: "cloud", bodyDays: days, historyDays: max(90, days + 1),
                                                       expiredAttachmentRefsJson: "[]")
        var cursor = try await store.storage.collabSyncCursor(realm: "cloud", participantId: actor, streamKey: "tasks").int64Value
        while self.client === client {
            let page = try await client.collabPage(after: cursor, sync: true)
            guard let next = page.nextCursor, next > cursor else { return }
            for item in page.items {
                try Task.checkCancellation()
                guard item.belongs(to: actor), self.client === client else { throw MacGatewayError.invalidResponse }
                let detail = try await client.collabDetail(task: item.taskId, actor: actor)
                guard self.client === client, item.deliveryId == detail.deliveryId, item.resultVersion == detail.resultVersion
                else { throw MacGatewayError.invalidResponse }
                try await store.consumeCollab(detail, actor: actor)
            }
            guard self.client === client else { throw CancellationError() }
            struct Cursor: Decodable { let cursor: Int64, streamKey: String }
            let data = try await client.send("POST", "/v2/cross-device/sync/cursor",
                body: ["streamKey": "tasks", "cursor": next], headers: IOSCollabDelivery.headers)
            let saved = try JSONDecoder().decode(Cursor.self, from: data)
            guard saved.cursor >= next, saved.streamKey == "tasks", self.client === client else { throw MacGatewayError.invalidResponse }
            cursor = try await store.storage.advanceCollabSyncCursor(realm: "cloud", participantId: actor,
                streamKey: "tasks", cursorValue: next).int64Value
            if !page.hasMore { return }
        }
    }

    func updateCollabItem(_ item: IOSCollabItem, unread: Bool? = nil, archived: Bool? = nil) async throws {
        guard let actor = connection?.deviceId, item.belongs(to: actor),
              let store = collabModel?.conversationStore else { throw MacGatewayError.invalidResponse }
        var patch = [String: Bool]()
        patch["unread"] = unread
        patch["archived"] = archived
        if item.remote {
            guard let client else { throw MacGatewayError.invalidResponse }
            var command: [String: Any] = patch
            command["taskId"] = item.taskId
            let data = try await client.send("POST", "/v2/cross-device/tasks/view", body: command, headers: IOSCollabDelivery.headers)
            let updated = try JSONDecoder().decode(IOSCollabItem.self, from: data)
            guard self.client === client, updated.belongs(to: actor), updated.deliveryId == item.deliveryId else {
                throw MacGatewayError.invalidResponse
            }
        }
        let saved = try await store.storage.updateCollabView(realm: item.realm, participantId: actor,
            taskId: item.taskId, json: IOSCollabDelivery.recoveryRef(patch))
        guard item.remote || saved != nil else { throw MacGatewayError.invalidResponse }
    }

    func retryCollabSummary(_ item: IOSCollabItem) async throws {
        guard let client, item.owner == connection?.deviceId, item.deliveryMode == .summary, item.summaryFailed,
              item.retryable, !item.aliasConflict, item.historyOnly != true, item.prunedAtMs == nil else {
            throw MacGatewayError.invalidResponse
        }
        let row = try await client.delivery(task: item.taskId, version: item.resultVersion)
        guard self.client === client, row.deliveryId == item.deliveryId, row.deliveryMode == "summary",
              row.state == "ready" || row.state == "claimed" else {
            throw MacGatewayError.invalidResponse
        }
        try await settleCenterDelivery(row, retry: true)
    }
}

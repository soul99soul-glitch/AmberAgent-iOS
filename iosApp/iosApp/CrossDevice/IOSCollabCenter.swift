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

    var defaultSilent: Bool {
        get { self == .silent }
        set { self = newValue ? .silent : .raw }
    }

    static func preference(_ defaults: UserDefaults) -> Self {
        // An existing summary delivery keeps its negotiated mode. Only new tasks use the toggle.
        defaults.string(forKey: key) == silent.rawValue ? .silent : .raw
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
        var lastRevision: Int64? { timeline.last?.objectValue?["revision"]?.intValue.map(Int64.init) }
    }
    let realm, taskId, deliveryId, owner: String
    var executor: String?
    let origin: IOSCollabDelivery.Origin
    let resultVersion: Int32
    let deliveryMode: IOSCollabMode
    var state: String
    let phase: String
    var createdAtMs: Int64
    let updatedAtMs: Int64
    var requestPreview, resultPreview, visibleMessageId: String?
    var historyLabel: String?
    let archivedAtMs, prunedAtMs, cursor: Int64?
    let approvalStatus: String?
    var unread, summaryFailed, aliasConflict, missingAttachment, retryable: Bool
    var buckets: [String]
    var historyOnly: Bool?
    var branches: [Branch]?
    var id: String { deliveryId }
    var archived: Bool { archivedAtMs != nil }
    var remote: Bool { cursor != nil }
    var progressBranch: Branch? {
        branches?.max { ($0.lastRevision ?? -1) < ($1.lastRevision ?? -1) }
    }

    func belongs(to actor: String) -> Bool {
        realm == "cloud" && owner == origin.deviceId && (actor == owner || actor == executor) &&
        !taskId.isEmpty && !deliveryId.isEmpty && resultVersion > 0
    }

    static func taskKey(_ key: String) -> String? {
        for prefix in ["handoff:return:", "device-call:"] where key.hasPrefix(prefix) {
            let task = String(key.dropFirst(prefix.count))
            return task.isEmpty ? nil : task
        }
        guard key.hasPrefix("result:cloud:"), key.contains("#"), !key.hasSuffix("#") else { return nil }
        return key.split(separator: "#").last.map(String.init)
    }

    static func historySource(key: String, card: CrossDeviceCard?, actor: String) -> String {
        if key.hasPrefix("result:cloud:") { return "cloud" }
        if let id = card?.sourceDeviceId, !id.isEmpty, id != actor { return id }
        // Legacy attributed answers sometimes retain only a label. Never infer a paired ID from a name.
        return "history:unknown"
    }

    static func historyTime(_ message: UIMessage, card: CrossDeviceCard?) -> Int64 {
        if let time = card?.createdAt, time > 0 { return time }
        return ChatContextSnapshot.epochMillis(from: message.createdAt) ?? 0
    }

    var terminalCardStatus: CrossDeviceCard.Status {
        phase == "failed" || phase == "cancelled" ? .failed : .done
    }

    func merging(local: Self?, actor: String? = nil) -> Self {
        var merged = self
        if remote { merged.visibleMessageId = nil }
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
        merged.visibleMessageId = local.visibleMessageId
        if prunedAtMs == nil && local.prunedAtMs == nil {
            merged.requestPreview = Self.preview(requestPreview) ?? local.requestPreview
            merged.resultPreview = Self.preview(resultPreview) ?? local.resultPreview
        }
        merged.aliasConflict = aliasConflict || local.aliasConflict
        if !inbox, state != "acked" {
            merged.missingAttachment = local.state != "acked" && (missingAttachment || local.missingAttachment)
        }
        merged.summaryFailed = summaryFailed || local.summaryFailed
        merged.retryable = retryable || local.retryable
        merged.historyOnly = historyOnly == true || local.historyOnly == true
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

    func historicalResult(for item: IOSCollabItem, actor: String) async throws -> String? {
        guard item.historyOnly == true, item.owner == actor, item.prunedAtMs == nil, !item.aliasConflict,
              let id = KotlinUuid.companion.parseOrNull(uuidString: item.origin.conversationId),
              let visible = item.visibleMessageId,
              let message = try await storage.fetchNodesByMessageId(id: id, messageIds: [visible]).first?.second?.currentMessage,
              message.id.toHexDashString() == visible, message.role == .assistant else { return nil }
        let card = ChatCrossDeviceCardMetadata.card(for: message)
        guard let key = ChatCrossDeviceAttributionMetadata.dedupeKey(for: message) ?? card?.cardId,
              IOSCollabItem.taskKey(key) == item.taskId else { return nil }
        if let card { return card.payload.detailText ?? card.payload.summary }
        return message.toText()
    }

    func localCollabDetail(actor: String, task: String, version: Int32) async throws -> IOSCollabItem? {
        guard let json = try await storage.collabTaskDetail(realm: "cloud", participantId: actor,
            taskId: task, resultVersion: version) else { return nil }
        return try JSONDecoder().decode(IOSCollabItem.self, from: Data(json.utf8))
    }

    /// A sync receipt only updates the ledger. Only a live, locally issued request may start delivery.
    @discardableResult
    func consumeCollab(_ item: IOSCollabItem, actor: String) async throws -> IOSCollabProjection? {
        guard item.belongs(to: actor) else { throw MacGatewayError.invalidResponse }
        guard let source = item.executor, item.cursor != nil else { return nil }
        let inbox = actor != item.owner
        let branch = inbox ? (item.branches?.last { $0.result != nil } ?? item.branches?.first) : item.progressBranch
        let terminal = inbox && ["committed", "projected", "acked"].contains(item.state)
        let revision = branch?.lastRevision ?? 0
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
                  binding.originDeviceId == actor, binding.targetConversationId == item.origin.conversationId.lowercased(),
                  binding.anchorMessageId == item.origin.anchorMessageId {
            return try await receiveDelivery(event, realm: "cloud", device: actor, source: source,
                                              conversation: item.origin.conversationId)
        }
        return nil
    }
}

extension IOSCollabProjection {
    var acceptsTaskProgress: Bool { status == "progress" || status == "waiting" || status == "stale" }
}

extension MacGatewayStore {
    func consumeCollabDetail(_ item: IOSCollabItem, actor: String, store: IOSConversationStore) async throws {
        guard let client, endpointRole == .cloud, connection?.deviceId == actor else { throw CancellationError() }
        let branch = item.progressBranch
        if item.owner == actor, let branch {
            guard (branch.callId == nil) != (branch.roundtripId == nil),
                  (branch.callId ?? branch.roundtripId) == item.taskId else { return }
            if let expected = expectedProgressSource(task: item.taskId, call: branch.callId != nil, device: actor),
               expected != item.executor { return }
        }
        let projection = try await store.consumeCollab(item, actor: actor)
        guard self.client === client, !Task.isCancelled, item.owner == actor, let projection,
              !item.aliasConflict, item.historyOnly != true, let branch, let source = item.executor,
              expectedProgressSource(task: item.taskId, call: branch.callId != nil, device: actor) == source,
              let phase = IOSCrossDeviceTaskSnapshot.Phase(rawValue: item.phase) else { return }
        let current = crossDeviceTasks[item.taskId]
        guard current?.isSettled != true,
              current == nil || current?.conversationId.lowercased() == item.origin.conversationId.lowercased() else { return }
        if ["committed", "projected", "acked"].contains(item.state) || projection.complete {
            let status = projection.status == "orphaned" ? "cancelled" : (phase.isTerminal ? item.phase : "completed")
            finishOutgoingTask(id: item.taskId, status: status, at: item.updatedAtMs)
            return
        }
        guard projection.acceptsTaskProgress, item.prunedAtMs == nil else { return }
        if let revision = branch.lastRevision, let current, revision < current.snapshot.revision { return }
        guard let last = branch.timeline.last, last.objectValue?["phase"] == .string(item.phase) else {
            // A sealed outcome can precede the final timeline entry.
            if phase.isTerminal { finishOutgoingTask(id: item.taskId, status: item.phase, at: item.updatedAtMs) }
            return
        }
        guard let data = try? JSONEncoder().encode(last),
              var snapshot = try? JSONDecoder().decode(IOSCrossDeviceTaskSnapshot.self, from: data),
              snapshot.revision >= 0,
              last.objectValue?["taskId"] == nil || last.objectValue?["taskId"] == .string(item.taskId),
              snapshot.callId == nil || snapshot.callId == branch.callId,
              snapshot.roundtripId == nil || snapshot.roundtripId == branch.roundtripId,
              snapshot.originDeviceId == nil || snapshot.originDeviceId == actor,
              snapshot.targetDeviceId == nil || snapshot.targetDeviceId == source,
              snapshot.conversationId == nil || snapshot.conversationId?.lowercased() == item.origin.conversationId.lowercased()
        else { return }
        snapshot.callId = branch.callId
        snapshot.roundtripId = branch.roundtripId
        snapshot.originDeviceId = actor
        snapshot.targetDeviceId = source
        snapshot.conversationId = item.origin.conversationId
        // Stored event time isn't a sample of the server clock at the time of this GET.
        snapshot.serverTimeMs = nil
        applyTaskProgress(snapshot)
    }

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
                try await consumeCollabDetail(detail, actor: actor, store: store)
                // Only feed sync mirrors read/archive state. Opening a detail has its own read action.
                let patch = try IOSCollabDelivery.recoveryRef(["unread": detail.unread, "archived": detail.archived])
                _ = try await store.storage.updateCollabView(realm: "cloud", participantId: actor,
                    taskId: detail.taskId, json: patch)
            }
            guard self.client === client else { throw CancellationError() }
            struct Cursor: Decodable { let cursor: Int64, streamKey: String }
            let data = try await client.send("POST", "/v2/cross-device/sync/cursor",
                body: ["streamKey": "tasks", "cursor": next], headers: IOSCollabDelivery.headers)
            let saved = try JSONDecoder().decode(Cursor.self, from: data)
            guard saved.cursor >= next, saved.streamKey == "tasks", self.client === client else { throw MacGatewayError.invalidResponse }
            cursor = try await store.storage.advanceCollabSyncCursor(realm: "cloud", participantId: actor,
                streamKey: "tasks", cursorValue: next).int64Value
            collabBoardRevision &+= 1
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
        collabBoardRevision &+= 1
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

enum CollabFacet: String, CaseIterable {
    case active = "进行中", silent = "静默与来信", history = "全部记录", scheduled = "定时与会话"
}

extension IOSCollabItem {
    var needsAttention: Bool {
        !archived && historyOnly != true && (buckets.contains("running") || buckets.contains("pending") ||
            summaryFailed || missingAttachment || approvalStatus == "pending" || phase == "waiting_approval" ||
            (phase == "failed" && retryable))
    }

    func silentResult(actor: String) -> Bool {
        actor == owner && phase != "cancelled" && state != "orphaned" &&
            deliveryMode == .silent && !archived && historyOnly != true &&
            (["ready", "claimed", "prepared", "committed", "projected", "acked"].contains(state) ||
             (buckets.contains("sent") && buckets.contains("inbox")))
    }

    func showsUnread(actor: String) -> Bool { unread && silentResult(actor: actor) }

    func matches(_ facet: CollabFacet, actor: String) -> Bool {
        switch facet {
        case .active: needsAttention
        case .silent: silentResult(actor: actor)
        case .history: true
        case .scheduled: false
        }
    }

    static func preview(_ value: String?) -> String? {
        guard let value else { return nil }
        let line = value.prefix(1024).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty, !line.lowercased().hasPrefix("data:"),
              !line.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let text = String(line.prefix(160))
        if text.count >= 128 && text.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
            (48...57).contains($0) || [43, 47, 61, 95, 45].contains($0) }) { return nil }
        return text
    }

    func peer(actor: String, peers: [IOSPairedDeviceCapabilitiesSnapshot]) -> String {
        let id = actor == owner ? executor : owner
        guard let id, !id.isEmpty, id != actor else { return "其他设备" }
        if id == "cloud" { return "云端" }
        let label = peers.first { $0.deviceId == id }?.deviceName ?? historyLabel ?? (id == "mac" ? "Mac" : "")
        guard !label.isEmpty, label != peers.first(where: { $0.deviceId == actor })?.deviceName else {
            return "其他设备"
        }
        return label
    }

    func headline(peer: String) -> String {
        if prunedAtMs == nil, let text = Self.preview(requestPreview) ?? Self.preview(resultPreview) { return text }
        return "与\(peer)的协作"
    }

    func subtitle(peer: String, actor: String) -> String {
        let role = actor == owner ? "\(peer)处理" : "帮\(peer)处理"
        return "\(role) · \(statusTitle)"
    }

    enum Day: String, CaseIterable { case today = "今天", yesterday = "昨天", older = "更早" }
    func dateLabel(now: Date, calendar: Calendar = .current) -> (Day, String) {
        guard createdAtMs > 0 else { return (.older, "") }
        let date = Date(timeIntervalSince1970: Double(createdAtMs) / 1000)
        let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        if calendar.isDate(date, inSameDayAs: now) {
            let minutes = Int(max(0, now.timeIntervalSince(date)) / 60)
            if minutes == 0 { return (.today, "刚刚") }
            if minutes < 60 { return (.today, "\(minutes)分钟前") }
            return (.today, String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0))
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) { return (.yesterday, "昨天") }
        return (.older, String(format: "%02d-%02d", parts.month ?? 0, parts.day ?? 0))
    }
}

extension MacGatewayStore {
    var activeBoardSlots: [MacGatewayStore] {
        ([self] + (macSlot.map { [$0] } ?? [])).filter { slot in
            slot.connection != nil && (slot.boardItems.contains { $0.column == .running || $0.column == .needsYou }
                || slot.hasActiveCloudTasks)
        }
    }

    // Pre-upgrade imports recorded the owner as executor and used the import time.
    // Recover display metadata from the exact projected message, without rewriting its binding.
    func restoreCollabDisplay(_ rows: inout [IOSCollabItem], store: IOSConversationStore) async throws {
        let candidates = rows.indices.filter { rows[$0].visibleMessageId != nil && rows[$0].prunedAtMs == nil &&
            (rows[$0].historyOnly == true || rows[$0].executor == rows[$0].owner) }
        let byConversation = Dictionary(grouping: candidates) { rows[$0].origin.conversationId }
        for (conversation, indices) in byConversation {
            guard let id = KotlinUuid.companion.parseOrNull(uuidString: conversation) else { continue }
            let ids = indices.compactMap { rows[$0].visibleMessageId }
            try Task.checkCancellation()
            guard let nodes = try? await store.storage.fetchNodesByMessageId(id: id, messageIds: ids) else { continue }
            var messages: [String: UIMessage] = [:]
            for node in nodes {
                if let message = node.second?.currentMessage { messages[message.id.toHexDashString()] = message }
            }
            for index in indices {
                var row = rows[index]
                guard let message = messages[row.visibleMessageId ?? ""] else { continue }
                let card = ChatCrossDeviceCardMetadata.card(for: message)
                guard let key = ChatCrossDeviceAttributionMetadata.dedupeKey(for: message) ?? card?.cardId,
                      IOSCollabItem.taskKey(key) == row.taskId else { continue }
                row.executor = IOSCollabItem.historySource(key: key, card: card, actor: row.owner)
                row.historyLabel = ChatCrossDeviceAttributionMetadata.sourceLabel(for: message) ?? card?.sourceDeviceName
                row.createdAtMs = IOSCollabItem.historyTime(message, card: card)
                row.requestPreview = row.requestPreview ?? IOSCollabItem.preview(card?.title)
                let result = card.map { $0.payload.detailText ?? $0.payload.summary ?? "" } ?? message.toText()
                row.resultPreview = row.resultPreview ?? IOSCollabItem.preview(result)
                rows[index] = row
            }
        }
        // Before event timestamps were forwarded, legacy Cloud deliveries were dated at launch.
        guard rows.contains(where: { $0.executor == "cloud" && $0.deliveryId.hasPrefix("local:cloud:") }) else { return }
        let events = Dictionary(grouping: cloudDialogueEvents.filter { $0.kind == .taskResult && $0.createdAtMs != nil },
                                by: { $0.workItemId })
        for index in rows.indices where rows[index].executor == "cloud" {
            let row = rows[index]
            guard row.owner == connection?.deviceId, row.deliveryId == "local:cloud:\(row.taskId)",
                  let event = events[row.taskId]?.last(where: {
                      $0.conversationId?.lowercased() == row.origin.conversationId.lowercased() &&
                      ($0.deliveryId == nil || $0.deliveryId == row.deliveryId) &&
                      (!$0.privateAudienceOnly || $0.audienceOwnerId == row.owner)
                  }), let time = event.createdAtMs else { continue }
            rows[index].createdAtMs = time
        }
    }
}

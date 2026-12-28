import Foundation

enum DesktopCollabMode: String, CaseIterable, Codable, Sendable {
    case raw, summary, silent
    static let key = "desktop.collab.deliveryMode"
    static let retentionKey = "desktop.collab.bodyDays"
    var title: String {
        switch self { case .raw: "原文直达"; case .summary: "汇总回复"; case .silent: "静默交付" }
    }

    func negotiated(server: Set<String>, peer: Set<String>) -> Self {
        guard self != .raw else { return .raw }
        let required: Set = [DesktopCollabDelivery.feature, self == .summary ? "summary" : "collab_center_v1"]
        return required.isSubset(of: server.intersection(peer)) ? self : .raw
    }
}

enum DesktopCollabBucket: String, Codable, CaseIterable, Sendable {
    case inbox, sent, running, pending, archive
    var title: String {
        switch self {
        case .inbox: "收件箱"
        case .sent: "已发送"
        case .running: "执行中"
        case .pending: "待处理"
        case .archive: "历史归档"
        }
    }
}

struct DesktopCollabBranch: Decodable, Sendable {
    var workItemId: String?
    var callId: String?
    var roundtripId: String?
    var sourceDeviceId: String?
    var executor: String?
    var request: CrossDeviceJSONValue?
    var timeline: [CrossDeviceJSONValue]
    var approvalStatus: String?
    var result: CrossDeviceJSONValue?
    var attachmentRefs: [String]?
    var errorCode: String?
}

extension CrossDeviceJSONValue {
    var collabText: String {
        switch self {
        case .null: return ""
        case .string(let text): return text
        case .object(let fields):
            if case .array(let messages) = fields["messages"] {
                let lines = messages.compactMap { $0.objectValue?["text"]?.stringValue }
                if !lines.isEmpty { return lines.joined(separator: "\n\n") }
            }
            for key in ["result", "detailText", "reply", "answer", "text", "body", "content", "output", "message", "summary", "title"] {
                guard let value = fields[key] else { continue }
                let text = value.collabText
                if !text.isEmpty { return text }
            }
        default: break
        }
        return (try? DesktopJSON.encode(self)) ?? ""
    }
}

struct DesktopCollabItem: Decodable, Sendable {
    let realm: String
    let taskId: String
    let deliveryId: String
    let resultVersion: Int32
    let deliveryMode: DesktopCollabMode
    let owner: String
    var executor: String?
    var origin: DesktopCollabDelivery.Origin
    var state: String
    var phase: String
    var updatedAtMs: Int64
    var createdAtMs: Int64
    var unread: Bool
    var buckets: Set<DesktopCollabBucket>
    var participantId: String?
    var archivedAtMs: Int64?
    var lastViewedAtMs: Int64?
    var prunedAtMs: Int64?
    var approvalStatus: String?
    var summaryFailed: Bool?
    var retryable: Bool?
    var missingAttachment: Bool?
    var aliasConflict: Bool?
    var historyOnly: Bool?
    var cursor: Int64?
    var branches: [DesktopCollabBranch]?

    func matches(_ other: Self) -> Bool {
        realm == other.realm && taskId == other.taskId && deliveryId == other.deliveryId &&
            resultVersion == other.resultVersion && owner == other.owner && deliveryMode == other.deliveryMode
    }

    func matches(_ row: DesktopCollabDelivery) -> Bool {
        realm == row.realm && taskId == row.taskId && deliveryId == row.deliveryId &&
            resultVersion == row.resultVersion && deliveryMode.rawValue == row.deliveryMode &&
            owner == row.owner && executor == row.executor && origin == row.origin && aliasConflict != true
    }

    func merging(local: Self) -> Self {
        guard matches(local) else {
            if resultVersion > local.resultVersion && !local.buckets.contains(.pending) { return self }
            var conflict = local
            conflict.aliasConflict = true
            if !conflict.buckets.contains(.archive) { conflict.buckets.insert(.pending) }
            return conflict
        }
        var value = self
        if local.buckets.contains(.pending) && !buckets.contains(.archive) { value.buckets.insert(.pending) }
        let executorMirror = local.participantId != nil && local.participantId == local.executor && local.participantId != owner
        if executorMirror || local.state == "acked" || state == "acked" {
            if value.missingAttachment == true, value.summaryFailed != true, value.aliasConflict != true,
               value.phase != "failed", value.phase != "waiting_approval", value.approvalStatus != "pending",
               !local.buckets.contains(.pending) {
                value.buckets.remove(.pending)
            }
            value.missingAttachment = false
        } else if local.missingAttachment == true { value.missingAttachment = true }
        if local.aliasConflict == true { value.aliasConflict = true }
        if local.summaryFailed == true {
            value.summaryFailed = true
            value.retryable = local.retryable
            value.buckets.remove(.running)
        }
        if local.state == "orphaned" {
            value.state = local.state
            value.buckets.remove(.running)
            value.retryable = false
            if !value.buckets.contains(.archive) { value.buckets.insert(.pending) }
        }
        if local.historyOnly == true { value.historyOnly = true }
        if local.phase == "failed" || local.phase == "cancelled" { value.phase = local.phase }
        if value.phase == "cancelled" || value.phase == "failed" { value.buckets.remove(.running) }
        if local.approvalStatus == "pending" { value.approvalStatus = "pending" }
        if local.origin.anchorMessageId != nil { value.origin = local.origin }
        if value.branches?.isEmpty != false { value.branches = local.branches }
        return value
    }
}

enum DesktopCollabEntry: Identifiable {
    case task(DesktopCollabItem)
    case letter(DesktopExternalLetter)

    var id: String {
        switch self { case .task(let t): "task:" + t.taskId; case .letter(let l): "letter:" + l.id }
    }
    var date: Date? {
        switch self {
        case .task(let t): Date(timeIntervalSince1970: Double(t.updatedAtMs) / 1000)
        case .letter(let l): l.date
        }
    }
    var unread: Bool {
        switch self { case .task(let t): t.unread; case .letter(let l): !l.isRead }
    }
    var buckets: Set<DesktopCollabBucket> {
        switch self {
        case .task(let t): t.buckets
        case .letter(let l): l.archived ? [.archive] : l.pending ? [.inbox, .pending] : [.inbox]
        }
    }

    static func merge(local: [DesktopCollabItem], cloud: [DesktopCollabItem],
                      letters: [DesktopExternalLetter]) -> [Self] {
        var tasks = Dictionary(local.map { ($0.taskId, $0) }, uniquingKeysWith: { _, last in last })
        for remote in cloud {
            tasks[remote.taskId] = tasks[remote.taskId].map { remote.merging(local: $0) } ?? remote
        }
        return (tasks.values.map(Self.task) + letters.map(Self.letter)).sorted {
            if $0.date == $1.date { return $0.id < $1.id }
            return ($0.date ?? .distantPast) > ($1.date ?? .distantPast)
        }
    }
}

struct DesktopCollabPage: Decodable, Sendable {
    let items: [DesktopCollabItem]
    let hasMore: Bool
    var nextCursor: Int64?
    var streamKey: String?
}

struct DesktopCollabViewPatch: Encodable, Sendable {
    let taskId: String
    var unread: Bool?
    var archived: Bool?
}

extension DesktopCloudClient {
    func collabRequest<T: Decodable & Sendable>(_ path: String, body: Data? = nil) async throws -> T {
        let response = try await sendRawWithHeaders(body == nil ? "GET" : "POST", "/v2/cross-device/" + path,
            rawBody: body, headers: DesktopCollabDelivery.headers)
        if let error = Self.responseError(status: response.status, data: response.data) { throw error }
        return try decode(response.data)
    }

    func centerDetail(_ task: String) async throws -> DesktopCollabItem {
        guard let value = task.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { throw DesktopCloudError.invalidResponse }
        return try await collabRequest("tasks/detail?taskId=" + value)
    }
}

extension DesktopCloudSelfStore {
    func refreshCollabUnread() async {
        guard let actor = connection?.deviceId, let items = try? await collabStorage?.center(actor),
              connection?.deviceId == actor else { return }
        unreadCollabTasks = Set(items.filter { $0.unread && !$0.buckets.contains(.archive) }.map(\.taskId))
    }

    func updateCollabUnread(_ item: DesktopCollabItem) {
        if item.unread && !item.buckets.contains(.archive) { unreadCollabTasks.insert(item.taskId) }
        else { unreadCollabTasks.remove(item.taskId) }
    }

    func centerItems() async throws -> (local: [DesktopCollabItem], remote: [DesktopCollabItem]) {
        guard let actor = connection?.deviceId, let storage = collabStorage else { return ([], []) }
        let local = try await storage.center(actor)
        guard collabEnabled, let client, await client.supportsCollabCenter else { return (local, []) }
        var remote: [DesktopCollabItem] = []
        var after: Int64 = 0
        repeat {
            let page: DesktopCollabPage
            do { page = try await client.collabRequest("center?after=\(after)&limit=200") }
            catch { break }
            guard activeCloudClient === client, !Task.isCancelled else { throw CancellationError() }
            remote += page.items.filter { $0.realm == "cloud" && ($0.owner == actor || $0.executor == actor) }
            guard page.hasMore, let next = page.nextCursor, next > after else { break }
            after = next
        } while true
        return (local, remote)
    }

    func centerDetail(_ item: DesktopCollabItem) async throws -> DesktopCollabItem {
        guard let actor = connection?.deviceId, item.owner == actor || item.executor == actor
        else { throw DesktopCloudError.unauthorized }
        let local = try await collabStorage?.detail(actor, task: item.taskId, version: item.resultVersion)
        if item.cursor != nil, let client, let remote = try? await client.centerDetail(item.taskId),
           activeCloudClient === client, item.matches(remote) {
            return local.map { remote.merging(local: $0) } ?? remote
        }
        guard let local, item.matches(local) else { throw DesktopCloudError.invalidResponse }
        return local
    }

    func changeCenterView(_ item: DesktopCollabItem, unread: Bool? = nil, archived: Bool? = nil) async throws {
        guard let actor = connection?.deviceId, let storage = collabStorage, item.owner == actor || item.executor == actor
        else { throw DesktopCloudError.unauthorized }
        let patch = DesktopCollabViewPatch(taskId: item.taskId, unread: unread, archived: archived)
        if item.cursor != nil {
            guard let client else { throw DesktopCloudError.unauthorized }
            let result: DesktopCollabItem = try await client.collabRequest("tasks/view", body: JSONEncoder().encode(patch))
            guard activeCloudClient === client, item.matches(result) else { throw DesktopCloudError.invalidResponse }
        }
        guard connection?.deviceId == actor else { throw CancellationError() }
        if let updated = try await storage.changeView(actor, patch: patch), connection?.deviceId == actor {
            updateCollabUnread(updated)
        } else if item.cursor == nil { throw DesktopCloudError.invalidResponse }
    }

    /// Feed consumption is view-only. Owner results are settled exclusively by the outstanding delivery loop.
    func syncCollabCenter() async throws {
        guard !syncingCollabCenter, let actor = connection?.deviceId, let client, let storage = collabStorage else { return }
        syncingCollabCenter = true
        defer { syncingCollabCenter = false }
        let days = defaults.integer(forKey: DesktopCollabMode.retentionKey)
        let key = syncKey("collab.pruned")
        if Date().timeIntervalSince1970 - defaults.double(forKey: key) >= 86400 {
            try await storage.prune(bodyDays: [7, 30, 60].contains(days) ? Int32(days) : 30, expired: [])
            defaults.set(Date().timeIntervalSince1970, forKey: key)
        }
        guard collabEnabled, await client.supportsCollabCenter else { return }
        var after = try await storage.centerCursor(actor)
        repeat {
            let page: DesktopCollabPage = try await client.collabRequest("sync?streamKey=tasks&after=\(after)&limit=50")
            guard page.streamKey == "tasks", let next = page.nextCursor, next >= after,
                  next == (page.items.last?.cursor ?? after), activeCloudClient === client else { throw DesktopCloudError.invalidResponse }
            var previous = after
            for item in page.items {
                try Task.checkCancellation()
                guard let seq = item.cursor, seq > previous, item.realm == "cloud",
                      activeCloudClient === client, actor == item.owner || actor == item.executor else {
                    throw DesktopCloudError.invalidResponse
                }
                previous = seq
                if item.executor == actor, item.owner != actor, item.prunedAtMs == nil {
                    let detail = try await client.centerDetail(item.taskId)
                    guard activeCloudClient === client, item.matches(detail), detail.executor == actor else {
                        throw DesktopCloudError.invalidResponse
                    }
                    try await storage.consumeInbox(detail, actor: actor)
                }
                if let local = try await storage.view(actor, task: item.taskId), item.matches(local) {
                    if item.unread != local.unread || item.archivedAtMs != local.archivedAtMs {
                        _ = try await storage.changeView(actor, patch: .init(taskId: item.taskId,
                            unread: item.unread, archived: item.archivedAtMs != nil))
                    }
                    guard activeCloudClient === client else { throw CancellationError() }
                    updateCollabUnread(item)
                }
            }
            guard next > after, activeCloudClient === client else { return }
            struct Cursor: Codable { let streamKey: String; let cursor: Int64 }
            let saved: Cursor = try await client.collabRequest("sync/cursor",
                body: JSONEncoder().encode(Cursor(streamKey: "tasks", cursor: next)))
            guard saved.streamKey == "tasks", saved.cursor >= next, activeCloudClient === client else {
                throw DesktopCloudError.invalidResponse
            }
            try await storage.advanceCenterCursor(actor, to: next)
            after = next
            if !page.hasMore { break }
        } while !Task.isCancelled
    }
}

extension DesktopWorkspace {
    func openCollabCenter() {
        activeSurface = .externalInbox
        refreshExternalInbox()
    }

    /// Look up the exact rendered message before leaving the center, including cold history.
    func collabTarget(_ item: DesktopCollabItem) async -> DesktopTranscriptFocus? {
        guard let actor = cloudSelf?.connection?.deviceId, item.owner == actor,
              item.aliasConflict != true, item.state != "orphaned",
              let id = UUID(uuidString: item.origin.conversationId), !externalConversationIDs.contains(id),
              let ledger = item.origin.originLedgerId, let anchor = item.origin.anchorMessageId,
              let messageID = UUID(uuidString: anchor) else { return nil }
        await loadConversation(id)?.value
        while !Task.isCancelled, cloudSelf?.connection?.deviceId == actor,
              let conversation = conversations.first(where: { $0.id == id }) {
            if let message = conversation.messages.first(where: { $0.id == messageID }) {
                let ref = message.resolvedOrigin(in: id)
                guard !message.isHiddenFromTimeline, ref.originLedgerId == ledger,
                      UUID(uuidString: ref.conversationId) == id, UUID(uuidString: ref.eventId) == messageID else { return nil }
                return .init(conversationID: id, messageID: messageID)
            }
            guard hasOlderMessages(for: id), await loadOlderMessages(for: id) > 0 else { return nil }
        }
        return nil
    }

    func quoteCollabResult(_ result: String, delivery: String, branch: Int) -> Bool {
        guard let id = selectedID, selectedConversation != nil, !externalConversationIDs.contains(id),
              !result.isEmpty, pendingReplyDrafts[id] == nil else { return false }
        pendingReplyDrafts[id] = .init(conversationId: id.uuidString.lowercased(), originLedgerId: "collaboration:" + delivery,
            eventId: "branch:\(branch)", role: "assistant", preview: result)
        openChatSurface()
        return true
    }
}

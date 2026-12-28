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

// These are wire values from the original center API, not navigation tabs.
enum DesktopCollabBucket: String, Codable, Sendable {
    case inbox, sent, running, pending, archive
}

enum DesktopCollabFilter: String, CaseIterable {
    case active = "进行中 / 待处理"
    case mail = "静默与来信"
    case all = "全部记录"
}

enum DesktopCollabDay: String, CaseIterable {
    case today = "今天"
    case yesterday = "昨天"
    case earlier = "更早"

    init(_ date: Date?, now: Date, calendar: Calendar = .current) {
        guard let date else { self = .earlier; return }
        if calendar.isDate(date, inSameDayAs: now) { self = .today }
        else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
                calendar.isDate(date, inSameDayAs: yesterday) { self = .yesterday }
        else { self = .earlier }
    }

    static func timestamp(_ date: Date?, now: Date, calendar: Calendar = .current) -> String {
        guard let date else { return "" }
        switch Self(date, now: now, calendar: calendar) {
        case .today:
            let minutes = Int(now.timeIntervalSince(date) / 60)
            if minutes < 1 { return "刚刚" }
            if minutes < 60 { return "\(minutes) 分钟前" }
            return String(format: "%02d:%02d", calendar.component(.hour, from: date), calendar.component(.minute, from: date))
        case .yesterday: return "昨天"
        case .earlier: return String(format: "%02d-%02d", calendar.component(.month, from: date), calendar.component(.day, from: date))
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

extension String {
    var nonblank: String? {
        let text = trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

extension CrossDeviceJSONValue {
    // Keep opaque references and unknown payloads out of user-facing summaries.
    var displayText: String? {
        switch self {
        case .string(let raw):
            guard let text = raw.nonblank, !["task:", "dialogue:", "relay:"].contains(where: text.hasPrefix) else { return nil }
            return text
        case .object(let fields):
            for key in ["pendingTask", "prompt", "instruction", "task", "query", "text", "messages", "result", "detailText",
                        "reply", "answer", "body", "content", "output", "message", "summary", "title"] {
                if let text = fields[key]?.displayText { return text }
            }
            return nil
        case .array(let values): return values.compactMap(\.displayText).joined(separator: "\n").nonblank
        default: return nil
        }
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

    var requestPreview: String?
    var resultPreview: String?

    var isArchived: Bool { archivedAtMs != nil || buckets.contains(.archive) }

    var needsAction: Bool {
        guard !isArchived, historyOnly != true, state != "orphaned", phase != "cancelled" else { return false }
        if aliasConflict == true { return true }
        return summaryFailed == true || missingAttachment == true || approvalStatus == "pending"
            || phase == "failed" || phase == "pending" || (phase == "waiting_approval" && approvalStatus == nil)
            || (buckets.contains(.pending) && phase != "completed")
    }

    var isRunning: Bool {
        !isArchived && historyOnly != true && state != "orphaned" && phase != "cancelled"
            && !needsAction && (buckets.contains(.running) || phase == "running" || phase == "queued")
            && !["acked", "projected", "committed"].contains(state)
    }

    var isSilentResult: Bool {
        participantId == owner && deliveryMode == .silent && !isArchived && historyOnly != true && !isRunning
            && state != "orphaned" && phase != "cancelled"
            && (phase == "completed" || ["committed", "projected", "acked"].contains(state))
    }

    var statusText: String {
        if aliasConflict == true { return "待核对来源" }
        if state == "orphaned" { return "原对话不可用" }
        if summaryFailed == true { return retryable == true ? "汇总失败 · 可重试" : "汇总失败" }
        if missingAttachment == true { return "附件待补齐" }
        if approvalStatus == "pending" || (phase == "waiting_approval" && approvalStatus == nil) { return "待审批" }
        if phase == "failed" { return retryable == true ? "待重试" : "执行失败" }
        if phase == "cancelled" { return "已取消" }
        if needsAction { return "待处理" }
        if isRunning { return "执行中" }
        return historyOnly == true ? "历史记录" : "已完成"
    }

    func roleText(local: String?, name: (String) -> String?) -> String {
        func label(_ id: String?) -> String {
            guard let id, !id.isEmpty, id != "legacy" else { return "其他设备" }
            if id == "cloud" { return "云端" }
            return name(id)?.nonblank ?? "其他设备"
        }
        if owner == (local ?? participantId) {
            if executor == owner || executor == "mac" { return "本机处理" }
            if executor == "cloud" { return "云端处理" }
            let device = label(executor)
            return device == "其他设备" ? "其他设备处理" : device + " 处理"
        }
        let device = label(owner)
        return "帮" + device + (device == "其他设备" || device == "云端" ? "处理" : " 处理")
    }

    var preview: String? {
        guard prunedAtMs == nil else { return nil }
        return requestPreview?.nonblank ?? resultPreview?.nonblank
            ?? branches?.lazy.compactMap { $0.request?.displayText }.first
            ?? branches?.lazy.compactMap { $0.result?.displayText }.first
    }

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
        if value.prunedAtMs == nil, local.prunedAtMs == nil {
            if value.requestPreview?.nonblank == nil { value.requestPreview = local.requestPreview }
            if value.resultPreview?.nonblank == nil { value.resultPreview = local.resultPreview }
        }
        if value.createdAtMs <= 0 { value.createdAtMs = local.createdAtMs }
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
        if value.prunedAtMs == nil, value.branches?.isEmpty != false { value.branches = local.branches }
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
        case .task(let item):
            let ms = item.createdAtMs > 0 ? item.createdAtMs : item.updatedAtMs
            return ms > 0 ? Date(timeIntervalSince1970: Double(ms) / 1000) : nil
        case .letter(let letter): return letter.date
        }
    }
    var unread: Bool {
        switch self { case .task(let t): t.isSilentResult && t.unread; case .letter(let l): !l.archived && !l.isRead }
    }

    func belongs(to filter: DesktopCollabFilter) -> Bool {
        switch (filter, self) {
        case (.all, _): true
        case (.active, .task(let item)): item.isRunning || item.needsAction
        case (.active, .letter(let letter)): letter.pending && !letter.archived
        case (.mail, .task(let item)): item.isSilentResult
        case (.mail, .letter(let letter)): !letter.archived
        }
    }
    var buckets: Set<DesktopCollabBucket> {
        switch self {
        case .task(let t): t.buckets
        case .letter(let l): l.archived ? [.archive] : l.pending ? [.inbox, .pending] : [.inbox]
        }
    }

    static func mergedTasks(local: [DesktopCollabItem], cloud: [DesktopCollabItem]) -> [DesktopCollabItem] {
        var tasks = Dictionary(local.map { ($0.taskId, $0) }, uniquingKeysWith: { _, last in last })
        for remote in cloud {
            tasks[remote.taskId] = tasks[remote.taskId].map { remote.merging(local: $0) } ?? remote
        }
        return Array(tasks.values)
    }

    static func merge(local: [DesktopCollabItem], cloud: [DesktopCollabItem],
                      letters: [DesktopExternalLetter]) -> [Self] {
        let tasks = cloud.isEmpty ? local : mergedTasks(local: local, cloud: cloud)
        return (tasks.map(Self.task) + letters.map(Self.letter)).sorted {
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
    func refreshCollabUnread(afterDeleting conversation: UUID? = nil) async {
        if conversation != nil && pendingCollabTasks.isEmpty && unreadCollabTasks.isEmpty { return }
        let expected = client
        guard let actor = connection?.deviceId, let items = try? await collabStorage?.center(actor),
              client === expected, connection?.deviceId == actor else { return }
        // Local hydration can finish after cloud sync. Only a complete list can replace the sets.
        for item in items {
            if let conversation {
                guard item.state == "orphaned", UUID(uuidString: item.origin.conversationId) == conversation else { continue }
            }
            updateCollabUnread(item)
        }
    }

    private func replaceCollabAttention(_ items: [DesktopCollabItem]) {
        unreadCollabTasks = Set(items.lazy.filter { $0.isSilentResult && $0.unread }.map(\.taskId))
        pendingCollabTasks = Set(items.lazy.filter(\.needsAction).map(\.taskId))
    }

    func updateCollabUnread(_ item: DesktopCollabItem) {
        if item.isSilentResult && item.unread { unreadCollabTasks.insert(item.taskId) }
        else { unreadCollabTasks.remove(item.taskId) }
        if item.needsAction { pendingCollabTasks.insert(item.taskId) }
        else { pendingCollabTasks.remove(item.taskId) }
    }

    func centerItems() async throws -> [DesktopCollabItem] {
        guard let actor = connection?.deviceId, let storage = collabStorage else { return [] }
        let expected = client
        let local = try await storage.center(actor)
        guard client === expected, connection?.deviceId == actor, !Task.isCancelled else { throw CancellationError() }
        guard collabEnabled, let client, await client.supportsCollabCenter else {
            guard self.client === expected, !Task.isCancelled else { throw CancellationError() }
            replaceCollabAttention(local)
            return local
        }
        var remote: [DesktopCollabItem] = []
        var after: Int64 = 0
        repeat {
            let page: DesktopCollabPage
            do { page = try await client.collabRequest("center?after=\(after)&limit=200") }
            catch { break }
            guard activeCloudClient === client, !Task.isCancelled else { throw CancellationError() }
            // Older servers omit participantId. Use the authenticated viewer for both roles.
            for var item in page.items where item.realm == "cloud" && (item.owner == actor || item.executor == actor) {
                item.participantId = actor
                remote.append(item)
            }
            guard page.hasMore, let next = page.nextCursor, next > after else { break }
            after = next
        } while true
        guard activeCloudClient === client, !Task.isCancelled else { throw CancellationError() }
        let items = DesktopCollabEntry.mergedTasks(local: local, cloud: remote)
        replaceCollabAttention(items)
        return items
    }

    func centerDetail(_ item: DesktopCollabItem) async throws -> DesktopCollabItem {
        guard let actor = connection?.deviceId, item.owner == actor || item.executor == actor
        else { throw DesktopCloudError.unauthorized }
        let expected = client
        let local = try await collabStorage?.detail(actor, task: item.taskId, version: item.resultVersion)
        guard activeCloudClient === expected, !Task.isCancelled else { throw CancellationError() }
        if item.cursor != nil, let client, var remote = try? await client.centerDetail(item.taskId),
           activeCloudClient === client, item.matches(remote) {
            remote.participantId = actor
            return local.map { remote.merging(local: $0) } ?? remote
        }
        guard activeCloudClient === expected, !Task.isCancelled else { throw CancellationError() }
        guard let local, item.matches(local) else { throw DesktopCloudError.invalidResponse }
        return local
    }

    func changeCenterView(_ item: DesktopCollabItem, unread: Bool? = nil, archived: Bool? = nil) async throws {
        guard let actor = connection?.deviceId, let storage = collabStorage, item.owner == actor || item.executor == actor
        else { throw DesktopCloudError.unauthorized }
        let patch = DesktopCollabViewPatch(taskId: item.taskId, unread: unread, archived: archived)
        var remote: DesktopCollabItem?
        if item.cursor != nil {
            guard let client else { throw DesktopCloudError.unauthorized }
            var result: DesktopCollabItem = try await client.collabRequest("tasks/view", body: JSONEncoder().encode(patch))
            guard activeCloudClient === client, item.matches(result) else { throw DesktopCloudError.invalidResponse }
            result.participantId = actor
            remote = result
        }
        guard connection?.deviceId == actor else { throw CancellationError() }
        let updated = try await storage.changeView(actor, patch: patch)
        guard connection?.deviceId == actor else { throw CancellationError() }
        if let updated { updateCollabUnread(remote?.merging(local: updated) ?? updated) }
        else if let remote { updateCollabUnread(remote) }
        else { throw DesktopCloudError.invalidResponse }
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
            for var item in page.items {
                try Task.checkCancellation()
                guard let seq = item.cursor, seq > previous, item.realm == "cloud",
                      activeCloudClient === client, actor == item.owner || actor == item.executor else {
                    throw DesktopCloudError.invalidResponse
                }
                previous = seq
                item.participantId = actor
                if item.executor == actor, item.owner != actor, item.prunedAtMs == nil {
                    let detail = try await client.centerDetail(item.taskId)
                    guard activeCloudClient === client, item.matches(detail), detail.executor == actor else {
                        throw DesktopCloudError.invalidResponse
                    }
                    try await storage.consumeInbox(detail, actor: actor)
                }
                let existing = try await storage.view(actor, task: item.taskId)
                guard activeCloudClient === client, !Task.isCancelled else { throw CancellationError() }
                if let local = existing, item.matches(local) {
                    if item.unread != local.unread || item.archivedAtMs != local.archivedAtMs {
                        _ = try await storage.changeView(actor, patch: .init(taskId: item.taskId,
                            unread: item.unread, archived: item.archivedAtMs != nil))
                    }
                    guard activeCloudClient === client, !Task.isCancelled else { throw CancellationError() }
                }
                updateCollabUnread(existing.map { item.merging(local: $0) } ?? item)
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
        activeSurface = .personalTasks
        taskSection = .crossDevice
        collabFilter = .active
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

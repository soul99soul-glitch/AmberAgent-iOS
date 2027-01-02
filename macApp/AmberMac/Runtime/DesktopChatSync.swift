import CryptoKit
import Foundation

enum DesktopSyncText {
    static func bounded(_ text: String, units: Int) -> String {
        let prefix = text.utf16.prefix(units)
        return String(decoding: prefix.last.map { (0xD800...0xDBFF).contains($0) } == true ? prefix.dropLast() : prefix, as: UTF16.self)
    }

    static func containsMedia(_ text: String) -> Bool {
        if text.localizedCaseInsensitiveContains(";base64,") { return true }
        // Also cover pasted, unwrapped base64 without a data URL.
        return text.split(whereSeparator: { $0.isWhitespace }).contains { token in
            token.utf8.count >= 256 && token.utf8.count.isMultiple(of: 4) && Data(base64Encoded: String(token)) != nil
        }
    }

    static func device(_ value: String?) -> String {
        let clean = (value ?? "").filter { !$0.isNewline && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) && !"[]<>".contains($0) }
            .trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty, !containsMedia(clean) else { return "设备" }
        return bounded(DesktopHistoryRedaction.redact(IOSCredentialRedactor.redactCredentials(clean)), units: 48)
    }

    static func validBot(_ id: String) -> Bool {
        !id.isEmpty && id.utf16.count <= 128 && id.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) }
            && DesktopHistoryRedaction.redact(id) == id && IOSCredentialRedactor.redactCredentials(id) == id
    }
}

extension Array where Element == DesktopMessage {
    /// Older Mac builds marked only the inbound user anchor. Keep its unmarked assistant
    /// output out of backfill, including multi-bubble turns, until the next user input.
    var ordinaryChat: [DesktopMessage] {
        var execution = false
        return filter { message in
            if message.role == .user, message.remoteResultID?.hasPrefix("chat.sync:") != true {
                execution = message.remoteResultID?.hasPrefix("roundtrip:in:") == true || message.botRelay != nil
            }
            return !execution && message.ordinaryChatKind != nil
        }
    }
}

struct DesktopChatSyncMessage: Codable, Sendable {
    var clientMessageId: String
    var conversationKey: String
    var botId: String?
    var role: String
    var text: String
    var attachmentPlaceholders: [String]
    var createdAtMs: Int64
    var toolSummary: String?
    var originDeviceId: String?
    var originDeviceName: String?
    var seq: Int64?
    var scope: String?
    var messageKind: String?

    static func stableID(_ key: String) -> UUID {
        SHA256.hash(data: Data(key.utf8)).withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    static func upload(_ message: DesktopMessage, botID: String?, name: String) -> Self? {
        guard botID.map(DesktopSyncText.validBot) ?? true, let kind = message.ordinaryChatKind,
              let date = message.effectiveCreatedAt, (0.001...253_402_214_400).contains(date.timeIntervalSince1970) else { return nil }
        // Voice can precede a quote or another tool in the same batch, while
        // ordinary display text is only taken from the post-tool suffix.
        let voices = message.role == .assistant && message.canonicalJSON?.contains("voice_message") == true
            ? message.orderedContentParts.compactMap { $0.audio?.voice } : []
        var placeholders: [String] = []
        func append(_ kind: String, _ count: Int) {
            placeholders += Array(repeating: "[\(kind) · 仅存于 Mac]", count: min(max(0, count), 8 - placeholders.count))
        }
        append("图片", message.images.count + message.tools.reduce(0) { $0 + $1.images.count })
        append("音频", message.audios.count - voices.count)
        append("视频", message.videos.count)
        append("文件", message.unsupportedPartCount)
        var body = message.text
        if !message.parts.isEmpty {
            let start = message.parts.lastIndex { $0.kind == .tool }.map { $0 + 1 } ?? 0
            body = message.parts[start...].compactMap { part -> String? in
                guard part.kind == .text, let text = part.text else { return nil }
                // The KMP bridge encodes each imported document as a separate text part.
                if message.role == .user && ((text.hasPrefix("\n\n--- ") && text.hasSuffix("\n---\n"))
                    || text.hasPrefix("\n\n[原始文件：")) {
                    append("文件", 1)
                    return nil
                }
                return text
            }.joined()
        }
        if message.role == .assistant { body = stripAssistantBubbleSplitMarkers(text: body) }
        for voice in voices {
            if body == voice.transcript { body = "" }
            body += (body.isEmpty ? "" : "\n") + voice.historyPart.text
        }
        body = body.replacingOccurrences(of: "\0", with: "")
        if DesktopSyncText.containsMedia(body) { body = ""; append("附件", 1) }
        body = DesktopHistoryRedaction.redact(IOSCredentialRedactor.redactCredentials(body))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty || !placeholders.isEmpty else { return nil }
        let summary = message.tools.isEmpty ? nil : "使用了 \(message.tools.count) 次工具"
        return Self(clientMessageId: message.id.uuidString.lowercased(), conversationKey: botID.map { "bot:\($0)" } ?? "primary",
                    botId: botID, role: message.role.rawValue, text: DesktopSyncText.bounded(body, units: 32768),
                    attachmentPlaceholders: placeholders, createdAtMs: Int64(date.timeIntervalSince1970 * 1000),
                    toolSummary: summary, originDeviceName: DesktopSyncText.device(name), scope: "chat", messageKind: kind)
    }

    @MainActor func incoming(local: String) throws -> DesktopMessage? {
        guard (scope == nil && messageKind == nil) ||
                (scope == "chat" && messageKind == (role == "user" ? "user_direct" : "final")) else { return nil }
        guard let origin = originDeviceId, !origin.isEmpty, !clientMessageId.isEmpty,
              role == "user" || role == "assistant", (1...253_402_214_400_000).contains(createdAtMs),
              botId.map(DesktopSyncText.validBot) ?? true,
              conversationKey == (botId.map { "bot:\($0)" } ?? "primary") else { throw DesktopCloudError.invalidResponse }
        guard origin != local else { return nil }
        let key = "chat.sync:\(origin.utf8.count):\(origin):\(clientMessageId)"
        let body = ([text] + attachmentPlaceholders.prefix(8).map { DesktopSyncText.bounded($0, units: 120) }
                    + [DesktopSyncText.bounded(toolSummary ?? "", units: 240)]).filter { !$0.isEmpty }.joined(separator: "\n")
        let date = Date(timeIntervalSince1970: Double(createdAtMs) / 1000)
        var message = DesktopMessage(id: Self.stableID(key), role: role == "user" ? .user : .assistant,
                                     text: body, parts: [.text(body)], createdAt: date)
        try message.markSynced(key: key, source: DesktopSyncText.device(originDeviceName), date: date)
        return message
    }
}

struct DesktopChatPage: Decodable, Sendable {
    let items: [DesktopChatSyncMessage]
    let nextSeq, latestSeq: Int64
    let hasMore: Bool
}

private struct ChatReceipt: Decodable, Sendable {
    struct Result: Decodable, Sendable { let clientMessageId, status: String }
    let results: [Result]
}

private extension DesktopCloudClient {
    func chatPage(after cursor: Int64, limit: Int = 200) async throws -> DesktopChatPage {
        try decode(await send("GET", "/v2/sync/messages?afterSeq=\(cursor)&limit=\(limit)"))
    }

    func sendChat(_ body: Data) async throws -> ChatReceipt {
        try decode(await send("POST", "/v2/sync/messages", rawBody: body))
    }
}

@MainActor final class DesktopChatSync {
    weak var workspace: DesktopWorkspace?
    private(set) var worker: Task<Void, Never>?
    private var generation = 0
    private var requested = false
    private(set) var needsRetry = false

    func stop() {
        generation += 1
        worker?.cancel()
        worker = nil
        requested = false
        needsRetry = false
    }

    private var acceptedSeq: Int64 = 0

    func acceptedChatVersions(for store: DesktopCloudSelfStore) -> [String: String] {
        guard store.connection != nil, store.cloudChatSyncEnabled else { return [:] }
        let raw = store.defaults.dictionary(forKey: store.syncKey("chat.accepted")) as? [String: String] ?? [:]
        var versions = [String: String]()
        versions.reserveCapacity(raw.count)
        for (k, v) in raw {
            if let colon = v.firstIndex(of: ":") {
                versions[k] = String(v[v.index(after: colon)...])
            } else {
                versions[k] = v
            }
        }
        return versions
    }

    func recordAccepted(_ entries: [(clientMessageId: String, text: String)], for store: DesktopCloudSelfStore,
                        nowMs: Int64? = nil) {
        guard store.connection != nil, !entries.isEmpty else { return }
        let key = store.syncKey("chat.accepted")
        var accepted = store.defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        let baseMs = nowMs ?? Int64((Date().timeIntervalSince1970 * 1000).rounded())
        for item in entries {
            acceptedSeq += 1
            let stamp = max(baseMs, acceptedSeq)
            accepted[item.clientMessageId.lowercased()] = "\(stamp):\(AutonomousSource.digest(item.text))"
        }
        if accepted.count > 2000 {
            let overflow = accepted.count - 2000
            let oldest = accepted.sorted { lhs, rhs in
                let lt = lhs.value.firstIndex(of: ":").flatMap { Int64(lhs.value[..<$0]) } ?? 0
                let rt = rhs.value.firstIndex(of: ":").flatMap { Int64(rhs.value[..<$0]) } ?? 0
                if lt != rt { return lt < rt }
                return lhs.key < rhs.key
            }
            for item in oldest.prefix(overflow) { accepted.removeValue(forKey: item.key) }
        }
        store.defaults.set(accepted, forKey: key)
    }

    func recordRejected(_ clientMessageIDs: [String], for store: DesktopCloudSelfStore) {
        guard store.connection != nil, !clientMessageIDs.isEmpty else { return }
        let key = store.syncKey("chat.accepted")
        guard var accepted = store.defaults.dictionary(forKey: key) as? [String: String], !accepted.isEmpty else { return }
        for id in clientMessageIDs { accepted.removeValue(forKey: id.lowercased()) }
        store.defaults.set(accepted, forKey: key)
    }

    func schedule(_ store: DesktopCloudSelfStore) {
        guard store.cloudChatSyncEnabled, workspace != nil, store.client != nil else { return }
        requested = true
        guard worker == nil else { return }
        let epoch = generation
        worker = Task { [weak store] in
            defer { if generation == epoch { worker = nil } }
            while requested, let store, generation == epoch, !Task.isCancelled {
                requested = false
                await sync(store)
            }
        }
    }

    // Queue only durable references. No prompt text or attachments in preferences.
    func enqueue(_ messages: [DesktopMessage], owner: UUID, store: DesktopCloudSelfStore) {
        guard store.cloudChatSyncEnabled, let workspace, workspace.chatTargets[owner] != nil else { return }
        guard !messages.isEmpty else { return }
        let key = store.syncKey("chat.pending")
        var pending = store.defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        for message in messages.ordinaryChat {
            pending[message.id.uuidString.lowercased()] = owner.uuidString
        }
        store.defaults.set(pending, forKey: key)
        schedule(store)
    }

    static func batch(_ rows: ArraySlice<DesktopChatSyncMessage>) throws -> (Data, Int) {
        var count = min(50, rows.count)
        while count > 0 {
            let body = try JSONEncoder().encode(["messages": Array(rows.prefix(count))])
            if body.count <= 256 * 1024 { return (body, count) }
            count /= 2
        }
        throw DesktopCloudError.invalidResponse
    }

    private func sync(_ store: DesktopCloudSelfStore) async {
        guard let workspace, let connection = store.connection, let client = store.client else { return }
        let epoch = generation
        needsRetry = true
        let defaults = store.defaults
        let pendingKey = store.syncKey("chat.pending")
        let cursorKey = store.syncKey("chat.cursor")
        let backfillKey = store.syncKey("chat.backfilled")
        let acceptedKey = store.syncKey("chat.accepted")
        let acceptedReconciledKey = store.syncKey("chat.acceptedReconciled")
        let cutoff = Int64(Date().addingTimeInterval(-7 * 86400).timeIntervalSince1970 * 1000)
        func check() throws {
            guard !Task.isCancelled, generation == epoch, store.cloudChatSyncEnabled, store.client === client,
                  store.connection == connection, !workspace.isTerminating, !workspace.isManagingBackup,
                  !workspace.isStorageReadOnlyLegacyFallback, workspace.specialistBots.loadFailure == nil
            else { throw CancellationError() }
        }
        do {
            await workspace.waitUntilLoaded()
            await workspace.persistence?.value
            await workspace.scheduler?.waitUntilLoaded()
            try check()
            // Capture the inbound window before our own backfill can move the server tail.
            let initialKey = store.syncKey("chat.initialLatest")
            var cursor = Int64(defaults.integer(forKey: cursorKey))
            var initialLatest: Int64?
            if defaults.object(forKey: cursorKey) == nil {
                if defaults.object(forKey: initialKey) == nil {
                    let probe = try await client.chatPage(after: 0, limit: 1)
                    try check()
                    guard probe.latestSeq >= 0 else { throw DesktopCloudError.invalidResponse }
                    defaults.set(probe.latestSeq, forKey: initialKey)
                }
                let latest = Int64(defaults.integer(forKey: initialKey))
                initialLatest = latest
                cursor = max(0, latest - 200)
            }
            let targets = workspace.chatTargets
            let pending = defaults.dictionary(forKey: pendingKey) as? [String: String] ?? [:]
            let backfill = !defaults.bool(forKey: backfillKey)
            let needsLegacyAcceptedReconcile = !backfill && defaults.object(forKey: acceptedKey) == nil && !defaults.bool(forKey: acceptedReconciledKey)
            var history: [DesktopChatSyncMessage] = []
            var outgoing: [DesktopChatSyncMessage] = []
            let liveOwners = Set(workspace.summaries.map(\.id)).union(workspace.conversations.map(\.id))
            var cleared = Set(pending.compactMap { id, owner -> String? in
                guard let uuid = UUID(uuidString: owner) else { return id }
                return targets[uuid] == nil && !liveOwners.contains(uuid) ? id : nil
            })
            // A partial first push would upload the same history again every time a busy target wakes.
            let deferred = backfill && targets.keys.contains { workspace.chatSyncBusy($0) }
            if deferred { return }
            for (owner, key) in targets {
                let ids = Set(pending.filter { $0.value == owner.uuidString }.keys)
                guard backfill || !ids.isEmpty else { continue }
                let current = workspace.conversations.first { $0.id == owner }
                let value: DesktopConversation?
                if let current, !workspace.hasOlderMessages(for: owner) ||
                    (!backfill && ids.isSubset(of: Set(current.messages.map { $0.id.uuidString.lowercased() }))) {
                    value = current
                } else if backfill && ids.isEmpty {
                    value = try await workspace.storage.loadHotWindow(owner, minTail: 200, hardCap: 400)?.conversation
                } else {
                    value = try await workspace.storage.load(owner)
                }
                try check()
                guard workspace.chatTargets[owner] == key, !backfill || !workspace.chatSyncBusy(owner) else { return }
                guard let value else { continue }
                let bot = key == "primary" ? nil : String(key.dropFirst(4))
                var count = 0
                for message in value.messages.ordinaryChat.reversed() {
                    let id = message.id.uuidString.lowercased()
                    let queued = ids.contains(id)
                    let recent = backfill && count < 200 && (message.effectiveCreatedAt?.timeIntervalSince1970 ?? 0) * 1000 >= Double(cutoff)
                    guard queued || recent else { continue }
                    if queued { cleared.insert(id) }
                    guard let row = DesktopChatSyncMessage.upload(message, botID: bot, name: DesktopCloudSelfStore.deviceName) else { continue }
                    if queued { outgoing.append(row) }
                    if recent { history.append(row); count += 1 }
                    if (!backfill || count == 200) && ids.isSubset(of: cleared) { break }
                }
                // A partial window is used only if it covers every queued ID. Missing IDs
                // after a full scan belong to deleted messages or superseded branches.
                cleared.formUnion(ids)
            }
            var seen = Set<String>()
            let recent = history.reversed().sorted { $0.createdAtMs < $1.createdAtMs }.suffix(200)
            var rows = (Array(recent) + outgoing.reversed()).filter { seen.insert($0.clientMessageId).inserted }
                .sorted { $0.createdAtMs < $1.createdAtMs }[...]
            while !rows.isEmpty {
                try check()
                guard targets == workspace.chatTargets else { throw CancellationError() }
                let (body, count) = try Self.batch(rows)
                let receipt = try await client.sendChat(body)
                try check()
                guard receipt.results.count == count, zip(rows.prefix(count), receipt.results).allSatisfy({
                    $0.clientMessageId == $1.clientMessageId && ["accepted","deduplicated","rejected"].contains($1.status)
                }) else { throw DesktopCloudError.invalidResponse }
                if receipt.results.contains(where: { $0.status == "rejected" }) {
                    store.notice = .init(text: "部分消息未被云端接收，原消息仍保留在本机。", isError: true)
                }
                let acceptedBatch = zip(rows.prefix(count), receipt.results).compactMap { row, res -> (String, String)? in
                    ["accepted", "deduplicated"].contains(res.status) ? (row.clientMessageId, row.text) : nil
                }
                let rejectedBatch = zip(rows.prefix(count), receipt.results).compactMap { row, res -> String? in
                    res.status == "rejected" ? row.clientMessageId : nil
                }
                recordAccepted(acceptedBatch, for: store)
                recordRejected(rejectedBatch, for: store)
                store.recordDeliveryActivity("sync_export", count: receipt.results.count { $0.status == "accepted" })
                rows = rows.dropFirst(count)
            }
            try check()
            var remaining = defaults.dictionary(forKey: pendingKey) as? [String: String] ?? [:]
            for id in cleared where remaining[id] == pending[id] { remaining[id] = nil }
            defaults.set(remaining, forKey: pendingKey)
            if backfill {
                defaults.set(true, forKey: backfillKey)
                defaults.set(true, forKey: acceptedReconciledKey)
            }

            var earliestPulledSeq: Int64?
            while true {
                try check()
                let page = try await client.chatPage(after: cursor)
                try check()
                guard page.latestSeq >= 0 else { throw DesktopCloudError.invalidResponse }
                if cursor > page.latestSeq {
                    initialLatest = page.latestSeq
                    cursor = max(0, page.latestSeq - 200)
                    continue
                }
                if earliestPulledSeq == nil || cursor < earliestPulledSeq! {
                    earliestPulledSeq = cursor
                }
                guard page.items.count <= 200, page.nextSeq >= cursor, page.nextSeq <= page.latestSeq,
                      !page.hasMore || page.nextSeq > cursor else {
                    throw DesktopCloudError.invalidResponse
                }
                let ownAccepted = page.items.compactMap { row -> (String, String)? in
                    guard row.originDeviceId == connection.deviceId, !row.clientMessageId.isEmpty else { return nil }
                    return (row.clientMessageId, row.text)
                }
                if !ownAccepted.isEmpty {
                    recordAccepted(ownAccepted, for: store)
                }
                let items = page.items.filter { row in
                    guard let initialLatest, (row.seq ?? 0) <= initialLatest else { return true }
                    return row.createdAtMs >= cutoff && (row.seq ?? 0) > initialLatest - 200
                }
                for (key, group) in Dictionary(grouping: items, by: \.conversationKey) {
                    var liveIDs = Set<UUID>()
                    let additions = try group.compactMap { row -> DesktopMessage? in
                        let incoming = try row.incoming(local: connection.deviceId)
                        if let incoming, (row.seq ?? 0) > (initialLatest ?? cursor) { liveIDs.insert(incoming.id) }
                        return incoming
                    }
                    guard !additions.isEmpty else { continue }
                    try check()
                    guard try await workspace.mergeChat(additions, key: key, liveIDs: liveIDs, check: check) else { return }
                }
                try check()
                cursor = page.nextSeq
                defaults.set(cursor, forKey: cursorKey)
                defaults.removeObject(forKey: initialKey)
                if !page.hasMore {
                    // Legacy upgrade one-shot read-only reconciliation: populate chat.accepted for recent
                    // server-confirmed own messages without re-uploading history via POST.
                    if needsLegacyAcceptedReconcile {
                        let reconcileStart = max(0, cursor - 200)
                        if cursor > 0 && (earliestPulledSeq ?? cursor) > reconcileStart {
                            let recentPage = try await client.chatPage(after: reconcileStart, limit: 200)
                            try check()
                            let confirmed = recentPage.items.compactMap { row -> (String, String)? in
                                guard row.originDeviceId == connection.deviceId, !row.clientMessageId.isEmpty else { return nil }
                                return (row.clientMessageId, row.text)
                            }
                            if !confirmed.isEmpty {
                                recordAccepted(confirmed, for: store)
                            }
                        }
                        defaults.set(true, forKey: acceptedReconciledKey)
                    }
                    needsRetry = false
                    break
                }
            }
        } catch is CancellationError {
        } catch {
            guard epoch == generation, store.client === client else { return }
            if !store.handleWave2Error(error, for: client) {
                store.notice = .init(text: "对话同步未完成，下次连接时重试。", isError: true)
            }
        }
    }
}

extension DesktopWorkspace {
    var chatTargets: [UUID: String] {
        var targets: [UUID: String] = [:]
        for bot in specialistBots.bots { targets[bot.conversationID] = "bot:" + bot.id }
        if let main = resolvedMainConversationID { targets[main] = "primary" }
        return targets
    }

    func chatSyncBusy(_ id: UUID) -> Bool {
        isConversationGenerating(id) || hasBackgroundWriter(id) || mutatingBranchConversationIDs.contains(id)
            || (imageGeneration.isRunning && imageGeneration.ownerID == id)
            || isLoadingOlderMessages(for: id) || loadingConversationIDs.contains(id)
            || pendingConversationWrites[id] != nil || unsavedConversationIDs.contains(id)
            || agentTasks.records.contains { $0.conversationID == id && $0.status == .waiting }
    }

    static func mergedChat(_ local: [DesktopMessage], additions: [DesktopMessage]) -> [DesktopMessage] {
        var ids = Set(local.map(\.id))
        for row in local { ids.formUnion(row.variantIDs) }
        let incoming = additions.filter { ids.insert($0.id).inserted }.sorted { ($0.effectiveCreatedAt ?? .distantPast) < ($1.effectiveCreatedAt ?? .distantPast) }
        var result: [DesktopMessage] = []
        var i = 0
        var inToolTurn = false
        for row in local {
            if row.role != .assistant { inToolTurn = false }
            while !inToolTurn, i < incoming.count, (incoming[i].effectiveCreatedAt ?? .distantPast) < (row.effectiveCreatedAt ?? .distantPast) {
                result.append(incoming[i])
                i += 1
            }
            result.append(row)
            if !row.tools.isEmpty { inToolTurn = true }
        }
        return result + incoming[i...]
    }

    func mergeChat(_ messages: [DesktopMessage], key: String, liveIDs: Set<UUID> = [], check: () throws -> Void) async throws -> Bool {
        let owner: UUID
        if key == "primary" {
            if let main = resolvedMainConversationID { owner = main }
            else {
                let main = DesktopConversation()
                insertLoadedConversation(main, atFront: true)
                primaryConversationID = main.id
                if selectedID == nil { selectedID = main.id }
                owner = main.id
            }
        } else {
            let botID = String(key.dropFirst(4))
            guard let bot = try specialistBots.syncedBot(id: botID) else { return true }
            owner = ensureSpecialistBotConversation(bot)
        }
        await persistence?.value
        try check()
        guard !chatSyncBusy(owner), chatTargets[owner] == key else { return false }
        await loadConversation(owner)?.value
        try check()
        guard !chatSyncBusy(owner), let initial = conversations.first(where: { $0.id == owner }) else { return false }
        var full = initial
        var additions = messages
        let initialWindow = conversationWindows[owner]
        let initialPrefix = insights.unloadedPrefixIDs[owner]
        let first = initial.messages.first?.effectiveCreatedAt ?? .distantFuture
        let expand = hasOlderMessages(for: owner) && messages.contains { ($0.effectiveCreatedAt ?? .distantPast) <= first }
        if expand {
            guard let loaded = try await storage.load(owner) else { throw DesktopCloudError.invalidResponse }
            full = loaded
        } else if let initialWindow, initialWindow.hasOlder {
            let older = Set(try await storage.olderMessageIDs(owner, beforeSeq: initialWindow.windowStartSeq))
            additions.removeAll { older.contains($0.id) }
        }
        try check()
        guard chatTargets[owner] == key, !chatSyncBusy(owner),
              let index = conversations.firstIndex(where: { $0.id == owner }), conversations[index] == initial else { return false }
        let merged = Self.mergedChat(full.messages, additions: additions)
        guard merged.count != full.messages.count else { return true }
        // Sorted historical inserts and an expanded cold prefix are not arrivals.
        if owner == selectedID, !liveIDs.isEmpty {
            let last = full.messages.last?.id
            for message in merged.reversed() {
                if message.id == last { break }
                if liveIDs.contains(message.id) { announceInsertion(message, in: owner) }
            }
        }
        full.messages = merged
        full.updatedAt = max(full.updatedAt, additions.compactMap(\.effectiveCreatedAt).max() ?? full.updatedAt)
        if expand {
            conversationWindows[owner] = nil
            insights.unloadedPrefixIDs[owner] = nil
        }
        conversations[index] = full
        persist(full)
        await persistence?.value
        if unsavedConversationIDs.contains(owner) {
            // Never replace a newer local edit that arrived while this save was in flight.
            if pendingConversationWrites[owner] == nil,
               let current = conversations.firstIndex(where: { $0.id == owner }), conversations[current] == full {
                conversations[current] = initial
                conversationWindows[owner] = initialWindow
                insights.unloadedPrefixIDs[owner] = initialPrefix
                noteConversationHistory(initial, edited: true)
                updateSummary(initial)
                unsavedConversationIDs.remove(owner)
            }
            throw CocoaError(.fileWriteUnknown)
        }
        try check()
        if key != "primary", let latest = additions.last(where: { $0.role == .assistant }) {
            specialistBots.recordIncomingReply(conversationID: owner, preview: latest.text,
                timestampMs: latest.effectiveCreatedAt.map { Int64($0.timeIntervalSince1970 * 1000) },
                messageID: latest.id.uuidString)
        }
        return true
    }
}

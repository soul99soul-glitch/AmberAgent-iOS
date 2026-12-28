import Foundation
import CryptoKit
@preconcurrency import Shared

struct IOSChatSyncMessage: Codable, Sendable {
    let clientMessageId: String
    let conversationKey: String
    let botId: String?
    let role: String
    let text: String
    let attachmentPlaceholders: [String]
    let createdAtMs: Int64
    var toolSummary: String?
    var originDeviceId: String?
    var originDeviceName: String?
    var seq: Int64?
    var scope: String?
    var messageKind: String?
}

private struct ChatUpload: Encodable { let messages: [IOSChatSyncMessage] }
private struct ChatReceipt: Decodable, Sendable {
    struct Result: Decodable, Sendable { let clientMessageId: String; let status: String }
    let results: [Result]
}
private struct ChatPage: Decodable, Sendable {
    let items: [IOSChatSyncMessage]
    let nextSeq: Int64
    let latestSeq: Int64
    let hasMore: Bool
}

private extension MacGatewayClient {
    func sendChatBatch(_ body: Data) async throws -> ChatReceipt {
        try decode(await sendData("POST", "/v2/sync/messages", bodyData: body))
    }

    func chatPage(after cursor: Int64, limit: Int = 200) async throws -> ChatPage {
        try decode(await sendData("GET", "/v2/sync/messages?afterSeq=\(cursor)&limit=\(limit)"))
    }
}

@MainActor
final class IOSChatSync {
    weak var model: ChatViewModel?
    weak var conversations: IOSConversationStore?
    private var worker: Task<Void, Never>?
    private var requested = false
    private var generation = 0
    private(set) var waitingForIdle: KotlinUuid?

    nonisolated static func isRemote(_ message: UIMessage) -> Bool {
        ChatCrossDeviceAttributionMetadata.dedupeKey(for: message)?.hasPrefix("chat.sync:") == true
    }

    static func contextMessage(_ message: UIMessage) -> UIMessage {
        guard isRemote(message), let source = ChatCrossDeviceAttributionMetadata.sourceLabel(for: message) else { return message }
        var parts = message.parts
        guard let index = parts.firstIndex(where: { $0 is UIMessagePart.Text && !ChatRuntimeContextBuilder.isDynamicEnvelopePart($0) }),
              let original = parts[index] as? UIMessagePart.Text else { return message }
        parts[index] = IosToolOutputJsonBridge.shared.doCopyText(part: original,
            text: "[来自 \(source)] " + original.text, removingMetadataKey: nil)
        return UIMessage(id: message.id, role: message.role, parts: parts,
            annotations: message.annotations, createdAt: message.createdAt, finishedAt: message.finishedAt,
            modelId: message.modelId, usage: message.usage, translation: message.translation)
    }

    /// Pre-envelope local chat has no scope fields. Infer its kind only after all
    /// trusted source markers have passed. Explicit metadata can restrict, never elevate.
    static func chatKind(_ message: UIMessage) -> String? {
        guard message.role == .user || message.role == .assistant,
              ChatMessageProjector.isConversationMessage(message),
              !ChatMessageProjector.isVoiceCallSummaryCard(message),
              !ChatCrossDeviceCardMetadata.isCrossDeviceCard(message),
              !ChatViewModel.isLocalGenerationError(message), !ChatViewModel.isOutputLimitNotice(message),
              !IOSAgentExperienceStore.isInherited(message),
              IosMailboxMessageBridge.shared.kind(message: message) == nil,
              !ChatRuntimeContextBuilder.isScheduledWakeConversation([message]),
              ChatCrossDeviceAttributionMetadata.dedupeKey(for: message) == nil else { return nil }
        let expected = message.role == .user ? "user_direct" : "final"
        for part in message.parts {
            let bridge = IosToolOutputJsonBridge.shared
            if bridge.metadataString(part: part, key: BotCollaborationToolCatalog.relayHopMetadataKey) != nil { return nil }
            let scope = bridge.metadataString(part: part, key: "scope")
            let kind = bridge.metadataString(part: part, key: "messageKind")
            guard (scope == nil && kind == nil) || (scope == "chat" && kind == expected) else { return nil }
        }
        return expected
    }

    // Legacy execution outputs can lack metadata. Inherit isolation from their input,
    // including when it lives on the preceding SQLite page.
    static func internalInput(_ message: UIMessage) -> Bool {
        message.role == .user && !isRemote(message) && chatKind(message) == nil
    }

    static func priorInput(store: IOSConversationStore, id: KotlinUuid, before: Int64) async throws -> UIMessage? {
        var cursor = before
        while true {
            try Task.checkCancellation()
            let page = try await store.storage.loadOlderNodes(id: id, beforeSeq: cursor, limit: 64)
            if let user = page.nodes.last(where: { $0.currentMessage.role == .user }) { return user.currentMessage }
            guard page.hasOlder, page.firstSeq < cursor else { return nil }
            cursor = page.firstSeq
        }
    }

    static func upload(_ message: UIMessage, botId: String?, terminal: Bool = false) -> IOSChatSyncMessage? {
        guard let kind = Self.chatKind(message), terminal || kind == "user_direct" || message.finishedAt != nil,
              let created = ChatContextSnapshot.epochMillis(from: message.createdAt) else { return nil }
        var placeholders: [String] = []
        for part in message.parts {
            switch part {
            case let tool as UIMessagePart.Tool where tool.toolName == "generate_image":
                for image in tool.output where image is UIMessagePart.Image {
                    placeholders.append("[图片 · 仅存于 iPhone]")
                }
            case is UIMessagePart.Image: placeholders.append("[图片 · 仅存于 iPhone]")
            case is UIMessagePart.Audio: placeholders.append("[语音 · 仅存于 iPhone]")
            case is UIMessagePart.Video: placeholders.append("[视频 · 仅存于 iPhone]")
            case is UIMessagePart.Document: placeholders.append("[文件 · 仅存于 iPhone]")
            default: break
            }
        }
        var text: String
        if message.role == .assistant {
            guard message.getTools().allSatisfy(\.isExecuted) else { return nil }
            // Earlier text in the same turn can be interim narration before a tool call.
            let parts = message.parts
            let start = parts.lastIndex(where: { $0 is UIMessagePart.Tool }).map { $0 + 1 } ?? 0
            text = parts[start...].compactMap { ($0 as? UIMessagePart.Text)?.text }.joined(separator: "\n")
            text = stripAssistantBubbleSplitMarkers(text: text).trimmingCharacters(in: .whitespacesAndNewlines)
            if text == ChatAsyncTaskSlot.keepaliveDefaultText { text = "" }
        } else {
            text = ChatRuntimeContextBuilder.realUserText(of: message)
        }
        if message.role == .user, let start = text.range(of: "[文件上下文]\n来源文件：") {
            text = String(text[..<start.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            placeholders.append("[文件 · 仅存于 iPhone]")
        }
        if text.localizedCaseInsensitiveContains(";base64,") {
            text = ""
            placeholders.append("[附件 · 仅存于 iPhone]")
        }
        text = IOSContextCompactionFidelity.redactCredentials(text.replacingOccurrences(of: "\0", with: ""))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !placeholders.isEmpty else { return nil }
        let units = text.utf16.prefix(32768)
        let bounded = String(decoding: units.last.map { (0xD800...0xDBFF).contains($0) } == true
            ? units.dropLast() : units, as: UTF16.self)
        return IOSChatSyncMessage(clientMessageId: message.id.toHexDashString(),
            conversationKey: botId.map { "bot:\($0)" } ?? "primary", botId: botId,
            role: message.role == .user ? "user" : "assistant", text: bounded,
            attachmentPlaceholders: Array(placeholders.prefix(8)), createdAtMs: created,
            scope: "chat", messageKind: kind)
    }

    // Stable IDs let SQLite check retries against the whole history, including older windows.
    static func stableID(_ value: String) -> KotlinUuid {
        let digest = SHA256.hash(data: Data(value.utf8))
        let uuid = digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        return KotlinUuid.companion.parse(uuidString: uuid.uuidString)
    }

    static func incoming(_ item: IOSChatSyncMessage, deviceId: String) throws -> UIMessage? {
        guard let origin = item.originDeviceId, !origin.isEmpty, !item.clientMessageId.isEmpty,
              item.role == "user" || item.role == "assistant",
              item.conversationKey == (item.botId.map { "bot:\($0)" } ?? "primary") else {
            throw URLError(.cannotParseResponse)
        }
        guard origin != deviceId,
              (item.scope == nil && item.messageKind == nil) ||
                (item.scope == "chat" && item.messageKind == (item.role == "user" ? "user_direct" : "final"))
        else { return nil }
        let key = "chat.sync:\(origin.utf8.count):\(origin):\(item.clientMessageId)"
        let label = (item.originDeviceName ?? "").filter { !$0.isNewline && !"[]<>".contains($0) }
            .trimmingCharacters(in: .whitespaces)
        let source = label.isEmpty ? "设备" : String(label.prefix(48))
        // Older clients published local waiting records as completed assistant messages.
        let isKeepalive = item.role == "assistant" &&
            item.text.trimmingCharacters(in: .whitespacesAndNewlines) == ChatAsyncTaskSlot.keepaliveDefaultText
        let text = ([isKeepalive ? "" : item.text] + item.attachmentPlaceholders + [item.toolSummary ?? ""])
            .filter { !$0.isEmpty }.joined(separator: "\n")
        guard !text.isEmpty else { return nil }
        let id = stableID(key)
        let attributed = ChatCrossDeviceAttributionMetadata.makeMessage(dedupeKey: key, text: text, sourceLabel: source, id: id)
        // Bound untrusted epoch values before passing calendar components to Kotlin/Native.
        let date = (0...253_402_214_400_000).contains(item.createdAtMs)
            ? chatLocalDateTime(Date(timeIntervalSince1970: Double(item.createdAtMs) / 1000)) : chatNowLocalDateTime()
        return UIMessage(id: id, role: item.role == "user" ? .user : .assistant, parts: attributed.parts,
            annotations: [], createdAt: date, finishedAt: date, modelId: nil, usage: nil, translation: nil)
    }

    private func primary(_ store: IOSConversationStore) -> KotlinUuid? {
        let bots = SpecialistBotStore.shared
        let remembered = bots.mainConversationId.flatMap { KotlinUuid.companion.parseOrNull(uuidString: $0) }
        return [remembered, store.currentConversation?.id].compactMap { $0 }.first { id in
            let key = id.toHexDashString()
            return bots.canSyncPrimary(key) && !store.isExecutionLine(id) && !store.isDeletedConversation(id)
                && store.summaries.contains { $0.id == id } && AmberHubStore.shared.allowsGlobalMemory(conversationId: key)
        }
    }

    /// Merge two timelines without reordering local variants or splitting a tool call from its continuation.
    static func merged(_ local: [UIMessage], with incoming: [UIMessage]) -> [UIMessage] {
        let ordered = incoming.sorted { $0.createdAt.compareTo(other: $1.createdAt) < 0 }
        var merged: [UIMessage] = []
        var next = 0
        var inToolTurn = false
        for message in local {
            if message.role != .assistant { inToolTurn = false }
            if !inToolTurn {
                while next < ordered.count && ordered[next].createdAt.compareTo(other: message.createdAt) < 0 {
                    merged.append(ordered[next])
                    next += 1
                }
            }
            merged.append(message)
            if !message.getTools().isEmpty { inToolTurn = true }
        }
        merged.append(contentsOf: ordered[next...])
        return merged
    }

    func resumeIfIdle(_ id: KotlinUuid, gateway: MacGatewayStore) {
        guard waitingForIdle == id else { return }
        waitingForIdle = nil
        schedule(gateway)
    }

    func enqueueCompleted(_ messages: [UIMessage], excluding baseline: Set<String>,
                          in id: KotlinUuid, gateway: MacGatewayStore) {
        guard gateway.cloudChatSyncEnabled else { return }
        var isolated = false
        for message in messages {
            if message.role == .user { isolated = Self.internalInput(message) }
            if !isolated, message.role == .assistant, !baseline.contains(message.id.toHexDashString()) {
                enqueue(message, in: id, gateway: gateway)
            }
        }
    }

    func stop() {
        waitingForIdle = nil
        generation += 1
        worker?.cancel()
        worker = nil
        requested = false
    }

    func schedule(_ gateway: MacGatewayStore) {
        guard gateway.cloudChatSyncEnabled, gateway.endpointRole == .cloud, conversations != nil else { return }
        requested = true
        guard worker == nil else { return }
        let epoch = generation
        worker = Task { [weak gateway] in
            defer { if epoch == generation { worker = nil } }
            while requested, let gateway, !Task.isCancelled {
                requested = false
                await sync(gateway)
            }
        }
    }

    // Retry by reference. No conversation text or attachment bytes in defaults.
    func enqueue(_ message: UIMessage, in id: KotlinUuid, gateway: MacGatewayStore) {
        guard gateway.cloudChatSyncEnabled, let store = conversations, let connection = gateway.connection else { return }
        let hex = id.toHexDashString()
        let bot = SpecialistBotStore.shared.findByConversationId(hex)
        guard bot != nil || id == primary(store),
              Self.upload(message, botId: bot?.id, terminal: true) != nil else { return }
        let key = "chat.pending.\(connection.gatewayId).\(connection.deviceId)"
        var pending = gateway.defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        pending[message.id.toHexDashString()] = hex
        gateway.defaults.set(pending, forKey: key)
        schedule(gateway)
    }

    func sync(_ gateway: MacGatewayStore) async {
        guard gateway.endpointRole == .cloud, gateway.cloudChatSyncEnabled, let client = gateway.client,
              let connection = gateway.connection, let store = conversations, let model else { return }
        let defaults = gateway.defaults
        let scope = "\(connection.gatewayId).\(connection.deviceId)"
        let pendingKey = "chat.pending.\(scope)"
        let cursorKey = "chat.cursor.\(scope)"
        let backfillKey = "chat.backfilled.\(scope)"
        let bots = SpecialistBotStore.shared
        let epoch = store.importEpoch
        func check() throws {
            guard !Task.isCancelled, gateway.cloudChatSyncEnabled, gateway.client === client,
                  gateway.connection?.gatewayId == connection.gatewayId, gateway.connection?.deviceId == connection.deviceId,
                  store === conversations, store.acceptsImportEpoch(epoch) else { throw CancellationError() }
        }
        do {
            let main = primary(store)
            let targets = bots.bots.compactMap { bot -> (KotlinUuid, String?)? in
                guard let id = KotlinUuid.companion.parseOrNull(uuidString: bot.conversationId) else { return nil }
                return (id, bot.id)
            } + (main.map { [($0, nil)] } ?? [])
            let pending = defaults.dictionary(forKey: pendingKey) as? [String: String] ?? [:]
            let backfill = !defaults.bool(forKey: backfillKey)
            let cutoff = Int64(Date().addingTimeInterval(-7 * 86400).timeIntervalSince1970 * 1000)
            var stale = Set(pending.keys.filter { key in
                guard let hex = pending[key], let id = KotlinUuid.companion.parseOrNull(uuidString: hex) else { return true }
                return store.isDeletedConversation(id) || (!bots.canSyncPrimary(hex) && bots.findByConversationId(hex) == nil)
            })
            var history: [IOSChatSyncMessage] = []
            var outgoing: [IOSChatSyncMessage] = []
            for (id, botId) in targets {
                try check()
                guard !store.isDeletedConversation(id) else { continue }
                if backfill {
                    var before = Int64.max
                    var count = 0
                    while count < 200 {
                        try check()
                        let page = try await store.storage.loadOlderNodes(id: id, beforeSeq: before, limit: 100)
                        guard !page.nodes.isEmpty, page.firstSeq < before else { break }
                        var isolated = false
                        if page.hasOlder, page.nodes.first?.currentMessage.role != .user,
                           let prior = try await Self.priorInput(store: store, id: id, before: page.firstSeq) {
                            isolated = Self.internalInput(prior)
                        }
                        let eligible = page.nodes.filter { node in
                            if node.currentMessage.role == .user { isolated = Self.internalInput(node.currentMessage) }
                            return !isolated
                        }
                        for node in eligible.reversed() {
                            if let row = Self.upload(node.currentMessage, botId: botId), row.createdAtMs >= cutoff {
                                history.append(row)
                                count += 1
                                if count == 200 { break }
                            }
                        }
                        guard page.hasOlder, let first = page.nodes.first,
                              (ChatContextSnapshot.epochMillis(from: first.currentMessage.createdAt) ?? cutoff) >= cutoff else { break }
                        before = page.firstSeq
                    }
                }
                let ids = pending.filter { $0.value == id.toHexDashString() }.map(\.key)
                if !ids.isEmpty {
                    let nodes = try await store.storage.fetchNodesByMessageId(id: id, messageIds: ids)
                    let pendingIDs = Set(ids)
                    var valid: [IOSChatSyncMessage] = []
                    for pair in nodes {
                        guard let node = pair.second, let seq = pair.first?.int64Value else { continue }
                        if node.currentMessage.role == .assistant,
                           let user = try await Self.priorInput(store: store, id: id, before: seq),
                           Self.internalInput(user) { continue }
                        valid += node.messages.filter { pendingIDs.contains($0.id.toHexDashString()) }
                            .compactMap { Self.upload($0, botId: botId, terminal: true) }
                    }
                    stale.formUnion(pendingIDs.subtracting(valid.map(\.clientMessageId)))
                    outgoing += valid
                }
            }
            let recent = history.reversed().sorted { $0.createdAtMs < $1.createdAtMs }.suffix(200)
            var seen = Set<String>()
            let rows = (Array(recent) + outgoing).filter { seen.insert($0.clientMessageId).inserted }
                .sorted { $0.createdAtMs < $1.createdAtMs }
            let encoder = JSONEncoder()
            var index = 0
            var rejected = 0
            while index < rows.count {
                try check()
                guard main == primary(store), targets.allSatisfy({ id, botId in
                    bots.findByConversationId(id.toHexDashString())?.id == botId
                }) else { throw CancellationError() }
                var end = min(index + 50, rows.count)
                var body = try encoder.encode(ChatUpload(messages: Array(rows[index..<end])))
                while body.count > 256 * 1024 && end > index + 1 {
                    end = index + (end - index) / 2
                    body = try encoder.encode(ChatUpload(messages: Array(rows[index..<end])))
                }
                guard body.count <= 256 * 1024 else { throw URLError(.dataLengthExceedsMaximum) }
                let receipt = try await client.sendChatBatch(body)
                try check()
                guard receipt.results.count == end - index,
                      zip(rows[index..<end], receipt.results).allSatisfy({ row, result in
                          result.clientMessageId == row.clientMessageId && ["accepted", "deduplicated", "rejected"].contains(result.status)
                      }) else { throw URLError(.badServerResponse) }
                for result in receipt.results where result.status == "accepted" {
                    store.storage.recordCollabActivity(name: "sync_export")
                }
                rejected += receipt.results.filter { $0.status == "rejected" }.count
                index = end
            }
            try check()
            var remaining = defaults.dictionary(forKey: pendingKey) as? [String: String] ?? [:]
            for id in seen.union(stale) where remaining[id] == pending[id] { remaining.removeValue(forKey: id) }
            if !pending.isEmpty { defaults.set(remaining, forKey: pendingKey) }
            if rejected > 0 {
                gateway.notice = .init(text: "云端拒收了 \(rejected) 条消息，原消息仍保留在本机。", isError: true)
            }
            if backfill && main != nil { defaults.set(true, forKey: backfillKey) }

            var cursor = Int64(defaults.integer(forKey: cursorKey))
            var initialLatest: Int64?
            if defaults.object(forKey: cursorKey) == nil {
                let probe = try await client.chatPage(after: 0, limit: 1)
                try check()
                guard probe.latestSeq >= 0 else { throw URLError(.cannotParseResponse) }
                initialLatest = probe.latestSeq
                cursor = max(0, probe.latestSeq - 200)
            }
            while true {
                try check()
                let page = try await client.chatPage(after: cursor)
                try check()
                guard page.latestSeq >= 0 else { throw URLError(.cannotParseResponse) }
                if page.latestSeq < cursor {
                    initialLatest = page.latestSeq
                    cursor = max(0, page.latestSeq - 200)
                    continue
                }
                guard page.nextSeq >= cursor, page.nextSeq <= page.latestSeq,
                      !page.hasMore || page.nextSeq > cursor else { throw URLError(.cannotParseResponse) }
                let items = page.items.filter { item in
                    guard let initialLatest, (item.seq ?? 0) <= initialLatest else { return true }
                    return (item.seq ?? 0) > initialLatest - 200 && item.createdAtMs >= cutoff
                }
                for group in Dictionary(grouping: items, by: \.conversationKey).values {
                    let messages = try group.compactMap { try Self.incoming($0, deviceId: connection.deviceId) }
                    guard !messages.isEmpty else { continue }
                    try check()
                    let target: KotlinUuid
                    if let botId = group.first?.botId {
                        guard let bot = try bots.syncedBot(id: botId) else { continue }
                        guard let id = KotlinUuid.companion.parseOrNull(uuidString: bot.conversationId) else { throw URLError(.cannotParseResponse) }
                        if model.isBusyForChatSync(id) { waitingForIdle = id; return }
                        guard await store.ensureConversation(id: id, title: bot.name) != nil else { throw URLError(.cannotWriteToFile) }
                        target = id
                    } else {
                        guard let main else { throw URLError(.cannotWriteToFile) }
                        target = main
                    }
                    let existing = try await store.storage.fetchNodesByMessageId(id: target, messageIds: messages.map { $0.id.toHexDashString() })
                    var ids = Set(existing.compactMap(\.second).flatMap(\.messages).map(\.id))
                    let additions = messages.filter { ids.insert($0.id).inserted }
                    try check()
                    guard !additions.isEmpty else { continue }
                    guard !model.isBusyForChatSync(target) else { waitingForIdle = target; return }
                    let saved = try await store.mergeSyncedMessages(additions, into: target, model: model) {
                        try check()
                        if let botId = group.first?.botId {
                            guard bots.findByConversationId(target.toHexDashString())?.id == botId else { throw CancellationError() }
                        } else if self.primary(store) != target { throw CancellationError() }
                    }
                    guard saved else {
                        if model.isBusyForChatSync(target) { waitingForIdle = target; return }
                        throw URLError(.cannotWriteToFile)
                    }
                    try check()
                    if group.first?.botId != nil, let reply = additions.last(where: { $0.role == .assistant }) {
                        _ = bots.recordIncomingReply(conversationId: target.toHexDashString(), preview: reply.toText(),
                            timestampMs: ChatContextSnapshot.epochMillis(from: reply.createdAt), messageId: reply.id.toHexDashString())
                    }
                }
                try check()
                cursor = page.nextSeq
                defaults.set(cursor, forKey: cursorKey)
                if !page.hasMore { break }
            }
        } catch is CancellationError {
        } catch {
            guard gateway.client === client, gateway.cloudChatSyncEnabled else { return }
            gateway.notice = .init(text: "对话同步未完成，下次连接时重试。", isError: true)
            _ = gateway.forgetIfRevoked(error, for: client)
        }
    }
}

extension MacGatewayStore {
    func bindChatSync(model: ChatViewModel, store: IOSConversationStore) {
        chatSync.conversations?.chatSyncGateway = nil
        chatSync.model = model
        chatSync.conversations = store
        store.chatSyncGateway = self
    }

    func syncPreference(_ key: String) -> String {
        guard let connection else { return key }
        return "\(key).\(connection.gatewayId).\(connection.deviceId)"
    }

    var cloudChatSyncEnabled: Bool {
        access(keyPath: \.cloudChatSyncEnabled)
        return defaults.bool(forKey: syncPreference("cloudChatSyncEnabled"))
    }

    func setChatSync(_ enabled: Bool) {
        withMutation(keyPath: \.cloudChatSyncEnabled) { defaults.set(enabled, forKey: syncPreference("cloudChatSyncEnabled")) }
        if enabled { chatSync.schedule(self) } else { chatSync.stop() }
    }
}

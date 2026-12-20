import Foundation
@preconcurrency import Shared

/// The JS bridge and the isolated worker share this projection. Never read an LLM prompt,
/// a compact summary, or cached text as a substitute for a still-existing message.
@MainActor
final class IOSPluginHistory {
    static let operations = ["list_days", "read_range", "delta", "search"]

    private let store: IOSConversationStore
    private let excluded: Set<String>
    private let authorized: () -> Bool

    init?(store: IOSConversationStore?, directory: URL, pluginId: String, hash: String,
          capabilities: IOSPluginCapabilities, approvedCandidate: Bool = false) {
        guard capabilities.historyRead, let store else { return nil }
        let plugins = IOSPluginFileStore(baseDirectory: directory)
        let check = { approvedCandidate || plugins.hasHistoryGrant(id: pluginId, hash: hash) }
        guard check() else { return nil }
        self.authorized = check
        self.store = store
        excluded = Set(capabilities.historyExcludedConversationIds.map { $0.lowercased() })
    }

    static func redact(_ text: String) -> String {
        IOSCredentialRedactor.redactCredentials(text)
            .replacingOccurrences(
                of: #"(?i)((?:验证码|校验码|动态码|密码|口令|密钥|一次性代码|verification code|otp|passcode|api[ _-]?key|token)\s*(?:是|为|is|[:：=])?\s*)[^\s,，。；;]+"#,
                with: "$1[REDACTED]", options: .regularExpression
            )
            .replacingOccurrences(of: #"(?is)<(?:think|reasoning)>.*?(?:</(?:think|reasoning)>|$)"#,
                                  with: "", options: .regularExpression)
    }

    func call(_ operation: String, arguments: String) async -> String {
        guard authorized(), Self.operations.contains(operation),
              let args = ChatToolCallParsing.jsonObject(arguments) else {
            return #"{"ok":false,"error":"history_denied"}"#
        }
        do { return try await query(operation, args) }
        catch { return #"{"ok":false,"error":"history_unavailable"}"# }
    }

    private struct Record {
        let id: String
        let conversationId: String
        let role: String
        let createdAtMs: Int64
        let text: String
        let archived: Bool
        let episodeId: String?
        var cursor: String { String(format: "%019lld", createdAtMs) + ":" + conversationId + ":" + id }
        var json: [String: Any] {
            var row: [String: Any] = ["id": id, "conversationId": conversationId, "role": role,
                                     "createdAtMs": createdAtMs, "text": text, "archived": archived]
            row["episodeId"] = episodeId
            return row
        }
    }

    private func query(_ operation: String, _ args: [String: Any]) async throws -> String {
        let from = args["fromMs"] as? Int64
        let to = args["toMs"] as? Int64
        let keyword = (args["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard operation != "read_range" || (from != nil && to != nil),
              operation != "search" || !keyword.isEmpty, (from ?? 0) <= (to ?? .max) else {
            return #"{"ok":false,"error":"invalid_history_arguments"}"#
        }
        let limit = min(100, max(1, args["limit"] as? Int ?? 30))
        let cursor = args["cursor"] as? String ?? ""
        let includeArchived = args["includeArchived"] as? Bool ?? true
        let includeVoice = args["includeVoiceTranscripts"] as? Bool ?? true
        let roles = args["roles"] as? [String]
        let excluded = excluded.union((args["excludeConversationIds"] as? [String] ?? []).map { $0.lowercased() })
        let daysOnly = operation == "list_days"
        var days: [String: Int] = [:]
        var records: [Record] = []
        var first: Int64?
        var last: Int64?
        var truncated = false
        let summaries = await store.visibleSummariesForListing()
        var baselines: [(KotlinUuid, IOSConversationWriteBaseline)] = []
        for summary in summaries {
            try Task.checkCancellation()
            let uuid = summary.id
            let key = uuid.toHexDashString().lowercased()
            guard !excluded.contains(key), !store.isDeletedConversation(uuid), !store.isExecutionLine(uuid) else { continue }
            let baseline = store.writeBaseline(for: uuid)
            let episodes = try await store.storage.episodes(id: uuid).map(ChatEpisodeRecord.init(row:))
            let timestamps = try await store.storage.allTimestamps(id: uuid)
            guard let messages = try await store.messagesForExport(for: uuid) else { continue }
            let compacts = IOSContextCompactionCoordinator.shared.timelineBoundaries(conversationId: uuid, messages: messages)
            let compacted = Set(compacts.flatMap(\.coveredMessageIds))
            let positions = Dictionary(messages.enumerated().map { ($0.element.id.toHexDashString(), $0.offset) },
                                       uniquingKeysWith: { a, _ in a })
            var episodeIds: [Int: String] = [:]
            for episode in episodes {
                guard let start = positions[episode.startMessageId], let end = positions[episode.endMessageId],
                      start <= end else { continue }
                for index in start...end { episodeIds[index] = episode.id }
            }
            baselines.append((uuid, baseline))
            for (index, message) in messages.enumerated() {
                if index.isMultiple(of: 64) { try Task.checkCancellation(); await Task.yield() }
                guard message.role == .user || message.role == .assistant,
                      !ChatMessageProjector.isVoiceCallSummaryCard(message),
                      !ChatRuntimeContextBuilder.isScheduledWakeConversation([message]) else { continue }
                let voice = ChatMessageProjector.isVoiceCallTranscript(message)
                guard voice ? includeVoice : ChatMessageProjector.isConversationMessage(message) else { continue }
                let role = voice ? "voice_transcript" : (message.role == .user ? "user" : "assistant")
                let id = message.id.toHexDashString()
                let archived = episodeIds[index] != nil || compacted.contains(id)
                guard (includeArchived || !archived), roles?.contains(role) != false,
                      let ms = timestamps[id]?.int64Value ?? ChatEpisodeTextNormalizer.epochMillis(from: message.createdAt),
                      ms >= (from ?? 0), ms <= (to ?? .max) else { continue }
                let raw = message.parts.compactMap { ($0 as? UIMessagePart.Text)?.text }
                    .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else { continue }
                let text = Self.redact(raw)
                guard !text.isEmpty, keyword.isEmpty || text.localizedCaseInsensitiveContains(keyword) else { continue }
                let row = Record(id: id, conversationId: key, role: role, createdAtMs: ms, text: text,
                                 archived: archived, episodeId: episodeIds[index])
                if daysOnly {
                    let c = Calendar.current.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(ms) / 1000))
                    let day = String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
                    guard day > cursor else { continue }
                    days[day, default: 0] += 1
                } else {
                    guard row.cursor > cursor else { continue }
                    records.append(row)
                    if records.count > 2 * limit {
                        records.sort { $0.cursor < $1.cursor }
                        records.removeSubrange(limit...)
                        truncated = true
                    }
                }
                first = min(first ?? ms, ms)
                last = max(last ?? ms, ms)
            }
        }
        guard authorized(), baselines.allSatisfy({ !store.isDeletedConversation($0.0) && store.writeBaseline(for: $0.0) == $0.1 }) else {
            return #"{"ok":false,"error":"history_changed"}"#
        }
        let keys = days.keys.sorted().prefix(limit)
        let page = records.sorted { $0.cursor < $1.cursor }.prefix(limit)
        let next = daysOnly ? keys.last : page.last?.cursor
        let coverage: [String: Any] = [
            "fromMs": first as Any? ?? NSNull(), "toMs": last as Any? ?? NSNull(),
            "includeArchived": includeArchived, "includeVoiceTranscripts": includeVoice
        ]
        var response: [String: Any] = [
            "ok": true, "coverage": coverage, "truncated": truncated || records.count > limit || days.count > limit,
            "nextCursor": next as Any? ?? args["cursor"] ?? NSNull()
        ]
        if daysOnly { response["days"] = keys.map { ["date": $0, "count": days[$0]!] as [String: Any] } }
        else { response["records"] = page.map(\.json) }
        return IOSWorkspaceStore.json(response)
    }
}

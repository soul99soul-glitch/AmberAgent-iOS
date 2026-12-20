import Foundation

/// Reads the durable selected branch, never the prompt, the search index or a second copy of the transcript.
struct DesktopPluginHistory: Sendable {
    let storage: any DesktopConversationStorage
    let insights: DesktopConversationInsights

    static let methods = ["list_days", "read_range", "delta", "search"]
    private struct Query: Decodable {
        var fromMs: Int64?
        var toMs: Int64?
        var cursor: String?
        var limit: Int?
        var roles: [String]?
        var includeArchived: Bool?
        var includeVoiceTranscripts: Bool?
        var excludeConversationIds: [UUID]?
        var query: String?
    }

    private struct Record {
        let id: UUID
        let conversationId: UUID
        let role: String
        let createdAtMs: Int64
        let text: String
        let archived: Bool
        let episodeId: UUID?

        // A deletion cannot shift a keyset cursor, even when its anchor message is gone.
        let cursor: String
    }

    static func redact(_ text: String) -> String {
        DesktopHistoryRedaction.redact(IOSCredentialRedactor.redactCredentials(text))
            .replacingOccurrences(of: #"(?i)(?<![0-9])[0-9]{4,8}(?![0-9])(?=.{0,35}(?:verification code|security code|login code|one[- ]time (?:pass)?(?:word|code)|passcode|otp|验证码|校验码|动态码|安全码|登录码))"#,
                                  with: "[REDACTED]", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)(验证码|校验码|动态码|安全码|登录码|一次性密码|密码|口令|密钥|令牌|api[ _-]?key|password|passcode|token|otp|verification code|security code|login code)(?:\s*(?:是|为|is|[:：=])?\s*)[^\s，。；,;]+"#,
                                  with: "$1 [REDACTED]", options: .regularExpression)
    }

    @concurrent func query(_ method: String, arguments: String) async throws -> String {
        guard Self.methods.contains(method),
              let q = try? JSONDecoder().decode(Query.self, from: Data(arguments.utf8)),
              method != "read_range" || (q.fromMs != nil && q.toMs != nil),
              (q.fromMs ?? .min) <= (q.toMs ?? .max) else {
            throw DesktopRuntimeError.message("history 参数无效，read_range 需要 fromMs 和 toMs。")
        }
        let needle = q.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard method != "search" || !needle.isEmpty else { throw DesktopRuntimeError.message("history.search 需要 query。") }
        do { return try await page(method, q, needle: needle) }
        catch is CancellationError { throw CancellationError() }
        catch { throw DesktopRuntimeError.message("读取本地历史失败。") }
    }

    @concurrent private func page(_ method: String, _ q: Query, needle: String) async throws -> String {
        let excluded = Set(q.excludeConversationIds ?? [])
        let limit = min(100, max(1, q.limit ?? 30))
        let cursor = q.cursor ?? ""
        let calendar = Calendar.current
        var days = [String: Int]()
        var page = [Record]()
        var first: Int64?, last: Int64?
        var archived = false, voice = false
        var truncated = false
        for summary in try await storage.listSummaries() where !excluded.contains(summary.id) {
            try Task.checkCancellation()
            guard let conversation = try await storage.load(summary.id) else { continue }
            let checkpoint = try await insights.savedCheckpoint(for: conversation)
            let covered = Set(checkpoint?.coveredMessageIDs ?? [])
            for message in conversation.messages {
                guard message.state == .complete, message.role == .user || message.role == .assistant,
                      !message.isHiddenFromTimeline, !message.isVoiceCallSummary, !message.text.isEmpty else { continue }
                let isVoice = message.isVoiceCallTranscript
                let isArchived = covered.contains(message.id)
                let role = isVoice ? "voice_transcript" : message.role.rawValue
                guard !isVoice || q.includeVoiceTranscripts != false, !isArchived || q.includeArchived != false,
                      q.roles?.contains(role) != false else { continue }
                // Untimed legacy rows keep a stable epoch instead of moving as the conversation is edited.
                let date = message.effectiveCreatedAt ?? Date(timeIntervalSince1970: 0)
                let ms = Int64(date.timeIntervalSince1970 * 1000)
                guard ms >= (q.fromMs ?? .min), ms <= (q.toMs ?? .max) else { continue }
                if method == "search" && !message.text.localizedCaseInsensitiveContains(needle) { continue }
                let text = method == "search" ? Self.redact(message.text) : message.text
                if method == "search" && !text.localizedCaseInsensitiveContains(needle) { continue }
                first = min(first ?? ms, ms)
                last = max(last ?? ms, ms)
                archived = archived || isArchived
                voice = voice || isVoice
                if method == "list_days" {
                    let day = String(format: "%04d-%02d-%02d", calendar.component(.year, from: date),
                                     calendar.component(.month, from: date), calendar.component(.day, from: date))
                    days[day, default: 0] += 1
                } else {
                    let key = "\(String(format: "%020lld", ms)):\(summary.id.uuidString):\(message.id.uuidString)"
                    guard key > cursor else { continue }
                    page.append(Record(id: message.id, conversationId: summary.id, role: role, createdAtMs: ms, text: text,
                                       archived: isArchived, episodeId: isArchived ? checkpoint?.id : nil, cursor: key))
                }
            }
            if page.count > limit {
                page.sort { $0.cursor < $1.cursor }
                page.removeSubrange(limit...)
                truncated = true
            }
        }
        var result: [String: Any] = ["coverage": ["fromMs": first as Any? ?? NSNull(), "toMs": last as Any? ?? NSNull(),
            "includeArchived": archived, "includeVoiceTranscripts": voice] as [String: Any]]
        if method == "list_days" {
            let keys = days.keys.filter { $0 > cursor }.sorted()
            let selected = keys.prefix(limit)
            result["days"] = selected.map { ["date": $0, "count": days[$0]!] as [String: Any] }
            result["nextCursor"] = selected.last ?? cursor
            truncated = keys.count > limit
        } else {
            page.sort { $0.cursor < $1.cursor }
            result["records"] = page.map { row -> [String: Any] in
                ["id": row.id.uuidString, "conversationId": row.conversationId.uuidString, "role": row.role,
                 "createdAtMs": row.createdAtMs, "text": method == "search" ? row.text : Self.redact(row.text),
                 "archived": row.archived, "episodeId": row.episodeId?.uuidString as Any? ?? NSNull()]
            }
            result["nextCursor"] = page.last?.cursor ?? cursor
        }
        result["truncated"] = truncated
        return try DesktopPluginStore.encodeJSONObject(result)
    }
}

extension DesktopPluginStore {
    static let disabledHistoryKey = "desktop.plugins.history.disabled"

    func setHistoryEnabled(_ plugin: DesktopInstalledPlugin, enabled: Bool) throws {
        guard historyApproved(plugin) else { throw DesktopRuntimeError.message("请通过 plugin_import 授权 capabilities.historyRead。") }
        if enabled { disabledHistoryPlugins.remove(plugin.id) } else { disabledHistoryPlugins.insert(plugin.id) }
        defaults.set(Array(disabledHistoryPlugins), forKey: Self.disabledHistoryKey)
    }

    func historyEnabled(_ plugin: DesktopInstalledPlugin) -> Bool {
        plugin.enabled && !disabledHistoryPlugins.contains(plugin.id) && historyApproved(plugin)
    }

    func historyApproved(_ plugin: DesktopInstalledPlugin) -> Bool {
        plugin.manifest.capabilities.historyRead == true &&
            defaults.stringArray(forKey: Self.approvedPermissionsPrefix + plugin.id)?.contains("history.read") == true
    }

    func canSampleHistory(_ plugin: DesktopInstalledPlugin) -> Bool {
        historyEnabled(plugin) && plugins.contains { $0.enabled && $0.id == plugin.id && $0.packageHash == plugin.packageHash }
    }

    func historyCall(for plugin: DesktopInstalledPlugin, hash: String? = nil) -> DesktopPluginHostCall? {
        guard plugin.manifest.capabilities.historyRead == true else { return nil }
        let identity = hash ?? plugin.packageHash
        return { [weak self] method, input in
            let authorized: @MainActor @Sendable () -> Bool = { [weak self] in
                guard let self, let current = self.plugins.first(where: { $0.id == plugin.id }) else { return false }
                return self.historyEnabled(current) && current.packageHash == identity
            }
            guard await authorized(), let history = await self?.history else { throw DesktopRuntimeError.message("未授权 history.read 或插件包已变更。") }
            let result = try await history.query(method, arguments: input)
            guard await authorized() else { throw DesktopRuntimeError.message("history.read 授权已失效。") }
            return result
        }
    }
}

import Foundation
import Observation

enum DesktopBotAvatarChange: Sendable {
    case unchanged
    case clear
    case replace(DesktopAvatarImport)
}

/// Persistent profile for an optional on-device Specialist Bot (专职小 Bot).
///
/// The main persona is owned exclusively by `DesktopAgentSoulStore` and is never stored here.
struct DesktopSpecialistBot: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var avatarEmoji: String
    fileprivate var avatarImageID: UUID?
    fileprivate var avatarDirectory: URL?

    var avatarAsset: DesktopAvatarAsset? {
        guard let id = avatarImageID, let avatarDirectory else { return nil }
        return DesktopAvatarAsset(url: avatarDirectory.appendingPathComponent(id.uuidString + ".image"), id: id)
    }

    var tagline: String
    var rolePrompt: String
    var modelID: UUID?
    var pinned = false
    var archived = false
    var conversationID: UUID
    var createdAtMs: Int64
    var updatedAtMs: Int64
    var unreadCount: Int
    var lastMessagePreview: String
    var lastMessageAtMs: Int64

    /// Alias matching Android's `SpecialistBot.instructions`.
    var instructions: String {
        get { rolePrompt }
        set { rolePrompt = newValue }
    }

    init(
        id: String,
        name: String,
        avatarEmoji: String = DesktopSpecialistBotStore.defaultAvatarEmoji,
        tagline: String = "",
        rolePrompt: String,
        conversationID: UUID = UUID(),
        createdAtMs: Int64 = 0,
        updatedAtMs: Int64 = 0,
        unreadCount: Int = 0,
        lastMessagePreview: String = "",
        lastMessageAtMs: Int64 = 0
    ) {
        self.id = id
        self.name = name
        self.avatarEmoji = avatarEmoji
        self.tagline = tagline
        self.rolePrompt = rolePrompt
        self.conversationID = conversationID
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.unreadCount = unreadCount
        self.lastMessagePreview = lastMessagePreview
        self.lastMessageAtMs = lastMessageAtMs
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, avatarEmoji, avatarImageID, tagline, rolePrompt, instructions
        case conversationId, conversationID, modelID, pinned, archived
        case createdAtMs, updatedAtMs, unreadCount, lastMessagePreview, lastMessageAtMs
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        avatarEmoji = try c.decodeIfPresent(String.self, forKey: .avatarEmoji) ?? DesktopSpecialistBotStore.defaultAvatarEmoji
        avatarImageID = try? c.decode(UUID.self, forKey: .avatarImageID)
        tagline = try c.decodeIfPresent(String.self, forKey: .tagline) ?? ""
        rolePrompt = try c.decodeIfPresent(String.self, forKey: .rolePrompt)
            ?? c.decodeIfPresent(String.self, forKey: .instructions)
            ?? ""
        modelID = try c.decodeIfPresent(UUID.self, forKey: .modelID)
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        if let rawConv = try c.decodeIfPresent(String.self, forKey: .conversationId)
            ?? c.decodeIfPresent(String.self, forKey: .conversationID),
           let parsed = UUID(uuidString: rawConv) {
            conversationID = parsed
        } else {
            conversationID = try c.decode(UUID.self, forKey: .conversationID)
        }
        createdAtMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtMs) ?? 0
        updatedAtMs = try c.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
        unreadCount = max(0, try c.decodeIfPresent(Int.self, forKey: .unreadCount) ?? 0)
        lastMessagePreview = try c.decodeIfPresent(String.self, forKey: .lastMessagePreview) ?? ""
        lastMessageAtMs = try c.decodeIfPresent(Int64.self, forKey: .lastMessageAtMs) ?? 0
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(avatarEmoji, forKey: .avatarEmoji)
        try c.encodeIfPresent(avatarImageID, forKey: .avatarImageID)
        try c.encode(tagline, forKey: .tagline)
        try c.encode(rolePrompt, forKey: .rolePrompt)
        try c.encodeIfPresent(modelID, forKey: .modelID)
        try c.encode(pinned, forKey: .pinned)
        try c.encode(archived, forKey: .archived)
        try c.encode(conversationID.uuidString.lowercased(), forKey: .conversationId)
        try c.encode(createdAtMs, forKey: .createdAtMs)
        try c.encode(updatedAtMs, forKey: .updatedAtMs)
        try c.encode(unreadCount, forKey: .unreadCount)
        try c.encode(lastMessagePreview, forKey: .lastMessagePreview)
        try c.encode(lastMessageAtMs, forKey: .lastMessageAtMs)
    }
}

enum DesktopSpecialistBotError: LocalizedError, Equatable, Sendable {
    case emptyName
    case reservedMainName(String)
    case duplicateName(String)
    case emptyRolePrompt
    case storageFailure(String)

    var errorDescription: String? {
        switch self {
        case .emptyName:
            "Bot 名称不能为空"
        case .reservedMainName(let name):
            "名称「\(name)」为主化身保留名称，请换一个专职名称"
        case .duplicateName(let name):
            "已存在同名专职 Bot「\(name)」"
        case .emptyRolePrompt:
            "Bot 职责说明不能为空"
        case .storageFailure(let detail):
            "无法保存专职 Bot：\(detail)"
        }
    }
}

private struct PersistedSpecialistBotEnvelope: Codable, Sendable {
    var version: Int = 1
    var bots: [DesktopSpecialistBot] = []
    var retiredIDs: Set<String>?
}

/// Atomic JSON file-backed store for on-device Specialist Bots.
///
/// Every mutation writes atomically to disk (temp file + fsync + atomic replace) BEFORE publishing
/// the updated `bots` state in memory, so a disk failure never leaves divergent in-memory state.
@MainActor @Observable
final class DesktopSpecialistBotStore {
    nonisolated static let defaultAvatarEmoji = "🤖"
    nonisolated static let maxNameLength = 40
    nonisolated static let maxTaglineLength = 120
    nonisolated static let maxInstructionsLength = 16_000
    nonisolated static let maxPreviewLength = 120
    private nonisolated static let maxDedupMessageIDs = 32
    private nonisolated static let reservedMainNames: Set<String> = ["main", "主对话", "主化身"]

    private(set) var bots: [DesktopSpecialistBot] = []
    private(set) var activeViewedConversationID: UUID?

    @ObservationIgnored private let storageFile: URL?
    @ObservationIgnored let loadFailure: DesktopSpecialistBotError?
    @ObservationIgnored private let clockMs: () -> Int64
    @ObservationIgnored private let idGenerator: () -> String
    @ObservationIgnored private var recordedReplyMessageIDs: [String: [String]] = [:]

    init(
        storageFile: URL? = nil,
        clockMs: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1_000).rounded()) },
        idGenerator: @escaping () -> String = { UUID().uuidString.lowercased() }
    ) {
        self.storageFile = storageFile
        self.clockMs = clockMs
        self.idGenerator = idGenerator
        let loaded = Result { try Self.loadFromDisk(storageFile) }
        switch loaded {
        case .success(let envelope):
            self.bots = envelope.bots
            self.retiredIDs = envelope.retiredIDs ?? []
            self.loadFailure = nil
        case .failure:
            self.loadFailure = .storageFailure("原有专职 Bot 数据无法读取，原文件已保留。")
        }
    }

    @ObservationIgnored private var retiredIDs = Set<String>()

    func syncedBot(id: String) throws -> DesktopSpecialistBot? {
        if let existing = find(id: id) { return existing }
        guard DesktopSyncText.validBot(id) else { throw DesktopCloudError.invalidResponse }
        guard !retiredIDs.contains(id) else { return nil }
        let conversation = DesktopChatSyncMessage.stableID("chat.bot:" + id)
        let now = clockMs()
        let bot = DesktopSpecialistBot(id: id, name: "同步助手 \(conversation.uuidString.prefix(6))",
            rolePrompt: "继续本会话的专职工作。", conversationID: conversation, createdAtMs: now, updatedAtMs: now)
        try restore(bot)
        return bot
    }

    // Keep all conversation IDs registered for bot isolation, including archived profiles.
    func list() -> [DesktopSpecialistBot] {
        bots.filter { !$0.archived }.sorted { $0.pinned && !$1.pinned }
    }

    func find(id: String?) -> DesktopSpecialistBot? {
        guard let clean = id?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else { return nil }
        return bots.first { $0.id == clean }
    }

    func find(conversationID: UUID?) -> DesktopSpecialistBot? {
        guard let conversationID else { return nil }
        return bots.first { $0.conversationID == conversationID }
    }

    func find(idOrName query: String?) -> DesktopSpecialistBot? {
        guard let clean = query?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else { return nil }
        if let exactID = bots.first(where: { $0.id == clean }) { return exactID.archived ? nil : exactID }
        return bots.first { !$0.archived && $0.name.caseInsensitiveCompare(clean) == .orderedSame }
    }

    @discardableResult
    func create(
        name: String,
        rolePrompt: String,
        avatarEmoji: String = DesktopSpecialistBotStore.defaultAvatarEmoji,
        tagline: String = "",
        conversationID: UUID? = nil,
        avatar: DesktopBotAvatarChange = .unchanged
    ) throws -> DesktopSpecialistBot {
        let cleanName = Self.clamp(name.trimmingCharacters(in: .whitespacesAndNewlines), limit: Self.maxNameLength)
        guard !cleanName.isEmpty else { throw DesktopSpecialistBotError.emptyName }
        guard !Self.isReservedMainName(cleanName) else { throw DesktopSpecialistBotError.reservedMainName(cleanName) }
        guard !bots.contains(where: { $0.name.caseInsensitiveCompare(cleanName) == .orderedSame }) else {
            throw DesktopSpecialistBotError.duplicateName(cleanName)
        }
        let cleanPrompt = Self.clamp(rolePrompt.trimmingCharacters(in: .whitespacesAndNewlines), limit: Self.maxInstructionsLength)
        guard !cleanPrompt.isEmpty else { throw DesktopSpecialistBotError.emptyRolePrompt }
        let cleanEmoji = Self.normalizeEmoji(avatarEmoji)
        let cleanTagline = Self.clamp(tagline.trimmingCharacters(in: .whitespacesAndNewlines), limit: Self.maxTaglineLength)
        let now = clockMs()
        let bot = DesktopSpecialistBot(
            id: idGenerator(),
            name: cleanName,
            avatarEmoji: cleanEmoji,
            tagline: cleanTagline,
            rolePrompt: cleanPrompt,
            conversationID: conversationID ?? UUID(),
            createdAtMs: now,
            updatedAtMs: now,
            unreadCount: 0,
            lastMessagePreview: "",
            lastMessageAtMs: 0
        )
        return try saveProfile(bot, replacing: nil, avatar: avatar)
    }

    @discardableResult
    func update(
        id: String,
        name: String? = nil,
        avatarEmoji: String? = nil,
        tagline: String? = nil,
        rolePrompt: String? = nil,
        pinned: Bool? = nil,
        archived: Bool? = nil,
        modelID: UUID? = nil,
        clearModel: Bool = false,
        avatar: DesktopBotAvatarChange = .unchanged
    ) throws -> DesktopSpecialistBot? {
        guard let index = bots.firstIndex(where: { $0.id == id }) else { return nil }
        let existing = bots[index]

        let resolvedName: String
        if let name {
            let clean = Self.clamp(name.trimmingCharacters(in: .whitespacesAndNewlines), limit: Self.maxNameLength)
            guard !clean.isEmpty else { throw DesktopSpecialistBotError.emptyName }
            guard !Self.isReservedMainName(clean) else { throw DesktopSpecialistBotError.reservedMainName(clean) }
            guard !bots.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(clean) == .orderedSame }) else {
                throw DesktopSpecialistBotError.duplicateName(clean)
            }
            resolvedName = clean
        } else {
            resolvedName = existing.name
        }

        let resolvedEmoji = avatarEmoji.map(Self.normalizeEmoji) ?? existing.avatarEmoji
        let resolvedTagline = tagline.map { Self.clamp($0.trimmingCharacters(in: .whitespacesAndNewlines), limit: Self.maxTaglineLength) }
            ?? existing.tagline
        let resolvedPrompt: String
        if let rolePrompt {
            let clean = Self.clamp(rolePrompt.trimmingCharacters(in: .whitespacesAndNewlines), limit: Self.maxInstructionsLength)
            guard !clean.isEmpty else { throw DesktopSpecialistBotError.emptyRolePrompt }
            resolvedPrompt = clean
        } else {
            resolvedPrompt = existing.rolePrompt
        }

        var updated = existing
        updated.name = resolvedName
        updated.avatarEmoji = resolvedEmoji
        updated.tagline = resolvedTagline
        updated.rolePrompt = resolvedPrompt
        if let pinned { updated.pinned = pinned }
        if let archived { updated.archived = archived }
        if clearModel { updated.modelID = nil }
        else if let modelID { updated.modelID = modelID }
        if case .unchanged = avatar, updated == existing { return existing }
        updated.updatedAtMs = clockMs()

        return try saveProfile(updated, replacing: index, avatar: avatar)
    }

    private func saveProfile(_ profile: DesktopSpecialistBot, replacing index: Int?,
                             avatar: DesktopBotAvatarChange) throws -> DesktopSpecialistBot {
        var bot = profile
        let old = bot.avatarAsset
        switch avatar {
        case .unchanged: break
        case .clear:
            bot.avatarImageID = nil
            bot.avatarDirectory = nil
        case .replace(let image):
            guard let storageFile else { throw DesktopSpecialistBotError.storageFailure("头像目录不可用") }
            let directory = Self.avatarDirectory(for: storageFile)
            bot.avatarImageID = UUID()
            bot.avatarDirectory = directory
            guard let new = bot.avatarAsset else { throw DesktopSpecialistBotError.storageFailure("无法保存头像") }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try image.data.write(to: new.url, options: .atomic)
            } catch {
                throw DesktopSpecialistBotError.storageFailure(error.localizedDescription)
            }
        }
        var next = bots
        if let index { next[index] = bot } else { next.append(bot) }
        do { try commit(next) }
        catch {
            if case .replace = avatar { removeUnusedAvatar(bot.avatarAsset) }
            throw error
        }
        if old != bot.avatarAsset { removeUnusedAvatar(old) }
        return bot
    }

    private static func avatarDirectory(for file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent("avatars", isDirectory: true)
    }

    func removeUnusedAvatar(_ asset: DesktopAvatarAsset?) {
        guard let asset, !bots.contains(where: { $0.avatarImageID == asset.id }) else { return }
        try? FileManager.default.removeItem(at: asset.url)
        Task { await DesktopAvatarDecoder.shared.evict(assetID: asset.id) }
    }

    @discardableResult
    func delete(id: String, deferAvatarCleanup: Bool = false) throws -> DesktopSpecialistBot? {
        guard let existing = bots.first(where: { $0.id == id }) else { return nil }
        let next = bots.filter { $0.id != id }
        try commit(next)
        if !deferAvatarCleanup { removeUnusedAvatar(existing.avatarAsset) }
        recordedReplyMessageIDs.removeValue(forKey: id)
        if activeViewedConversationID == existing.conversationID {
            activeViewedConversationID = nil
        }
        return existing
    }

    func restore(_ bot: DesktopSpecialistBot) throws {
        try commit(bots + [bot])
    }

    func setActiveViewedConversation(_ conversationID: UUID?) {
        activeViewedConversationID = conversationID
        if let conversationID {
            _ = markRead(conversationID: conversationID)
        }
    }

    func clearActiveViewedConversation(_ conversationID: UUID?) {
        guard let conversationID, activeViewedConversationID == conversationID else { return }
        activeViewedConversationID = nil
    }

    func isConversationCurrentlyViewed(_ conversationID: UUID) -> Bool {
        activeViewedConversationID == conversationID
    }

    @discardableResult
    func markRead(botID: String) -> Bool {
        guard let index = bots.firstIndex(where: { $0.id == botID }) else { return false }
        return markRead(at: index)
    }

    @discardableResult
    func markRead(conversationID: UUID) -> Bool {
        guard let index = bots.firstIndex(where: { $0.conversationID == conversationID }) else { return false }
        return markRead(at: index)
    }

    private func markRead(at index: Int) -> Bool {
        guard bots.indices.contains(index), bots[index].unreadCount > 0 else { return false }
        var next = bots
        next[index].unreadCount = 0
        return tryCommitReplyState(next)
    }

    /// Updates `lastMessagePreview`/`lastMessageAtMs` (guarded against out-of-order timestamps)
    /// and increments `unreadCount` when the user is not currently viewing this bot's conversation.
    /// Idempotent per `messageID`.
    @discardableResult
    func recordIncomingReply(
        conversationID: UUID,
        preview: String,
        timestampMs: Int64? = nil,
        messageID: String? = nil,
        incrementUnreadIfNotViewed: Bool = true
    ) -> DesktopSpecialistBot? {
        guard let index = bots.firstIndex(where: { $0.conversationID == conversationID }) else { return nil }
        let existing = bots[index]
        let normalizedMessageID = messageID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let normalizedMessageID, !normalizedMessageID.isEmpty,
           recordedReplyMessageIDs[existing.id]?.contains(normalizedMessageID) == true {
            return existing
        }

        let resolvedTimestamp = timestampMs ?? clockMs()
        let shouldIncrementUnread = incrementUnreadIfNotViewed && activeViewedConversationID != conversationID
        var updated = existing
        if shouldIncrementUnread {
            updated.unreadCount = existing.unreadCount + 1
        }
        if resolvedTimestamp >= existing.lastMessageAtMs {
            let cleaned = Self.sanitizePreview(preview)
            if !cleaned.isEmpty {
                updated.lastMessagePreview = cleaned
            }
        }
        updated.lastMessageAtMs = max(existing.lastMessageAtMs, resolvedTimestamp)

        if updated != existing {
            var next = bots
            next[index] = updated
            guard tryCommitReplyState(next) else { return nil }
        }

        if let normalizedMessageID, !normalizedMessageID.isEmpty {
            var recent = recordedReplyMessageIDs[existing.id] ?? []
            recent.append(normalizedMessageID)
            if recent.count > Self.maxDedupMessageIDs {
                recent.removeFirst(recent.count - Self.maxDedupMessageIDs)
            }
            recordedReplyMessageIDs[existing.id] = recent
        }
        return updated
    }

    func hasUnreadExcluding(_ conversationID: UUID?) -> Bool {
        bots.contains { !$0.archived && $0.conversationID != conversationID && $0.unreadCount > 0 }
    }

    func totalUnreadCount(excluding conversationID: UUID? = nil) -> Int {
        bots.reduce(0) { sum, bot in
            bot.archived || bot.conversationID == conversationID ? sum : sum + bot.unreadCount
        }
    }

    // MARK: - Persistence (Atomic write before publish)

    private func commit(_ next: [DesktopSpecialistBot]) throws {
        if let loadFailure { throw loadFailure }
        let retired = retiredIDs.union(bots.map(\.id)).subtracting(next.map(\.id))
        if let file = storageFile {
            let directory = file.deletingLastPathComponent()
            let fm = FileManager.default
            do {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: file.path, isDirectory: &isDir), isDir.boolValue {
                    throw DesktopSpecialistBotError.storageFailure("目标存储路径是目录而非文件")
                }
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let data = try encoder.encode(PersistedSpecialistBotEnvelope(version: 1, bots: next, retiredIDs: retired.isEmpty ? nil : retired))
                let tmpURL = directory.appendingPathComponent("specialist-bots-\(UUID().uuidString).tmp")
                defer { try? fm.removeItem(at: tmpURL) }
                fm.createFile(atPath: tmpURL.path, contents: nil)
                let handle = try FileHandle(forWritingTo: tmpURL)
                do {
                    try handle.write(contentsOf: data)
                    try handle.synchronize()
                    try handle.close()
                } catch {
                    try? handle.close()
                    throw error
                }
                if Darwin.rename(tmpURL.path, file.path) != 0 {
                    let code = errno
                    throw DesktopSpecialistBotError.storageFailure(String(cString: strerror(code)))
                }
            } catch let error as DesktopSpecialistBotError {
                throw error
            } catch {
                throw DesktopSpecialistBotError.storageFailure(error.localizedDescription)
            }
        }
        retiredIDs = retired
        bots = next
    }

    private func tryCommitReplyState(_ next: [DesktopSpecialistBot]) -> Bool {
        do {
            try commit(next)
            return true
        } catch {
            return false
        }
    }

    private static func loadFromDisk(_ file: URL?) throws -> PersistedSpecialistBotEnvelope {
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return .init() }
        let data = try Data(contentsOf: file)
        var envelope = try JSONDecoder().decode(PersistedSpecialistBotEnvelope.self, from: data)
        var seenIDs = Set<String>()
        envelope.bots = envelope.bots.compactMap { bot in
            let trimmedID = bot.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedName = bot.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty, !trimmedName.isEmpty, seenIDs.insert(trimmedID).inserted else { return nil }
            var normalized = bot
            normalized.avatarEmoji = normalizeEmoji(bot.avatarEmoji)
            if bot.avatarImageID != nil { normalized.avatarDirectory = avatarDirectory(for: file) }
            normalized.unreadCount = max(0, bot.unreadCount)
            return normalized
        }
        return envelope
    }

    // MARK: - Helpers & Prompt Builder

    nonisolated static func isReservedMainName(_ name: String) -> Bool {
        reservedMainNames.contains(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    nonisolated static func normalizeEmoji(_ raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return defaultAvatarEmoji }
        return String(trimmed.prefix(8))
    }

    nonisolated static func sanitizePreview(_ raw: String) -> String {
        let stripped = stripAssistantBubbleSplitMarkers(text: raw)
        let collapsed = stripped
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > maxPreviewLength else { return collapsed }
        return String(collapsed.prefix(maxPreviewLength - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    private nonisolated static func clamp(_ text: String, limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit))
    }

    /// Builds the isolated system prompt for a Specialist Bot conversation.
    /// Keeps `<host-core-discipline>` (Layer 1) intact while completely replacing the main persona's
    /// `<agent-soul>` and never inheriting main-session Layer 4A `<operating-guide>`.
    static func buildSystemPrompt(
        for bot: DesktopSpecialistBot,
        version: DesktopPromptRendererVersion = DesktopSoulPromptV2Catalog.defaultRendererVersion
    ) -> String {
        let layer1: String = switch version {
        case .v1:
            DesktopAgentSoulStore.hostCoreDisciplineV1
        case .v2:
            DesktopSoulPromptV2Catalog.hostCoreDiscipline.trimmingCharacters(in: .newlines)
        }
        var lines: [String] = [
            layer1,
            "",
            "**专职 Bot 身份与职责（Specialist Bot）**",
            "- 你是专职小 Bot「\(bot.name)」（头像标识：\(bot.avatarEmoji)，bot_id：\(bot.id)），与用户的主化身协同工作，但拥有独立的对话流与职责边界。"
        ]
        let trimmedTagline = bot.tagline.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTagline.isEmpty {
            lines.append("- 一句话定位：\(trimmedTagline)")
        }
        lines.append("- 你的核心职责、专业边界与说话口吻：")
        lines.append("<specialist_bot_instructions>")
        lines.append(bot.rolePrompt.trimmingCharacters(in: .whitespacesAndNewlines))
        lines.append("</specialist_bot_instructions>")
        lines.append("- 你默认共享全局核心记忆、当前模型和完整工具能力；底层诚实执行守则始终生效，不虚构未执行的工具结果。")
        lines.append("- 如需与其他专职 Bot 配合，可调用 `bot_list` 查看成员并用 `bot_send_message` 协作；如需向主化身汇报，可调用 `bot_send_message(target=\"main\", ...)`。你无权创建新的专职 Bot，也不要修改主化身人设。")
        return lines.joined(separator: "\n")
    }
}

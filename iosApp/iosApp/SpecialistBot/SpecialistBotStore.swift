import Darwin
import ImageIO
import UniformTypeIdentifiers
import Foundation
import Observation
import os

private let specialistBotLogger = Logger(subsystem: "app.amber.ios", category: "SpecialistBotStore")

/// Persistent profile for an optional on-device Specialist Bot (专职小 Bot).
///
/// The main persona is always owned exclusively by `AgentSoulStore` + `AmberPersonaStore`
/// and is never stored in this list.
struct SpecialistBot: Codable, Identifiable, Equatable, Hashable, Sendable {
    let id: String
    var name: String
    var avatarEmoji: String
    fileprivate(set) var avatarFileName: String?
    var tagline: String
    var instructions: String
    let conversationId: String
    var createdAtMs: Int64
    var updatedAtMs: Int64
    var archived = false
    var pinned = false
    var modelID: String?
    var unreadCount: Int
    var lastMessagePreview: String
    var lastMessageAtMs: Int64
    fileprivate var recentReplyMessageIds: [String] = []

    init(
        id: String,
        name: String,
        avatarEmoji: String = SpecialistBotStore.defaultAvatarEmoji,
        tagline: String = "",
        instructions: String = "",
        conversationId: String,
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
        self.instructions = instructions
        self.conversationId = conversationId
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.unreadCount = unreadCount
        self.lastMessagePreview = lastMessagePreview
        self.lastMessageAtMs = lastMessageAtMs
    }

    private enum CodingKeys: String, CodingKey {
        case archived, pinned, modelID
        case id, name, avatarEmoji, avatarFileName, tagline, instructions, conversationId
        case createdAtMs, updatedAtMs, unreadCount, lastMessagePreview, lastMessageAtMs, recentReplyMessageIds
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        avatarEmoji = try c.decodeIfPresent(String.self, forKey: .avatarEmoji) ?? SpecialistBotStore.defaultAvatarEmoji
        avatarFileName = try c.decodeIfPresent(String.self, forKey: .avatarFileName)
        tagline = try c.decodeIfPresent(String.self, forKey: .tagline) ?? ""
        instructions = try c.decodeIfPresent(String.self, forKey: .instructions) ?? ""
        conversationId = try c.decode(String.self, forKey: .conversationId)
        createdAtMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtMs) ?? 0
        updatedAtMs = try c.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
        archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        modelID = try c.decodeIfPresent(String.self, forKey: .modelID)
        unreadCount = max(0, try c.decodeIfPresent(Int.self, forKey: .unreadCount) ?? 0)
        lastMessagePreview = try c.decodeIfPresent(String.self, forKey: .lastMessagePreview) ?? ""
        lastMessageAtMs = try c.decodeIfPresent(Int64.self, forKey: .lastMessageAtMs) ?? 0
        recentReplyMessageIds = try c.decodeIfPresent([String].self, forKey: .recentReplyMessageIds) ?? []
    }
}

enum SpecialistBotStoreError: LocalizedError, Equatable {
    case invalidAvatar
    case emptyName
    case reservedMainName(String)
    case duplicateName(String)
    case emptyInstructions
    case storageWriteFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidAvatar: return "无法读取头像，请选择有效的图片文件。"
        case .emptyName:
            return IOSAppLocalization.string("Bot 名称不能为空", defaultValue: "Bot 名称不能为空")
        case .reservedMainName(let name):
            return "名称「\(name)」为主化身保留名称，请换一个专职名称"
        case .duplicateName(let name):
            return "已存在同名专职 Bot「\(name)」"
        case .emptyInstructions:
            return IOSAppLocalization.string("Bot 职责说明不能为空", defaultValue: "Bot 职责说明不能为空")
        case .storageWriteFailed(let detail):
            return detail.isEmpty ? "无法保存专职 Bot，请检查设备存储后重试。" : detail
        }
    }
}

private struct PersistedSpecialistBotEnvelope: Codable {
    var version: Int = 1
    var bots: [SpecialistBot] = []
    var retiredConversations: Set<String>?
}

/// Atomic JSON file-backed store for on-device Specialist Bots.
///
/// Persist-before-publish guarantee: every mutation atomically writes and fsyncs the JSON
/// envelope to disk before updating `bots`. If disk persistence fails, the previous state
/// remains intact and the error is surfaced to the caller.
@MainActor
@Observable
final class SpecialistBotStore {
    static let shared = SpecialistBotStore()

    nonisolated static let directoryName = "specialist_bots"
    nonisolated static let fileName = "specialist_bots.json"
    nonisolated static let defaultAvatarEmoji = "🤖"
    nonisolated static let maxNameLength = 40
    nonisolated static let maxTaglineLength = 120
    nonisolated static let maxInstructionsLength = 16_000
    nonisolated static let maxPreviewLength = 120
    nonisolated static let presetEmojis: [String] = [
        "🤖", "💰", "📅", "📚", "✍️", "🔍", "🎯", "💪", "🍳", "✈️"
    ]
    private static let maxDedupMessageIds = 32
    private static let mainConversationDefaultsKey = "app.amber.ios.specialistBots.mainConversationId"

    private nonisolated static let reservedMainNames: Set<String> = ["main", "主对话", "主化身"]

    // An old task must never gain main-session privileges when its Bot is deleted.
    private var retiredConversations = Set<String>()
    private var directoryUnavailable = false

    func miniAppBotId(_ conversationId: String) throws -> String? {
        guard !directoryUnavailable, !conversationId.isEmpty,
              !retiredConversations.contains(AmberHubStore.shared.wakeMemoryOwner(for: conversationId).lowercased()) else { throw MiniAppFailure.denied }
        return findByConversationId(conversationId)?.id
    }

    private(set) var bots: [SpecialistBot] = []
    private(set) var activeViewedConversationId: String?

    @ObservationIgnored private let storageURL: URL?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let clock: () -> Int64
    @ObservationIgnored private let idGenerator: () -> String

    /// Optional testing hook to simulate atomic write failures without mutating real disk permissions.
    @ObservationIgnored var atomicWriteOverrideForTesting: ((Data, URL) throws -> Void)?

    init(
        storageURL: URL? = SpecialistBotStore.defaultStorageURL(),
        userDefaults: UserDefaults = .standard,
        clock: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) },
        idGenerator: @escaping () -> String = { UUID().uuidString.lowercased() }
    ) {
        self.storageURL = storageURL
        self.defaults = userDefaults
        self.clock = clock
        self.idGenerator = idGenerator
        let saved = Self.loadFromDisk(at: storageURL)
        self.bots = saved?.bots ?? []
        retiredConversations = saved?.retiredConversations ?? []
        directoryUnavailable = saved == nil
    }

    static func defaultStorageURL() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return docs
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent(fileName)
    }

    // MARK: - Main Conversation Anchor

    /// Persisted local main persona conversation ID used for safe fallback when leaving or deleting a Specialist Bot.
    var mainConversationId: String? {
        get {
            guard let raw = defaults.string(forKey: Self.mainConversationDefaultsKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else {
                return nil
            }
            return raw
        }
        set {
            let clean = newValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let clean, !clean.isEmpty {
                defaults.set(clean, forKey: Self.mainConversationDefaultsKey)
            } else {
                defaults.removeObject(forKey: Self.mainConversationDefaultsKey)
            }
        }
    }

    func rememberMainConversationIfApplicable(_ conversationId: String?) {
        guard let clean = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !clean.isEmpty,
              canSyncPrimary(clean) else {
            return
        }
        if mainConversationId != clean {
            mainConversationId = clean
        }
    }

    // MARK: - Queries

    func list() -> [SpecialistBot] {
        bots.filter { !$0.archived }.sorted { $0.pinned && !$1.pinned }
    }

    func findById(_ id: String?) -> SpecialistBot? {
        guard let clean = id?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else {
            return nil
        }
        return bots.first { $0.id.caseInsensitiveCompare(clean) == .orderedSame }
    }

    func findByConversationId(_ conversationId: String?) -> SpecialistBot? {
        guard let clean = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else {
            return nil
        }
        let owner = AmberHubStore.shared.wakeMemoryOwner(for: clean)
        return bots.first { $0.conversationId.caseInsensitiveCompare(owner) == .orderedSame }
    }

    func findByIdOrName(_ query: String?) -> SpecialistBot? {
        guard let clean = query?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else {
            return nil
        }
        if let byId = bots.first(where: { !$0.archived && $0.id.caseInsensitiveCompare(clean) == .orderedSame }) {
            return byId
        }
        return bots.first { !$0.archived && $0.name.caseInsensitiveCompare(clean) == .orderedSame }
    }

    func canSyncPrimary(_ id: String) -> Bool {
        let owner = AmberHubStore.shared.wakeMemoryOwner(for: id)
        return !directoryUnavailable && !retiredConversations.contains(owner.lowercased()) && findByConversationId(id) == nil
    }

    func memoryAgentId(for conversationId: String?) -> String {
        findByConversationId(conversationId).map { "bot:\($0.id)" } ?? "global"
    }

    func isSpecialistBotConversation(_ conversationId: String?) -> Bool {
        findByConversationId(conversationId) != nil
    }

    func hasUnreadExcluding(currentConversationId: String?) -> Bool {
        let normalizedCurrent = currentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return bots.contains { bot in
            !bot.archived && bot.unreadCount > 0 && bot.conversationId.lowercased() != normalizedCurrent
        }
    }

    func isConversationCurrentlyViewed(_ conversationId: String) -> Bool {
        guard let active = activeViewedConversationId else { return false }
        return active.caseInsensitiveCompare(conversationId) == .orderedSame
    }

    // MARK: - CRUD (Atomic Persist-Before-Publish)

    // Chat sync carries a bot identity, never remote persona instructions.
    func syncedBot(id: String) throws -> SpecialistBot? {
        if let bot = findById(id) {
            guard bot.id == id else { throw CocoaError(.fileReadCorruptFile) }
            return bot
        }
        guard !directoryUnavailable, !id.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let conversation = IOSChatSync.stableID("chat.bot:\(id)").toHexDashString()
        guard !retiredConversations.contains(conversation) else { return nil }
        let now = clock()
        let bot = SpecialistBot(id: id, name: "同步助手 \(conversation.prefix(6))", instructions: "继续本会话的专职工作。",
            conversationId: conversation, createdAtMs: now, updatedAtMs: now)
        try commit(bots + [bot])
        return bot
    }

    @discardableResult
    func create(
        name: String,
        instructions: String,
        avatarEmoji: String = SpecialistBotStore.defaultAvatarEmoji,
        tagline: String = ""
    ) throws -> SpecialistBot {
        try insert(name: name, instructions: instructions, avatarEmoji: avatarEmoji, tagline: tagline, fileName: nil)
    }

    @discardableResult
    func create(name: String, instructions: String, avatarEmoji: String = SpecialistBotStore.defaultAvatarEmoji,
                tagline: String = "", avatar: SpecialistBotAvatarChange) async throws -> SpecialistBot {
        let fileName = try await stageAvatar(avatar)
        defer { removeAvatar(fileName) }
        return try insert(name: name, instructions: instructions, avatarEmoji: avatarEmoji, tagline: tagline, fileName: fileName)
    }

    private func insert(name: String, instructions: String, avatarEmoji: String, tagline: String,
                        fileName: String?) throws -> SpecialistBot {
        let cleanName = Self.clamp(name.trimmingCharacters(in: .whitespacesAndNewlines), limit: Self.maxNameLength)
        guard !cleanName.isEmpty else { throw SpecialistBotStoreError.emptyName }
        guard !Self.isReservedMainName(cleanName) else {
            throw SpecialistBotStoreError.reservedMainName(cleanName)
        }
        guard !bots.contains(where: { $0.name.caseInsensitiveCompare(cleanName) == .orderedSame }) else {
            throw SpecialistBotStoreError.duplicateName(cleanName)
        }
        let cleanInstructions = Self.clamp(
            instructions.trimmingCharacters(in: .whitespacesAndNewlines),
            limit: Self.maxInstructionsLength
        )
        guard !cleanInstructions.isEmpty else { throw SpecialistBotStoreError.emptyInstructions }

        let now = clock()
        var bot = SpecialistBot(
            id: idGenerator(),
            name: cleanName,
            avatarEmoji: Self.normalizeEmoji(avatarEmoji),
            tagline: Self.clamp(tagline.trimmingCharacters(in: .whitespacesAndNewlines), limit: Self.maxTaglineLength),
            instructions: cleanInstructions,
            conversationId: generateValidUUIDString(),
            createdAtMs: now,
            updatedAtMs: now,
            unreadCount: 0,
            lastMessagePreview: "",
            lastMessageAtMs: 0
        )
        bot.avatarFileName = fileName
        try commit(bots + [bot])
        return bot
    }

    @discardableResult
    func update(
        id: String,
        name: String? = nil,
        avatarEmoji: String? = nil,
        tagline: String? = nil,
        instructions: String? = nil
    ) throws -> SpecialistBot? {
        try edit(id: id, name: name, avatarEmoji: avatarEmoji, tagline: tagline, instructions: instructions,
                 keepAvatar: true, fileName: nil)
    }

    @discardableResult
    func update(id: String, name: String? = nil, avatarEmoji: String? = nil, tagline: String? = nil,
                instructions: String? = nil, avatar: SpecialistBotAvatarChange) async throws -> SpecialistBot? {
        if case .keep = avatar {
            return try update(id: id, name: name, avatarEmoji: avatarEmoji, tagline: tagline, instructions: instructions)
        }
        let fileName = try await stageAvatar(avatar)
        defer { removeAvatar(fileName) }
        return try edit(id: id, name: name, avatarEmoji: avatarEmoji, tagline: tagline, instructions: instructions,
                        keepAvatar: false, fileName: fileName)
    }

    private func edit(id: String, name: String?, avatarEmoji: String?, tagline: String?, instructions: String?,
                      keepAvatar: Bool, fileName: String?) throws -> SpecialistBot? {
        guard let existingIndex = bots.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        let existing = bots[existingIndex]

        let resolvedName: String
        if let name {
            let clean = Self.clamp(name.trimmingCharacters(in: .whitespacesAndNewlines), limit: Self.maxNameLength)
            guard !clean.isEmpty else { throw SpecialistBotStoreError.emptyName }
            guard !Self.isReservedMainName(clean) else {
                throw SpecialistBotStoreError.reservedMainName(clean)
            }
            guard !bots.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(clean) == .orderedSame }) else {
                throw SpecialistBotStoreError.duplicateName(clean)
            }
            resolvedName = clean
        } else {
            resolvedName = existing.name
        }

        let resolvedEmoji = avatarEmoji.map(Self.normalizeEmoji) ?? existing.avatarEmoji
        let resolvedTagline = tagline.map {
            Self.clamp($0.trimmingCharacters(in: .whitespacesAndNewlines), limit: Self.maxTaglineLength)
        } ?? existing.tagline
        let resolvedInstructions: String
        if let instructions {
            let clean = Self.clamp(
                instructions.trimmingCharacters(in: .whitespacesAndNewlines),
                limit: Self.maxInstructionsLength
            )
            guard !clean.isEmpty else { throw SpecialistBotStoreError.emptyInstructions }
            resolvedInstructions = clean
        } else {
            resolvedInstructions = existing.instructions
        }

        if keepAvatar, resolvedName == existing.name &&
            resolvedEmoji == existing.avatarEmoji &&
            resolvedTagline == existing.tagline &&
            resolvedInstructions == existing.instructions {
            return existing
        }

        var updated = existing
        updated.name = resolvedName
        updated.avatarEmoji = resolvedEmoji
        updated.tagline = resolvedTagline
        updated.instructions = resolvedInstructions
        updated.updatedAtMs = clock()

        if !keepAvatar { updated.avatarFileName = fileName }
        let saved = try save(updated, index: existingIndex)
        if !keepAvatar { removeAvatar(existing.avatarFileName) }
        return saved
    }

    func setState(id: String, pinned: Bool? = nil, archived: Bool? = nil, modelID: String? = nil) throws -> SpecialistBot? {
        guard let index = bots.firstIndex(where: { $0.id == id }) else { return nil }
        var updated = bots[index]
        if let pinned { updated.pinned = pinned }
        if let archived { updated.archived = archived }
        if let modelID { updated.modelID = modelID.isEmpty ? nil : modelID }
        guard updated != bots[index] else { return updated }
        updated.updatedAtMs = clock()
        return try save(updated, index: index)
    }

    func avatarURL(_ fileName: String?) -> URL? {
        guard let fileName, let storageURL, fileName.hasSuffix(".png"),
              UUID(uuidString: String(fileName.dropLast(4))) != nil else { return nil }
        return storageURL.deletingLastPathComponent()
            .appendingPathComponent("SpecialistBotAvatars", isDirectory: true)
            .appendingPathComponent(fileName)
    }

    private func removeAvatar(_ name: String?) {
        guard let url = avatarURL(name), !bots.contains(where: { $0.avatarFileName == name }) else { return }
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile { }
        catch { specialistBotLogger.warning("Could not remove replaced Bot avatar") }
        Task { await AmberPersonaMotionFrameCache.shared.invalidate(url: url) }
    }

    // Finish the large write before looking up a mutable index or reading the latest Bot.
    // On validation or commit failure the caller removes only the unreferenced file.
    private func stageAvatar(_ avatar: SpecialistBotAvatarChange) async throws -> String? {
        guard case .replace(let image) = avatar else { return nil }
        let name = UUID().uuidString + ".png"
        guard let url = avatarURL(name) else { throw SpecialistBotStoreError.storageWriteFailed("") }
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try image.data.write(to: url, options: .atomic)
        }.value
        return name
    }

    private func save(_ bot: SpecialistBot, index: Int) throws -> SpecialistBot {
        var next = bots
        next[index] = bot
        try commit(next)
        return bot
    }

    @discardableResult
    func delete(id: String) throws -> SpecialistBot? {
        guard let existing = bots.first(where: { $0.id == id }) else {
            return nil
        }
        let nextList = bots.filter { $0.id != id }
        try commit(nextList, retiring: existing.conversationId)
        removeAvatar(existing.avatarFileName)
        if let active = activeViewedConversationId,
           active.caseInsensitiveCompare(existing.conversationId) == .orderedSame {
            activeViewedConversationId = nil
        }
        return existing
    }

    // MARK: - Viewed State & Unread Tracking

    func setActiveViewedConversation(_ conversationId: String?) {
        let clean = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalized = (clean?.isEmpty == false) ? clean : nil
        activeViewedConversationId = normalized
        if let normalized {
            if let index = bots.firstIndex(where: { $0.conversationId.caseInsensitiveCompare(normalized) == .orderedSame }) {
                _ = markReadAtIndex(index)
            } else {
                rememberMainConversationIfApplicable(normalized)
            }
        }
    }

    func clearActiveViewedConversation(_ conversationId: String?) {
        guard let clean = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !clean.isEmpty,
              let active = activeViewedConversationId,
              active.caseInsensitiveCompare(clean) == .orderedSame else {
            return
        }
        activeViewedConversationId = nil
    }

    @discardableResult
    func markRead(botId: String) -> Bool {
        guard let index = bots.firstIndex(where: { $0.id == botId }) else { return false }
        return markReadAtIndex(index)
    }

    private func markReadAtIndex(_ index: Int) -> Bool {
        guard bots.indices.contains(index) else { return false }
        let existing = bots[index]
        guard existing.unreadCount > 0 else { return false }
        var nextList = bots
        var updated = existing
        updated.unreadCount = 0
        nextList[index] = updated
        return tryCommitReplyState(nextList)
    }

    /// Updates `lastMessagePreview` / `lastMessageAtMs` (with out-of-order guard) and increments
    /// `unreadCount` when the user is not currently viewing this bot's conversation.
    ///
    /// Idempotent per `messageId` so callers across run hooks and relay routers never double-count.
    @discardableResult
    func recordIncomingReply(
        conversationId: String,
        preview: String,
        timestampMs: Int64? = nil,
        messageId: String? = nil,
        incrementUnreadIfNotViewed: Bool = true
    ) -> SpecialistBot? {
        guard let index = bots.firstIndex(where: { $0.conversationId.caseInsensitiveCompare(conversationId) == .orderedSame }) else {
            return nil
        }
        let existing = bots[index]
        let rawMessageId = messageId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedMessageId = (rawMessageId?.isEmpty == false) ? rawMessageId : nil
        if let normalizedMessageId,
           existing.recentReplyMessageIds.contains(normalizedMessageId) {
            return existing
        }

        let effectiveTs = timestampMs ?? clock()
        let isViewed = activeViewedConversationId.map {
            $0.caseInsensitiveCompare(existing.conversationId) == .orderedSame
        } ?? false
        let shouldIncrementUnread = incrementUnreadIfNotViewed && !isViewed

        var updated = existing
        if shouldIncrementUnread {
            updated.unreadCount += 1
        }
        if effectiveTs >= existing.lastMessageAtMs {
            let cleaned = Self.sanitizePreview(preview)
            if !cleaned.isEmpty {
                updated.lastMessagePreview = cleaned
            }
            updated.lastMessageAtMs = effectiveTs
        }
        if let normalizedMessageId {
            updated.recentReplyMessageIds.append(normalizedMessageId)
            if updated.recentReplyMessageIds.count > Self.maxDedupMessageIds {
                updated.recentReplyMessageIds.removeFirst(updated.recentReplyMessageIds.count - Self.maxDedupMessageIds)
            }
        }

        if updated != existing {
            var nextList = bots
            nextList[index] = updated
            guard tryCommitReplyState(nextList) else {
                return nil
            }
        }

        return updated
    }

    // MARK: - Persistence Helpers

    private func generateValidUUIDString() -> String {
        let candidate = idGenerator().trimmingCharacters(in: .whitespacesAndNewlines)
        if UUID(uuidString: candidate) != nil {
            return candidate.lowercased()
        }
        return UUID().uuidString.lowercased()
    }

    private static func loadFromDisk(at url: URL?) -> PersistedSpecialistBotEnvelope? {
        guard let url, FileManager.default.fileExists(atPath: url.path) else {
            return PersistedSpecialistBotEnvelope()
        }
        do {
            let data = try Data(contentsOf: url)
            var envelope = try JSONDecoder().decode(PersistedSpecialistBotEnvelope.self, from: data)
            var seenIds = Set<String>()
            envelope.bots = envelope.bots.compactMap { bot in
                let trimmedId = bot.id.trimmingCharacters(in: .whitespacesAndNewlines)
                let trimmedName = bot.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let trimmedConv = bot.conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedId.isEmpty, !trimmedName.isEmpty, !trimmedConv.isEmpty,
                      seenIds.insert(trimmedId).inserted else {
                    return nil
                }
                var copy = bot
                copy.avatarEmoji = normalizeEmoji(bot.avatarEmoji)
                copy.unreadCount = max(0, bot.unreadCount)
                return copy
            }
            return envelope
        } catch {
            specialistBotLogger.warning("Failed to load specialist bots from disk: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func commit(_ next: [SpecialistBot], retiring conversation: String? = nil) throws {
        var retired = retiredConversations
        if let conversation {
            retired.insert(conversation.lowercased())
            if let deleted = findByConversationId(conversation) {
                // A locally created bot has a random conversation ID, unlike the ID used on first pull.
                retired.insert(IOSChatSync.stableID("chat.bot:\(deleted.id)").toHexDashString())
            }
        }
        if let url = storageURL {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let payload: Data
            do {
                payload = try encoder.encode(PersistedSpecialistBotEnvelope(version: 1, bots: next, retiredConversations: retired))
            } catch {
                throw SpecialistBotStoreError.storageWriteFailed(error.localizedDescription)
            }
            do {
                if let override = atomicWriteOverrideForTesting {
                    try override(payload, url)
                } else {
                    try Self.writeAtomicallyWithSync(data: payload, to: url)
                }
            } catch let botError as SpecialistBotStoreError {
                throw botError
            } catch {
                throw SpecialistBotStoreError.storageWriteFailed(error.localizedDescription)
            }
        }
        retiredConversations = retired
        bots = next
    }

    private func tryCommitReplyState(_ next: [SpecialistBot]) -> Bool {
        do {
            try commit(next)
            return true
        } catch {
            specialistBotLogger.warning("Could not save specialist bot reply metadata: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private static func writeAtomicallyWithSync(data: Data, to destination: URL) throws {
        let directory = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tmpURL = directory.appendingPathComponent("specialist-bots-\(UUID().uuidString).tmp")
        var didCreateTemp = false
        defer {
            if didCreateTemp && FileManager.default.fileExists(atPath: tmpURL.path) {
                try? FileManager.default.removeItem(at: tmpURL)
            }
        }

        let created = FileManager.default.createFile(atPath: tmpURL.path, contents: nil)
        guard created else {
            throw SpecialistBotStoreError.storageWriteFailed("无法创建临时存储文件")
        }
        didCreateTemp = true

        let handle = try FileHandle(forWritingTo: tmpURL)
        do {
            try handle.write(contentsOf: data)
            if Darwin.fsync(handle.fileDescriptor) != 0 {
                let code = errno
                try? handle.close()
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }

        if Darwin.rename(tmpURL.path, destination.path) != 0 {
            let code = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        didCreateTemp = false
    }

    // MARK: - Formatting & Validation Utilities

    nonisolated static func isReservedMainName(_ name: String) -> Bool {
        reservedMainNames.contains(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    nonisolated static func normalizeEmoji(_ raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return defaultAvatarEmoji }
        return String(trimmed.prefix(8))
    }

    nonisolated static func sanitizePreview(_ raw: String) -> String {
        let collapsed = stripAssistantBubbleSplitMarkers(text: raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        if collapsed.count > maxPreviewLength {
            return String(collapsed.prefix(maxPreviewLength - 1)).trimmingCharacters(in: .whitespaces) + "…"
        }
        return collapsed
    }

    private nonisolated static func clamp(_ text: String, limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit))
    }

    /// Builds the dedicated role & instructions prompt injected for a Specialist Bot conversation.
    ///
    /// Strictly replaces the main persona's `<agent_soul_persona>` block while keeping the underlying
    /// `<agents_md>` execution discipline, global Core Memory, and full tool catalog intact.
    nonisolated static func buildSpecialistBotSystemPrompt(
        bot: SpecialistBot,
        mainPersonaName: String = AgentSoulStore.defaultDisplayName
    ) -> String {
        let trimmedMain = mainPersonaName.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeMainName = trimmedMain.isEmpty ? AgentSoulStore.defaultDisplayName : trimmedMain
        var lines: [String] = [
            "**专职 Bot 身份与职责（Specialist Bot）**",
            "- 你是专职小 Bot「\(bot.name)」（头像标识：\(bot.avatarEmoji)，bot_id：\(bot.id)），与用户的主化身「\(safeMainName)」协同工作，但拥有独立的对话流与职责边界。"
        ]
        let trimmedTagline = bot.tagline.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTagline.isEmpty {
            lines.append("- 一句话定位：\(trimmedTagline)")
        }
        lines.append("- 你的核心职责、专业边界与说话口吻：")
        lines.append("<specialist_bot_instructions>")
        lines.append(bot.instructions.trimmingCharacters(in: .whitespacesAndNewlines))
        lines.append("</specialist_bot_instructions>")
        lines.append("- 你默认共享全局核心记忆、当前模型和完整工具能力；底层诚实执行守则始终生效，不虚构未执行的工具结果。")
        lines.append("- 如需与其他专职 Bot 配合，可调用 `bot_list` 查看成员并用 `bot_send_message` 协作；如需向主化身「\(safeMainName)」汇报，可调用 `bot_send_message(target=\"main\", ...)`。你无权创建新的专职 Bot，也无法修改主化身的全局形象人设。")
        lines.append(ASSISTANT_BUBBLE_SPLIT_PROMPT)
        return lines.joined(separator: "\n")
    }
}

enum SpecialistBotAvatarChange: Sendable {
    case keep, clear, replace(SpecialistBotPortrait)

    @MainActor static func workspaceImage(_ value: Any?, workspace: IOSWorkspaceStore = .shared) async throws -> Self {
        guard let value else { return .keep }
        guard let raw = value as? String else { throw SpecialistBotStoreError.invalidAvatar }
        let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.isEmpty { return .clear }
        await workspace.hydrateAsyncIfNeeded()
        guard let record = workspace.fileRecord(idOrPath: path) else { throw SpecialistBotStoreError.invalidAvatar }
        let url = try workspace.packageFileURL(for: record)
        return .replace(try await Task.detached(priority: .userInitiated) {
            try SpecialistBotPortrait(SpecialistBotPortrait.readInput(from: url))
        }.value)
    }
}

/// A bounded square image, with the original animation timing for multi-frame sources.
struct SpecialistBotPortrait: Sendable {
    let data: Data
    let firstFrame: CGImage

    static let maxInputBytes = 12 * 1024 * 1024
    static let maxFrames = 120
    static let maxOutputBytes = 8 * 1024 * 1024

    static func readInput(from url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: maxInputBytes + 1), data.count <= maxInputBytes else {
            throw SpecialistBotStoreError.invalidAvatar
        }
        return data
    }

    init(_ input: Data) throws {
        guard input.count <= Self.maxInputBytes,
              let source = AmberAnimatedImageDecoder.imageSource(data: input),
              CGImageSourceGetCount(source) <= Self.maxFrames,
              CGImageSourceGetStatus(source) == .statusComplete,
              let metadata = AmberAnimatedImageDecoder.inspectMetadata(source: source) else {
            throw SpecialistBotStoreError.invalidAvatar
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString,
                                                                  metadata.frameCount, nil) else {
            throw SpecialistBotStoreError.invalidAvatar
        }
        if metadata.isAnimated {
            CGImageDestinationSetProperties(destination, [
                kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGLoopCount: 0]
            ] as CFDictionary)
        }
        var first: CGImage?
        for index in 0..<metadata.frameCount {
            guard output.length <= Self.maxOutputBytes else { throw SpecialistBotStoreError.invalidAvatar }
            try autoreleasepool {
                guard let frame = AmberAnimatedImageDecoder.decodeThumbnail(from: source, at: index, maxPixelSize: 320)?.cgImage
                else { throw SpecialistBotStoreError.invalidAvatar }
                let side = min(frame.width, frame.height)
                let crop = CGRect(x: (frame.width - side) / 2, y: (frame.height - side) / 2, width: side, height: side)
                guard let square = frame.cropping(to: crop) else { throw SpecialistBotStoreError.invalidAvatar }
                if index == 0 { first = square }
                let delay = Double(metadata.frameDelaysMs[index]) / 1000
                let options = [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: delay]]
                CGImageDestinationAddImage(destination, square, metadata.isAnimated ? options as CFDictionary : nil)
            }
        }
        guard CGImageDestinationFinalize(destination), output.length <= Self.maxOutputBytes, let first else {
            throw SpecialistBotStoreError.invalidAvatar
        }
        data = output as Data
        firstFrame = first
    }
}

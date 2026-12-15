import AppIntents
import CoreSpotlight
import Foundation
import UniformTypeIdentifiers

// MARK: - Privacy Redaction for Spotlight & Siri Indexing

enum IOSIndexedEntityPrivacy {
    nonisolated static let maxTitleLength = 100
    nonisolated static let maxSummaryLength = 280

    private nonisolated static let sshKeyLineRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:ssh-(?:rsa|ed25519|dss)|ecdsa-sha2-nistp(?:256|384|521))\s+[A-Za-z0-9+/=]{16,}(?:\s+\S+)?"#
    )

    private nonisolated static let hexKeySecretRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:private[_-]?key|secret[_-]?key|master[_-]?key|mnemonic|seed[_-]?phrase)\b\s*[:=]?\s*[A-Za-z0-9+/=_-]{12,}"#
    )

    /// Sanitizes user-visible text before exposing it to Spotlight / Siri / App Intents:
    /// strips markdown syntax, redacts credentials/tokens/private keys, collapses whitespace,
    /// and bounds output length.
    nonisolated static func sanitize(_ raw: String?, maxLength: Int = maxSummaryLength) -> String {
        guard let raw else { return "" }
        let stripped = AgentNoteMarkdownFormatter.stripMarkdownSyntax(raw)
        var redacted = IOSCredentialRedactor.redactCredentials(stripped)
        redacted = replacing(sshKeyLineRegex, in: redacted, with: IOSCredentialRedactor.redactionMask)
        redacted = replacing(hexKeySecretRegex, in: redacted, with: IOSCredentialRedactor.redactionMask)
        let collapsed = redacted
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "" }
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(max(1, maxLength - 1)))
            .trimmingCharacters(in: .whitespaces) + "…"
    }

    private nonisolated static func replacing(
        _ regex: NSRegularExpression,
        in text: String,
        with template: String
    ) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}

// MARK: - Read-Only Data Source Snapshot

struct IOSAmberIndexedEntitySnapshot: Sendable {
    var bots: [IOSSpecialistBotEntity]
    var tasks: [IOSActionInboxTaskEntity]
    var notes: [IOSAgentNoteEntity]

    init(
        bots: [IOSSpecialistBotEntity] = [],
        tasks: [IOSActionInboxTaskEntity] = [],
        notes: [IOSAgentNoteEntity] = []
    ) {
        self.bots = bots
        self.tasks = tasks
        self.notes = notes
    }
}

@MainActor
enum IOSAmberIndexedEntityDataSource {
    /// Optional testing hook so unit tests can supply deterministic entities without touching disk stores.
    static var testingSnapshotProvider: (@MainActor () -> IOSAmberIndexedEntitySnapshot)?

    static func specialistBots(
        store: SpecialistBotStore = .shared,
        limit: Int? = 20
    ) -> [IOSSpecialistBotEntity] {
        let items: [IOSSpecialistBotEntity]
        if let testingSnapshotProvider {
            items = testingSnapshotProvider().bots
        } else {
            items = store.bots.map(IOSSpecialistBotEntity.init(bot:))
        }
        if let limit {
            return Array(items.prefix(limit))
        }
        return items
    }

    static func actionInboxTasks(
        todoStore: PersonalTodoStore = .shared,
        intentInboxStore: AmberIntentInboxStore = .shared,
        specialistBotStore: SpecialistBotStore = .shared,
        limit: Int? = 30
    ) -> [IOSActionInboxTaskEntity] {
        let items: [IOSActionInboxTaskEntity]
        if let testingSnapshotProvider {
            items = testingSnapshotProvider().tasks
        } else {
            let projection = PersonalTasksInboxBuilder.buildProjection(
                todoState: todoStore.state,
                intentCandidates: intentInboxStore.pendingCandidates,
                mainConversationId: specialistBotStore.mainConversationId ?? "",
                specialistBots: specialistBotStore.bots
            )
            items = mapActionInboxProjection(projection)
        }
        if let limit {
            return Array(items.prefix(limit))
        }
        return items
    }

    static func mapActionInboxProjection(_ projection: TaskInboxProjection) -> [IOSActionInboxTaskEntity] {
        var result: [IOSActionInboxTaskEntity] = []
        var seen = Set<String>()
        func append(_ entries: [TaskInboxEntry], bucketLabel: String) {
            for entry in entries where seen.insert(entry.id).inserted {
                result.append(IOSActionInboxTaskEntity(entry: entry, bucketLabel: bucketLabel))
            }
        }
        append(projection.activeItems, bucketLabel: "进行中")
        append(projection.suggestedItems, bucketLabel: "为你发现")
        append(projection.recentDoneItems, bucketLabel: "最近做过")
        return result
    }

    static func agentNotes(
        notesStore: AgentNotesStore = .shared,
        limit: Int? = 30
    ) -> [IOSAgentNoteEntity] {
        let items: [IOSAgentNoteEntity]
        if let testingSnapshotProvider {
            items = testingSnapshotProvider().notes
        } else {
            items = mapNotesState(notesStore.state)
        }
        if let limit {
            return Array(items.prefix(limit))
        }
        return items
    }

    static func mapNotesState(_ state: AgentNotesState) -> [IOSAgentNoteEntity] {
        let archivedIds = state.archivedNoteIds
        return state.notes
            .filter { !$0.archived && !archivedIds.contains($0.id) }
            .sorted { lhs, rhs in
                if lhs.pinned != rhs.pinned { return lhs.pinned }
                return lhs.createdAtMs > rhs.createdAtMs
            }
            .map(IOSAgentNoteEntity.init(note:))
    }
}

// MARK: - 1. Specialist Bot IndexedEntity

struct IOSSpecialistBotEntity: IndexedEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: LocalizedStringResource("Amber 专职助手", table: "AppIntents")
    )
    static let defaultQuery = IOSSpecialistBotEntityQuery()

    let id: String
    let avatarEmoji: String
    let conversationId: String

    @Property(title: LocalizedStringResource("名称", table: "AppIntents"))
    var name: String

    @Property(title: LocalizedStringResource("简介", table: "AppIntents"))
    var tagline: String

    @Property(title: LocalizedStringResource("未读消息数", table: "AppIntents"))
    var unreadCount: Int

    var displayRepresentation: DisplayRepresentation {
        let displayTitle = avatarEmoji.isEmpty ? name : "\(avatarEmoji) \(name)"
        if tagline.isEmpty {
            return DisplayRepresentation(
                title: "\(displayTitle)",
                subtitle: LocalizedStringResource("Amber 专职助手", table: "AppIntents")
            )
        }
        return DisplayRepresentation(
            title: "\(displayTitle)",
            subtitle: "\(tagline)"
        )
    }

    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = CSSearchableItemAttributeSet(contentType: .content)
        attributes.title = name
        attributes.displayName = avatarEmoji.isEmpty ? name : "\(avatarEmoji) \(name)"
        if !tagline.isEmpty {
            attributes.contentDescription = tagline
        }
        attributes.keywords = [name, "Amber", "专职助手", "Bot"]
        return attributes
    }

    /// Maps only read-only public metadata; system `instructions` are intentionally excluded
    /// from Spotlight/Siri indexing to avoid leaking private rules or secrets.
    init(bot: SpecialistBot) {
        self.id = bot.id
        self.avatarEmoji = bot.avatarEmoji.trimmingCharacters(in: .whitespacesAndNewlines)
        self.conversationId = bot.conversationId
        let safeName = IOSIndexedEntityPrivacy.sanitize(
            bot.name,
            maxLength: IOSIndexedEntityPrivacy.maxTitleLength
        )
        self.name = safeName.isEmpty ? "专职助手" : safeName
        self.tagline = IOSIndexedEntityPrivacy.sanitize(
            bot.tagline,
            maxLength: IOSIndexedEntityPrivacy.maxSummaryLength
        )
        self.unreadCount = max(0, bot.unreadCount)
    }

    init(
        id: String,
        name: String,
        tagline: String = "",
        avatarEmoji: String = SpecialistBotStore.defaultAvatarEmoji,
        unreadCount: Int = 0,
        conversationId: String = ""
    ) {
        self.id = id
        self.avatarEmoji = avatarEmoji.trimmingCharacters(in: .whitespacesAndNewlines)
        self.conversationId = conversationId
        let safeName = IOSIndexedEntityPrivacy.sanitize(
            name,
            maxLength: IOSIndexedEntityPrivacy.maxTitleLength
        )
        self.name = safeName.isEmpty ? "专职助手" : safeName
        self.tagline = IOSIndexedEntityPrivacy.sanitize(
            tagline,
            maxLength: IOSIndexedEntityPrivacy.maxSummaryLength
        )
        self.unreadCount = max(0, unreadCount)
    }
}

struct IOSSpecialistBotEntityQuery: EntityQuery, EntityStringQuery {
    func entities(for identifiers: [IOSSpecialistBotEntity.ID]) async throws -> [IOSSpecialistBotEntity] {
        let wanted = Set(identifiers)
        let all = await IOSAmberIndexedEntityDataSource.specialistBots(limit: nil)
        return all.filter { wanted.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [IOSSpecialistBotEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = await IOSAmberIndexedEntityDataSource.specialistBots(limit: nil)
        guard !query.isEmpty else { return Array(all.prefix(20)) }
        return all.filter {
            $0.name.lowercased().contains(query) || $0.tagline.lowercased().contains(query)
        }
    }

    func suggestedEntities() async throws -> [IOSSpecialistBotEntity] {
        await IOSAmberIndexedEntityDataSource.specialistBots(limit: 20)
    }
}

// MARK: - 2. Action Inbox Task IndexedEntity

struct IOSActionInboxTaskEntity: IndexedEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: LocalizedStringResource("Amber 任务事项", table: "AppIntents")
    )
    static let defaultQuery = IOSActionInboxTaskEntityQuery()

    let id: String
    let conversationId: String?

    @Property(title: LocalizedStringResource("标题", table: "AppIntents"))
    var title: String

    @Property(title: LocalizedStringResource("状态", table: "AppIntents"))
    var statusLabel: String

    @Property(title: LocalizedStringResource("摘要", table: "AppIntents"))
    var summary: String

    @Property(title: LocalizedStringResource("来源", table: "AppIntents"))
    var sourceName: String

    @Property(title: LocalizedStringResource("已完成", table: "AppIntents"))
    var isCompleted: Bool

    @Property(title: LocalizedStringResource("已置顶", table: "AppIntents"))
    var isPinned: Bool

    var displayRepresentation: DisplayRepresentation {
        let subtitleParts = [statusLabel, sourceName].filter { !$0.isEmpty }
        if subtitleParts.isEmpty {
            return DisplayRepresentation(title: "\(title)")
        }
        return DisplayRepresentation(
            title: "\(title)",
            subtitle: "\(subtitleParts.joined(separator: " · "))"
        )
    }

    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = CSSearchableItemAttributeSet(contentType: .content)
        attributes.title = title
        attributes.displayName = title
        if !summary.isEmpty {
            attributes.contentDescription = summary
        } else if !statusLabel.isEmpty {
            attributes.contentDescription = statusLabel
        }
        attributes.keywords = [statusLabel, sourceName, "Amber", "任务", "待办"].filter { !$0.isEmpty }
        return attributes
    }

    init(entry: TaskInboxEntry, bucketLabel: String) {
        self.id = entry.id
        self.conversationId = entry.conversationId
        let safeTitle = IOSIndexedEntityPrivacy.sanitize(
            entry.title,
            maxLength: IOSIndexedEntityPrivacy.maxTitleLength
        )
        self.title = safeTitle.isEmpty ? "待处理事项" : safeTitle
        let badge = IOSIndexedEntityPrivacy.sanitize(entry.statusBadge, maxLength: 32)
        self.statusLabel = badge.isEmpty ? bucketLabel : badge
        self.summary = IOSIndexedEntityPrivacy.sanitize(
            entry.subtitle,
            maxLength: IOSIndexedEntityPrivacy.maxSummaryLength
        )
        self.sourceName = IOSIndexedEntityPrivacy.sanitize(
            entry.sourceLabel,
            maxLength: 48
        )
        self.isCompleted = entry.completed
        self.isPinned = entry.pinned
    }

    init(
        id: String,
        title: String,
        statusLabel: String = "进行中",
        summary: String = "",
        sourceName: String = "",
        isCompleted: Bool = false,
        isPinned: Bool = false,
        conversationId: String? = nil
    ) {
        self.id = id
        self.conversationId = conversationId
        let safeTitle = IOSIndexedEntityPrivacy.sanitize(
            title,
            maxLength: IOSIndexedEntityPrivacy.maxTitleLength
        )
        self.title = safeTitle.isEmpty ? "待处理事项" : safeTitle
        self.statusLabel = IOSIndexedEntityPrivacy.sanitize(statusLabel, maxLength: 32)
        self.summary = IOSIndexedEntityPrivacy.sanitize(
            summary,
            maxLength: IOSIndexedEntityPrivacy.maxSummaryLength
        )
        self.sourceName = IOSIndexedEntityPrivacy.sanitize(sourceName, maxLength: 48)
        self.isCompleted = isCompleted
        self.isPinned = isPinned
    }
}

struct IOSActionInboxTaskEntityQuery: EntityQuery, EntityStringQuery {
    func entities(for identifiers: [IOSActionInboxTaskEntity.ID]) async throws -> [IOSActionInboxTaskEntity] {
        let wanted = Set(identifiers)
        let all = await IOSAmberIndexedEntityDataSource.actionInboxTasks(limit: nil)
        return all.filter { wanted.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [IOSActionInboxTaskEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = await IOSAmberIndexedEntityDataSource.actionInboxTasks(limit: nil)
        guard !query.isEmpty else { return Array(all.prefix(30)) }
        return all.filter {
            $0.title.lowercased().contains(query)
                || $0.summary.lowercased().contains(query)
                || $0.sourceName.lowercased().contains(query)
                || $0.statusLabel.lowercased().contains(query)
        }
    }

    func suggestedEntities() async throws -> [IOSActionInboxTaskEntity] {
        await IOSAmberIndexedEntityDataSource.actionInboxTasks(limit: 30)
    }
}

// MARK: - 3. Agent Note IndexedEntity

struct IOSAgentNoteEntity: IndexedEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: LocalizedStringResource("Amber 动态便签", table: "AppIntents")
    )
    static let defaultQuery = IOSAgentNoteEntityQuery()

    let id: String
    let createdAt: Date?
    let conversationId: String?

    @Property(title: LocalizedStringResource("标题", table: "AppIntents"))
    var title: String

    @Property(title: LocalizedStringResource("内容摘要", table: "AppIntents"))
    var excerpt: String

    @Property(title: LocalizedStringResource("作者", table: "AppIntents"))
    var authorName: String

    @Property(title: LocalizedStringResource("分类", table: "AppIntents"))
    var categoryLabel: String

    @Property(title: LocalizedStringResource("已置顶", table: "AppIntents"))
    var isPinned: Bool

    var displayRepresentation: DisplayRepresentation {
        let subtitleParts = [authorName, categoryLabel].filter { !$0.isEmpty }
        if subtitleParts.isEmpty {
            return DisplayRepresentation(title: "\(title)")
        }
        return DisplayRepresentation(
            title: "\(title)",
            subtitle: "\(subtitleParts.joined(separator: " · "))"
        )
    }

    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = CSSearchableItemAttributeSet(contentType: .text)
        attributes.title = title
        attributes.displayName = title
        if !excerpt.isEmpty {
            attributes.contentDescription = excerpt
        }
        if !authorName.isEmpty {
            attributes.authorNames = [authorName]
        }
        attributes.contentCreationDate = createdAt
        attributes.keywords = [authorName, categoryLabel, "Amber", "动态", "便签"].filter { !$0.isEmpty }
        return attributes
    }

    init(note: AgentNoteItem) {
        self.id = note.id
        self.createdAt = note.createdAtMs > 0
            ? Date(timeIntervalSince1970: TimeInterval(note.createdAtMs) / 1_000)
            : nil
        self.conversationId = note.conversationId
        let safeTitle = IOSIndexedEntityPrivacy.sanitize(
            note.title,
            maxLength: IOSIndexedEntityPrivacy.maxTitleLength
        )
        self.title = safeTitle.isEmpty ? "动态便签" : safeTitle
        let sanitizedBody = AgentNoteMarkdownFormatter.sanitizeNoteBody(note.body)
        self.excerpt = IOSIndexedEntityPrivacy.sanitize(
            sanitizedBody,
            maxLength: IOSIndexedEntityPrivacy.maxSummaryLength
        )
        self.authorName = IOSIndexedEntityPrivacy.sanitize(note.authorName, maxLength: 48)
        self.categoryLabel = note.category?.displayBadge ?? "动态便签"
        self.isPinned = note.pinned
    }

    init(
        id: String,
        title: String,
        excerpt: String,
        authorName: String = AgentSoulStore.defaultDisplayName,
        categoryLabel: String = "动态便签",
        isPinned: Bool = false,
        createdAt: Date? = nil,
        conversationId: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.conversationId = conversationId
        let safeTitle = IOSIndexedEntityPrivacy.sanitize(
            title,
            maxLength: IOSIndexedEntityPrivacy.maxTitleLength
        )
        self.title = safeTitle.isEmpty ? "动态便签" : safeTitle
        self.excerpt = IOSIndexedEntityPrivacy.sanitize(
            excerpt,
            maxLength: IOSIndexedEntityPrivacy.maxSummaryLength
        )
        self.authorName = IOSIndexedEntityPrivacy.sanitize(authorName, maxLength: 48)
        self.categoryLabel = IOSIndexedEntityPrivacy.sanitize(categoryLabel, maxLength: 32)
        self.isPinned = isPinned
    }
}

struct IOSAgentNoteEntityQuery: EntityQuery, EntityStringQuery {
    func entities(for identifiers: [IOSAgentNoteEntity.ID]) async throws -> [IOSAgentNoteEntity] {
        let wanted = Set(identifiers)
        let all = await IOSAmberIndexedEntityDataSource.agentNotes(limit: nil)
        return all.filter { wanted.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [IOSAgentNoteEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = await IOSAmberIndexedEntityDataSource.agentNotes(limit: nil)
        guard !query.isEmpty else { return Array(all.prefix(30)) }
        return all.filter {
            $0.title.lowercased().contains(query)
                || $0.excerpt.lowercased().contains(query)
                || $0.authorName.lowercased().contains(query)
                || $0.categoryLabel.lowercased().contains(query)
        }
    }

    func suggestedEntities() async throws -> [IOSAgentNoteEntity] {
        await IOSAmberIndexedEntityDataSource.agentNotes(limit: 30)
    }
}

// MARK: - Spotlight Index Donation Helper

@MainActor
enum IOSAmberSpotlightIndexer {
    static func donateAllEntities() async {
        let index = CSSearchableIndex.default()
        let bots = IOSAmberIndexedEntityDataSource.specialistBots(limit: 50)
        let tasks = IOSAmberIndexedEntityDataSource.actionInboxTasks(limit: 80)
        let notes = IOSAmberIndexedEntityDataSource.agentNotes(limit: 80)
        try? await index.indexAppEntities(bots)
        try? await index.indexAppEntities(tasks)
        try? await index.indexAppEntities(notes)
    }
}

// MARK: - 4. Content Handoff Intent (Siri On-Screen / Entity Handoff)

struct IOSHandOffContentToAmberIntent: IOSAmberNavigationIntent {
    static let title = LocalizedStringResource("把内容交给 Amber", table: "AppIntents")
    static let description = IntentDescription(LocalizedStringResource(
        "把文本、任务事项、动态便签或专职助手上下文直接递交给 Amber 处理。",
        table: "AppIntents"
    ))
    static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(title: LocalizedStringResource("内容", table: "AppIntents"))
    var text: String?

    @Parameter(title: LocalizedStringResource("指令", table: "AppIntents"))
    var instruction: String?

    @Parameter(title: LocalizedStringResource("专职助手", table: "AppIntents"))
    var bot: IOSSpecialistBotEntity?

    @Parameter(title: LocalizedStringResource("相关任务", table: "AppIntents"))
    var task: IOSActionInboxTaskEntity?

    @Parameter(title: LocalizedStringResource("相关便签", table: "AppIntents"))
    var note: IOSAgentNoteEntity?

    static func composeHandoffPrompt(
        text: String? = nil,
        instruction: String? = nil,
        bot: IOSSpecialistBotEntity? = nil,
        task: IOSActionInboxTaskEntity? = nil,
        note: IOSAgentNoteEntity? = nil
    ) throws -> String {
        var sections: [String] = []

        if let bot {
            let botSummary = bot.tagline.isEmpty
                ? "指定专职助手：\(bot.name)"
                : "指定专职助手：\(bot.name)（\(bot.tagline)）"
            sections.append(botSummary)
        }
        if let task {
            var line = "关联任务：「\(task.title)」"
            if !task.statusLabel.isEmpty {
                line += " [\(task.statusLabel)]"
            }
            if !task.summary.isEmpty {
                line += " — \(task.summary)"
            }
            sections.append(line)
        }
        if let note {
            var line = "关联动态便签：「\(note.title)」"
            if !note.authorName.isEmpty {
                line += "（来自 \(note.authorName)）"
            }
            if !note.excerpt.isEmpty {
                line += " — \(note.excerpt)"
            }
            sections.append(line)
        }
        if let rawText = text?.trimmingCharacters(in: .whitespacesAndNewlines), !rawText.isEmpty {
            sections.append("递交内容：\n\(rawText)")
        }
        if let rawInstruction = instruction?.trimmingCharacters(in: .whitespacesAndNewlines), !rawInstruction.isEmpty {
            sections.append("处理要求：\(rawInstruction)")
        }

        let joined = sections.joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else {
            throw IOSAppIntentError.emptyPrompt
        }

        if joined.count <= IOSAppDeepLink.maximumPromptLength {
            return joined
        }
        let truncated = String(joined.prefix(IOSAppDeepLink.maximumPromptLength - 1))
            .trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        return try IOSAppIntentError.validatedPrompt(truncated)
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let prompt = try Self.composeHandoffPrompt(
            text: text,
            instruction: instruction,
            bot: bot,
            task: task,
            note: note
        )
        try submitPrompt(prompt, target: .current)
        return .result(dialog: IntentDialog(LocalizedStringResource("已把内容交给 Amber 处理。", table: "AppIntents")))
    }
}

import Foundation
import Observation

/// Agent 形象人设的持久化模型（全局统一形象人设 + 历史快照 + C-SOUL-V1 云端同步）。
///
/// 设计取舍：
/// - 只有一个「当前形象人设」，不做多套并存，避免用户在多个自我之间失去主角感。
/// - 每次写入把旧版压入快照栈（最多 8 条），支持一键回退，而不是不可逆覆盖。
/// - `soulPrompt` 的正文仍由既有的 `agentRuntime.agentSoulMarkdown` 承载并注入
///   system prompt，本 store 只补上「称呼 / 签名 / 快照 / 修订号」这些需要的字段，
///   不另造第二条注入链路。

struct AgentSoulSnapshot: Codable, Equatable, Identifiable {
    let id: String
    var displayName: String
    var tagline: String
    var soulPrompt: String
    var userAddressing: String
    var avatarPresetId: String
    var savedAtMs: Int64
    var summary: String?

    var savedAt: Date { Date(timeIntervalSince1970: Double(savedAtMs) / 1000) }

    init(
        id: String,
        displayName: String,
        tagline: String,
        soulPrompt: String,
        userAddressing: String = "",
        avatarPresetId: String = "",
        savedAtMs: Int64,
        summary: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.tagline = tagline
        self.soulPrompt = soulPrompt
        self.userAddressing = userAddressing
        self.avatarPresetId = avatarPresetId
        self.savedAtMs = savedAtMs
        self.summary = summary
    }

    private enum CodingKeys: String, CodingKey {
        case id, displayName, tagline, soulPrompt, userAddressing, avatarPresetId, savedAtMs, summary
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? AgentSoulStore.defaultDisplayName
        tagline = try container.decodeIfPresent(String.self, forKey: .tagline) ?? ""
        soulPrompt = try container.decodeIfPresent(String.self, forKey: .soulPrompt) ?? ""
        userAddressing = try container.decodeIfPresent(String.self, forKey: .userAddressing) ?? ""
        avatarPresetId = try container.decodeIfPresent(String.self, forKey: .avatarPresetId) ?? ""
        savedAtMs = try container.decodeIfPresent(Int64.self, forKey: .savedAtMs) ?? 0
        summary = try container.decodeIfPresent(String.self, forKey: .summary)
    }
}

struct AgentSoulDraft: Codable, Equatable, Sendable {
    var displayName: String
    var tagline: String
    var soulPrompt: String
    var userAddressing: String
    var avatarPresetId: String
    var savedAtMs: Int64
    var reason: String?

    init(
        displayName: String,
        tagline: String = "",
        soulPrompt: String = "",
        userAddressing: String = "",
        avatarPresetId: String = "",
        savedAtMs: Int64 = 0,
        reason: String? = nil
    ) {
        self.displayName = displayName
        self.tagline = tagline
        self.soulPrompt = soulPrompt
        self.userAddressing = userAddressing
        self.avatarPresetId = avatarPresetId
        self.savedAtMs = savedAtMs
        self.reason = reason
    }
}

struct AgentSoulGatewaySyncState: Codable, Equatable, Sendable {
    var syncedRevision: Int64
    var pendingPush: Bool
    var pendingPushSource: String?

    init(syncedRevision: Int64 = 0, pendingPush: Bool = false, pendingPushSource: String? = nil) {
        self.syncedRevision = syncedRevision
        self.pendingPush = pendingPush
        self.pendingPushSource = pendingPushSource
    }
}

enum AgentSoulSource: String, Codable, Equatable {
    case manual
    case conversation
}

// MARK: - C-SOUL-V1.1 (`/v2/soul`) 跨端统一契约模型

struct CloudSoulHistoryItemPayload: Codable, Equatable, Sendable {
    var id: String
    var displayName: String
    var tagline: String
    var soulMarkdown: String
    var userAddressing: String
    var avatarPresetId: String
    var updatedAtMs: Int64
    var source: String
    var summary: String?

    init(
        id: String,
        displayName: String,
        tagline: String = "",
        soulMarkdown: String = "",
        userAddressing: String = "",
        avatarPresetId: String = "",
        updatedAtMs: Int64 = 0,
        source: String = "default",
        summary: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.tagline = tagline
        self.soulMarkdown = soulMarkdown
        self.userAddressing = userAddressing
        self.avatarPresetId = avatarPresetId
        self.updatedAtMs = updatedAtMs
        self.source = source
        self.summary = summary
    }

    private enum CodingKeys: String, CodingKey {
        case id, displayName, tagline, soulMarkdown, userAddressing, avatarPresetId, updatedAtMs, source, summary
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? AgentSoulStore.defaultDisplayName
        tagline = try container.decodeIfPresent(String.self, forKey: .tagline) ?? ""
        soulMarkdown = try container.decodeIfPresent(String.self, forKey: .soulMarkdown) ?? ""
        userAddressing = try container.decodeIfPresent(String.self, forKey: .userAddressing) ?? ""
        avatarPresetId = try container.decodeIfPresent(String.self, forKey: .avatarPresetId) ?? ""
        updatedAtMs = try container.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
        source = try container.decodeIfPresent(String.self, forKey: .source) ?? "default"
        summary = try container.decodeIfPresent(String.self, forKey: .summary)
    }
}

struct CloudSoulSnapshotPayload: Codable, Equatable, Sendable {
    var revision: Int64
    var updatedAtMs: Int64
    var displayName: String
    var tagline: String
    var soulMarkdown: String
    var userAddressing: String
    var avatarPresetId: String
    var isDefault: Bool
    var source: String
    var history: [CloudSoulHistoryItemPayload]

    init(
        revision: Int64,
        updatedAtMs: Int64,
        displayName: String,
        tagline: String = "",
        soulMarkdown: String = "",
        userAddressing: String = "",
        avatarPresetId: String = "",
        isDefault: Bool = false,
        source: String = "default",
        history: [CloudSoulHistoryItemPayload] = []
    ) {
        self.revision = revision
        self.updatedAtMs = updatedAtMs
        self.displayName = displayName
        self.tagline = tagline
        self.soulMarkdown = soulMarkdown
        self.userAddressing = userAddressing
        self.avatarPresetId = avatarPresetId
        self.isDefault = isDefault
        self.source = source
        self.history = history
    }

    private enum CodingKeys: String, CodingKey {
        case revision, updatedAtMs, displayName, tagline, soulMarkdown, userAddressing, avatarPresetId, isDefault, source, history
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        revision = try container.decodeIfPresent(Int64.self, forKey: .revision) ?? 0
        updatedAtMs = try container.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? AgentSoulStore.defaultDisplayName
        tagline = try container.decodeIfPresent(String.self, forKey: .tagline) ?? ""
        soulMarkdown = try container.decodeIfPresent(String.self, forKey: .soulMarkdown) ?? ""
        userAddressing = try container.decodeIfPresent(String.self, forKey: .userAddressing) ?? ""
        avatarPresetId = try container.decodeIfPresent(String.self, forKey: .avatarPresetId) ?? ""
        isDefault = try container.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        source = try container.decodeIfPresent(String.self, forKey: .source) ?? "default"
        history = try container.decodeIfPresent([CloudSoulHistoryItemPayload].self, forKey: .history) ?? []
    }
}

struct CloudSoulPutRequestPayload: Codable, Equatable, Sendable {
    var displayName: String
    var tagline: String
    var soulMarkdown: String
    var isDefault: Bool
    var updatedAtMs: Int64
    var source: String
    var baseRevision: Int64?
    var userAddressing: String?
    var avatarPresetId: String?

    init(
        displayName: String,
        tagline: String,
        soulMarkdown: String,
        isDefault: Bool,
        updatedAtMs: Int64,
        source: String,
        baseRevision: Int64? = nil,
        userAddressing: String? = nil,
        avatarPresetId: String? = nil
    ) {
        self.displayName = displayName
        self.tagline = tagline
        self.soulMarkdown = soulMarkdown
        self.isDefault = isDefault
        self.updatedAtMs = updatedAtMs
        self.source = source
        self.baseRevision = baseRevision
        self.userAddressing = userAddressing
        self.avatarPresetId = avatarPresetId
    }
}

struct CloudSoulConflictResponsePayload: Decodable, Equatable, Sendable {
    var error: String?
    var current: CloudSoulSnapshotPayload
}

@MainActor
@Observable
final class AgentSoulStore {
    static let shared: AgentSoulStore = {
        let store = AgentSoulStore()
        store.avatarPresetApplier = { preset in
            if AmberPersonaStore.shared.preset != preset {
                AmberPersonaStore.shared.preset = preset
            }
        }
        return store
    }()

    nonisolated static let defaultDisplayName = "Amber"
    nonisolated static let maximumSnapshots = 8
    nonisolated static let maximumNameLength = 64
    nonisolated static let maximumTaglineLength = 200
    nonisolated static let maximumSoulLength = 32_000
    nonisolated static let maximumUserAddressingLength = 32
    nonisolated static let maximumAvatarPresetIdLength = 48

    struct ContentTuple: Equatable, Sendable {
        var displayName: String
        var tagline: String
        var soulPrompt: String
        var userAddressing: String
        var avatarPresetId: String
        var isDefault: Bool
    }

    private(set) var displayName: String
    private(set) var tagline: String
    private(set) var soulPrompt: String
    private(set) var userAddressing: String
    private(set) var avatarPresetId: String
    private(set) var updatedAtMs: Int64
    private(set) var source: AgentSoulSource
    private(set) var snapshots: [AgentSoulSnapshot]
    private(set) var lastSyncedRevision: Int64
    private(set) var pendingPush: Bool
    private(set) var pendingPushSource: String?
    private(set) var syncedGatewayId: String?
    private(set) var originGatewayId: String?
    private(set) var conflictBackup: AgentSoulDraft?
    private(set) var wasExplicitlyResetToDefault: Bool

    var syncedRevision: Int64 { lastSyncedRevision }

    var currentContent: ContentTuple {
        ContentTuple(
            displayName: displayName,
            tagline: tagline,
            soulPrompt: soulPrompt,
            userAddressing: userAddressing,
            avatarPresetId: avatarPresetId,
            isDefault: isDefault
        )
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let notePoster: (String) -> Void
    /// 既有的设置库（非单例）。用于把 soul 正文写进 system prompt 注入通道。
    @ObservationIgnored private let settingsStore: IOSSharedSettingsStore?
    @ObservationIgnored private var gatewaySyncStates: [String: AgentSoulGatewaySyncState] = [:]
    /// 本地主动变更（UI 保存 / 回退 / 恢复默认 / 对话内工具自塑）时的上云回调。
    /// 注意：`applyCloudSoulSnapshot` 绝不触发此回调，严防拉取远端后再反向 PUT 形成死循环。
    @ObservationIgnored var localMutationHandler: ((AgentSoulStore, String) -> Void)?
    /// 应用远端预设头像 ID 的回调（不认识的预设 ID 回落到默认头像 `.amberFox`）。
    @ObservationIgnored var avatarPresetApplier: ((AmberPersonaPreset) -> Void)?
    @ObservationIgnored private(set) var isApplyingRemoteAvatarPreset = false

    private enum Keys {
        static let displayName = "app.amber.ios.agentSoul.displayName"
        static let tagline = "app.amber.ios.agentSoul.tagline"
        static let soulPrompt = "app.amber.ios.agentSoul.soulPrompt"
        static let userAddressing = "app.amber.ios.agentSoul.userAddressing"
        static let avatarPresetId = "app.amber.ios.agentSoul.avatarPresetId"
        static let updatedAt = "app.amber.ios.agentSoul.updatedAt"
        static let source = "app.amber.ios.agentSoul.source"
        static let snapshots = "app.amber.ios.agentSoul.snapshots"
        static let lastSyncedRevision = "app.amber.ios.agentSoul.lastSyncedRevision"
        static let pendingPush = "app.amber.ios.agentSoul.pendingPush"
        static let pendingPushSource = "app.amber.ios.agentSoul.pendingPushSource"
        static let syncedGatewayId = "app.amber.ios.agentSoul.syncedGatewayId"
        static let originGatewayId = "app.amber.ios.agentSoul.originGatewayId"
        static let gatewaySyncStates = "app.amber.ios.agentSoul.gatewaySyncStates"
        static let conflictBackup = "app.amber.ios.agentSoul.conflictBackup"
        static let rejectedSeedGateway = "app.amber.ios.agentSoul.rejectedSeedGateway"
        static let wasExplicitlyResetToDefault = "app.amber.ios.agentSoul.wasExplicitlyResetToDefault"
    }

    /// - Parameters:
    ///   - settingsStore: 既有的设置库；传入后 soul 变更会同步进 system prompt 注入通道。
    ///   - notePoster: 测试替身，用来替代真实设置库写入。
    init(
        userDefaults: UserDefaults = .standard,
        settingsStore: IOSSharedSettingsStore? = nil,
        notePoster: ((String) -> Void)? = nil,
        avatarPresetApplier: ((AmberPersonaPreset) -> Void)? = nil
    ) {
        self.defaults = userDefaults
        self.settingsStore = settingsStore
        self.avatarPresetApplier = avatarPresetApplier
        if let notePoster {
            self.notePoster = notePoster
        } else if let settingsStore {
            self.notePoster = { markdown in settingsStore.setAgentSoulMarkdown(markdown) }
        } else {
            self.notePoster = { _ in }
        }
        self.displayName = userDefaults.string(forKey: Keys.displayName) ?? Self.defaultDisplayName
        self.tagline = userDefaults.string(forKey: Keys.tagline) ?? ""
        self.soulPrompt = userDefaults.string(forKey: Keys.soulPrompt) ?? ""
        self.userAddressing = userDefaults.string(forKey: Keys.userAddressing) ?? ""
        self.avatarPresetId = userDefaults.string(forKey: Keys.avatarPresetId) ?? ""
        self.updatedAtMs = Int64(userDefaults.double(forKey: Keys.updatedAt) * 1000)
        self.source = AgentSoulSource(rawValue: userDefaults.string(forKey: Keys.source) ?? "") ?? .manual
        let savedGatewayId = userDefaults.string(forKey: Keys.syncedGatewayId)
        self.syncedGatewayId = savedGatewayId
        self.originGatewayId = userDefaults.string(forKey: Keys.originGatewayId)
        var loadedGatewayStates: [String: AgentSoulGatewaySyncState] = [:]
        if let data = userDefaults.data(forKey: Keys.gatewaySyncStates),
           let decoded = try? JSONDecoder().decode([String: AgentSoulGatewaySyncState].self, from: data) {
            loadedGatewayStates = decoded
        }
        let initialRevision: Int64
        let initialPendingPush: Bool
        let initialPendingPushSource: String?
        if let savedGatewayId, !savedGatewayId.isEmpty, let gwState = loadedGatewayStates[savedGatewayId] {
            initialRevision = gwState.syncedRevision
            initialPendingPush = gwState.pendingPush
            initialPendingPushSource = gwState.pendingPushSource
        } else {
            initialRevision = Int64(userDefaults.integer(forKey: Keys.lastSyncedRevision))
            initialPendingPush = userDefaults.bool(forKey: Keys.pendingPush)
            initialPendingPushSource = userDefaults.string(forKey: Keys.pendingPushSource)
            if let savedGatewayId, !savedGatewayId.isEmpty {
                loadedGatewayStates[savedGatewayId] = AgentSoulGatewaySyncState(
                    syncedRevision: initialRevision,
                    pendingPush: initialPendingPush,
                    pendingPushSource: initialPendingPushSource
                )
            }
        }
        self.gatewaySyncStates = loadedGatewayStates
        self.lastSyncedRevision = initialRevision
        self.pendingPush = initialPendingPush
        self.pendingPushSource = initialPendingPushSource
        if let data = userDefaults.data(forKey: Keys.conflictBackup),
           let decoded = try? JSONDecoder().decode(AgentSoulDraft.self, from: data) {
            self.conflictBackup = decoded
        } else {
            self.conflictBackup = nil
        }
        if let data = userDefaults.data(forKey: Keys.snapshots),
           let decoded = try? JSONDecoder().decode([AgentSoulSnapshot].self, from: data) {
            self.snapshots = decoded
        } else {
            self.snapshots = []
        }
        self.wasExplicitlyResetToDefault = userDefaults.bool(forKey: Keys.wasExplicitlyResetToDefault)
    }

    nonisolated static func resolvedAvatarPreset(for presetId: String) -> AmberPersonaPreset {
        switch presetId.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "", AmberPersonaPreset.amberFox.rawValue:
            return .amberFox
        case AmberPersonaPreset.amberCrystal.rawValue:
            return .amberCrystal
        default:
            return .amberFox
        }
    }

    nonisolated static func syncableAvatarPresetId(for preset: AmberPersonaPreset) -> String? {
        switch preset {
        case .amberFox, .amberCrystal:
            return preset.rawValue
        case .customPortrait:
            return nil
        }
    }

    var isDefault: Bool {
        displayName == Self.defaultDisplayName
            && tagline.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && soulPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && userAddressing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && avatarPresetId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 注入 system prompt 的正文：称呼 + 对用户称呼 + 签名 + 完整灵魂设定。
    var systemPromptSection: String {
        var lines: [String] = []
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let addressing = userAddressing.trimmingCharacters(in: .whitespacesAndNewlines)
        let signature = tagline.trimmingCharacters(in: .whitespacesAndNewlines)
        let soul = soulPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        // 默认形态（称呼 Amber、无对用户称呼、无签名、无正文）不得注入任何内容，
        // 否则每轮都往 system prompt 塞一段空壳说明。
        guard !signature.isEmpty || !soul.isEmpty || !addressing.isEmpty || name != Self.defaultDisplayName else { return "" }

        lines.append("**当前形象人设（Soul）**")
        if !name.isEmpty, name != Self.defaultDisplayName {
            lines.append("- 你在本对话中的称呼是「\(name)」。以这个名字自然地指代自己。")
        }
        if !addressing.isEmpty {
            lines.append("- 对用户的称呼：称呼用户为「\(addressing)」。")
        }
        if !signature.isEmpty {
            lines.append("- 一句话气质：\(signature)")
        }
        if !soul.isEmpty {
            lines.append("")
            lines.append("- 角色性格、语气与相处方式：")
            lines.append(soul)
        }
        lines.append("")
        lines.append("保持以上称呼、性格与口吻自然交流；同时完整保留既有的工具调用、后台任务与安全边界能力，")
        lines.append("不因角色扮演而拒绝本应执行的工具操作。")
        return lines.joined(separator: "\n")
    }

    /// 常驻注入给模型的「形象人设（Soul）自塑与持久化」权责说明。
    /// 明确把「工程纪律底线（SOUL.md）」与「形象人设（人设 Soul）」解耦，
    /// 授权并要求模型在用户提出改人设/改称呼/写入 soul 时直接调用 `agent_soul_update`。
    nonisolated static let toolGuidanceSection: String = """
    **形象人设（人设 Soul）与工程底线分层规则（最高优先级）**
    - **底线与人设解耦**：`<agents_md>`（`SOUL.md`）中的“要证据、要回执、不瞎编、诚实执行工具”是你的底层工程纪律，永远保留；而你的外显「形象人设（Soul）」（称呼 `displayName`、一句话签名 `tagline`、性格口吻与相处方式 `soulPrompt`）存储在顶部「形象人设 · 人设 Soul」中，可随时按用户意愿更新，**修改形象人设绝不会破坏或扒掉你的工程底线**。
    - **直接调用 `agent_soul_update` 持久化**：当前会话已常驻挂载免审批工具 `agent_soul_get` 与 `agent_soul_update`。当用户在对话中要求更换人设、设定角色（如“弄一个逗逼靠谱的赵匡胤/赵大哥人设”）、修改你的称呼/签名/说话风格、或说“写入你的 soul / 改你的人设”时，你**必须立即直接调用 `agent_soul_update`**（传入 `displayName`、`tagline`、`soulPrompt` 及简短 `summary`）将新人设持久化写入形象人设。
    - **禁止拒绝与纠偏历史误判**：严禁回答“我没法改自己的 SOUL.md”、“需要你去改那份文件”或“只写进记忆里”。即使本会话早期消息中曾误称“无法修改 SOUL.md”，那也是旧回合未挂载工具时的过期说法——现在必须以本规则为准，直接调用 `agent_soul_update` 完成人设持久化更新，并立即按新称呼与新人设口吻回复用户。
    """

    /// 更新形象人设。旧版自动进快照栈（最多 8 条）。返回是否真的产生了变化。
    /// 长度截断（clamp）仅用于用户输入，不用于远端同步。
    @discardableResult
    func update(
        displayName newName: String,
        tagline newTagline: String?,
        soulPrompt newSoul: String,
        userAddressing newUserAddressing: String? = nil,
        avatarPresetId newAvatarPresetId: String? = nil,
        summary: String? = nil,
        source newSource: AgentSoulSource = .conversation
    ) -> Bool {
        // Editors submit the whole form. Only a changed field is new user input.
        func edited(_ value: String?, current: String, limit: Int) -> String {
            guard let value, value != current else { return current }
            return Self.clamp(value, limit: limit).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let name = edited(newName, current: displayName, limit: Self.maximumNameLength)
        let taglineValue = edited(newTagline ?? "", current: tagline, limit: Self.maximumTaglineLength)
        let soul = edited(newSoul, current: soulPrompt, limit: Self.maximumSoulLength)
        let addressingValue = edited(newUserAddressing, current: userAddressing, limit: Self.maximumUserAddressingLength)
        let presetValue = edited(newAvatarPresetId, current: avatarPresetId, limit: Self.maximumAvatarPresetIdLength)

        let resolvedName = name.isEmpty ? Self.defaultDisplayName : name
        guard resolvedName != displayName
            || taglineValue != tagline
            || soul != soulPrompt
            || addressingValue != userAddressing
            || presetValue != avatarPresetId else {
            return false
        }

        pushSnapshot(summary: summary)
        let previousPreset = avatarPresetId
        displayName = resolvedName
        tagline = taglineValue
        soulPrompt = soul
        userAddressing = addressingValue
        avatarPresetId = presetValue
        wasExplicitlyResetToDefault = false
        updatedAtMs = Self.nowMs()
        source = newSource
        originGatewayId = syncedGatewayId ?? originGatewayId
        let cloudSource = (newSource == .conversation) ? "chat_self_update" : "ios_ui"
        markPendingPushIfPaired(source: cloudSource)
        persist()
        publishSystemPrompt()
        applyAvatarPresetToUI(previous: previousPreset, next: presetValue)
        localMutationHandler?(self, cloudSource)
        return true
    }

    /// 仅更新同步用预设头像 ID（不触碰、不截断其他字段）。自定义图片和 sprite 不同步。
    @discardableResult
    func updateAvatarPresetId(_ newPresetId: String, source newSource: AgentSoulSource = .manual) -> Bool {
        guard !isApplyingRemoteAvatarPreset else { return false }
        let presetValue = Self.clamp(newPresetId, limit: Self.maximumAvatarPresetIdLength)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard presetValue != avatarPresetId else { return false }
        pushSnapshot(summary: "更换预设形象")
        avatarPresetId = presetValue
        updatedAtMs = Self.nowMs()
        source = newSource
        originGatewayId = syncedGatewayId ?? originGatewayId
        let cloudSource = (newSource == .conversation) ? "chat_self_update" : "ios_ui"
        markPendingPushIfPaired(source: cloudSource)
        persist()
        localMutationHandler?(self, cloudSource)
        return true
    }

    /// 一键回退到某个快照（同样把当前版本压栈，回退也可再回退）。
    @discardableResult
    func restore(snapshotID: String) -> Bool {
        guard let snapshot = snapshots.first(where: { $0.id == snapshotID }) else { return false }
        pushSnapshot(summary: "回退前自动保存")
        let previousPreset = avatarPresetId
        displayName = snapshot.displayName
        tagline = snapshot.tagline
        soulPrompt = snapshot.soulPrompt
        userAddressing = snapshot.userAddressing
        avatarPresetId = snapshot.avatarPresetId
        wasExplicitlyResetToDefault = false
        updatedAtMs = Self.nowMs()
        source = .manual
        originGatewayId = syncedGatewayId ?? originGatewayId
        markPendingPushIfPaired(source: "ios_ui")
        persist()
        publishSystemPrompt()
        applyAvatarPresetToUI(previous: previousPreset, next: avatarPresetId)
        localMutationHandler?(self, "ios_ui")
        return true
    }

    /// 恢复默认 Amber：清空称呼/签名/设定/对用户称呼/预设头像，并保留一次可回退的快照。
    @discardableResult
    func resetToDefault() -> Bool {
        guard !isDefault || !wasExplicitlyResetToDefault else { return false }
        let wasAlreadyDefault = isDefault
        if !wasAlreadyDefault {
            pushSnapshot(summary: "恢复默认前自动保存")
        }
        let previousPreset = avatarPresetId
        displayName = Self.defaultDisplayName
        tagline = ""
        soulPrompt = ""
        userAddressing = ""
        avatarPresetId = ""
        wasExplicitlyResetToDefault = true
        updatedAtMs = Self.nowMs()
        source = .manual
        originGatewayId = syncedGatewayId ?? originGatewayId
        if !wasAlreadyDefault {
            markPendingPushIfPaired(source: "ios_ui")
        }
        persist()
        if !wasAlreadyDefault { publishSystemPrompt() }
        applyAvatarPresetToUI(previous: previousPreset, next: "")
        if !wasAlreadyDefault {
            localMutationHandler?(self, "ios_ui")
        }
        return true
    }

    // MARK: - 冲突备份独立槽（绝不写入 snapshots，防远端 history 覆盖）

    func makeDraft(reason: String? = nil) -> AgentSoulDraft {
        AgentSoulDraft(
            displayName: displayName,
            tagline: tagline,
            soulPrompt: soulPrompt,
            userAddressing: userAddressing,
            avatarPresetId: avatarPresetId,
            savedAtMs: updatedAtMs > 0 ? updatedAtMs : Self.nowMs(),
            reason: reason
        )
    }

    func saveConflictBackup(_ draft: AgentSoulDraft) {
        conflictBackup = draft
        persist()
    }

    func dismissConflictBackup() {
        guard conflictBackup != nil else { return }
        conflictBackup = nil
        persist()
    }

    /// "恢复本机版本"：将独立 `conflictBackup` 写回本地、置 pendingPush=true，并触发 reconcile
    /// （此时 `baseRevision` 为最新服务端 `syncedRevision`）。
    @discardableResult
    func restoreConflictBackup() -> Bool {
        guard let backup = conflictBackup else { return false }
        conflictBackup = nil
        pushSnapshot(summary: "恢复本机版本前自动保存")
        let previousPreset = avatarPresetId
        displayName = backup.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Self.defaultDisplayName
            : backup.displayName
        tagline = backup.tagline
        soulPrompt = backup.soulPrompt
        userAddressing = backup.userAddressing
        avatarPresetId = backup.avatarPresetId
        wasExplicitlyResetToDefault = false
        updatedAtMs = Self.nowMs()
        source = .manual
        originGatewayId = syncedGatewayId ?? originGatewayId
        markPendingPushIfPaired(source: "ios_ui")
        persist()
        publishSystemPrompt()
        applyAvatarPresetToUI(previous: previousPreset, next: avatarPresetId)
        localMutationHandler?(self, "ios_ui")
        return true
    }

    // MARK: - C-SOUL-V1.1 云端双向同步 (`GET /v2/soul` & `PUT /v2/soul`)

    func handleGatewayUnpaired() {
        if let gw = syncedGatewayId, !gw.isEmpty {
            if originGatewayId == nil, !isDefault {
                originGatewayId = gw
            }
            gatewaySyncStates.removeValue(forKey: gw)
        }
        syncedGatewayId = nil
        lastSyncedRevision = 0
        pendingPush = false
        pendingPushSource = nil
        persist()
    }

    func prepareForGatewayIfNeeded(_ gatewayId: String) {
        guard !gatewayId.isEmpty, syncedGatewayId != gatewayId else { return }
        defaults.removeObject(forKey: Keys.rejectedSeedGateway)
        if let previousGatewayId = syncedGatewayId, !previousGatewayId.isEmpty {
            gatewaySyncStates[previousGatewayId] = AgentSoulGatewaySyncState(
                syncedRevision: lastSyncedRevision,
                pendingPush: pendingPush,
                pendingPushSource: pendingPushSource
            )
            if originGatewayId == nil, !isDefault {
                originGatewayId = previousGatewayId
            }
        }
        syncedGatewayId = gatewayId
        // Only the active persona is stored. A cursor or pending bit from a previous
        // visit cannot acknowledge or upload the content currently on screen.
        lastSyncedRevision = 0
        pendingPush = false
        pendingPushSource = nil
        if hasForeignOrigin(for: gatewayId) {
            adoptUninitializedForeignGatewayIfNeeded(gatewayId)
        } else {
            recordSyncedRevision(0, gatewayId: gatewayId)
        }
    }

    func hasForeignOrigin(for gatewayId: String?) -> Bool {
        guard let originGatewayId, !originGatewayId.isEmpty else { return false }
        return originGatewayId != gatewayId
    }

    func canBootstrapToUninitializedGateway(_ gatewayId: String?) -> Bool {
        guard !isDefault, let gatewayId, defaults.string(forKey: Keys.rejectedSeedGateway) != gatewayId else { return false }
        return !hasForeignOrigin(for: gatewayId)
    }

    func recordRejectedPush(baseRevision: Int64, gatewayId: String?) {
        if baseRevision == 0 { defaults.set(gatewayId, forKey: Keys.rejectedSeedGateway) }
        markPendingPush(false, gatewayId: gatewayId)
    }

    func contentMatches(_ remote: CloudSoulSnapshotPayload) -> Bool {
        let remoteName = (remote.isDefault || remote.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            ? Self.defaultDisplayName
            : remote.displayName
        let remoteTagline = remote.isDefault ? "" : remote.tagline
        let remoteSoul = remote.isDefault ? "" : remote.soulMarkdown
        let remoteAddressing = remote.isDefault ? "" : remote.userAddressing
        let remotePreset = remote.isDefault ? "" : remote.avatarPresetId
        return displayName == remoteName
            && tagline == remoteTagline
            && soulPrompt == remoteSoul
            && userAddressing == remoteAddressing
            && avatarPresetId == remotePreset
            && isDefault == remote.isDefault
    }

    func markPendingPush(_ pending: Bool, source: String? = nil, gatewayId: String? = nil) {
        let effectiveGw = gatewayId ?? syncedGatewayId
        pendingPush = pending
        pendingPushSource = pending ? (source ?? pendingPushSource ?? "ios_ui") : nil
        if let effectiveGw, !effectiveGw.isEmpty {
            gatewaySyncStates[effectiveGw] = AgentSoulGatewaySyncState(
                syncedRevision: lastSyncedRevision,
                pendingPush: pendingPush,
                pendingPushSource: pendingPushSource
            )
        }
        persist()
    }

    func recordSyncedRevision(_ revision: Int64, gatewayId: String?) {
        let effectiveGw = gatewayId ?? syncedGatewayId
        if let effectiveGw, !effectiveGw.isEmpty {
            syncedGatewayId = effectiveGw
        }
        lastSyncedRevision = revision
        if let effectiveGw, !effectiveGw.isEmpty {
            gatewaySyncStates[effectiveGw] = AgentSoulGatewaySyncState(
                syncedRevision: revision,
                pendingPush: pendingPush,
                pendingPushSource: pendingPushSource
            )
        }
        persist()
    }

    func adoptUninitializedForeignGatewayIfNeeded(_ gatewayId: String?, saveBackup: Bool = true) {
        if let gatewayId, !gatewayId.isEmpty {
            syncedGatewayId = gatewayId
        }
        lastSyncedRevision = 0
        pendingPush = false
        pendingPushSource = nil
        if let gatewayId, !gatewayId.isEmpty {
            gatewaySyncStates[gatewayId] = AgentSoulGatewaySyncState(syncedRevision: 0, pendingPush: false, pendingPushSource: nil)
        }
        if hasForeignOrigin(for: gatewayId), !isDefault {
            if saveBackup {
                conflictBackup = makeDraft(reason: "切换网关前已保留原人设")
            }
            let previousPreset = avatarPresetId
            displayName = Self.defaultDisplayName
            tagline = ""
            soulPrompt = ""
            userAddressing = ""
            avatarPresetId = ""
            updatedAtMs = Self.nowMs()
            source = .manual
            originGatewayId = nil
            snapshots = []
            persist()
            publishSystemPrompt()
            applyAvatarPresetToUI(previous: previousPreset, next: "")
        } else {
            persist()
        }
    }

    func makeCloudPutRequest(
        source cloudSource: String = "ios_ui",
        baseRevision: Int64? = nil
    ) -> CloudSoulPutRequestPayload {
        CloudSoulPutRequestPayload(
            displayName: displayName,
            tagline: tagline,
            soulMarkdown: soulPrompt,
            isDefault: isDefault,
            updatedAtMs: updatedAtMs > 0 ? updatedAtMs : Self.nowMs(),
            source: cloudSource,
            baseRevision: baseRevision,
            userAddressing: userAddressing,
            avatarPresetId: avatarPresetId
        )
    }

    /// 应用来自远端 `GET /v2/soul`、`PUT /v2/soul` 或首次配对引导的权威快照。
    /// - 重要不变量（I1 / I4）：
    ///   1. 绝不截断（不 clamp）远端内容；
    ///   2. 绝不置 pendingPush；
    ///   3. 绝不触发 `localMutationHandler`，严防反向 PUT 死循环；
    ///   4. 绝不覆盖独立槽 `conflictBackup`。
    @discardableResult
    func applyCloudSoulSnapshot(
        _ remote: CloudSoulSnapshotPayload,
        gatewayId: String? = nil,
        acceptAuthoritativeRevision: Bool = true,
        clearPending: Bool = true,
        saveConflictBackupOnFirstAttach: Bool = false
    ) -> Bool {
        let effectiveGatewayId = gatewayId ?? syncedGatewayId
        if let gatewayId, !gatewayId.isEmpty, syncedGatewayId != gatewayId {
            prepareForGatewayIfNeeded(gatewayId)
        }
        if saveConflictBackupOnFirstAttach, !isDefault {
            if hasForeignOrigin(for: effectiveGatewayId) {
                conflictBackup = makeDraft(reason: "切换网关前已保留原人设")
            } else if lastSyncedRevision == 0 && !contentMatches(remote) {
                conflictBackup = makeDraft(reason: "首次连接云端，已采用云端人设并保留本机版本")
            }
        }

        // I4: 应用远端内容时一律不截断（不 clamp）。
        let resolvedName = (remote.isDefault || remote.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            ? Self.defaultDisplayName
            : remote.displayName
        let resolvedTagline = remote.isDefault ? "" : remote.tagline
        let resolvedSoul = remote.isDefault ? "" : remote.soulMarkdown
        let resolvedAddressing = remote.isDefault ? "" : remote.userAddressing
        let resolvedAvatarPresetId = remote.isDefault ? "" : remote.avatarPresetId
        let resolvedSource: AgentSoulSource = (remote.source == "chat_self_update" || remote.source == "conversation")
            ? .conversation
            : .manual

        let previousAvatarPresetId = avatarPresetId
        let contentChanged = resolvedName != displayName
            || resolvedTagline != tagline
            || resolvedSoul != soulPrompt
            || resolvedAddressing != userAddressing
            || resolvedAvatarPresetId != avatarPresetId

        var snapshotsChanged = false
        if !remote.history.isEmpty {
            let mappedSnapshots = remote.history.prefix(Self.maximumSnapshots).map { item in
                let histName = item.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                return AgentSoulSnapshot(
                    id: item.id,
                    displayName: histName.isEmpty ? Self.defaultDisplayName : item.displayName,
                    tagline: item.tagline,
                    soulPrompt: item.soulMarkdown,
                    userAddressing: item.userAddressing,
                    avatarPresetId: item.avatarPresetId,
                    savedAtMs: item.updatedAtMs > 0 ? item.updatedAtMs : Self.nowMs(),
                    summary: Self.summaryLabel(forCloudSource: item.source, customSummary: item.summary)
                )
            }
            if mappedSnapshots != snapshots {
                snapshots = mappedSnapshots
                snapshotsChanged = true
            }
        } else if contentChanged {
            pushSnapshot(summary: "云端同步前自动保存")
            snapshotsChanged = true
        }

        if displayName != resolvedName { displayName = resolvedName }
        if tagline != resolvedTagline { tagline = resolvedTagline }
        if soulPrompt != resolvedSoul { soulPrompt = resolvedSoul }
        if userAddressing != resolvedAddressing { userAddressing = resolvedAddressing }
        if avatarPresetId != resolvedAvatarPresetId { avatarPresetId = resolvedAvatarPresetId }
        let previousReset = wasExplicitlyResetToDefault
        if !remote.isDefault {
            wasExplicitlyResetToDefault = false
        } else if remote.revision > 0, remote.source != "default" {
            wasExplicitlyResetToDefault = true
        }
        let resolvedUpdatedAtMs = remote.updatedAtMs > 0 ? remote.updatedAtMs : Self.nowMs()
        if contentChanged || (remote.updatedAtMs > 0 && updatedAtMs != remote.updatedAtMs) {
            updatedAtMs = resolvedUpdatedAtMs
        }
        if source != resolvedSource { source = resolvedSource }
        var metadataChanged = previousReset != wasExplicitlyResetToDefault
        if clearPending && (pendingPush || pendingPushSource != nil) {
            pendingPush = false
            pendingPushSource = nil
            metadataChanged = true
        }
        if let effectiveGatewayId, !effectiveGatewayId.isEmpty {
            if syncedGatewayId != effectiveGatewayId {
                syncedGatewayId = effectiveGatewayId
                metadataChanged = true
            }
            let nextOrigin: String? = remote.isDefault ? nil : effectiveGatewayId
            if originGatewayId != nextOrigin {
                originGatewayId = nextOrigin
                metadataChanged = true
            }
        }
        let revisionChanged: Bool
        if acceptAuthoritativeRevision {
            revisionChanged = remote.revision != lastSyncedRevision
        } else {
            revisionChanged = remote.revision > lastSyncedRevision
        }
        if revisionChanged {
            lastSyncedRevision = remote.revision
        }
        if let effectiveGatewayId, !effectiveGatewayId.isEmpty {
            gatewaySyncStates[effectiveGatewayId] = AgentSoulGatewaySyncState(
                syncedRevision: lastSyncedRevision,
                pendingPush: pendingPush,
                pendingPushSource: pendingPushSource
            )
        }
        if contentChanged || snapshotsChanged || revisionChanged || metadataChanged {
            persist()
        }
        if contentChanged {
            publishSystemPrompt()
            applyAvatarPresetToUI(previous: previousAvatarPresetId, next: resolvedAvatarPresetId)
        }
        return contentChanged || revisionChanged
    }

    private func markPendingPushIfPaired(source: String) {
        defaults.removeObject(forKey: Keys.rejectedSeedGateway)
        guard let gw = syncedGatewayId, !gw.isEmpty else { return }
        pendingPush = true
        pendingPushSource = source
        gatewaySyncStates[gw] = AgentSoulGatewaySyncState(
            syncedRevision: lastSyncedRevision,
            pendingPush: true,
            pendingPushSource: source
        )
    }

    private func applyAvatarPresetToUI(previous: String, next: String) {
        guard let avatarPresetApplier else { return }
        guard previous != next else { return }
        isApplyingRemoteAvatarPreset = true
        defer { isApplyingRemoteAvatarPreset = false }
        avatarPresetApplier(Self.resolvedAvatarPreset(for: next))
    }

    private static func summaryLabel(forCloudSource cloudSource: String, customSummary: String?) -> String {
        if let customSummary, !customSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return customSummary
        }
        switch cloudSource {
        case "chat_self_update", "conversation":
            return "来自对话自塑"
        case "mac_ui":
            return "来自 Mac 端设定"
        case "ios_ui", "manual":
            return "来自手动编辑"
        case "default":
            return "默认版本"
        default:
            return "历史版本"
        }
    }

    // MARK: - 快照

    private func pushSnapshot(summary: String?) {
        let current = AgentSoulSnapshot(
            id: UUID().uuidString,
            displayName: displayName,
            tagline: tagline,
            soulPrompt: soulPrompt,
            userAddressing: userAddressing,
            avatarPresetId: avatarPresetId,
            savedAtMs: updatedAtMs > 0 ? updatedAtMs : Self.nowMs(),
            summary: summary
        )
        // 未初始化的空白不值得占一档，否则首次设置会先存一条空气。
        // 注意：只要用户此前设过称呼/签名/正文/对用户称呼/预设头像，哪怕正文为空也要留档，
        // 否则「先改名、再写正文」会把改名那一步从历史里抹掉。
        guard !isDefault else { return }
        snapshots.insert(current, at: 0)
        if snapshots.count > Self.maximumSnapshots {
            snapshots = Array(snapshots.prefix(Self.maximumSnapshots))
        }
    }

    /// 供「灵感」生成等只读场景使用的摘要文本。
    var snapshotDigest: String {
        guard !snapshots.isEmpty else { return "（无历史快照）" }
        return snapshots.prefix(3).enumerated().map { index, snapshot in
            let label = snapshot.summary?.isEmpty == false ? snapshot.summary! : "历史版本"
            return "\(index + 1). \(snapshot.displayName) · \(label)"
        }.joined(separator: "\n")
    }

    // MARK: - 持久化

    private func persist() {
        defaults.set(displayName, forKey: Keys.displayName)
        defaults.set(tagline, forKey: Keys.tagline)
        defaults.set(soulPrompt, forKey: Keys.soulPrompt)
        defaults.set(userAddressing, forKey: Keys.userAddressing)
        defaults.set(avatarPresetId, forKey: Keys.avatarPresetId)
        defaults.set(Double(updatedAtMs) / 1000, forKey: Keys.updatedAt)
        defaults.set(source.rawValue, forKey: Keys.source)
        defaults.set(Int(lastSyncedRevision), forKey: Keys.lastSyncedRevision)
        defaults.set(pendingPush, forKey: Keys.pendingPush)
        if let pendingPushSource, !pendingPushSource.isEmpty {
            defaults.set(pendingPushSource, forKey: Keys.pendingPushSource)
        } else {
            defaults.removeObject(forKey: Keys.pendingPushSource)
        }
        if let syncedGatewayId, !syncedGatewayId.isEmpty {
            defaults.set(syncedGatewayId, forKey: Keys.syncedGatewayId)
        } else {
            defaults.removeObject(forKey: Keys.syncedGatewayId)
        }
        if let originGatewayId, !originGatewayId.isEmpty {
            defaults.set(originGatewayId, forKey: Keys.originGatewayId)
        } else {
            defaults.removeObject(forKey: Keys.originGatewayId)
        }
        if let data = try? JSONEncoder().encode(gatewaySyncStates) {
            defaults.set(data, forKey: Keys.gatewaySyncStates)
        }
        if let conflictBackup, let data = try? JSONEncoder().encode(conflictBackup) {
            defaults.set(data, forKey: Keys.conflictBackup)
        } else {
            defaults.removeObject(forKey: Keys.conflictBackup)
        }
        if let data = try? JSONEncoder().encode(snapshots) {
            defaults.set(data, forKey: Keys.snapshots)
        }
        defaults.set(wasExplicitlyResetToDefault, forKey: Keys.wasExplicitlyResetToDefault)
    }

    private func publishSystemPrompt() {
        notePoster(soulPrompt.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    private static func clamp(_ text: String, limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit))
    }
}

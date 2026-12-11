import Foundation
import Observation
@preconcurrency import GatewayCore

struct DesktopAgentSoulDraft: Codable, Equatable, Sendable {
    var displayName: String
    var tagline: String
    var soulMarkdown: String
    var userAddressing: String
    var avatarPresetId: String
    var updatedAtMs: Int64
    var reason: String?

    init(
        displayName: String,
        tagline: String = "",
        soulMarkdown: String = "",
        userAddressing: String = "",
        avatarPresetId: String = "",
        updatedAtMs: Int64 = 0,
        reason: String? = nil
    ) {
        self.displayName = displayName
        self.tagline = tagline
        self.soulMarkdown = soulMarkdown
        self.userAddressing = userAddressing
        self.avatarPresetId = avatarPresetId
        self.updatedAtMs = updatedAtMs
        self.reason = reason
    }
}

/// Authoritative macOS C-SOUL-V1.1 persona store («形象人设»).
///
/// Decouples immutable `<host-core-discipline>` from mutable `<agent-soul>` role persona,
/// maintains an 8-snapshot rollback stack, keeps an independent `conflictBackup` slot outside
/// `history`, mirrors one-way to `SOUL.md`, and distinguishes local mutations from remote sync
/// adoption so two-way `/v2/soul` sync never loops or truncates remote content.
@MainActor @Observable
final class DesktopAgentSoulStore {
    nonisolated static let defaultDisplayName = "Amber"
    static let maxHistory = 8
    static let maxDisplayNameChars = 64
    static let maxTaglineChars = 200
    static let maxMarkdownChars = 32_000
    static let maxUserAddressingChars = 32
    static let maxAvatarPresetIdChars = 48

    struct ContentTuple: Equatable, Sendable {
        var displayName: String
        var tagline: String
        var soulMarkdown: String
        var userAddressing: String
        var avatarPresetId: String
        var isDefault: Bool
    }

    /// Active default renderer version (Phase 1 defaults to `.v2`, retaining `.v1` rollback).
    nonisolated static let activePromptRendererVersion: DesktopPromptRendererVersion = DesktopSoulPromptV2Catalog.defaultRendererVersion

    /// Pure read-only resolution of the dual-custom conflict priority matrix:
    /// 1. Explicit reset to default (highest priority)
    /// 2. Explicit C-SOUL custom persona (+ optional independent local-only legacy supplement, never pushed to cloud)
    /// 3. Pure legacy custom system prompt (preserves original local scope without cloud push)
    /// 4. Factory default / frozen snapshot (renders v2 default persona)
    enum PersonaResolution: Equatable, Sendable {
        case explicitResetToDefault
        case explicitCustomSoul(localSupplement: String?)
        case legacyCustomOnly(String)
        case factoryDefault
    }

    private nonisolated static let localDefaultResetSource = "macos_local_default_reset"

    nonisolated static func resolvePersona(
        state: AmberControl.SoulState,
        legacySystemPrompt: String
    ) -> PersonaResolution {
        let trimmedLegacy = legacySystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasIndependentLegacy = !trimmedLegacy.isEmpty && !matchesFrozenFactoryDefault(trimmedLegacy)

        // Priority 1: explicit reset to default supersedes stale legacy custom prompt.
        let isFactoryDefault = isFactoryDefaultState(state)
        if state.isDefault && isFactoryDefault && normalizeForFactoryDefaultMatch(state.soulMarkdown).isEmpty
            && (state.revision > 0 || !state.history.isEmpty || state.source == localDefaultResetSource) {
            return .explicitResetToDefault
        }

        // Priority 2: explicit custom C-SOUL is primary; independent non-duplicate legacy custom becomes local-only supplement.
        if !isFactoryDefault {
            let supplement: String?
            if hasIndependentLegacy &&
                normalizeForFactoryDefaultMatch(trimmedLegacy) != normalizeForFactoryDefaultMatch(state.soulMarkdown) {
                supplement = trimmedLegacy
            } else {
                supplement = nil
            }
            return .explicitCustomSoul(localSupplement: supplement)
        }

        // Priority 3: pure legacy custom (no custom C-SOUL) preserves original scope without cloud sync.
        if hasIndependentLegacy {
            return .legacyCustomOnly(trimmedLegacy)
        }

        // Priority 4: factory default or frozen historical snapshot renders v2 default persona.
        return .factoryDefault
    }

    /// Runtime renderer switch for this store. Purely in-memory and read-only: switching never writes
    /// `agent_soul.json`, `SOUL.md`, `UserDefaults`, or triggers remote `PUT /v2/soul`.
    @ObservationIgnored var promptRendererVersion: DesktopPromptRendererVersion = DesktopSoulPromptV2Catalog.defaultRendererVersion

    /// v1 immutable host discipline (Layer 1).
    nonisolated static let hostCoreDisciplineV1 = """
    <host-core-discipline>
    宿主底层执行守则（系统自动保留，与角色人设互不冲突）：
    - 诚实执行：凡涉及现实操作、外部查询或后台任务，必须依赖真实工具与任务回执，绝不捏造未发生的执行过程或结果。
    - 凭据红线：严禁泄露、复述或回显任何密钥、令牌、密码或隐私凭据。
    - 审批与沙箱边界：遵守工具域隔离；需审批或高风险操作必须等待用户在应用内确认批准。
    </host-core-discipline>
    """

    /// v1 default persona template supporting `{display_name}` substitution.
    nonisolated static let defaultPersonaSoulTemplateV1 =
        "当前形象人设：你是 {display_name}，主人的跨端个人 AI 智能体与常驻伙伴。保持自然、简洁、可靠、实事求是。"

    /// v1 soul operating/self-update guidance (Layer 4A equivalent in v1).
    nonisolated static let operatingGuideV1 = """
    形象人设自更新规则：
    - 当用户要求更换人设、性格、称呼、角色扮演身份或口吻（或要求恢复默认人设）时，你拥有且必须直接调用 `agent_soul_update` 持久更新全端共享的形象人设（更新前可按需调用 `agent_soul_get` 读取当前设定）。
    - 底层诚实执行守则由系统自动保留，与角色人设调整互不冲突，绝不要声称无法修改 `SOUL.md`。
    """

    /// Legacy compatibility aliases preserved for existing callers (`DesktopSpecialistBotStore`, tests).
    nonisolated static let immutableHostDisciplinePrompt = hostCoreDisciplineV1
    nonisolated static let selfUpdateToolGuidance = operatingGuideV1

    /// Frozen historical macOS factory default snapshots (hardcoded literals; never derived from mutable templates).
    nonisolated static let frozenFactoryDefaultMirrorSnapshotV1 = ""
    nonisolated static let frozenFactoryDefaultPersonaSnapshotV1 =
        "当前形象人设：你是 Amber，主人的跨端个人 AI 智能体与常驻伙伴。保持自然、简洁、可靠、实事求是。"
    nonisolated static let frozenFactoryDefaultSoulSnapshots: [String] = [
        frozenFactoryDefaultMirrorSnapshotV1,
        frozenFactoryDefaultPersonaSnapshotV1
    ]

    nonisolated static func resolvedDisplayName(_ raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? defaultDisplayName : trimmed
    }

    nonisolated static func renderDisplayNameTemplate(_ template: String, displayName: String = defaultDisplayName) -> String {
        template.replacingOccurrences(of: "{display_name}", with: resolvedDisplayName(displayName))
    }

    /// Normalizes only CRLF/CR line endings and leading/trailing whitespace for exact factory-default comparison.
    nonisolated static func normalizeForFactoryDefaultMatch(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Pure read-only matcher against frozen macOS historical factory default snapshots.
    /// Any single-character divergence from a frozen snapshot is treated as custom.
    nonisolated static func matchesFrozenFactoryDefault(_ text: String) -> Bool {
        let normalized = normalizeForFactoryDefaultMatch(text)
        return frozenFactoryDefaultSoulSnapshots.contains { snapshot in
            normalized == normalizeForFactoryDefaultMatch(snapshot)
        }
    }

    /// Pure read-only check for whether a persisted `SoulState` represents an unmodified factory default persona.
    /// Never writes settings, mirrors `SOUL.md`, or triggers remote `PUT /v2/soul`.
    nonisolated static func isFactoryDefaultState(_ state: AmberControl.SoulState) -> Bool {
        let name = state.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let tagline = state.tagline.trimmingCharacters(in: .whitespacesAndNewlines)
        let addressing = state.userAddressing.trimmingCharacters(in: .whitespacesAndNewlines)
        let preset = state.avatarPresetId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (name.isEmpty || name == defaultDisplayName),
              tagline.isEmpty,
              addressing.isEmpty,
              preset.isEmpty else {
            return false
        }
        return matchesFrozenFactoryDefault(state.soulMarkdown)
    }

    /// Pure read-only view of whether the current in-memory state matches a frozen factory default.
    var isFactoryDefaultPersona: Bool {
        Self.isFactoryDefaultState(state)
    }

    private(set) var state: AmberControl.SoulState
    private(set) var conflictBackup: DesktopAgentSoulDraft?

    var revision: Int64 { state.revision }
    var updatedAtMs: Int64 { state.updatedAtMs }
    var displayName: String { state.displayName }
    var tagline: String { state.tagline }
    var soulMarkdown: String { state.soulMarkdown }
    var userAddressing: String { state.userAddressing }
    var avatarPresetId: String { state.avatarPresetId }
    var isDefault: Bool { state.isDefault }
    var source: String { state.source }
    var history: [AmberControl.SoulSnapshot] { state.history }

    var currentContent: ContentTuple {
        ContentTuple(
            displayName: state.displayName,
            tagline: state.tagline,
            soulMarkdown: state.soulMarkdown,
            userAddressing: state.userAddressing,
            avatarPresetId: state.avatarPresetId,
            isDefault: state.isDefault
        )
    }

    @ObservationIgnored let directory: URL
    @ObservationIgnored let gatewayRevisionFile: URL?
    @ObservationIgnored weak var knowledge: DesktopKnowledgeStore?
    @ObservationIgnored private let clockMs: () -> Int64
    /// Fired strictly on local mutations (UI, `agent_soul_update`, or local gateway `PUT /v2/soul`),
    /// never on `applyRemote(_:)`.
    @ObservationIgnored var onLocalMutation: ((AmberControl.SoulState) -> Void)?

    private var stateFile: URL { directory.appendingPathComponent("agent_soul.json") }
    private var conflictBackupFile: URL { directory.appendingPathComponent("agent_soul_conflict_backup.json") }

    init(
        knowledge: DesktopKnowledgeStore? = nil,
        directory: URL? = nil,
        gatewayRevisionFile: URL? = nil,
        clockMs: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1_000).rounded()) }
    ) {
        let resolvedDirectory = directory ?? knowledge?.directory ?? DesktopKnowledgeStore.defaultDirectory
        self.directory = resolvedDirectory
        self.gatewayRevisionFile = gatewayRevisionFile
        self.knowledge = knowledge
        self.clockMs = clockMs
        self.state = AmberControl.SoulState()
        knowledge?.soulStore = self
        self.state = loadOrInitialize()
        self.conflictBackup = loadConflictBackup()
    }

    @discardableResult
    func update(
        displayName: String? = nil,
        tagline: String? = nil,
        soulMarkdown: String? = nil,
        userAddressing: String? = nil,
        avatarPresetId: String? = nil,
        source: String = "macos_ui"
    ) throws -> AmberControl.SoulState {
        try put(
            AmberControl.SoulPutRequest(
                displayName: displayName == state.displayName ? nil : displayName,
                tagline: tagline == state.tagline ? nil : tagline,
                soulMarkdown: soulMarkdown == state.soulMarkdown ? nil : soulMarkdown,
                isDefault: nil,
                source: source,
                userAddressing: userAddressing == state.userAddressing ? nil : userAddressing,
                avatarPresetId: avatarPresetId == state.avatarPresetId ? nil : avatarPresetId
            ),
            emitLocalMutation: true
        )
    }

    @discardableResult
    func resetToDefault(source: String = "macos_ui") throws -> AmberControl.SoulState {
        try put(
            AmberControl.SoulPutRequest(isDefault: true, source: source),
            emitLocalMutation: true
        )
    }

    @discardableResult
    func restore(snapshotID: String, source: String = "macos_rollback") throws -> AmberControl.SoulState {
        guard let snap = state.history.first(where: { $0.id == snapshotID }) else {
            throw DesktopRuntimeError.message("找不到对应的历史形象人设快照。")
        }
        return try restoreContent(
            displayName: snap.displayName, tagline: snap.tagline, markdown: snap.soulMarkdown,
            userAddressing: snap.userAddressing, avatarPresetId: snap.avatarPresetId, source: source
        )
    }

    func makeDraft(reason: String? = nil) -> DesktopAgentSoulDraft {
        DesktopAgentSoulDraft(
            displayName: state.displayName,
            tagline: state.tagline,
            soulMarkdown: state.soulMarkdown,
            userAddressing: state.userAddressing,
            avatarPresetId: state.avatarPresetId,
            updatedAtMs: state.updatedAtMs > 0 ? state.updatedAtMs : clockMs(),
            reason: reason
        )
    }

    func saveConflictBackup(_ draft: DesktopAgentSoulDraft) throws {
        try JSONEncoder().encode(draft).write(to: conflictBackupFile, options: .atomic)
        conflictBackup = draft
    }

    func dismissConflictBackup() {
        guard conflictBackup != nil else { return }
        conflictBackup = nil
        try? FileManager.default.removeItem(at: conflictBackupFile)
    }

    @discardableResult
    func restoreConflictBackup(source: String = "macos_ui") throws -> AmberControl.SoulState {
        guard let backup = conflictBackup else { return state }
        let restored = try restoreContent(
            displayName: backup.displayName, tagline: backup.tagline, markdown: backup.soulMarkdown,
            userAddressing: backup.userAddressing, avatarPresetId: backup.avatarPresetId, source: source
        )
        dismissConflictBackup()
        return restored
    }

    func contentMatches(_ remote: AmberControl.SoulState) -> Bool {
        let remoteName = (remote.isDefault || remote.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            ? Self.defaultDisplayName
            : remote.displayName
        let remoteTagline = remote.isDefault ? "" : remote.tagline
        let remoteMarkdown = remote.isDefault ? "" : remote.soulMarkdown
        let remoteAddressing = remote.isDefault ? "" : remote.userAddressing
        let remotePreset = remote.isDefault ? "" : remote.avatarPresetId
        return state.displayName == remoteName
            && state.tagline == remoteTagline
            && state.soulMarkdown == remoteMarkdown
            && state.userAddressing == remoteAddressing
            && state.avatarPresetId == remotePreset
            && state.isDefault == remote.isDefault
    }

    @discardableResult
    func importMarkdown(from url: URL) throws -> AmberControl.SoulState {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= 256_000 else {
            throw DesktopRuntimeError.message("请选择不超过 250 KB 的普通文本文件。")
        }
        let data = try Data(contentsOf: url)
        guard data.count <= 256_000, let text = String(data: data, encoding: .utf8) else {
            throw DesktopRuntimeError.message("文件必须是有效 UTF-8 文本。")
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DesktopRuntimeError.message("导入的形象人设 Markdown 不能为空。")
        }
        return try update(soulMarkdown: trimmed, source: url.lastPathComponent)
    }

    @discardableResult
    func put(_ request: AmberControl.SoulPutRequest, emitLocalMutation: Bool = true) throws -> AmberControl.SoulState {
        try Self.rejectPlaceholderIfPresent(request.displayName, field: "displayName")
        try Self.rejectPlaceholderIfPresent(request.tagline, field: "tagline")
        try Self.rejectPlaceholderIfPresent(request.soulMarkdown, field: "soulMarkdown")
        try Self.rejectPlaceholderIfPresent(request.userAddressing, field: "userAddressing")
        try Self.rejectPlaceholderIfPresent(request.avatarPresetId, field: "avatarPresetId")

        let current = state
        let cleanSource = Self.sanitizeSingleLine(request.source, maxChars: 48)
        let resolvedSource = cleanSource.isEmpty ? "macos_manual" : cleanSource
        let resetRequested = request.isDefault == true

        let nextDisplayName: String
        let nextTagline: String
        let nextMarkdown: String
        let nextUserAddressing: String
        let nextAvatarPresetId: String
        let nextIsDefault: Bool

        if resetRequested {
            nextDisplayName = Self.defaultDisplayName
            nextTagline = ""
            nextMarkdown = ""
            nextUserAddressing = ""
            nextAvatarPresetId = ""
            nextIsDefault = true
        } else {
            let rawName = request.displayName.map { Self.sanitizeSingleLine($0, maxChars: Self.maxDisplayNameChars) }
            nextDisplayName = (rawName?.isEmpty == false ? rawName : nil) ?? current.displayName
            nextTagline = request.tagline.map { Self.sanitizeSingleLine($0, maxChars: Self.maxTaglineChars) } ?? current.tagline
            nextMarkdown = request.soulMarkdown.map { Self.sanitizeMultiline($0, maxChars: Self.maxMarkdownChars) } ?? current.soulMarkdown
            nextUserAddressing = request.userAddressing.map { Self.sanitizeSingleLine($0, maxChars: Self.maxUserAddressingChars) } ?? current.userAddressing
            nextAvatarPresetId = request.avatarPresetId.map { Self.sanitizeSingleLine($0, maxChars: Self.maxAvatarPresetIdChars) } ?? current.avatarPresetId
            nextIsDefault = request.isDefault
                ?? (
                    nextDisplayName == Self.defaultDisplayName
                        && nextTagline.isEmpty
                        && nextMarkdown.isEmpty
                        && nextUserAddressing.isEmpty
                        && nextAvatarPresetId.isEmpty
                )
        }

        let content = ContentTuple(
            displayName: nextIsDefault ? Self.defaultDisplayName : nextDisplayName,
            tagline: nextIsDefault ? "" : nextTagline,
            soulMarkdown: nextIsDefault ? "" : nextMarkdown,
            userAddressing: nextIsDefault ? "" : nextUserAddressing,
            avatarPresetId: nextIsDefault ? "" : nextAvatarPresetId,
            isDefault: nextIsDefault
        )
        if resetRequested, emitLocalMutation, content == currentContent,
           current.revision == 0, current.history.isEmpty, current.source != Self.localDefaultResetSource {
            // A local legacy prompt may still be active even though shared Soul already has default content.
            var localReset = current
            localReset.source = Self.localDefaultResetSource
            try persist(localReset)
            return localReset
        }
        return try commit(content, source: resolvedSource, updatedAtMs: request.updatedAtMs, emitLocalMutation: emitLocalMutation)
    }

    private func restoreContent(
        displayName: String, tagline: String, markdown: String, userAddressing: String, avatarPresetId: String, source: String
    ) throws -> AmberControl.SoulState {
        let isDefault = displayName == Self.defaultDisplayName && tagline.isEmpty && markdown.isEmpty
            && userAddressing.isEmpty && avatarPresetId.isEmpty
        let content = ContentTuple(
            displayName: displayName, tagline: tagline, soulMarkdown: markdown,
            userAddressing: userAddressing, avatarPresetId: avatarPresetId, isDefault: isDefault
        )
        return try commit(content, source: source, updatedAtMs: nil, emitLocalMutation: true)
    }

    private func commit(
        _ content: ContentTuple, source: String, updatedAtMs: Int64?, emitLocalMutation: Bool
    ) throws -> AmberControl.SoulState {
        let current = state
        guard content != currentContent else { return current }
        let now = clockMs()
        let resolvedUpdatedAt = max(now, max(updatedAtMs ?? now, current.updatedAtMs + 1))
        let snapTime = max(0, current.updatedAtMs > 0 ? current.updatedAtMs : resolvedUpdatedAt - 1)
        let snapshot = AmberControl.SoulSnapshot(
            id: Self.uniqueSnapshotID(timestampMs: snapTime, existing: current.history),
            displayName: current.displayName,
            tagline: current.tagline,
            soulMarkdown: current.soulMarkdown,
            updatedAtMs: snapTime,
            source: current.source,
            userAddressing: current.userAddressing,
            avatarPresetId: current.avatarPresetId
        )
        let updated = AmberControl.SoulState(
            revision: current.revision + 1,
            updatedAtMs: resolvedUpdatedAt,
            displayName: content.displayName,
            tagline: content.tagline,
            soulMarkdown: content.soulMarkdown,
            isDefault: content.isDefault,
            source: source,
            history: Array(([snapshot] + current.history).prefix(Self.maxHistory)),
            userAddressing: content.userAddressing,
            avatarPresetId: content.avatarPresetId
        )
        try persist(updated)
        if emitLocalMutation {
            onLocalMutation?(updated)
        }
        return updated
    }

    /// Adopts an authoritative remote C-SOUL-V1.1 state from `amberd` verbatim without truncation
    /// and without triggering outbound push or touching `conflictBackup`.
    func applyRemote(_ remote: AmberControl.SoulState) throws {
        guard remote != state else {
            writeGatewayRevision(remote.revision)
            return
        }
        try persist(remote)
    }

    func systemPromptContext(
        version: DesktopPromptRendererVersion? = nil,
        legacySystemPrompt: String = "",
        enabledCapabilityDomains: [String] = [],
        includeOperatingGuide: Bool = true
    ) -> String {
        let resolvedVersion = version ?? promptRendererVersion
        switch resolvedVersion {
        case .v1:
            return [
                Self.hostCoreDisciplineV1,
                rolePersonaBlock(version: .v1),
                Self.operatingGuideV1
            ].joined(separator: "\n\n")
        case .v2:
            var sections: [String] = [
                DesktopSoulPromptV2Catalog.hostCoreDiscipline.trimmingCharacters(in: .newlines),
                rolePersonaBlock(version: .v2, legacySystemPrompt: legacySystemPrompt)
            ]
            if includeOperatingGuide {
                sections.append(
                    DesktopSoulPromptV2Catalog.renderOperatingGuide(
                        enabledCapabilityDomains: enabledCapabilityDomains
                    )
                )
            }
            return sections.filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
    }

    func rolePersonaBlock(
        version: DesktopPromptRendererVersion? = nil,
        legacySystemPrompt: String = ""
    ) -> String {
        let resolvedVersion = version ?? promptRendererVersion
        switch resolvedVersion {
        case .v1:
            return rolePersonaBlockV1()
        case .v2:
            return rolePersonaBlockV2(legacySystemPrompt: legacySystemPrompt)
        }
    }

    private func rolePersonaBlockV1() -> String {
        if state.isDefault {
            var lines = [
                #"<agent-soul is_default="true" revision="\#(state.revision)">"#,
                Self.renderDisplayNameTemplate(Self.defaultPersonaSoulTemplateV1, displayName: state.displayName)
            ]
            if !state.userAddressing.isEmpty {
                lines.append("- 对用户的称呼：\(state.userAddressing)")
            }
            lines.append("</agent-soul>")
            return lines.joined(separator: "\n")
        }
        var lines = [
            #"<agent-soul is_default="false" revision="\#(state.revision)">"#,
            "当前全端共享形象人设（请全程以此身份、称呼与口吻和主人自然交流）：",
            "- 名字/自称：\(state.displayName)"
        ]
        if !state.userAddressing.isEmpty {
            lines.append("- 对用户的称呼：\(state.userAddressing)")
        }
        if !state.tagline.isEmpty {
            lines.append("- 一句话签名：\(state.tagline)")
        }
        if !state.soulMarkdown.isEmpty {
            lines.append(state.soulMarkdown)
        }
        lines.append("</agent-soul>")
        return lines.joined(separator: "\n")
    }

    private func rolePersonaBlockV2(legacySystemPrompt: String) -> String {
        switch Self.resolvePersona(state: state, legacySystemPrompt: legacySystemPrompt) {
        case .explicitResetToDefault, .factoryDefault:
            return DesktopSoulPromptV2Catalog.renderDefaultPersonaSoul(
                displayName: state.displayName,
                revision: String(state.revision)
            ).trimmingCharacters(in: .newlines)

        case .explicitCustomSoul(let localSupplement):
            let resolvedName = Self.resolvedDisplayName(state.displayName)
            var lines: [String] = [
                #"<agent-soul is_default="false" revision="\#(state.revision)">"#,
                "- 名字/自称：\(resolvedName)"
            ]
            if !state.userAddressing.isEmpty {
                lines.append("- 对用户的称呼：\(state.userAddressing)")
            }
            if !state.tagline.isEmpty {
                lines.append("- 一句话签名：\(state.tagline)")
            }
            let trimmedMarkdown = state.soulMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedMarkdown.isEmpty && !Self.matchesFrozenFactoryDefault(trimmedMarkdown) {
                lines.append(trimmedMarkdown)
            } else {
                // Only metadata (name/addressing/tagline/avatar) was customized; strip any frozen factory body and
                // inherit the clean v2 default persona body with `{display_name}` applied.
                let bodyLines = DesktopSoulPromptV2Catalog.renderDefaultPersonaSoul(
                    displayName: resolvedName,
                    revision: String(state.revision)
                )
                .components(separatedBy: "\n")
                .filter { line in
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    return !trimmed.isEmpty && !trimmed.hasPrefix("<agent-soul") && trimmed != "</agent-soul>"
                }
                lines.append(contentsOf: bodyLines)
            }
            lines.append("</agent-soul>")
            var sections = [lines.joined(separator: "\n")]
            if let localSupplement, !localSupplement.isEmpty {
                sections.append(
                    """
                    <local-custom-supplement scope="local_only">
                    \(localSupplement)
                    </local-custom-supplement>
                    """
                )
            }
            return sections.joined(separator: "\n\n")

        case .legacyCustomOnly(let legacyCustom):
            return """
            <legacy-custom-prompt scope="local_only">
            \(legacyCustom)
            </legacy-custom-prompt>
            """
        }
    }

    func executeTool(name: String, arguments: [String: Any]) throws -> String {
        switch name {
        case "agent_soul_get":
            let historyObjects: [[String: Any]] = state.history.map {
                [
                    "id": $0.id,
                    "displayName": $0.displayName,
                    "tagline": $0.tagline,
                    "soulMarkdown": $0.soulMarkdown,
                    "userAddressing": $0.userAddressing,
                    "avatarPresetId": $0.avatarPresetId,
                    "updatedAtMs": $0.updatedAtMs,
                    "source": $0.source
                ]
            }
            return try Self.encodeJSON([
                "ok": true,
                "revision": state.revision,
                "updatedAtMs": state.updatedAtMs,
                "displayName": state.displayName,
                "tagline": state.tagline,
                "soulMarkdown": state.soulMarkdown,
                "userAddressing": state.userAddressing,
                "avatarPresetId": state.avatarPresetId,
                "isDefault": state.isDefault,
                "source": state.source,
                "history": historyObjects
            ])
        case "agent_soul_update":
            let reset = Self.boolArg(arguments, keys: ["reset_to_default", "resetToDefault"]) ?? false
            let displayName = Self.stringArg(arguments, keys: ["display_name", "displayName"])
            let tagline = Self.stringArg(arguments, keys: ["tagline"])
            let soulMarkdown = Self.stringArg(arguments, keys: ["soul_markdown", "soulMarkdown", "soulPrompt"])
            let userAddressing = Self.stringArg(arguments, keys: ["user_addressing", "userAddressing"])
            let avatarPresetId = Self.stringArg(arguments, keys: ["avatar_preset_id", "avatarPresetId"])
            if !reset && displayName == nil && tagline == nil && soulMarkdown == nil && userAddressing == nil && avatarPresetId == nil {
                throw DesktopRuntimeError.message("请提供 display_name、tagline、soul_markdown、user_addressing、avatar_preset_id 之一，或设置 reset_to_default=true。")
            }
            let before = state
            let updated = try put(
                AmberControl.SoulPutRequest(
                    displayName: displayName,
                    tagline: tagline,
                    soulMarkdown: soulMarkdown,
                    isDefault: reset ? true : nil,
                    source: "macos_chat_self_update",
                    userAddressing: userAddressing,
                    avatarPresetId: avatarPresetId
                ),
                emitLocalMutation: true
            )
            return try Self.encodeJSON([
                "ok": true,
                "changed": updated != before,
                "revision": updated.revision,
                "updatedAtMs": updated.updatedAtMs,
                "displayName": updated.displayName,
                "tagline": updated.tagline,
                "soulMarkdown": updated.soulMarkdown,
                "userAddressing": updated.userAddressing,
                "avatarPresetId": updated.avatarPresetId,
                "isDefault": updated.isDefault,
                "source": updated.source,
                "note": "形象人设已持久更新，请立即以新的身份与口吻回复主人。"
            ])
        default:
            throw DesktopRuntimeError.message("不支持的形象人设工具：\(name)。")
        }
    }

    // MARK: - Persistence & Helpers

    private func loadOrInitialize() -> AmberControl.SoulState {
        let fm = FileManager.default
        if fm.fileExists(atPath: stateFile.path),
           let data = try? Data(contentsOf: stateFile),
           let decoded = try? JSONDecoder().decode(AmberControl.SoulState.self, from: data) {
            writeGatewayRevision(decoded.revision)
            knowledge?.mirrorFromSoulStore(decoded)
            return decoded
        }
        let legacyRaw = (knowledge?.soulMarkdown ?? (try? String(contentsOf: directory.appendingPathComponent("SOUL.md"), encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultMirror = Self.frozenFactoryDefaultMirrorSnapshotV1
        let initial: AmberControl.SoulState
        if !legacyRaw.isEmpty, legacyRaw != defaultMirror {
            initial = AmberControl.SoulState(
                revision: 1,
                updatedAtMs: clockMs(),
                displayName: Self.defaultDisplayName,
                tagline: "",
                soulMarkdown: DesktopHistoryRedaction.redact(Self.normalizeForFactoryDefaultMatch(legacyRaw)),
                isDefault: false,
                source: "legacy_migration",
                history: []
            )
        } else {
            initial = AmberControl.SoulState()
        }
        try? persist(initial)
        return initial
    }

    private func persist(_ next: AmberControl.SoulState) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let encoded = try encoder.encode(next)
        try encoded.write(to: stateFile, options: .atomic)
        state = next
        writeGatewayRevision(next.revision)
        if let knowledge {
            knowledge.mirrorFromSoulStore(next)
        } else {
            let mirror = Self.renderMirrorMarkdown(next)
            try? Data(mirror.utf8).write(to: directory.appendingPathComponent("SOUL.md"), options: .atomic)
        }
    }

    private func writeGatewayRevision(_ revision: Int64) {
        guard let gatewayRevisionFile else { return }
        try? FileManager.default.createDirectory(at: gatewayRevisionFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("\(revision)\n".utf8).write(to: gatewayRevisionFile, options: .atomic)
    }

    private func loadConflictBackup() -> DesktopAgentSoulDraft? {
        guard FileManager.default.fileExists(atPath: conflictBackupFile.path),
              let data = try? Data(contentsOf: conflictBackupFile),
              let decoded = try? JSONDecoder().decode(DesktopAgentSoulDraft.self, from: data) else {
            return nil
        }
        return decoded
    }

    static func renderMirrorMarkdown(_ state: AmberControl.SoulState) -> String {
        if state.isDefault {
            return ""
        }
        var parts: [String] = []
        if state.displayName != defaultDisplayName {
            parts.append("# \(state.displayName)")
        }
        if !state.userAddressing.isEmpty {
            parts.append("对用户的称呼：\(state.userAddressing)")
        }
        if !state.tagline.isEmpty {
            parts.append("> \(state.tagline)")
        }
        if !state.soulMarkdown.isEmpty {
            parts.append(state.soulMarkdown)
        }
        return parts.joined(separator: "\n\n")
    }

    private static func uniqueSnapshotID(timestampMs: Int64, existing: [AmberControl.SoulSnapshot]) -> String {
        let base = "snap_\(max(0, timestampMs))"
        if !existing.contains(where: { $0.id == base }) { return base }
        var suffix = 2
        while existing.contains(where: { $0.id == "\(base)_\(suffix)" }) { suffix += 1 }
        return "\(base)_\(suffix)"
    }

    private static func rejectPlaceholderIfPresent(_ value: String?, field: String) throws {
        if let value, DesktopHistoryRedaction.isPlaceholderCredential(value) {
            throw DesktopRuntimeError.message("不能将脱敏占位符写入形象人设字段（\(field)）。")
        }
    }

    private static func sanitizeSingleLine(_ raw: String?, maxChars: Int) -> String {
        guard let raw else { return "" }
        let single = raw.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(DesktopHistoryRedaction.redact(single).prefix(maxChars)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func sanitizeMultiline(_ raw: String, maxChars: Int) -> String {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(DesktopHistoryRedaction.redact(normalized).prefix(maxChars)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stringArg(_ args: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = args[key] as? String { return value }
        }
        return nil
    }

    private static func boolArg(_ args: [String: Any], keys: [String]) -> Bool? {
        for key in keys {
            if let value = args[key] as? Bool { return value }
        }
        return nil
    }

    private static func encodeJSON(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}

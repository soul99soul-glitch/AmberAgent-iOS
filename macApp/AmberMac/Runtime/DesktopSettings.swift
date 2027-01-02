import Foundation
import Observation
import Security

enum DesktopSendShortcut: String, Codable, CaseIterable, Identifiable, Sendable {
    case returnKey, commandReturn, shiftReturn
    var id: String { rawValue }

    // Keep a previously selected Shift-Return working without offering it to new users.
    var choices: [Self] { self == .shiftReturn ? Self.allCases : [.returnKey, .commandReturn] }
    var title: String {
        switch self {
        case .returnKey: "回车发送"
        case .commandReturn: "⌘ + 回车发送"
        case .shiftReturn: "⇧ + 回车发送"
        }
    }
    var sendLabel: String {
        switch self {
        case .commandReturn: "⌘Return"
        case .returnKey: "Return"
        case .shiftReturn: "⇧Return"
        }
    }
    var newlineLabel: String { self == .returnKey ? "⇧Return" : "Return" }
}

enum DesktopMessageFontFamily: String, Codable, CaseIterable, Identifiable, Sendable {
    case system, serif, mono
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: "系统"
        case .serif: "衬线"
        case .mono: "等宽"
        }
    }
}

/// Controls whether and how the model's reasoning/thinking card is shown in the transcript.
/// Does not disable backend model reasoning; `.hidden` only hides the UI card.
enum DesktopThinkingDisplayMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case hidden
    case collapsed
    case expanded

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hidden: "不显示"
        case .collapsed: "默认折叠"
        case .expanded: "默认展开"
        }
    }

    var detail: String {
        switch self {
        case .hidden: "不在对话中显示思考过程卡片，不影响模型正常推理。"
        case .collapsed: "保留思考过程入口，完成后默认收起，点击可随时展开查看。"
        case .expanded: "思考过程默认保持展开显示。"
        }
    }
}

protocol DesktopCredentialStore {
    func load(id: UUID) throws -> String
    func save(_ value: String, id: UUID) throws
    func delete(id: UUID) throws
}

struct DesktopKeychain: DesktopCredentialStore, Sendable {
    private let service: String
    init(service: String = "app.amber.mac.providers") { self.service = service }

    private func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: id.uuidString]
    }

    func load(id: UUID) throws -> String {
        var request = query(id)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else { throw failure(status) }
        return value
    }

    func save(_ value: String, id: UUID) throws {
        if value.isEmpty { try delete(id: id); return }
        if DesktopHistoryRedaction.isPlaceholderCredential(value) {
            throw DesktopRuntimeError.message("不能将脱敏占位符保存为凭据。")
        }
        let attributes = [kSecValueData as String: Data(value.utf8)]
        var status = SecItemUpdate(query(id) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(id)
            item.merge(attributes) { _, new in new }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw failure(status) }
    }

    func delete(id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
    }

    private func failure(_ status: OSStatus) -> DesktopRuntimeError {
        .message("无法访问钥匙串（\(status)），请解锁钥匙串后重试。")
    }
}

private struct UncheckedDesktopCredentialBox: @unchecked Sendable {
    let store: any DesktopCredentialStore
}

@MainActor @Observable
final class DesktopSettings {
    private static let persistedSettingsKey = "desktop.settings.v1"
    private static let recoverySettingsKey = "desktop.settings.recovery.v1"

    private(set) var providers: [DesktopProviderConfiguration]
    var selectedProviderID: UUID? { didSet { if !isInitializing { persist() } } }
    var systemPrompt: String { didSet { persist() } }
    var appearance: String { didSet { persist() } }
    var messageFontFamily: DesktopMessageFontFamily { didSet { persist() } }
    private var storedMessageFontSize: Double
    var messageFontSize: Double {
        get { storedMessageFontSize }
        set {
            let value = newValue.isFinite ? min(22, max(12, newValue)) : 14
            guard storedMessageFontSize != value else { return }
            storedMessageFontSize = value
            persist()
        }
    }
    var assistantName: String { didSet { persist() } }
    var userNickname: String { didSet { persist() } }
    private var storedThinkingDisplayMode: DesktopThinkingDisplayMode
    var thinkingDisplayMode: DesktopThinkingDisplayMode {
        get { storedThinkingDisplayMode }
        set {
            guard storedThinkingDisplayMode != newValue else { return }
            storedThinkingDisplayMode = newValue
            if newValue == .expanded && !reasoningExpandedByDefault {
                reasoningExpandedByDefault = true
                return
            } else if newValue == .collapsed && reasoningExpandedByDefault {
                reasoningExpandedByDefault = false
                return
            }
            persist()
        }
    }
    var showsThinking: Bool { thinkingDisplayMode != .hidden }
    var reasoningExpandedByDefault: Bool {
        didSet {
            guard !isInitializing else { return }
            if storedThinkingDisplayMode != .hidden {
                storedThinkingDisplayMode = reasoningExpandedByDefault ? .expanded : .collapsed
            }
            persist()
        }
    }
    /// iOS「自动展开思考」: open while the model is thinking, fold softly once the answer starts.
    var autoExpandThinking: Bool { didSet { persist() } }
    /// Aligned with iOS: default to segmented block delivery so streaming avoids mid-markdown jitter.
    var replyDeliveryMode: DesktopReplyDeliveryMode { didSet { persist() } }
    var automaticallyFollowGeneration: Bool { didSet { persist() } }
    /// Tool calls stay in the conversation data either way; this only hides their cards in the transcript.
    var hidesToolCalls: Bool { didSet { persist() } }
    /// Enables native interactive `task-ui` cards in assistant replies and injects the protocol capability prompt.
    var intelligentUIEnabled: Bool { didSet { persist() } }
    var genUISemanticGenerationEnabled: Bool { didSet { persist() } }
    var genUIToolDirectBindingEnabled: Bool { didSet { persist() } }
    var genUILiveWidgetsEnabled: Bool { didSet { persist() } }
    /// Transiently prepends `<current_time>...</current_time>` to the current turn's user message at request time (default on).
    var injectCurrentTimePerTurn: Bool { didSet { persist() } }
    var sendShortcut: DesktopSendShortcut { didSet { persist() } }
    /// 长程工具任务的轮数上限；默认值足够跑满一小时以上的多步任务，可在设置里下调或再调高。
    private var storedAgentToolRoundLimit: Int
    var agentToolRoundLimit: Int {
        get { storedAgentToolRoundLimit }
        set {
            let value = DesktopAgentRunLimits.clampedRounds(newValue)
            guard storedAgentToolRoundLimit != value else { return }
            storedAgentToolRoundLimit = value
            persist()
        }
    }
    /// 单次工具任务的实际运行时长上限（分钟）；到点就停，不靠轮数估算。
    private var storedAgentRunMinutes: Int
    var agentRunMinutes: Int {
        get { storedAgentRunMinutes }
        set {
            let value = DesktopAgentRunLimits.clampedMinutes(newValue)
            guard storedAgentRunMinutes != value else { return }
            storedAgentRunMinutes = value
            persist()
        }
    }
    /// 单次模型请求无任何响应（含思考）触发自动重试的等待秒数（默认 90 秒，可调，无硬上限）。
    private var storedModelNoResponseRetrySeconds: Double
    var modelNoResponseRetrySeconds: Double {
        get { storedModelNoResponseRetrySeconds }
        set {
            let value = DesktopAgentRunLimits.validModelNoResponseRetrySeconds(newValue)
            guard storedModelNoResponseRetrySeconds != value else { return }
            storedModelNoResponseRetrySeconds = value
            persist()
        }
    }
    /// 单次模型请求无响应时的自动重试次数（默认 2 次，可调，0 表示关闭自动重试；用完后继续等待）。
    private var storedModelNoResponseRetryCount: Int
    var modelNoResponseRetryCount: Int {
        get { storedModelNoResponseRetryCount }
        set {
            let value = DesktopAgentRunLimits.validModelNoResponseRetryCount(newValue)
            guard storedModelNoResponseRetryCount != value else { return }
            storedModelNoResponseRetryCount = value
            persist()
        }
    }
    var modelNoResponseRetryPolicy: DesktopModelNoResponseRetryPolicy {
        DesktopModelNoResponseRetryPolicy(
            timeoutSeconds: modelNoResponseRetrySeconds,
            maxRetries: modelNoResponseRetryCount
        )
    }
    /// 需要动工具的任务从第几步起自动转后台（默认 2；0 表示关闭自动转后台，无硬上限）。
    private var storedBackgroundAutoDetachToolStep: Int
    var backgroundAutoDetachToolStep: Int {
        get { storedBackgroundAutoDetachToolStep }
        set {
            let value = DesktopAgentRunLimits.validAutoDetachToolStep(newValue)
            guard storedBackgroundAutoDetachToolStep != value else { return }
            storedBackgroundAutoDetachToolStep = value
            persist()
        }
    }
    /// 无人值守「代我审批」审批模型调用超时（秒，默认 60 秒，可调，无硬上限）。
    private var storedDelegatedApprovalTimeoutSeconds: Double
    var delegatedApprovalTimeoutSeconds: Double {
        get { storedDelegatedApprovalTimeoutSeconds }
        set {
            let value = newValue.isFinite && newValue > 0 ? newValue : DesktopDelegatedApprover.defaultReviewTimeoutSeconds
            guard storedDelegatedApprovalTimeoutSeconds != value else { return }
            storedDelegatedApprovalTimeoutSeconds = value
            persist()
        }
    }
    /// 无人值守「代我审批」本地审计记录保留天数（默认 90 天，可调，无硬上限）。
    private var storedDelegatedApprovalRetentionDays: Int
    var delegatedApprovalRetentionDays: Int {
        get { storedDelegatedApprovalRetentionDays }
        set {
            let value = max(1, newValue)
            guard storedDelegatedApprovalRetentionDays != value else { return }
            storedDelegatedApprovalRetentionDays = value
            persist()
        }
    }
    var notificationsEnabled: Bool { didSet { persist() } }
    var speechVoiceIdentifier: String { didSet { persist() } }
    private var storedSpeechRate: Double
    var speechRate: Double {
        get { storedSpeechRate }
        set {
            let value = newValue.isFinite ? min(0.6, max(0.2, newValue)) : 0.5
            guard storedSpeechRate != value else { return }
            storedSpeechRate = value
            persist()
        }
    }
    private var storedVoiceSettings: DesktopVoiceSettings
    var voiceSettings: DesktopVoiceSettings {
        get { storedVoiceSettings }
        set {
            var updated = newValue
            // Whisper edits take effect immediately, including during an active call.
            if updated.cloudAsrBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                != storedVoiceSettings.cloudAsrBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines) {
                updated.cloudAsrApiKeyRef = nil
            }
            storedVoiceSettings = updated
            persistVoiceSettings()
        }
    }
    var voiceCredentialRevision = 0
    private var auxiliaryThinking: [String: String]
    var automaticSpeech = false { didSet { if !isInitializing { persist() } } }
    var speakerPrivacy = true { didSet { if !isInitializing { persist() } } }
    private(set) var auxiliaryModelIDs: [String: UUID]
    private(set) var settingsRecoveryMessage: String?
    private(set) var hasSettingsRecoveryCopy: Bool
    let macDecision: DesktopMacUIDecision
    let residentBudget: ResidentMemoryBudget
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored private let credentials: any DesktopCredentialStore
    @ObservationIgnored let voiceSecrets: any DesktopVoiceSecretStore
    @ObservationIgnored let loadCodexTokens: (String) -> IOSCodexAuthTokens?
    @ObservationIgnored let loadSIWCCredentials: (String) -> DesktopSIWCCredentials?
    /// True iff `desktop.settings.v1` already existed in `defaults` before this launch initialized.
    /// Used by `DesktopAgentTasks` to distinguish fresh installs from existing users (Q1).
    @ObservationIgnored let hadPersistedSettingsOnLaunch: Bool
    @ObservationIgnored private var isInitializing = true

    private struct Record: Codable {
        var providers: [DesktopProviderConfiguration]
        var selectedProviderID: UUID?
        var systemPrompt: String
        var appearance: String
        var auxiliaryThinking: [String: String]?
        var automaticSpeech: Bool?
        var speakerPrivacy: Bool?
        var auxiliaryModelIDs: [String: UUID]?
        var messageFontFamily: DesktopMessageFontFamily?
        var messageFontSize: Double?
        var assistantName: String?
        var userNickname: String?
        var reasoningExpandedByDefault: Bool?
        var autoExpandThinking: Bool?
        var thinkingDisplayMode: DesktopThinkingDisplayMode?
        var replyDeliveryMode: DesktopReplyDeliveryMode?
        var automaticallyFollowGeneration: Bool?
        var hidesToolCalls: Bool?
        var intelligentUIEnabled: Bool?
        var genUISemanticGenerationEnabled: Bool?
        var genUIToolDirectBindingEnabled: Bool?
        var genUILiveWidgetsEnabled: Bool?
        var injectCurrentTimePerTurn: Bool?
        var sendShortcut: DesktopSendShortcut?
        var notificationsEnabled: Bool?
        var speechVoiceIdentifier: String?
        var speechRate: Double?
        var agentToolRoundLimit: Int?
        var agentRunMinutes: Int?
        var modelNoResponseRetrySeconds: Double?
        var modelNoResponseRetryCount: Int?
        var backgroundAutoDetachToolStep: Int?
        var delegatedApprovalTimeoutSeconds: Double?
        var delegatedApprovalRetentionDays: Int?
    }

    init(
        defaults: UserDefaults = .standard,
        credentials: any DesktopCredentialStore = DesktopKeychain(),
        voiceSecrets: any DesktopVoiceSecretStore = DesktopKeychainVoiceSecretStore(),
        loadCodexTokens: @escaping (String) -> IOSCodexAuthTokens? = { IOSCodexAuthStore.load(providerId: $0) },
        loadSIWCCredentials: @escaping (String) -> DesktopSIWCCredentials? = { DesktopSIWCAuthStore.load(providerId: $0) }
    ) {
        self.defaults = defaults
        residentBudget = ResidentMemoryBudget(defaults: defaults)
        macDecision = DesktopMacUIDecision(defaults: defaults)
        self.credentials = credentials
        self.voiceSecrets = voiceSecrets
        self.loadCodexTokens = loadCodexTokens
        self.loadSIWCCredentials = loadSIWCCredentials
        let persistedData = defaults.data(forKey: Self.persistedSettingsKey)
        hadPersistedSettingsOnLaunch = persistedData != nil
        hasSettingsRecoveryCopy = defaults.data(forKey: Self.recoverySettingsKey) != nil
        let record = persistedData.flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
        if let persistedData, record == nil {
            defaults.set(persistedData, forKey: Self.recoverySettingsKey)
            hasSettingsRecoveryCopy = true
            settingsRecoveryMessage = "设置文件无法读取，已保留恢复副本。当前使用默认设置；保存新设置后即可继续使用。"
        } else {
            settingsRecoveryMessage = nil
        }
        let initial = DesktopProviderConfiguration(name: "OpenAI", kind: .openAI,
            baseURL: "https://api.openai.com/v1", modelID: "")
        let loadedProviders = record?.providers ?? [initial]
        providers = loadedProviders
        selectedProviderID = record?.selectedProviderID ?? loadedProviders.first?.id
        systemPrompt = record?.systemPrompt ?? ""
        appearance = record?.appearance ?? "system"
        messageFontFamily = record?.messageFontFamily ?? .system
        storedMessageFontSize = min(22, max(12, record?.messageFontSize ?? 14))
        assistantName = record?.assistantName ?? "Amber"
        userNickname = record?.userNickname ?? "你"
        let loadedReasoningExpanded = record?.reasoningExpandedByDefault ?? false
        reasoningExpandedByDefault = loadedReasoningExpanded
        storedThinkingDisplayMode = record?.thinkingDisplayMode ?? (loadedReasoningExpanded ? .expanded : .collapsed)
        autoExpandThinking = record?.autoExpandThinking ?? true
        replyDeliveryMode = record?.replyDeliveryMode ?? .default
        automaticallyFollowGeneration = record?.automaticallyFollowGeneration ?? true
        hidesToolCalls = record?.hidesToolCalls ?? false
        intelligentUIEnabled = record?.intelligentUIEnabled ?? true
        genUISemanticGenerationEnabled = record?.genUISemanticGenerationEnabled ?? true
        genUIToolDirectBindingEnabled = record?.genUIToolDirectBindingEnabled ?? true
        genUILiveWidgetsEnabled = record?.genUILiveWidgetsEnabled ?? true
        injectCurrentTimePerTurn = record?.injectCurrentTimePerTurn ?? true
        sendShortcut = record?.sendShortcut ?? .returnKey
        storedAgentToolRoundLimit = DesktopAgentRunLimits.clampedRounds(record?.agentToolRoundLimit ?? DesktopAgentRunLimits.defaultRounds)
        storedAgentRunMinutes = DesktopAgentRunLimits.clampedMinutes(record?.agentRunMinutes ?? DesktopAgentRunLimits.defaultMinutes)
        storedModelNoResponseRetrySeconds = DesktopAgentRunLimits.validModelNoResponseRetrySeconds(record?.modelNoResponseRetrySeconds)
        storedModelNoResponseRetryCount = DesktopAgentRunLimits.validModelNoResponseRetryCount(record?.modelNoResponseRetryCount)
        storedBackgroundAutoDetachToolStep = DesktopAgentRunLimits.validAutoDetachToolStep(record?.backgroundAutoDetachToolStep)
        let savedTimeout = record?.delegatedApprovalTimeoutSeconds
        storedDelegatedApprovalTimeoutSeconds = (savedTimeout?.isFinite == true && (savedTimeout ?? 0) > 0)
            ? savedTimeout! : DesktopDelegatedApprover.defaultReviewTimeoutSeconds
        storedDelegatedApprovalRetentionDays = max(1, record?.delegatedApprovalRetentionDays ?? DesktopDelegatedApprover.defaultAuditRetentionDays)
        notificationsEnabled = record?.notificationsEnabled ?? false
        speechVoiceIdentifier = record?.speechVoiceIdentifier ?? ""
        storedSpeechRate = min(0.6, max(0.2, record?.speechRate ?? 0.5))
        if let voiceData = defaults.data(forKey: Self.voiceSettingsDefaultsKey),
           let decodedVoice = try? JSONDecoder().decode(DesktopVoiceSettings.self, from: voiceData) {
            storedVoiceSettings = decodedVoice
        } else {
            storedVoiceSettings = DesktopVoiceSettings()
        }
        auxiliaryThinking = record?.auxiliaryThinking ?? [:]
        automaticSpeech = record?.automaticSpeech ?? false
        speakerPrivacy = record?.speakerPrivacy ?? true
        auxiliaryModelIDs = record?.auxiliaryModelIDs ?? [:]
        macDecision.bailianWorkspaceHost = { [weak self] in self?.decisionWorkspaceHost() }
        repairSelection()
        removeUnavailableAuxiliaryModels()
        isInitializing = false
        // Also commits the one-time legacy single-model -> stable model UUID migration.
        if record != nil || persistedData == nil { persist() }
    }

    func unreadableSettingsRecoveryData() -> Data? {
        defaults.data(forKey: Self.recoverySettingsKey)
    }

    var selectedProvider: DesktopProviderConfiguration? {
        providers.first { $0.id == selectedProviderID }
    }

    var selectedModelID: UUID? {
        guard let model = selectedProvider?.selectedModel,
              !model.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return model.id
    }

    var selectedModelSupportedReasoningLevels: [DesktopReasoningLevel] {
        guard let provider = selectedProvider, let model = provider.selectedModel else { return [] }
        return DesktopThinkingPolicy.supportedLevels(for: model, provider: provider)
    }

    var selectedModelReasoning: DesktopReasoningLevel {
        guard let provider = selectedProvider, let model = provider.selectedModel else { return .off }
        let supported = DesktopThinkingPolicy.supportedLevels(for: model, provider: provider)
        return DesktopThinkingPolicy.coercedLevel(model.reasoning, supported: supported, modelID: model.modelID)
    }

    func setSelectedModelReasoning(_ level: DesktopReasoningLevel) {
        guard let providerID = selectedProviderID,
              let providerIndex = providers.firstIndex(where: { $0.id == providerID }),
              let model = providers[providerIndex].selectedModel,
              let modelIndex = providers[providerIndex].models.firstIndex(where: { $0.id == model.id }) else { return }
        let supported = DesktopThinkingPolicy.supportedLevels(for: model, provider: providers[providerIndex])
        let coerced = DesktopThinkingPolicy.coercedLevel(level, supported: supported, modelID: model.modelID)
        guard providers[providerIndex].models[modelIndex].reasoning != coerced else { return }
        providers[providerIndex].models[modelIndex].reasoning = coerced
        persist()
    }
    var assistantDisplayName: String {
        let name = assistantName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Amber" : name
    }
    var userDisplayName: String {
        let name = userNickname.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "你" : name
    }

    var modelSelections: [DesktopModelSelection] { modelSelections(including: nil) }

    func modelSelections(including currentID: UUID?, type: DesktopModelType = .chat, requiringTools: Bool = false) -> [DesktopModelSelection] {
        providers.flatMap { provider in
            let enabled = provider.models.filter {
                $0.enabled && ($0.id == currentID || (!$0.hidden && $0.effectiveModelType == type))
                    && (!requiringTools || $0.supportsToolCall != false)
                    && !$0.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            let ordered = enabled.filter(\.isCustomRoutingGroup)
                + enabled.filter { $0.isRoutingGroup && !$0.isCustomRoutingGroup }
                + enabled.filter { !$0.isRoutingGroup }
            return ordered.map { model in
                DesktopModelSelection(id: model.id, providerID: provider.id, providerName: provider.name,
                    modelName: model.displayName, modelID: model.modelID, isRoutingGroup: model.isRoutingGroup)
            }
        }
    }

    func selectModel(_ id: UUID) {
        guard let index = providers.firstIndex(where: { $0.models.contains(where: { $0.id == id && $0.enabled && $0.effectiveModelType == .chat }) }) else { return }
        providers[index].selectedModelID = id
        if selectedProviderID != providers[index].id { selectedProviderID = providers[index].id }
        else { persist() }
    }

    func configuration(forModelID id: UUID) -> DesktopProviderConfiguration? {
        guard var provider = providers.first(where: { $0.models.contains(where: { $0.id == id && $0.enabled }) }) else { return nil }
        provider.selectedModelID = id
        return provider
    }

    func configuration(for task: DesktopAuxiliaryModelTask, chat: DesktopProviderConfiguration? = nil) -> DesktopProviderConfiguration? {
        // P1-9: Distinguish "follow run model" (nil) from "explicitly selected approvalReview model disabled/deleted" (non-nil ID that no longer resolves).
        if task == .approvalReview, auxiliaryModelIDs[task.rawValue] != nil, configuredAuxiliaryModel(for: task) == nil {
            return nil
        }
        let auxiliary = configuredAuxiliaryModel(for: task)
        let fallback = chat ?? selectedProvider
        guard var provider = auxiliary ?? fallback else { return nil }
        let level = requestedAuxiliaryLevel(for: task)
        if (task == .automation || task == .approvalReview), auxiliary == nil, level == nil { return provider }
        let levels = thinkingLevels(for: task, auxiliary: auxiliary, fallback: fallback)
        if !levels.isEmpty, let id = provider.selectedModel?.id,
           let index = provider.models.firstIndex(where: { $0.id == id }) {
            provider.models[index].reasoning = DesktopThinkingPolicy.coercedLevel(
                level ?? selectedModelReasoning, supported: levels, modelID: provider.models[index].modelID, auxiliary: true)
        }
        return provider
    }

    func thinkingLevels(for task: DesktopAuxiliaryModelTask) -> [DesktopReasoningLevel] {
        thinkingLevels(for: task, auxiliary: configuredAuxiliaryModel(for: task), fallback: selectedProvider)
    }

    func thinkingLevels(for task: DesktopAuxiliaryModelTask, auxiliary: DesktopProviderConfiguration?,
                        fallback: DesktopProviderConfiguration?) -> [DesktopReasoningLevel] {
        guard task == .voice || task == .compaction || task == .vision || task == .automation || task == .approvalReview else { return [] }
        let provider = auxiliary ?? (task == .vision ? nil : fallback)
        let levels = DesktopThinkingPolicy.supportedLevels(for: provider?.selectedModel, provider: provider)
        return levels.contains(where: \.isEnabled) ? levels : []
    }

    // nil follows the chat model. Keep that choice distinct from the model's own automatic effort.
    func requestedAuxiliaryLevel(for task: DesktopAuxiliaryModelTask) -> DesktopReasoningLevel? {
        let raw = auxiliaryThinking[task.rawValue] ?? (task == .voice || task == .automation || task == .approvalReview ? "chat" : "off")
        return DesktopReasoningLevel(rawValue: raw)
    }

    func auxiliaryLevel(for task: DesktopAuxiliaryModelTask) -> DesktopReasoningLevel? {
        guard let level = requestedAuxiliaryLevel(for: task) else { return nil }
        let modelID = (configuredAuxiliaryModel(for: task) ?? selectedProvider)?.selectedModel?.modelID
        return DesktopThinkingPolicy.coercedLevel(level, supported: thinkingLevels(for: task), modelID: modelID, auxiliary: true)
    }

    func setAuxiliaryLevel(_ level: DesktopReasoningLevel?, for task: DesktopAuxiliaryModelTask) {
        auxiliaryThinking[task.rawValue] = level?.rawValue ?? "chat"
        persist()
    }

    func configuredAuxiliaryModel(for task: DesktopAuxiliaryModelTask) -> DesktopProviderConfiguration? {
        auxiliaryModelIDs[task.rawValue].flatMap(configuration(forModelID:))
    }

    func setAuxiliaryModel(_ id: UUID?, for task: DesktopAuxiliaryModelTask) {
        guard id == nil || id.flatMap(configuration(forModelID:)) != nil else { return }
        // Clearing a dedicated automation model also clears its old effort. A combined patch
        // applies the new automationThinking after selecting the model.
        if (task == .automation || task == .approvalReview), id == nil, auxiliaryModelIDs[task.rawValue] != nil {
            auxiliaryThinking[task.rawValue] = nil
        }
        auxiliaryModelIDs[task.rawValue] = id
        persist()
    }

    func apiKey(for id: UUID) throws -> String { try credentials.load(id: id) }

    /// Live credential loader safe to execute inside a detached task off MainActor.
    /// Reads fresh from the underlying store on every call (never caches across requests).
    func makeLiveAPIKeyLoader(for id: UUID) -> @Sendable () throws -> String {
        let box = UncheckedDesktopCredentialBox(store: credentials)
        return { try box.store.load(id: id) }
    }

    func loadAPIKeyOffMain(for id: UUID) async throws -> String {
        let loader = makeLiveAPIKeyLoader(for: id)
        return try await Task.detached(priority: .userInitiated) { try loader() }.value
    }

    // A random generation, never the key or a fingerprint of it.
    func credentialGeneration(for id: UUID) -> String {
        defaults.string(forKey: "desktop.provider.credentialGeneration." + id.uuidString) ?? ""
    }

    private func rotateCredentialGeneration(_ id: UUID) {
        defaults.set(UUID().uuidString, forKey: "desktop.provider.credentialGeneration." + id.uuidString)
    }

    func saveProvider(_ config: DesktopProviderConfiguration, apiKey: String,
                      editing original: DesktopProviderConfiguration? = nil) throws {
        var value = try validatedProvider(config)
        if value.usesMagpie { _ = try DesktopMagpieRoutes(value, key: apiKey) }
        // A settings window can outlive several model switches in the composer.
        if let original, original.id == value.id, original.selectedModelID == value.selectedModelID,
           let current = providers.first(where: { $0.id == value.id })?.selectedModelID,
           value.models.contains(where: { $0.id == current && $0.enabled }) {
            value.selectedModelID = current
        }
        value.repairChatSelection()
        let otherIDs = providers.filter { $0.id != value.id }.flatMap { $0.models.map(\.id) }
        guard Set(otherIDs).isDisjoint(with: value.models.map(\.id)) else {
            throw DesktopRuntimeError.message("模型标识重复，请重新添加该模型。")
        }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let changed = providers.contains { $0.id == value.id } && (try? credentials.load(id: value.id)) != key
        try credentials.save(key, id: value.id)
        if changed { rotateCredentialGeneration(value.id) }
        if let index = providers.firstIndex(where: { $0.id == value.id }) { providers[index] = value }
        else { providers.append(value) }
        repairSelection()
        removeUnavailableAuxiliaryModels()
        persist()
    }

    // Imported settings never overwrite an existing provider or touch Keychain.
    @discardableResult func importProviderCopies(_ configs: [DesktopProviderConfiguration]) throws -> [UUID] {
        let copies = try configs.map { config in
            let source = try validatedProvider(config)
            var copy = source
            copy.id = UUID()
            var modelIDs: [UUID: UUID] = [:]
            copy.models = source.models.map { model in
                var value = model
                value.id = UUID(); modelIDs[model.id] = value.id
                return value
            }
            copy.selectedModelID = source.selectedModelID.flatMap { modelIDs[$0] }
            copy.repairChatSelection()
            return try validatedProvider(copy)
        }
        guard !copies.isEmpty else { return [] }
        providers += copies
        repairSelection()
        persist()
        return copies.map(\.id)
    }

    func removeImportedProviders(_ ids: [UUID]) {
        let removed = Set(ids)
        guard providers.contains(where: { removed.contains($0.id) }) else { return }
        providers.removeAll { removed.contains($0.id) }
        repairSelection()
        removeUnavailableAuxiliaryModels()
        persist()
    }

    private func validatedProvider(_ config: DesktopProviderConfiguration) throws -> DesktopProviderConfiguration {
        var value = config
        value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.baseURL = value.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.baseURL.hasSuffix("/") { value.baseURL.removeLast() }
        guard !value.name.isEmpty else { throw DesktopRuntimeError.message("请填写服务商名称。") }
        if value.usesMagpie { value = try DesktopMagpieRoutes.normalized(value) }
        guard !value.models.isEmpty || value.usesMagpie || !(value.authMode == .apiKey || value.authMode.isPlan) else { throw DesktopRuntimeError.message("请至少添加一个模型。") }
        value.models = try value.models.map { try $0.validated(for: value.kind) }
        guard Set(value.models.map(\.id)).count == value.models.count else {
            throw DesktopRuntimeError.message("模型标识重复，请重新添加该模型。")
        }
        if value.authMode == .codexOAuth, value.kind != .responses {
            throw DesktopRuntimeError.message("Codex 登录须使用 Responses 协议。")
        }
        if value.authMode == .chatgptSiwc {
            guard value.kind == .responses else {
                throw DesktopRuntimeError.message("ChatGPT 套餐登录须使用 Responses 协议。")
            }
            value.baseURL = DesktopChatGPTSIWCConstants.apiBaseURL
        }
        if value.authMode == .grokOAuth, value.kind != .openAI {
            throw DesktopRuntimeError.message("Grok 登录须使用 OpenAI 兼容协议。")
        }
        if value.authMode.isPlan {
            guard value.kind == .openAI else { throw DesktopRuntimeError.message("编程套餐须使用 OpenAI 兼容协议。") }
            if let base = value.authMode.planBaseURL { value.baseURL = base }
        }
        if value.authMode == .antigravityOAuth, value.kind != .gemini {
            throw DesktopRuntimeError.message("Antigravity 登录须使用 Gemini 协议。")
        }
        if !value.usesMagpie { try Self.validateEndpoint(value.baseURL) }
        return value
    }

    func deleteProvider(_ id: UUID) throws {
        try credentials.delete(id: id)
        rotateCredentialGeneration(id)
        providers.removeAll { $0.id == id }
        if selectedProviderID == id { selectedProviderID = providers.first?.id }
        repairSelection()
        removeUnavailableAuxiliaryModels()
        persist()
    }

    static func validateEndpoint(_ value: String) throws {
        guard let url = URLComponents(string: value), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.scheme == "https" || (url.scheme == "http" && (isLoopback(host) || isPrivateLANHost(host))) else {
            throw DesktopRuntimeError.message("请使用 HTTPS API 地址；本机或局域网服务可使用 HTTP 回环或内网地址。地址中不能包含密钥、查询参数或片段。")
        }
    }

    nonisolated static func isLoopbackEndpoint(_ value: String) -> Bool {
        guard let url = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host, !host.isEmpty else { return false }
        return isLoopback(host.lowercased())
    }

    nonisolated private static func isLoopback(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "localhost" || lower == "127.0.0.1" || lower == "[::1]" || lower == "::1"
    }

    private static func isPrivateLANHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower.hasSuffix(".local") { return true }
        let parts = lower.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return false }
        switch (parts[0], parts[1]) {
        case (10, _): return true
        case (172, 16...31): return true
        case (192, 168): return true
        case (100, 64...127): return true
        default: return false
        }
    }

    private func persistVoiceSettings() {
        if let data = try? JSONEncoder().encode(voiceSettings) {
            defaults.set(data, forKey: Self.voiceSettingsDefaultsKey)
        }
    }

    private func persist() {
        let record = Record(providers: providers, selectedProviderID: selectedProviderID,
            systemPrompt: systemPrompt, appearance: appearance,
            auxiliaryThinking: auxiliaryThinking, automaticSpeech: automaticSpeech, speakerPrivacy: speakerPrivacy,
            auxiliaryModelIDs: auxiliaryModelIDs,
            messageFontFamily: messageFontFamily, messageFontSize: messageFontSize,
            assistantName: assistantName, userNickname: userNickname,
            reasoningExpandedByDefault: reasoningExpandedByDefault, autoExpandThinking: autoExpandThinking,
            thinkingDisplayMode: storedThinkingDisplayMode,
            replyDeliveryMode: replyDeliveryMode,
            automaticallyFollowGeneration: automaticallyFollowGeneration, hidesToolCalls: hidesToolCalls,
            intelligentUIEnabled: intelligentUIEnabled,
            genUISemanticGenerationEnabled: genUISemanticGenerationEnabled,
            genUIToolDirectBindingEnabled: genUIToolDirectBindingEnabled,
            genUILiveWidgetsEnabled: genUILiveWidgetsEnabled,
            injectCurrentTimePerTurn: injectCurrentTimePerTurn,
            sendShortcut: sendShortcut, notificationsEnabled: notificationsEnabled,
            speechVoiceIdentifier: speechVoiceIdentifier, speechRate: speechRate,
            agentToolRoundLimit: agentToolRoundLimit, agentRunMinutes: agentRunMinutes,
            modelNoResponseRetrySeconds: modelNoResponseRetrySeconds,
            modelNoResponseRetryCount: modelNoResponseRetryCount,
            backgroundAutoDetachToolStep: backgroundAutoDetachToolStep,
            delegatedApprovalTimeoutSeconds: delegatedApprovalTimeoutSeconds,
            delegatedApprovalRetentionDays: delegatedApprovalRetentionDays)
        if let data = try? JSONEncoder().encode(record) {
            defaults.set(data, forKey: Self.persistedSettingsKey)
            settingsRecoveryMessage = nil
        }
    }

    private func repairSelection() {
        for index in providers.indices { providers[index].selectedModelID = providers[index].selectedModel?.id }
        let configured = providers.filter { provider in
            provider.selectedModel.map { !$0.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        }
        if !configured.contains(where: { $0.id == selectedProviderID }), let first = configured.first {
            selectedProviderID = first.id
            return
        }
        if !providers.contains(where: { $0.id == selectedProviderID && $0.selectedModel != nil }) {
            selectedProviderID = providers.first(where: { $0.selectedModel != nil })?.id
        }
    }

    private func removeUnavailableAuxiliaryModels() {
        // Visibility only affects new choices. Keep explicit task assignments.
        let available = Set(providers.flatMap(\.models).filter {
            $0.enabled && !$0.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.map(\.id))
        if let id = auxiliaryModelIDs[DesktopAuxiliaryModelTask.automation.rawValue], !available.contains(id) {
            auxiliaryThinking[DesktopAuxiliaryModelTask.automation.rawValue] = nil
        }
        // P1-9: Preserve unavailable explicit `approvalReview` ID so unattended runs escalate to human instead of silently switching providers.
        auxiliaryModelIDs = auxiliaryModelIDs.filter { key, value in
            key == DesktopAuxiliaryModelTask.approvalReview.rawValue || available.contains(value)
        }
    }
}

// MARK: - app_config. Typed bindings share the exact objects edited by Settings.

@MainActor struct DesktopConfigFields {
    typealias Write = @MainActor () throws -> Void
    enum WriteError: Error { case requiresUserAction }
    var values: [String: Any] = [:]
    var writers: [String: @MainActor (Any) throws -> Write] = [:]

    mutating func bind<T: Codable & Sendable>(_ key: String, _ current: T, valid: @escaping @MainActor (T) -> Bool = { _ in true },
                                   write: @escaping @MainActor (T) throws -> Void) {
        // Retain the validation predicate until the entire submitted patch has been validated.
        guard let data = try? JSONEncoder().encode(current),
              let json = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else { return }
        values[key] = json
        writers[key] = { raw in
            let bytes = try JSONSerialization.data(withJSONObject: raw, options: .fragmentsAllowed)
            let parsed = try JSONDecoder().decode(T.self, from: bytes)
            guard valid(parsed) else { throw DesktopRuntimeError.message("设置值无效") }
            return { try write(parsed) }
        }
    }

    mutating func bind<Owner: AnyObject, T: Codable & Sendable>(_ key: String, _ owner: Owner,
            _ path: ReferenceWritableKeyPath<Owner, T>, valid: @escaping @MainActor (T) -> Bool = { _ in true }) {
        bind(key, owner[keyPath: path], valid: valid) { owner[keyPath: path] = $0 }
    }
}

@MainActor extension DesktopWorkspace {
    private static let configDomains = ["settings", "models", "providers", "jev", "search", "memory", "voice_tts",
        "sync", "proactive", "notifications", "execution", "permissions", "extensions", "persona_bots", "cloud"]

    func manageAppConfig(domain: String, action: String, arguments: [String: Any],
                         approval: (runID: UUID, callID: String)? = nil) async throws -> [String: Any] {
        if action == "list_domains" { return ["ok": true, "domains": Self.configDomains] }
        let failure: (String) -> [String: Any] = { ["ok": false, "status": $0] }
        guard Self.configDomains.contains(domain), ["get", "set", "upsert", "delete"].contains(action)
        else { return failure("unsupported") }
        let id = arguments["id"] as? String
        let key = arguments["key"] as? String
        if domain == "extensions" {
            guard (arguments["id"] == nil || id != nil), (arguments["key"] == nil || key != nil),
                  arguments.keys.allSatisfy({ ["domain", "action", "id", "key", "value", "values"].contains($0) })
            else { return failure("invalid_request") }
        }
        if domain == "proactive", let cloud = cloudSelf, cloud.connection != nil, cloud.proactiveSummary == nil {
            await cloud.refreshProactiveSummary()
        }
        let current = appConfigFields(domain, id: id)
        if action == "get" {
            guard !current.values.isEmpty else { return failure("unsupported") }
            let writable = current.values["writable"] as? [String] ?? current.writers.keys.sorted()
            if let key {
                guard let value = current.values[key] else { return failure("unsupported") }
                return ["ok": true, "domain": domain, "key": key, "value": value, "writable": writable.contains(key)]
            }
            return ["ok": true, "domain": domain, "values": current.values, "writable": writable]
        }
        var patch: [String: Any] = [:]
        if let key, let value = arguments["value"], arguments["values"] == nil {
            patch[key] = value
        } else if let dictionary = arguments["values"] as? [String: Any], key == nil, arguments["value"] == nil {
            patch = dictionary
        } else if action != "delete" { return failure("invalid_request") }
        guard !patch.isEmpty || action == "delete" else { return failure("invalid_request") }
        if domain == "providers" {
            do { return try settings.manageProvider(action: action, id: id, patch: patch) }
            catch { return failure("failed") }
        }
        guard action != "delete" else { return failure("unsupported") }
        if domain == "extensions", id == nil || current.values["transport"] as? String == "stdio" {
            return try await mcp.manageStdio(action: action, id: id, patch: patch)
        }
        if domain == "memory", let error = settings.residentBudget.validateAgentPatch(&patch) { return error }
        if domain == "jev" {
            guard patch.keys.allSatisfy({ ["apiStyle", "endpoint"].contains($0) }) else { return failure("unsupported") }
            let decision = settings.macDecision
            guard let name = (patch["apiStyle"] ?? decision.provider.rawValue) as? String,
                  let style = IOSJevAPIStyle(rawValue: name) else { return failure("invalid_value") }
            if let raw = patch["endpoint"] {
                guard let address = raw as? String else { return failure("invalid_value") }
                if let approval {
                    try agentTasks.consumeEndpointApproval(runID: approval.runID, callID: approval.callID,
                                                           target: decision.endpointTarget(address, for: style))
                }
                do { try decision.setEndpoint(address, for: style) }
                catch { return failure("invalid_value") }
            }
            if style != decision.provider { decision.provider = style }
            // The effective address differs from a bare domain or reset string.
            return ["ok": true, "status": "ok", "domain": domain, "before": current.values,
                    "after": appConfigFields(domain, id: id).values, "effective": "immediate"]
        }
        if domain == "permissions", patch.keys.contains(where: Self.systemPermissionFields.contains) {
            return failure("requires_user_action")
        }
        if patch["theme"] != nil && patch["appearance"] != nil { return failure("invalid_request") }
        // Validate the complete patch against the requested selection before mutating either slot.
        let target = domain == "models" ? appConfigFields(domain, id: id, modelPatch: patch) : current
        guard patch.keys.allSatisfy({ target.writers[$0] != nil }) else { return failure("unsupported") }
        if domain == "voice_tts", let raw = patch["dashScopeVoice"] {
            guard let updated = DashScopeRealtimeWire.applying(raw, to: settings.voiceSettings.dashScopeVoice)
            else { return failure("invalid_value") }
            patch["dashScopeVoice"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(updated))
        }
        let before = current.values.filter { patch[$0.key] != nil }
        let writes: [DesktopConfigFields.Write]
        // Resolve the system login item before applying other preferences in a mixed patch.
        var keys = patch.keys.sorted { lhs, rhs in
            if lhs.hasSuffix("Thinking") == rhs.hasSuffix("Thinking") { return lhs < rhs }
            return !lhs.hasSuffix("Thinking")
        }
        if let index = keys.firstIndex(of: "macUIProvider") {
            keys.remove(at: index)
            keys.insert("macUIProvider", at: 0)
        }
        if let index = keys.firstIndex(of: "launchAtLogin") {
            keys.remove(at: index)
            keys.insert("launchAtLogin", at: 0)
        }
        do { writes = try keys.map { try target.writers[$0]!(patch[$0]!) } }
        catch { return failure("invalid_value") }
        if domain == "notifications", patch["enabled"] as? Bool == true, !(await notifications.hasAuthorization()) {
            return failure("requires_user_action")
        }
        do {
            switch domain {
            case "search": try searchSettings.applyAgentPatch(patch)
            case "persona_bots":
                if !NSDictionary(dictionary: before).isEqual(to: patch) {
                    _ = try agentSoul.update(displayName: patch["displayName"] as? String, tagline: patch["tagline"] as? String,
                        userAddressing: patch["userAddressing"] as? String, source: "macos_agent")
                }
            case "proactive":
                guard let cloud = cloudSelf, !cloud.isUpdatingHeartbeat, cloud.client != nil else { return failure("unavailable") }
                await cloud.updateHeartbeat(intervalMinutes: patch["heartbeatIntervalMinutes"] as? Int,
                    maxDigsPerDay: patch["heartbeatMaxDigsPerDay"] as? Int,
                    maxTokensPerDay: patch["heartbeatMaxTokensPerDay"] as? Int,
                    maxDeliveriesPerDay: patch["heartbeatMaxDeliveriesPerDay"] as? Int,
                    autoReactionsEnabled: patch["autoReactionsEnabled"] as? Bool,
                    quietHoursStart: patch["quietHoursStart"] as? String, quietHoursEnd: patch["quietHoursEnd"] as? String,
                    pulseTime: patch["pulseTime"] as? String)
                guard cloud.heartbeatError == nil else { return failure("failed") }
            default: for apply in writes { try apply() }
            }
        } catch DesktopConfigFields.WriteError.requiresUserAction { return failure("requires_user_action") }
        catch { return failure("failed") }
        let after = appConfigFields(domain, id: id).values.filter { patch[$0.key] != nil }
        let effective: String
        if domain == "settings", patch["silentLaunch"] != nil { effective = "next_launch" }
        else if domain == "settings", patch["launchAtLogin"] != nil { effective = "next_login" }
        else if domain == "settings", patch["keepRunningOnClose"] != nil { effective = "next_window_close" }
        else if domain == "voice_tts", patch.keys.contains(where: {
            ["callEngineMode", "callInterruptMode", "showLiveTranscriptInCall", "codexRealtimeVoice", "asrMode", "customVocabulary",
             "geminiLiveModel", "geminiLiveVoice", "dashScopeVoice"].contains($0)
        }) { effective = "next_call" }
        else if ["models", "execution", "persona_bots", "search", "memory", "extensions"].contains(domain) {
            effective = "next_turn"
        } else { effective = "immediate" }
        let matches = NSDictionary(dictionary: after).isEqual(to: patch)
        return ["ok": matches, "status": matches ? "ok" : "readback_mismatch", "domain": domain,
                "before": before, "after": after, "effective": effective]
    }

    private static let systemPermissionFields: Set<String> = ["mailRead", "mailWatch", "calendar", "reminders",
        "screenSnapshot", "screenRecord", "microphone", "accessibility"]

    private func appConfigFields(_ domain: String, id: String?, modelPatch: [String: Any] = [:]) -> DesktopConfigFields {
        let s = settings
        var f = DesktopConfigFields()
        switch domain {
        case "jev":
            f.values = s.macDecision.endpointValues
            f.values["apiStyle"] = s.macDecision.provider.rawValue
            f.values["writable"] = ["apiStyle", "endpoint"]
        case "settings":
            f.bind("macUIMode", s.macDecision, \.mode)
            f.bind("macUIProvider", s.macDecision, \.provider)
            f.bind("macUIModel", s.macDecision, \.model, valid: { DesktopMacUIDecision.validModel($0) })
            f.bind("macUIControls", s.macDecision, \.controls)
            f.bind("macUIScreenshots", s.macDecision, \.screenshots)
            for key in ["theme", "appearance"] {
                f.bind(key, s, \.appearance, valid: { ["system", "light", "dark"].contains($0) })
            }
            f.bind("sendShortcut", s, \.sendShortcut, valid: { s.sendShortcut.choices.contains($0) })
            f.bind("messageFontFamily", s, \.messageFontFamily)
            f.bind("messageFontSize", s, \.messageFontSize, valid: { (12...22).contains($0) })
            f.bind("assistantName", DesktopHistoryRedaction.redact(s.assistantName),
                   valid: { DesktopHistoryRedaction.redact($0) == $0 }) { s.assistantName = $0 }
            f.bind("userNickname", DesktopHistoryRedaction.redact(s.userNickname),
                   valid: { DesktopHistoryRedaction.redact($0) == $0 }) { s.userNickname = $0 }
            f.bind("replyDeliveryMode", s, \.replyDeliveryMode)
            f.bind("thinkingDisplayMode", s, \.thinkingDisplayMode)
            f.bind("autoExpandThinking", s, \.autoExpandThinking)
            f.bind("automaticallyFollowGeneration", s, \.automaticallyFollowGeneration)
            f.bind("hidesToolCalls", s, \.hidesToolCalls)
            f.bind("intelligentUIEnabled", s, \.intelligentUIEnabled)
            f.bind("injectCurrentTimePerTurn", s, \.injectCurrentTimePerTurn)
            if let mode = gatewayControl?.backgroundMode {
                mode.refreshLoginItem()
                f.bind("keepRunningOnClose", mode.keepRunningOnClose) { mode.setKeepsRunning($0) }
                f.bind("silentLaunch", mode.silentLaunch) { mode.setSilentLaunch($0) }
                f.bind("launchAtLogin", mode.launchAtLogin) { enabled in
                    if mode.loginRequiresApproval && enabled { throw DesktopConfigFields.WriteError.requiresUserAction }
                    guard mode.launchAtLogin != enabled || mode.loginRequiresApproval else { return }
                    mode.setLaunchAtLogin(enabled)
                    if mode.loginRequiresApproval { throw DesktopConfigFields.WriteError.requiresUserAction }
                    guard mode.launchAtLogin == enabled else { throw DesktopRuntimeError.message("登录项未更新") }
                }
            }
        case "execution":
            f.bind("agentToolRoundLimit", s, \.agentToolRoundLimit, valid: { (64...8192).contains($0) })
            f.bind("agentRunMinutes", s, \.agentRunMinutes, valid: { (30...720).contains($0) })
            f.bind("modelNoResponseRetrySeconds", s, \.modelNoResponseRetrySeconds, valid: { $0.isFinite && $0 > 0 })
            f.bind("modelNoResponseRetryCount", s, \.modelNoResponseRetryCount, valid: { $0 >= 0 })
            f.bind("backgroundAutoDetachToolStep", s, \.backgroundAutoDetachToolStep, valid: { $0 >= 0 })
            f.bind("delegatedApprovalTimeoutSeconds", s, \.delegatedApprovalTimeoutSeconds, valid: { $0.isFinite && $0 > 0 })
            f.bind("delegatedApprovalRetentionDays", s, \.delegatedApprovalRetentionDays, valid: { $0 >= 1 })
        case "notifications":
            f.bind("enabled", s, \.notificationsEnabled)
        case "voice_tts":
            f.bind("autoReadout", s, \.automaticSpeech)
            f.bind("speakerPrivacy", s, \.speakerPrivacy)
            f.bind("speechRate", s, \.speechRate, valid: { (0.2...0.6).contains($0) })
            f.bind("callEngineMode", s, \.voiceSettings.callEngineMode)
            f.bind("showLiveTranscriptInCall", s, \.voiceSettings.showLiveTranscriptInCall)
            f.bind("callInterruptMode", s, \.voiceSettings.callInterruptMode)
            f.bind("codexRealtimeVoice", s, \.voiceSettings.codexRealtimeVoice)
            f.bind("geminiLiveModel", s.voiceSettings.geminiLiveModel.rawValue,
                   valid: { GeminiLiveModel(rawValue: $0) != nil }) { value in
                if let model = GeminiLiveModel(rawValue: value) { s.voiceSettings.geminiLiveModel = model }
            }
            f.bind("geminiLiveVoice", s, \.voiceSettings.geminiLiveVoice)
            f.bind("dashScopeVoice", s, \.voiceSettings.dashScopeVoice)
            f.bind("customVocabulary", s.voiceSettings.customVocabulary.map(DesktopHistoryRedaction.redact), valid: {
                $0.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && DesktopHistoryRedaction.redact($0) == $0 }
            }) { s.voiceSettings.customVocabulary = $0 }
            let mediaModes = MediaASRMode.allCases.map(\.rawValue)
            f.values["mediaAsrModes"] = mediaModes
            f.bind("mediaAsrMode", s.voiceSettings.mediaAsrMode.rawValue, valid: mediaModes.contains) { raw in
                if let mode = MediaASRMode(rawValue: raw) { s.voiceSettings.mediaAsrMode = mode }
            }
            let asrModes = IOSVoiceASRMode.selectableCases(current: s.voiceSettings.asrMode).map(\.rawValue)
            f.values["asrModes"] = asrModes
            f.bind("asrMode", s.voiceSettings.asrMode.rawValue, valid: asrModes.contains) { raw in
                if let mode = IOSVoiceASRMode(rawValue: raw) { s.voiceSettings.asrMode = mode }
            }
            let profiles = [TtsEngineProfile.systemProfileId] + s.voiceSettings.profiles.map(\.id)
            f.values["profileIds"] = profiles
            f.bind("activeTtsProfileId", s.voiceSettings.activeTtsProfileId, valid: profiles.contains) { s.selectActiveTtsProfile(id: $0) }
        case "models":
            let chats = s.modelSelections
            let ids = Set(chats.map(\.id))
            let images = s.modelSelections(including: nil, type: .image)
            f.values["available"] = chats.map {
                ["id": $0.id.uuidString, "providerId": $0.providerID.uuidString, "model": DesktopHistoryRedaction.redact($0.modelID)]
            }
            f.values["availableImages"] = images.map {
                ["id": $0.id.uuidString, "providerId": $0.providerID.uuidString, "model": DesktopHistoryRedaction.redact($0.modelID)]
            }
            f.bind("default", s.selectedModelID, valid: { $0.map(ids.contains) ?? false }) {
                if let id = $0 { s.selectModel(id) }
            }
            func selection(_ key: String, current: DesktopProviderConfiguration?) -> DesktopProviderConfiguration? {
                guard let raw = modelPatch[key] else { return current }
                return (raw as? String).flatMap(UUID.init(uuidString:)).flatMap(s.configuration(forModelID:))
            }
            let primary = selection("default", current: s.selectedProvider)
            let primaryLevels = DesktopThinkingPolicy.supportedLevels(for: primary?.selectedModel, provider: primary)
            if !primaryLevels.isEmpty {
                f.bind("defaultThinking", s.selectedModelReasoning, valid: primaryLevels.contains) {
                    s.setSelectedModelReasoning($0)
                }
            }
            for task in DesktopAuxiliaryModelTask.allCases {
                let allowed: Set<UUID>
                switch task {
                case .automation: allowed = Set(s.modelSelections(including: nil, requiringTools: true).map(\.id))
                case .imageGeneration: allowed = Set(images.map(\.id))
                default: allowed = ids
                }
                f.bind(task.rawValue, s.auxiliaryModelIDs[task.rawValue], valid: { $0.map(allowed.contains) ?? true }) {
                    s.setAuxiliaryModel($0, for: task)
                }
                let auxiliary = selection(task.rawValue, current: s.configuredAuxiliaryModel(for: task))
                let levels = s.thinkingLevels(for: task, auxiliary: auxiliary, fallback: primary)
                if !levels.isEmpty {
                    f.bind(task.rawValue + "Thinking", s.auxiliaryLevel(for: task), valid: { $0.map(levels.contains) ?? true }) {
                        s.setAuxiliaryLevel($0, for: task)
                    }
                }
            }
        case "providers":
            f.values = s.agentProviders(id: id)
        case "search":
            let search = searchSettings
            f.bind("resultCount", search.resultCount, valid: { (1...DesktopSearchSettings.resultLimit).contains($0) }) { _ in }
            f.bind("executionMode", search.executionMode) { _ in }
            f.bind("enabledServices", search.enabledServices, valid: { Set($0).count == $0.count }) { _ in }
            f.bind("serviceOrder", search.serviceOrder, valid: { Set($0) == Set(DesktopSearchService.allCases) && $0.count == DesktopSearchService.allCases.count }) { _ in }
            f.values["configured"] = Dictionary(uniqueKeysWithValues: DesktopSearchService.allCases.map {
                ($0.rawValue, !$0.requiresAPIKey || search.hasAPIKey(for: $0))
            })
        case "memory":
            let budget = s.residentBudget
            f.values = budget.config
            if !budget.locked {
                f.bind(ResidentMemoryBudget.field, budget.value, valid: ResidentMemoryBudget.range.contains) {
                    budget.set($0)
                }
            }
            let plugins = self.plugins
            f.bind("enabled", plugins.isCoreEnabled(.knowledge)) { plugins.setCoreEnabled(.knowledge, enabled: $0) }
        case "persona_bots":
            f.bind("displayName", DesktopHistoryRedaction.redact(agentSoul.displayName)) { _ in }
            f.bind("tagline", DesktopHistoryRedaction.redact(agentSoul.tagline)) { _ in }
            f.bind("userAddressing", DesktopHistoryRedaction.redact(agentSoul.userAddressing)) { _ in }
        case "permissions":
            f.bind("toolsEnabled", agentTasks, \.toolsEnabled)
            f.bind("subagentsEnabled", agentTasks, \.subagentsEnabled)
            f.bind("trustProfile", agentTasks, \.trustProfile)
            if let consent = cloudSelf?.deviceToolConsent {
                f.bind("deviceStatus", consent, \.deviceStatus)
                f.bind("clipboard", consent, \.clipboard)
                f.bind("history", consent, \.history)
                f.bind("memory", consent, \.memory)
                f.bind("macRunTask", consent, \.macRunTask)
                f.bind("macOpenUrl", consent, \.macOpenUrl)
                f.values["requires_user_action"] = Self.systemPermissionFields.sorted()
            }
        case "extensions":
            let plugins = self.plugins, mcp = self.mcp
            if let id {
                if let plugin = DesktopCorePlugin(rawValue: id) {
                    f.bind("enabled", plugins.isCoreEnabled(plugin)) { plugins.setCoreEnabled(plugin, enabled: $0) }
                } else if let plugin = plugins.plugins.first(where: { $0.id == id }) {
                    f.bind("enabled", plugin.enabled) { try plugins.setPluginEnabled(id, enabled: $0) }
                } else if let uuid = UUID(uuidString: id), let server = mcp.store.servers.first(where: { $0.id == uuid }) {
                    if server.transport == .stdio {
                        f.values = mcp.stdioValues(server)
                    } else {
                        f.bind("enabled", server.enabled) {
                            try mcp.store.setEnabled(id: uuid, enabled: $0)
                            if !$0 { mcp.disconnect(id: uuid) }
                        }
                    }
                }
            } else {
                f.values["core"] = DesktopCorePlugin.allCases.map(\.rawValue)
                f.values["plugins"] = plugins.plugins.map(\.id)
                f.values["mcp"] = mcp.store.servers.map { $0.id.uuidString }
                f.values["writable"] = DesktopMCPConfig.createFields
            }
            bindExtensionConfig(&f, id: id)
        case "sync":
            if let cloud = cloudSelf, cloud.connection != nil {
                f.bind("chatSyncEnabled", cloud.cloudChatSyncEnabled) { cloud.setChatSync($0) }
                f.bind("memorySyncEnabled", cloud.isMemorySyncEnabled) { cloud.setMemorySyncEnabled($0) }
                f.bind("fullMemorySyncEnabled", cloud.cloudFullMemorySyncEnabled) { cloud.setFullMemorySync($0) }
            }
        case "cloud":
            if let cloud = cloudSelf, cloud.connection != nil {
                f.bind("shareLiveDevicePresenceEnabled", cloud.shareLiveDevicePresenceEnabled) {
                    cloud.setShareLiveDevicePresence($0)
                }
            }
            f.values["paired"] = cloudSelf?.connection != nil
            f.values["reachable"] = cloudSelf?.isReachable
        case "proactive":
            if let cloud = cloudSelf, cloud.client != nil, let r = cloud.proactiveSummary?.restraint {
                for (key, time) in [("quietHoursStart", r.quietHoursStart), ("quietHoursEnd", r.quietHoursEnd), ("pulseTime", r.pulseTime)] {
                    f.bind(key, time, valid: { $0.wholeMatch(of: /([01][0-9]|2[0-3]):[0-5][0-9]/) != nil }) { _ in }
                }
                f.bind("heartbeatIntervalMinutes", r.heartbeatIntervalMinutes, valid: { $0 == 0 || (15...1440).contains($0) }) { _ in }
                f.bind("heartbeatMaxDigsPerDay", r.heartbeatMaxDigsPerDay, valid: { (0...48).contains($0) }) { _ in }
                f.bind("heartbeatMaxTokensPerDay", r.heartbeatMaxTokensPerDay, valid: { (0...500_000).contains($0) }) { _ in }
                f.bind("heartbeatMaxDeliveriesPerDay", r.heartbeatMaxDeliveriesPerDay, valid: { (0...5).contains($0) }) { _ in }
                f.bind("autoReactionsEnabled", r.autoReactionsEnabled) { _ in }
            }
        default: break
        }
        return f
    }
}

private extension DesktopSettings {
    func agentProviders(id: String?) -> [String: Any] {
        let items: [[String: Any]] = providers.compactMap { p in
            if let id, p.id != UUID(uuidString: id) { return nil }
            let reference = p.id.uuidString.lowercased()
            var item: [String: Any] = ["id": p.id.uuidString, "kind": p.kind.rawValue,
                "name": DesktopHistoryRedaction.redact(p.name), "authMode": p.authMode.rawValue,
                "promptCaching": p.promptCaching, "writable": p.kind == .claude ? ["name", "promptCaching", "modelType"] : ["name", "modelType"],
                "credentialWritable": false, "credentialRef": reference]
            item["models"] = p.models.map {
                ["id": $0.id.uuidString, "modelID": DesktopHistoryRedaction.redact($0.modelID),
                 "modelType": $0.effectiveModelType.rawValue]
            }
            if let model = p.selectedModel ?? (p.models.count == 1 ? p.models.first : nil) {
                item["modelID"] = DesktopHistoryRedaction.redact(model.modelID)
                item["modelType"] = model.effectiveModelType.rawValue
            }
            switch p.authMode {
            case .codexOAuth: item["configured"] = loadCodexTokens(reference) != nil
            case .chatgptSiwc: item["configured"] = loadSIWCCredentials(reference) != nil
            case .grokOAuth, .antigravityOAuth: item["configured"] = NSNull()
            default: item["configured"] = try? !apiKey(for: p.id).isEmpty
            }
            return item
        }
        return id == nil ? ["providers": items, "writable": ["name", "kind", "baseURL", "modelID", "modelType"]] : items.first ?? [:]
    }

    func manageProvider(action: String, id: String?, patch: [String: Any]) throws -> [String: Any] {
        let unsupported: [String: Any] = ["ok": false, "status": "unsupported"]
        let existing = providers.first { $0.id == id.flatMap(UUID.init(uuidString:)) }
        var target = existing?.id
        let before = existing.map { agentProviders(id: $0.id.uuidString) } ?? [:]
        let type = (patch["modelType"] as? String).flatMap(DesktopModelType.init(rawValue:))
        guard patch["modelType"] == nil || type != nil else { return unsupported }
        if action == "delete" {
            guard let target, patch.isEmpty, let existing else { return unsupported }
            switch existing.authMode {
            case .codexOAuth, .chatgptSiwc, .grokOAuth, .antigravityOAuth:
                return ["ok": false, "status": "requires_user_action"]
            default: try deleteProvider(target)
            }
        } else if var provider = existing {
            guard Set(patch.keys).isSubset(of: ["name", "promptCaching", "modelID", "modelType"]),
                  patch["modelID"] == nil || type != nil else { return unsupported }
            if let type {
                let modelIndex: Int?
                if let raw = patch["modelID"] {
                    guard let key = raw as? String else { return unsupported }
                    let matches = provider.models.indices.filter {
                        provider.models[$0].id == UUID(uuidString: key) || provider.models[$0].modelID == key
                    }
                    guard matches.count == 1 else { return unsupported }
                    modelIndex = matches.first
                } else {
                    modelIndex = provider.models.count == 1 ? 0 : provider.models.firstIndex { $0.id == provider.selectedModelID }
                }
                guard let modelIndex else { return unsupported }
                provider.models[modelIndex].modelType = type
                provider.repairChatSelection()
            }
            if let value = patch["name"] {
                guard let name = value as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      name.count <= 128, name == DesktopHistoryRedaction.redact(name) else { return unsupported }
                provider.name = name
            }
            if let value = patch["promptCaching"] {
                guard provider.kind == .claude, let flag = value as? NSNumber,
                      CFGetTypeID(flag) == CFBooleanGetTypeID() else { return unsupported }
                provider.promptCaching = flag.boolValue
            }
            guard let index = providers.firstIndex(where: { $0.id == provider.id }), provider.usesMagpie == existing?.usesMagpie
            else { return unsupported }
            providers[index] = provider
            if type != nil { repairSelection() }
            persist()
        } else {
            guard id == nil, action == "upsert", Set(patch.keys).subtracting(["modelType"]) == ["name", "kind", "baseURL", "modelID"],
                  let name = patch["name"] as? String, name == DesktopHistoryRedaction.redact(name),
                  let raw = patch["kind"] as? String, let kind = DesktopProviderKind(rawValue: raw),
                  let url = patch["baseURL"] as? String, let model = patch["modelID"] as? String,
                  !model.isEmpty, model == DesktopHistoryRedaction.redact(model) else { return unsupported }
            var p = DesktopProviderConfiguration(name: name, kind: kind, baseURL: url, modelID: model)
            p.models[0].modelType = type
            try saveProvider(p, apiKey: "")
            target = p.id
        }
        let after = target.map { agentProviders(id: $0.uuidString) } ?? [:]
        return ["ok": action == "delete" ? after.isEmpty : !after.isEmpty, "before": before, "after": after, "effective": "next_turn"]
    }
}

private extension DesktopSearchSettings {
    func applyAgentPatch(_ patch: [String: Any]) throws {
        let enabled = (patch["enabledServices"] as? [String])?.compactMap(DesktopSearchService.init(rawValue:)) ?? enabledServices
        let order = (patch["serviceOrder"] as? [String])?.compactMap(DesktopSearchService.init(rawValue:)) ?? serviceOrder
        let mode = (patch["executionMode"] as? String).flatMap(DesktopSearchExecutionMode.init(rawValue:))
        try saveConfiguration(enabledServices: enabled, serviceOrder: order, executionMode: mode, resultCount: patch["resultCount"] as? Int)
    }
}

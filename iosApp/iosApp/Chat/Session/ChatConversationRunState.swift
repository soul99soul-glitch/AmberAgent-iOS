import Foundation
import Observation
@preconcurrency import Shared

struct PendingAssistantRegeneration {
    let slotId = UUID().uuidString.lowercased()
    let conversationId: KotlinUuid
    let targetNodeId: KotlinUuid
    let selectedMessageId: KotlinUuid
    let precedingUserId: KotlinUuid
    let originalTail: [UIMessage]

    func restoringOriginalTail(in messages: [UIMessage]) -> [UIMessage] {
        guard let anchor = messages.firstIndex(where: { $0.id == precedingUserId }) else { return messages }
        return Array(messages[...anchor]) + originalTail + messages[(anchor + 1)...]
    }
}

struct ChatMessagePersistenceResult {
    let saved: Bool
    let acceptedBaselines: [IOSConversationWriteBaseline]
    let after: IOSConversationWriteBaseline?
}

/// A live run keeps its presentation even while another conversation is on screen.
/// The Host's bindings capture this state, never the currently selected conversation.
@MainActor @Observable
final class ChatConversationRunState {
    let conversationId: KotlinUuid?
    @ObservationIgnored let completionFeedback = ChatCompletionFeedback()
    @ObservationIgnored private var _messages: [UIMessage] = []
    @ObservationIgnored private(set) var messagesMutationRevision: UInt64 = 0
    @ObservationIgnored private(set) var replacedProvisionalTail: UIMessage?
    var messages: [UIMessage] {
        get {
            access(keyPath: \.messages)
            return _messages
        }
        set {
            withMutation(keyPath: \.messages) {
                _messages = newValue
                messagesMutationRevision &+= 1
                replacedProvisionalTail = nil
            }
        }
        _modify {
            access(keyPath: \.messages)
            _$observationRegistrar.willSet(self, keyPath: \.messages)
            defer {
                messagesMutationRevision &+= 1
                replacedProvisionalTail = nil
                _$observationRegistrar.didSet(self, keyPath: \.messages)
            }
            yield &_messages
        }
    }

    func replaceProvisionalMessage(_ message: UIMessage, at index: Int) {
        withMutation(keyPath: \.messages) {
            replacedProvisionalTail = index == _messages.count - 1 ? _messages[index] : nil
            _messages[index] = message
            messagesMutationRevision &+= 1
        }
    }
    /// 无 `@Observable` 依赖登记的只读入口，共享单一底层数组存储，不引入第二份 CoW 引用。
    var untrackedMessages: [UIMessage] {
        _messages
    }
    var isLoading = false
    let approvalCards = ChatApprovalCards()
    var pendingMemoryApproval: MemoryToolApprovalRequest?
    var pendingSearchApproval: SearchToolApprovalRequest?
    var pendingWebMountApproval: WebMountToolApprovalRequest?
    var pendingWorkspaceApproval: WorkspaceToolApprovalRequest?
    var pendingIshHandoffApproval: IshHandoffToolApprovalRequest?
    var pendingMcpApproval: McpToolApprovalRequest?
    var pendingCouncilApproval: CouncilToolApprovalRequest?
    var pendingAskUser: ChatAskUserRequest?
    var pendingRecipeApproval: RecipeToolApprovalRequest?
    /// 增强 Phase E：当前 pending 审批的 Jev 分诊标注（三态中性事实）。
    /// nil = 无标注（未配置/失败/非 active）——审批卡片与原样一致。
    var jevApprovalTriage: IOSJevApprovalTriage?
    /// Jev 自动批准复核：当前 pending 审批由复核收紧而来时的风险标签。
    var jevAutoApprovalEscalation: [String]?
    /// Jev 完成校验：触发提示的最终消息 id；它不再是最后一条消息时提示自动消失。
    var jevCompletionNoticeMessageId: String?
    /// 分诊迟到守卫：每次触发/清除递增，迟到结果比对 token 决定是否落地。
    var approvalTriageToken: Int = 0
    var contextCompactState: ChatContextCompactState = .idle
    var pendingAssistantRegeneration: PendingAssistantRegeneration?
    var steerQueue: [IOSSteerQueueEntry] = [] {
        didSet { steerQueueRevision &+= 1 }
    }
    var steerQueueRevision = 0
    var steerQueueLoaded = true
    var selectedFollowupRunId: String?
    var liveTaskMessageIds: Set<String> = []
    var liveTaskTailMessageIds: Set<String> = []
    /// Timeline-only acknowledgements follow the user even when a slot resplices its transcript.
    @ObservationIgnored var interjectionReplyIDs: [String: String] = [:]
    var routingTail: Task<Void, Never>?
    @ObservationIgnored var routingEntryIds: Set<String> = []
    @ObservationIgnored var messagePersistencePendingCount = 0
    @ObservationIgnored var messagePersistenceTail: Task<ChatMessagePersistenceResult, Never>?
    @ObservationIgnored var pendingDeleteMessageCount = 0
    @ObservationIgnored var messageDeletionTail: Task<Void, Never>?
    @ObservationIgnored var terminalContinuationCount = 0
    @ObservationIgnored var steerCommitWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored var isCommittingSteerQueue = false
    @ObservationIgnored var steerQueueRestoreTargetsAfterCommit: Set<String?> = []
    @ObservationIgnored var steerQueueAutoContinueTask: Task<Void, Never>?
    var waitingForChildRunId: String?
    var childResultWakeTask: Task<Void, Never>?

    func clearChildResultWait() {
        waitingForChildRunId = nil
        childResultWakeTask?.cancel()
        childResultWakeTask = nil
    }

    var isOrchestratedChild = false
    var hasOrchestrationLinks = false
    var toolExposureBridge: IosToolExposureBridge?
    var agentFocusRequest: Bool?
    @ObservationIgnored var queuedDraft: (runID: String, text: String)?
    @ObservationIgnored private var _inputText = ""
    var inputText: String {
        get {
            access(keyPath: \.inputText)
            return _inputText
        }
        set {
            applyInputText(newValue, isExternalWrite: true)
        }
    }
    /// 无 `@Observable` 依赖登记的只读草稿入口，供编辑器同步与事件路径读取。
    var untrackedInputText: String {
        _inputText
    }
    /// Narrow boolean signal that only notifies observers on empty <-> non-empty transitions,
    /// avoiding per-keystroke invalidations in views that only care whether a draft exists.
    private(set) var hasDraftText = false
    /// Narrow boolean signal that only notifies observers on blank/whitespace <-> non-blank transitions.
    private(set) var hasTrimmedDraftText = false
    /// Incremented only on programmatic / external writes to `inputText` (never on user editor keystrokes),
    /// allowing `ComposerInputTextView` to stay synced without subscribing its container to every keystroke.
    private(set) var externalDraftRevision: UInt64 = 0

    func updateInputTextFromEditor(_ newValue: String) {
        applyInputText(newValue, isExternalWrite: false)
    }

    private func applyInputText(_ newValue: String, isExternalWrite: Bool) {
        guard _inputText != newValue else { return }
        withMutation(keyPath: \.inputText) {
            _inputText = newValue
            queuedDraft = nil
        }
        let nextHasDraft = !newValue.isEmpty
        if nextHasDraft != hasDraftText {
            hasDraftText = nextHasDraft
        }
        let nextHasTrimmed = newValue.rangeOfCharacter(from: .whitespacesAndNewlines.inverted) != nil
        if nextHasTrimmed != hasTrimmedDraftText {
            hasTrimmedDraftText = nextHasTrimmed
        }
        if isExternalWrite {
            externalDraftRevision &+= 1
        }
    }
    var generationConfiguration: (provider: ProviderSetting, params: TextGenerationParams, dynamicSnapshot: IOSDynamicToolCatalogSnapshot?)?
    @ObservationIgnored private var lastMemoryUsageRunId: String?
    @ObservationIgnored private var lastMarkedMemoryIds: Set<Int32> = []

    @discardableResult
    func recordMemoryUsage(
        ids: Set<Int32>, runId: String?, now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000),
        force: Bool = false, persistence: IOSMemoryPersistence = .shared
    ) -> Bool {
        if !force, let runId, runId == lastMemoryUsageRunId, ids == lastMarkedMemoryIds {
            return false
        }
        guard persistence.markUsed(ids: ids, now: now, force: force, runId: runId) else { return false }
        if let runId {
            lastMemoryUsageRunId = runId
            lastMarkedMemoryIds = ids
        }
        return true
    }

    init(conversationId: KotlinUuid?) {
        self.conversationId = conversationId
    }
}


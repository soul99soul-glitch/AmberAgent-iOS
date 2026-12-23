import SwiftUI
import Shared
import SwiftStreamingMarkdown

private struct IOSWorkspaceStoreEnvironmentKey: EnvironmentKey {
    static let defaultValue: IOSWorkspaceStore? = nil
}

extension EnvironmentValues {
    @Entry var chatMessageInteractionStore: IOSMessageInteractionStore? = nil
    @Entry var chatLocalReplyNavigation: ChatTimelineChunkCallbacks? = nil
    @Entry var chatAgentDisplayNameOverride: String? = nil
    @Entry var chatAgentReactionBotEmoji: String? = nil
    @Entry var chatStreamingFrontendHint: IOSStreamingFrontendArtifact? = nil

    @MainActor
    var workspaceStore: IOSWorkspaceStore {
        get { self[IOSWorkspaceStoreEnvironmentKey.self] ?? .shared }
        set { self[IOSWorkspaceStoreEnvironmentKey.self] = newValue }
    }
}

extension View {
    @MainActor
    func environment(_ object: IOSWorkspaceStore) -> some View {
        environment(\.workspaceStore, object)
    }
}

private struct LocalMessageInteractions: View {
    let messageID: String
    let showsQuote: Bool
    var isUserBubble: Bool = false
    let onToggle: ((String) -> Void)?
    @Environment(\.chatMessageInteractionStore) private var store
    @Environment(\.intelligentUIConversationID) private var conversationID
    @Environment(\.chatLocalReplyNavigation) private var navigation
    @Environment(\.chatAgentReactionBotEmoji) private var specialistBotEmoji

    var body: some View {
        if let conversationID, let metadata = store?.observedMetadata(for: messageID, in: conversationID) {
            if showsQuote {
                if let reply = metadata.replyTo {
                    CloudReplyToReferenceCard(replyTo: reply) { navigation?.openLoadedReply(reply) ?? false }
                }
            } else if !metadata.reactions.isEmpty {
                CloudMessageReactionPillsView(
                    targetCanonicalKey: messageID,
                    reactions: metadata.reactions,
                    onToggleUserReaction: onToggle,
                    overlappingBubble: true,
                    isUserBubble: isUserBubble,
                    specialistBotEmoji: specialistBotEmoji
                )
            }
        }
    }
}

/// Parent text/tool updates must not reconstruct every completed tool card.
/// The callback captures this row's stable State location and the same Tool.
private struct ChatToolPartRow: View, @MainActor Equatable {
    let tool: UIMessagePart.Tool
    let localeIdentifier: String
    let onTap: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.tool === rhs.tool && lhs.localeIdentifier == rhs.localeIdentifier
    }

    var body: some View {
        ChatToolTimeline(steps: [ChatToolStepModel(tool: tool)], onTapStep: { _ in onTap() })
    }
}

private final class MessageBubbleActionBox {
    var onRegenerate: () -> Void = {}
    var onRequestEdit: (String) -> Void = { _ in }
    var onEdit: (String) -> Void = { _ in }
    var onDelete: () -> Void = {}
    var onSelectVariant: (Int) -> Void = { _ in }
    var onGenerativeWidgetAction: (String) -> Void = { _ in }
    var onModifyGeneratedImage: (String, String, String) -> Void = { _, _, _ in }
    var onOpenMiniApp: (String) -> Void = { _ in }
    var onOpenMiniApps: () -> Void = {}
    var onOpenSubagentConversation: ((String) -> Void)? = nil
    var onRetryVoiceMinutes: ((String) -> Void)? = nil
    var onOpenVoiceCallTranscript: ((VoiceCallSummaryCardModel) -> Void)? = nil
    var onQuoteReply: ((MacGatewayCloudDialogueReplyTo) -> Void)? = nil
    var onToggleLocalReaction: ((String) -> Void)? = nil
    var artifactPinAction: ChatArtifactPinHandler? = nil
    var workspaceStore: IOSWorkspaceStore? = nil
    var completionFeedback: ChatCompletionFeedback? = nil
}

struct MessageBubbleView: View {

    let message: UIMessage
    var displayTexts: [Int: String] = [:]
    var mailboxSender: String? = nil
    var mailboxPixelNickname: String? = nil
    var voiceCallCard: VoiceCallSummaryCardModel?
    var crossDeviceCard: CrossDeviceCard? = nil
    var messageIndex: Int = 0
    var isAssistantContinuation: Bool = false
    var variantInfo: IOSConversationStore.VariantInfo? = nil
    var displaySetting: DisplaySetting? = nil
    var generativeUiSetting: GenerativeUiSetting? = nil
    // Branching actions (Android ChatService parity). Defaults are no-ops so
    // existing call sites / previews that don't supply them still compile.
    var onRegenerate: () -> Void = {}
    var onRequestEdit: (String) -> Void = { _ in }
    var onEdit: (String) -> Void = { _ in }
    var onDelete: () -> Void = {}
    var onSelectVariant: (Int) -> Void = { _ in }
    var onGenerativeWidgetAction: (String) -> Void = { _ in }
    var onModifyGeneratedImage: (String, String, String) -> Void = { _, _, _ in }
    var onOpenMiniApp: (String) -> Void = { _ in }
    var onOpenMiniApps: () -> Void = {}
    var onOpenSubagentConversation: ((String) -> Void)? = nil
    var onRetryVoiceMinutes: ((String) -> Void)? = nil
    var onOpenVoiceCallTranscript: ((VoiceCallSummaryCardModel) -> Void)? = nil
    var onQuoteReply: ((MacGatewayCloudDialogueReplyTo) -> Void)? = nil
    var onToggleLocalReaction: ((String) -> Void)? = nil
    var isGenerating: Bool = false
    /// Global chat busy flag (any in-flight generation), used by MiniApp modify gate.
    var isChatGenerationActive: Bool = false
    /// True only for the last message — gates the live "thinking" timer so a stopped/older
    /// reasoning (whose finishedAt was never set on cancel) doesn't keep counting.
    var isLastMessage: Bool = false
    /// 这条消息「曾经流式过」的记忆(来自 projection 层)。控制层用它让完成后的
    /// 可见行继续走同一套流式 renderer,避免回收后切回同步 renderer 造成行高跳变。
    var hasEverStreamed: Bool = false
    /// False only when the live assistant message is far below the current viewport.
    /// That lets the offscreen stream freeze its last rendered snapshot instead of reparsing
    /// growing Markdown/widget payloads while the user is reading history.
    var liveMarkdownRenderingEnabled: Bool = true
    /// Snapshot captured when the streaming assistant row left the viewport.
    /// When present, offscreen/frozen rows render this stable text instead of the
    /// ever-growing live message payload.
    var frozenMarkdownSnapshot: String? = nil
    /// Reasoning effort label (e.g. "Auto") shown on the thinking pill. nil hides the suffix.
    var reasoningLevelLabel: String? = nil
    /// One-shot VoiceOver focus target issued after an external image anchor scroll succeeds.
    var imageAccessibilityFocusToolCallID: String? = nil
    /// Set when this message heads a phone-automation step group (L1 projection):
    /// the group header renders first; the message's own parts render only when
    /// the group is expanded.
    var phoneToolGroup: ChatPhoneToolGroupSummary? = nil
    /// Set when this message belongs to a turn drawn as one progress line: only the
    /// head draws it, on its first task run; every other run keeps just its media.
    var assistantTurn: ChatAssistantTurnRole? = nil
    /// Set when this message heads a continuous automation process screenshot batch.
    var automationScreenshotGroup: ChatAutomationScreenshotBatchSummary? = nil

    @Environment(\.workspaceStore) private var workspaceStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @Environment(\.chatMessageEditingAllowed) private var messageEditingAllowed
    @Environment(\.chatCompletionFeedback) private var completionFeedback
    @Environment(\.chatArtifactPinAction) private var artifactPinAction
    @Environment(\.chatMessageAnchorHighlighted) private var chatMessageAnchorHighlighted
    @State private var actionBox = MessageBubbleActionBox()
    private var renderPreferences: IOSChatRenderPreferences { IOSChatRenderPreferences.shared }

    var body: some View {
        let _ = {
            actionBox.onRegenerate = onRegenerate
            actionBox.onRequestEdit = onRequestEdit
            actionBox.onEdit = onEdit
            actionBox.onDelete = onDelete
            actionBox.onSelectVariant = onSelectVariant
            actionBox.onGenerativeWidgetAction = onGenerativeWidgetAction
            actionBox.onModifyGeneratedImage = onModifyGeneratedImage
            actionBox.onOpenMiniApp = onOpenMiniApp
            actionBox.onOpenMiniApps = onOpenMiniApps
            actionBox.onOpenSubagentConversation = onOpenSubagentConversation
            actionBox.onRetryVoiceMinutes = onRetryVoiceMinutes
            actionBox.onOpenVoiceCallTranscript = onOpenVoiceCallTranscript
            actionBox.onQuoteReply = onQuoteReply
            actionBox.onToggleLocalReaction = onToggleLocalReaction
            actionBox.artifactPinAction = artifactPinAction
            actionBox.workspaceStore = workspaceStore
            actionBox.completionFeedback = completionFeedback
        }()
        let prefs = renderPreferences
        let resolvedIdentity = ChatPreparedMessageIdentityCache.shared.identity(for: message, index: messageIndex)
        MessageBubbleEquatableContent(
            message: message,
            displayTexts: displayTexts,
            mailboxSender: mailboxSender,
            mailboxPixelNickname: mailboxPixelNickname,
            voiceCallCard: voiceCallCard,
            crossDeviceCard: crossDeviceCard,
            contentIdentity: resolvedIdentity,
            messageIndex: messageIndex,
            isAssistantContinuation: isAssistantContinuation,
            variantInfo: variantInfo,
            displaySetting: displaySetting,
            generativeUiSetting: generativeUiSetting,
            displaySignature: Self.displaySignature(displaySetting, prefs: prefs),
            generativeSignature: Self.generativeSignature(generativeUiSetting),
            isGenerating: isGenerating,
            isChatGenerationActive: isChatGenerationActive,
            isLastMessage: isLastMessage,
            hasEverStreamed: hasEverStreamed,
            liveMarkdownRenderingEnabled: liveMarkdownRenderingEnabled,
            frozenMarkdownSnapshot: frozenMarkdownSnapshot,
            reasoningLevelLabel: reasoningLevelLabel,
            imageAccessibilityFocusToolCallID: imageAccessibilityFocusToolCallID,
            phoneToolGroup: phoneToolGroup,
            assistantTurn: assistantTurn,
            automationScreenshotGroup: automationScreenshotGroup,
            workspaceStoreID: ObjectIdentifier(workspaceStore),
            reduceMotion: reduceMotion,
            locale: locale,
            messageEditingAllowed: messageEditingAllowed,
            hasArtifactPinAction: artifactPinAction != nil,
            chatMessageAnchorHighlighted: chatMessageAnchorHighlighted,
            appLanguage: prefs.appLanguage,
            actions: actionBox
        )
        .equatable()
    }

    private static func displaySignature(_ setting: DisplaySetting?, prefs: IOSChatRenderPreferences) -> Int {
        var hasher = Hasher()
        hasher.combine(prefs.fontScale)
        hasher.combine(prefs.chatFont)
        hasher.combine(prefs.agentName)
        hasher.combine(prefs.appLanguage)
        hasher.combine(prefs.replyDeliveryMode)
        if let setting {
            hasher.combine(ObjectIdentifier(setting))
            hasher.combine(setting.hash)
        } else {
            hasher.combine(0)
        }
        return hasher.finalize()
    }

    /// Called only by the copy action; raw protocol text remains available to storage/model paths.
    static func copyText(for message: UIMessage) -> String {
        message.role == MessageRole.assistant ? IOSConversationExporter.shareText(for: message) : message.toText()
    }

    private static func generativeSignature(_ setting: GenerativeUiSetting?) -> Int {
        guard let setting else { return 0 }
        var hasher = Hasher()
        hasher.combine(ObjectIdentifier(setting))
        hasher.combine(setting.hash)
        return hasher.finalize()
    }

    static func shouldRenderReasoningCard(_ reasoning: UIMessagePart.Reasoning) -> Bool {
        !ReasoningMetadataKt.isEmptyProtocolReasoning(reasoning: reasoning)
    }

    static func firstVisibleReasoningIndex(in parts: [UIMessagePart]) -> Int? {
        parts.firstIndex { part in
            guard let reasoning = part as? UIMessagePart.Reasoning else { return false }
            return shouldRenderReasoningCard(reasoning)
        }
    }

    static func hasVisibleAssistantContent(in parts: [UIMessagePart]) -> Bool {
        parts.contains { part in
            if let text = part as? UIMessagePart.Text {
                return text.text.contains { !$0.isWhitespace }
                    && stripAssistantBubbleSplitMarkers(text: text.text).contains { !$0.isWhitespace }
            }
            if let reasoning = part as? UIMessagePart.Reasoning {
                return shouldRenderReasoningCard(reasoning)
            }
            return true
        }
    }

    struct AssistantHeaderPresentation: Equatable {
        let showsHeaderRow: Bool
        let showsAgentName: Bool
        let showsVariantBadge: Bool
        let showsVariantSwitcher: Bool
    }

    static func assistantHeaderPresentation(
        isAssistantContinuation: Bool,
        hasMultipleVariants: Bool,
        canBranch: Bool
    ) -> AssistantHeaderPresentation {
        let showsAgentName = !isAssistantContinuation
        let showsVariantSwitcher = hasMultipleVariants && canBranch
        let showsVariantBadge = hasMultipleVariants && !canBranch
        return AssistantHeaderPresentation(
            showsHeaderRow: showsAgentName || showsVariantBadge,
            showsAgentName: showsAgentName,
            showsVariantBadge: showsVariantBadge,
            showsVariantSwitcher: showsVariantSwitcher
        )
    }

    static func instantToDate(_ instant: KotlinInstant) -> Date {
        Date(timeIntervalSince1970:
            Double(instant.epochSeconds) + Double(instant.nanosecondsOfSecond) / 1_000_000_000)
    }
}

private struct MessageBubbleEquatableContent: View, @MainActor Equatable {
    let message: UIMessage
    let displayTexts: [Int: String]
    let mailboxSender: String?
    let mailboxPixelNickname: String?
    let voiceCallCard: VoiceCallSummaryCardModel?
    let crossDeviceCard: CrossDeviceCard?
    let contentIdentity: ChatMessageContentIdentity
    let messageIndex: Int
    let isAssistantContinuation: Bool
    let variantInfo: IOSConversationStore.VariantInfo?
    let displaySetting: DisplaySetting?
    let generativeUiSetting: GenerativeUiSetting?
    let displaySignature: Int
    let generativeSignature: Int
    let isGenerating: Bool
    let isChatGenerationActive: Bool
    let isLastMessage: Bool
    let hasEverStreamed: Bool
    let liveMarkdownRenderingEnabled: Bool
    let frozenMarkdownSnapshot: String?
    let reasoningLevelLabel: String?
    let imageAccessibilityFocusToolCallID: String?
    let phoneToolGroup: ChatPhoneToolGroupSummary?
    let assistantTurn: ChatAssistantTurnRole?
    let automationScreenshotGroup: ChatAutomationScreenshotBatchSummary?
    let workspaceStoreID: ObjectIdentifier
    let reduceMotion: Bool
    let locale: Locale
    let messageEditingAllowed: Bool
    let hasArtifactPinAction: Bool
    let chatMessageAnchorHighlighted: Bool
    let appLanguage: String
    let actions: MessageBubbleActionBox

    private var observesChatGenerationActive: Bool {
        contentIdentity.cachedParts.contains { part in
            if part is UIMessagePart.MiniApp { return true }
            if let tool = part as? UIMessagePart.Tool {
                return NativeTimelineToolFactsCache.facts(for: tool).isGenerateImage
            }
            return false
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        // Isolate `isLastMessage`: flipping `isLastMessage` (`true -> false`) on an
        // idle/settled message does not change `isGenerating && isLastMessage` and
        // must never re-evaluate body text or Markdown subtrees.
        lhs.message === rhs.message &&
            lhs.displayTexts == rhs.displayTexts &&
            lhs.mailboxSender == rhs.mailboxSender &&
            lhs.mailboxPixelNickname == rhs.mailboxPixelNickname &&
            lhs.voiceCallCard == rhs.voiceCallCard &&
            lhs.crossDeviceCard == rhs.crossDeviceCard &&
            lhs.contentIdentity.matches(rhs.message, trustingMetadataEpoch: true) &&
            lhs.isAssistantContinuation == rhs.isAssistantContinuation &&
            lhs.variantInfo == rhs.variantInfo &&
            lhs.displaySignature == rhs.displaySignature &&
            lhs.generativeSignature == rhs.generativeSignature &&
            lhs.isGenerating == rhs.isGenerating &&
            (lhs.isGenerating && lhs.isLastMessage) == (rhs.isGenerating && rhs.isLastMessage) &&
            (!(lhs.observesChatGenerationActive || rhs.observesChatGenerationActive) ||
                lhs.isChatGenerationActive == rhs.isChatGenerationActive) &&
            lhs.hasEverStreamed == rhs.hasEverStreamed &&
            (lhs.liveMarkdownRenderingEnabled == rhs.liveMarkdownRenderingEnabled ||
                (!lhs.isGenerating && !rhs.isGenerating &&
                 lhs.frozenMarkdownSnapshot == nil && rhs.frozenMarkdownSnapshot == nil)) &&
            lhs.frozenMarkdownSnapshot == rhs.frozenMarkdownSnapshot &&
            lhs.reasoningLevelLabel == rhs.reasoningLevelLabel &&
            lhs.imageAccessibilityFocusToolCallID == rhs.imageAccessibilityFocusToolCallID &&
            lhs.phoneToolGroup?.signature == rhs.phoneToolGroup?.signature &&
            lhs.assistantTurn == rhs.assistantTurn &&
            lhs.automationScreenshotGroup?.signature == rhs.automationScreenshotGroup?.signature &&
            lhs.workspaceStoreID == rhs.workspaceStoreID &&
            lhs.reduceMotion == rhs.reduceMotion &&
            lhs.locale == rhs.locale &&
            lhs.messageEditingAllowed == rhs.messageEditingAllowed &&
            lhs.hasArtifactPinAction == rhs.hasArtifactPinAction &&
            lhs.chatMessageAnchorHighlighted == rhs.chatMessageAnchorHighlighted
    }

    var body: some View {
        MessageBubbleStatefulContent(
            message: message,
            displayTexts: displayTexts,
            mailboxSender: mailboxSender,
            mailboxPixelNickname: mailboxPixelNickname,
            voiceCallCard: voiceCallCard,
            crossDeviceCard: crossDeviceCard,
            contentIdentity: contentIdentity,
            messageIndex: messageIndex,
            isAssistantContinuation: isAssistantContinuation,
            variantInfo: variantInfo,
            displaySetting: displaySetting,
            generativeUiSetting: generativeUiSetting,
            displaySignature: displaySignature,
            generativeSignature: generativeSignature,
            isGenerating: isGenerating,
            isChatGenerationActive: isChatGenerationActive,
            isLastMessage: isLastMessage,
            hasEverStreamed: hasEverStreamed,
            liveMarkdownRenderingEnabled: liveMarkdownRenderingEnabled,
            frozenMarkdownSnapshot: frozenMarkdownSnapshot,
            reasoningLevelLabel: reasoningLevelLabel,
            imageAccessibilityFocusToolCallID: imageAccessibilityFocusToolCallID,
            phoneToolGroup: phoneToolGroup,
            assistantTurn: assistantTurn,
            automationScreenshotGroup: automationScreenshotGroup,
            workspaceStore: actions.workspaceStore ?? .shared,
            reduceMotion: reduceMotion,
            locale: locale,
            messageEditingAllowed: messageEditingAllowed,
            completionFeedback: actions.completionFeedback,
            hasArtifactPinAction: hasArtifactPinAction,
            chatMessageAnchorHighlighted: chatMessageAnchorHighlighted,
            appLanguage: appLanguage,
            actions: actions
        )
    }
}

private struct MessageBubbleOuterShellSignature: Equatable {
    let awaitingSegmentedFirstBlock: Bool
    let isAssistantContinuation: Bool
    let showsVariantSwitcher: Bool
    let variantSelectedIndex: Int
    let variantCount: Int
    let annotationsCount: Int
    let displaySignature: Int
    let generativeSignature: Int
    let reduceMotion: Bool
    let appLanguage: String
    let localeIdentifier: String
    let hostedTextPartMask: UInt64
    let hostedTextEmptyMask: UInt64
}

@MainActor
private final class MessageBubbleOuterLayoutTracker {
    private var lastMessageID: String?
    private var hostedTextPartIndices: Set<Int> = []
    private var lastSignature: MessageBubbleOuterShellSignature?

    func shouldMarkRowDirty(
        messageID: String,
        canUseGraphHost: Bool,
        hasOuterMediaOrNonTextParts: Bool,
        parts: [UIMessagePart],
        isLiveStreaming: Bool,
        streamingFrontendArtifacts: [Int: IOSStreamingFrontendArtifact],
        displayTextProvider: (UIMessagePart.Text, Int) -> String,
        awaitingSegmentedFirstBlock: Bool,
        isAssistantContinuation: Bool,
        showsVariantSwitcher: Bool,
        variantSelectedIndex: Int,
        variantCount: Int,
        annotationsCount: Int,
        displaySignature: Int,
        generativeSignature: Int,
        reduceMotion: Bool,
        appLanguage: String,
        localeIdentifier: String
    ) -> Bool {
        if lastMessageID != messageID {
            lastMessageID = messageID
            hostedTextPartIndices.removeAll(keepingCapacity: true)
            lastSignature = nil
        }

        guard canUseGraphHost, !hasOuterMediaOrNonTextParts else {
            lastSignature = nil
            return true
        }

        var hostedMask: UInt64 = 0
        var emptyMask: UInt64 = 0
        var nonEmptyTextCount = 0

        for (partIndex, part) in parts.enumerated() {
            guard let textPart = part as? UIMessagePart.Text, !textPart.text.isEmpty else {
                continue
            }
            if partIndex >= 64 || streamingFrontendArtifacts[partIndex] != nil {
                lastSignature = nil
                return true
            }
            if isLiveStreaming {
                hostedTextPartIndices.insert(partIndex)
            }
            guard hostedTextPartIndices.contains(partIndex) else {
                lastSignature = nil
                return true
            }
            let bit = UInt64(1) << UInt64(partIndex)
            hostedMask |= bit
            nonEmptyTextCount += 1
            if displayTextProvider(textPart, partIndex).isEmpty {
                emptyMask |= bit
            }
        }

        guard nonEmptyTextCount > 0 else {
            lastSignature = nil
            return true
        }

        let signature = MessageBubbleOuterShellSignature(
            awaitingSegmentedFirstBlock: awaitingSegmentedFirstBlock,
            isAssistantContinuation: isAssistantContinuation,
            showsVariantSwitcher: showsVariantSwitcher,
            variantSelectedIndex: variantSelectedIndex,
            variantCount: variantCount,
            annotationsCount: annotationsCount,
            displaySignature: displaySignature,
            generativeSignature: generativeSignature,
            reduceMotion: reduceMotion,
            appLanguage: appLanguage,
            localeIdentifier: localeIdentifier,
            hostedTextPartMask: hostedMask,
            hostedTextEmptyMask: emptyMask
        )
        if signature == lastSignature {
            return false
        }
        lastSignature = signature
        return true
    }
}

private struct MessageBubbleStatefulContent: View {
    let message: UIMessage
    let displayTexts: [Int: String]
    let mailboxSender: String?
    let mailboxPixelNickname: String?
    let voiceCallCard: VoiceCallSummaryCardModel?
    let crossDeviceCard: CrossDeviceCard?
    let contentIdentity: ChatMessageContentIdentity
    let messageIndex: Int
    let isAssistantContinuation: Bool
    let variantInfo: IOSConversationStore.VariantInfo?
    let displaySetting: DisplaySetting?
    let generativeUiSetting: GenerativeUiSetting?
    let displaySignature: Int
    let generativeSignature: Int
    let isGenerating: Bool
    let isChatGenerationActive: Bool
    let isLastMessage: Bool
    let hasEverStreamed: Bool
    let liveMarkdownRenderingEnabled: Bool
    let frozenMarkdownSnapshot: String?
    let reasoningLevelLabel: String?
    let imageAccessibilityFocusToolCallID: String?
    let phoneToolGroup: ChatPhoneToolGroupSummary?
    let assistantTurn: ChatAssistantTurnRole?
    let automationScreenshotGroup: ChatAutomationScreenshotBatchSummary?
    let workspaceStore: IOSWorkspaceStore
    let reduceMotion: Bool
    let locale: Locale
    let messageEditingAllowed: Bool
    let completionFeedback: ChatCompletionFeedback?
    let hasArtifactPinAction: Bool
    let chatMessageAnchorHighlighted: Bool
    let appLanguage: String
    let actions: MessageBubbleActionBox

    @State private var workspaceSaveAlert: WorkspaceSaveAlert?
    @State private var toolDetailTarget: ToolDetailTarget?
    @State private var showingStoryline = false
    @State private var taskStepCache = ChatTaskToolStepCache()
    @State private var outerLayoutTracker = MessageBubbleOuterLayoutTracker()
    @State private var resultCardLayoutRevision: UInt64 = 0
    /// Latched at first mount so an already-rendered historical bubble (`hasEverStreamed == false`)
    /// never plays a deferred fade-in if a later turn/persistence event adds it to `streamedMessageIDs`.
    @State private var allowsDeferredStreamedEntrance: Bool
    @Environment(\.chatTimelineGrowth) private var timelineGrowth
    @Environment(\.chatStreamingFrontendHint) private var streamingFrontendHint
    @AccessibilityFocusState private var focusedGeneratedImageToolCallID: String?

    init(
        message: UIMessage,
        displayTexts: [Int: String],
        mailboxSender: String?,
        mailboxPixelNickname: String?,
        voiceCallCard: VoiceCallSummaryCardModel?,
        crossDeviceCard: CrossDeviceCard?,
        contentIdentity: ChatMessageContentIdentity,
        messageIndex: Int,
        isAssistantContinuation: Bool,
        variantInfo: IOSConversationStore.VariantInfo?,
        displaySetting: DisplaySetting?,
        generativeUiSetting: GenerativeUiSetting?,
        displaySignature: Int,
        generativeSignature: Int,
        isGenerating: Bool,
        isChatGenerationActive: Bool,
        isLastMessage: Bool,
        hasEverStreamed: Bool,
        liveMarkdownRenderingEnabled: Bool,
        frozenMarkdownSnapshot: String?,
        reasoningLevelLabel: String?,
        imageAccessibilityFocusToolCallID: String?,
        phoneToolGroup: ChatPhoneToolGroupSummary?,
        assistantTurn: ChatAssistantTurnRole?,
        automationScreenshotGroup: ChatAutomationScreenshotBatchSummary?,
        workspaceStore: IOSWorkspaceStore,
        reduceMotion: Bool,
        locale: Locale,
        messageEditingAllowed: Bool,
        completionFeedback: ChatCompletionFeedback?,
        hasArtifactPinAction: Bool,
        chatMessageAnchorHighlighted: Bool,
        appLanguage: String,
        actions: MessageBubbleActionBox
    ) {
        self.message = message
        self.displayTexts = displayTexts
        self.mailboxSender = mailboxSender
        self.mailboxPixelNickname = mailboxPixelNickname
        self.voiceCallCard = voiceCallCard
        self.crossDeviceCard = crossDeviceCard
        self.contentIdentity = contentIdentity
        self.messageIndex = messageIndex
        self.isAssistantContinuation = isAssistantContinuation
        self.variantInfo = variantInfo
        self.displaySetting = displaySetting
        self.generativeUiSetting = generativeUiSetting
        self.displaySignature = displaySignature
        self.generativeSignature = generativeSignature
        self.isGenerating = isGenerating
        self.isChatGenerationActive = isChatGenerationActive
        self.isLastMessage = isLastMessage
        self.hasEverStreamed = hasEverStreamed
        self.liveMarkdownRenderingEnabled = liveMarkdownRenderingEnabled
        self.frozenMarkdownSnapshot = frozenMarkdownSnapshot
        self.reasoningLevelLabel = reasoningLevelLabel
        self.imageAccessibilityFocusToolCallID = imageAccessibilityFocusToolCallID
        self.phoneToolGroup = phoneToolGroup
        self.assistantTurn = assistantTurn
        self.automationScreenshotGroup = automationScreenshotGroup
        self.workspaceStore = workspaceStore
        self.reduceMotion = reduceMotion
        self.locale = locale
        self.messageEditingAllowed = messageEditingAllowed
        self.completionFeedback = completionFeedback
        self.hasArtifactPinAction = hasArtifactPinAction
        self.chatMessageAnchorHighlighted = chatMessageAnchorHighlighted
        self.appLanguage = appLanguage
        self.actions = actions
        _allowsDeferredStreamedEntrance = State(initialValue: hasEverStreamed)
    }

    private var cachedParts: [UIMessagePart] { contentIdentity.cachedParts }

    private var onRegenerate: () -> Void { actions.onRegenerate }
    private var onRequestEdit: (String) -> Void { actions.onRequestEdit }
    private var onEdit: (String) -> Void { actions.onEdit }
    private var onDelete: () -> Void { actions.onDelete }
    private var onSelectVariant: (Int) -> Void { actions.onSelectVariant }
    private var onGenerativeWidgetAction: (String) -> Void { actions.onGenerativeWidgetAction }
    private var onModifyGeneratedImage: (String, String, String) -> Void { actions.onModifyGeneratedImage }
    private var onOpenMiniApp: (String) -> Void { actions.onOpenMiniApp }
    private var onOpenMiniApps: () -> Void { actions.onOpenMiniApps }
    private var onOpenSubagentConversation: ((String) -> Void)? { actions.onOpenSubagentConversation }
    private var onOpenVoiceCallTranscript: ((VoiceCallSummaryCardModel) -> Void)? { actions.onOpenVoiceCallTranscript }
    private var onQuoteReply: ((MacGatewayCloudDialogueReplyTo) -> Void)? { actions.onQuoteReply }
    private var onToggleLocalReaction: ((String) -> Void)? { actions.onToggleLocalReaction }
    private var artifactPinAction: ChatArtifactPinHandler? { actions.artifactPinAction }

    private var isUser: Bool {
        message.role == MessageRole.user
    }

    private var canBranch: Bool {
        // Disable branch actions while a run is active, including tool approval
        // pauses where no stream job is currently running.
        messageEditingAllowed && !isGenerating
    }

    private func streamingBoundarySignature(
        text: String,
        partIndex: Int,
        isLiveStreaming: Bool,
        nonEmptyTextPartCount: Int,
        isSourceMessageComplete: Bool
    ) -> ChatStreamingGraphContentSignature {
        let isSegmented = IOSChatRenderPreferences.shared.isSegmentedReplyDelivery
        let textToken: ChatStreamingGraphContentSignature.TextToken = (isSegmented && isLiveStreaming && liveMarkdownRenderingEnabled)
            ? .segmentedCommittedUTF16(ChatSegmentedMarkdownCommitPolicy.committedUTF16Count(in: text, isStreaming: true))
            : .full(text)
        return ChatStreamingGraphContentSignature(
            partIndex: partIndex,
            isSegmented: isSegmented,
            isLiveStreaming: isLiveStreaming,
            reduceMotion: reduceMotion,
            liveMarkdownRenderingEnabled: liveMarkdownRenderingEnabled,
            hasEverStreamed: hasEverStreamed,
            isSourceMessageComplete: isSourceMessageComplete,
            displaySignature: displaySignature,
            generativeSignature: generativeSignature,
            textToken: textToken,
            frozenMarkdownSnapshot: nonEmptyTextPartCount == 1 ? frozenMarkdownSnapshot : nil
        )
    }

    private func hasFollowingPart(after partIndex: Int) -> Bool {
        let nextIndex = partIndex + 1
        guard nextIndex < cachedParts.count else { return false }
        return cachedParts[nextIndex...].contains { part in
            if let text = part as? UIMessagePart.Text {
                return !text.text.isEmpty
            }
            if let reasoning = part as? UIMessagePart.Reasoning {
                return Self.shouldRenderReasoningCard(reasoning)
            }
            return true
        }
    }

    private var hasNonTextVisibleAssistantParts: Bool {
        cachedParts.contains { part in
            if part is UIMessagePart.Text || part is UIMessagePart.Reasoning { return false }
            if let tool = part as? UIMessagePart.Tool {
                return NativeTimelineToolFactsCache.facts(for: tool).isMediaBearing
            }
            return true
        }
    }

    private func isAwaitingSegmentedFirstBlock(messageHexID: String) -> Bool {
        guard !isUser,
              isLastMessage,
              liveMarkdownRenderingEnabled,
              IOSChatRenderPreferences.shared.isSegmentedReplyDelivery,
              !hasNonTextVisibleAssistantParts else {
            return false
        }
        let isLiveStream = isGenerating && isLastMessage
        let isActiveSegmentedTurn = isLiveStream
            || (hasEverStreamed
                && ChatSegmentedBubbleReadiness.shared.isSegmentedPacingActive(messageID: messageHexID)
                && hasVisibleAssistantContent)
        guard isActiveSegmentedTurn else {
            return false
        }
        return !ChatSegmentedBubbleReadiness.shared.isReady(messageID: messageHexID)
    }

    private func markOuterRowDirtyIfNeeded(
        messageHexID: String,
        isSubAgentResult: Bool,
        isLiveStream: Bool,
        streamingFrontendArtifacts: [Int: IOSStreamingFrontendArtifact],
        awaitingSegmentedFirstBlock: Bool
    ) {
        let hasMediaTurnTools = assistantTurn?.progress?.tools.contains {
            NativeTimelineToolFactsCache.facts(for: $0).isMediaBearing
        } == true
        let hasOuterMediaOrNonTextParts = hasNonTextVisibleAssistantParts || hasMediaTurnTools || automationScreenshotGroup != nil
        let shouldInvalidate = outerLayoutTracker.shouldMarkRowDirty(
            messageID: messageHexID,
            canUseGraphHost: timelineGrowth != nil && !isUser && !isSubAgentResult,
            hasOuterMediaOrNonTextParts: hasOuterMediaOrNonTextParts,
            parts: cachedParts,
            isLiveStreaming: isLiveStream,
            streamingFrontendArtifacts: streamingFrontendArtifacts,
            displayTextProvider: { part, index in displayText(for: part, at: index) },
            awaitingSegmentedFirstBlock: awaitingSegmentedFirstBlock,
            isAssistantContinuation: isAssistantContinuation,
            showsVariantSwitcher: (variantInfo?.hasMultipleVariants == true) && canBranch,
            variantSelectedIndex: variantInfo?.selectedIndex ?? 0,
            variantCount: variantInfo?.variantCount ?? 0,
            annotationsCount: message.annotations.count,
            displaySignature: displaySignature,
            generativeSignature: generativeSignature,
            reduceMotion: reduceMotion,
            appLanguage: appLanguage,
            localeIdentifier: locale.identifier
        )
        if shouldInvalidate {
            ChatTimelineRowLayoutInvalidation.markRowDirty(messageHexID)
        }
    }

    private func computeStreamingFrontendArtifacts(
        isLiveStream: Bool,
        isSubAgentResult: Bool
    ) -> [Int: IOSStreamingFrontendArtifact] {
        guard !isUser, !isSubAgentResult, isLiveStream else { return [:] }
        var matched: [Int: IOSStreamingFrontendArtifact] = [:]
        for (index, part) in cachedParts.enumerated() {
            if let textPart = part as? UIMessagePart.Text,
               !textPart.text.isEmpty,
               let artifact = IOSStreamingFrontendArtifact.classify(textPart.text, hint: streamingFrontendHint) {
                matched[index] = artifact
            }
        }
        return matched
    }

    var body: some View {
        let messageHexID = contentIdentity.messageId
        let isSubAgentResult = contentIdentity.hasNonNilTopLevelTextMetadata
            && ChatMessageProjector.isSubAgentResult(message)
        let isLiveStream = isGenerating && isLastMessage
        let streamingFrontendArtifacts = computeStreamingFrontendArtifacts(
            isLiveStream: isLiveStream,
            isSubAgentResult: isSubAgentResult
        )
        let awaitingSegmentedFirstBlock = (!isUser && !isSubAgentResult)
            ? isAwaitingSegmentedFirstBlock(messageHexID: messageHexID)
            : false
        let _ = markOuterRowDirtyIfNeeded(
            messageHexID: messageHexID,
            isSubAgentResult: isSubAgentResult,
            isLiveStream: isLiveStream,
            streamingFrontendArtifacts: streamingFrontendArtifacts,
            awaitingSegmentedFirstBlock: awaitingSegmentedFirstBlock
        )
        #if DEBUG
        let _ = ChatRenderProbe.record("message", id: messageHexID)
        #endif
        Group {
            if isSubAgentResult {
                ChatSubAgentResultCard(
                    sender: mailboxSender ?? IosMailboxMessageBridge.shared.sender(message: message) ?? "subagent",
                    nickname: mailboxPixelNickname,
                    displayText: stripAssistantBubbleSplitMarkers(
                        text: cachedParts.enumerated().compactMap { index, part in
                            guard let text = part as? UIMessagePart.Text else { return nil }
                            return displayText(for: text, at: index)
                        }.joined(separator: "\n\n")
                    ),
                    displaySetting: displaySetting
                )
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let crossDeviceCard {
                let cardView = IOSCrossDeviceCardView(card: crossDeviceCard)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contextMenu { messageActions }
                if crossDeviceCard.kind == .result {
                    cardView
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { oldHeight, newHeight in
                            if oldHeight > 0, abs(newHeight - oldHeight) > 0.5 {
                                ChatTimelineRowLayoutInvalidation.markRowDirty(messageHexID)
                                resultCardLayoutRevision &+= 1
                            }
                        }
                        .accessibilityValue(resultCardLayoutRevision == .max ? " " : "")
                } else {
                    cardView
                }
            } else if let voiceCallCard {
                VoiceCallSummaryCardView(
                    card: voiceCallCard,
                    onTap: { onOpenVoiceCallTranscript?(voiceCallCard) },
                    retry: { actions.onRetryVoiceMinutes?(voiceCallCard.callId) },
                    onExpansionChange: {
                        ChatTimelineRowLayoutInvalidation.markRowDirty(messageHexID, remeasureOnChildUpdate: true)
                    }
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .contextMenu { messageActions }
            } else if isUser {
                let mailboxSender = IosMailboxMessageBridge.shared.sender(message: message)
                let crossDeviceSource = ChatCrossDeviceAttributionMetadata.sourceLabel(for: message)
                ChatUserMessageRow {
                    LocalMessageInteractions(messageID: messageHexID, showsQuote: true, onToggle: nil)
                    if let sender = mailboxSender {
                        Label(mailboxSourceTitle(sender), systemImage: "arrow.turn.down.right")
                            .font(.caption)
                            .foregroundStyle(AmberTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("chat.mailbox.source")
                    } else if let crossDeviceSource {
                        Text(verbatim: "来自 \(crossDeviceSource)")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(AmberTheme.muted)
                            .padding(.trailing, 4)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("chat.crossDevice.userSource")
                    }
                    variantSwitcher
                    messagePartsWithAnchorHighlight(
                        isLiveStream: isLiveStream,
                        streamingFrontendArtifacts: streamingFrontendArtifacts
                    )
                    LocalMessageInteractions(messageID: messageHexID, showsQuote: false, isUserBubble: true, onToggle: onToggleLocalReaction)
                }
                .chatUserSendEntrance(key: (mailboxSender == nil && crossDeviceSource == nil) ? "local-user:\(messageHexID)" : nil)
            } else {
                // The status row already showed the name. Keep it visible while the finished
                // voice bar fades in, even if a caption is still waiting for Markdown layout.
                let isSegmented = !contentIdentity.hasVoiceClip && IOSChatRenderPreferences.shared.isSegmentedReplyDelivery
                let headerEntranceKey = "\(messageHexID):segmented-header"
                let needsDeferredSegmentedHeaderEntrance = isSegmented
                    && allowsDeferredStreamedEntrance
                    && hasEverStreamed
                    && frozenMarkdownSnapshot == nil
                    && !ChatLiveEntranceRegistry.hasRevealed(headerEntranceKey)
                let (animateSegmentedHeader, headerReady): (Bool, Bool) = {
                    if !isGenerating && !isLastMessage && !needsDeferredSegmentedHeaderEntrance {
                        // Finalized historical bubble: never subscribe to any readiness cell.
                        return (false, true)
                    }
                    let animate = isSegmented
                        && (isLiveStream
                            || (isLastMessage && hasEverStreamed && ChatSegmentedBubbleReadiness.shared.isSegmentedPacingActive(messageID: messageHexID))
                            || needsDeferredSegmentedHeaderEntrance)
                    let ready = !needsDeferredSegmentedHeaderEntrance
                        || !hasVisibleAssistantText
                        || ChatSegmentedBubbleReadiness.shared.isReady(messageID: messageHexID)
                    return (animate, ready)
                }()
                let headerPresentation = MessageBubbleView.assistantHeaderPresentation(
                    isAssistantContinuation: isAssistantContinuation,
                    hasMultipleVariants: variantInfo?.hasMultipleVariants == true,
                    canBranch: canBranch
                )
                ChatAssistantStack {
                    if !awaitingSegmentedFirstBlock, headerPresentation.showsHeaderRow {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            if headerPresentation.showsAgentName {
                                ChatAgentName(sourceSuffix: ChatCrossDeviceAttributionMetadata.sourceLabel(for: message),
                                              syncedChat: IOSChatSync.isRemote(message))
                            }
                            if headerPresentation.showsVariantBadge {
                                variantBadge
                            }
                        }
                        .modifier(ChatSegmentedHeaderEntranceModifier(
                            key: headerEntranceKey,
                            enabled: animateSegmentedHeader,
                            ready: headerReady
                        ))
                    }
                    if !awaitingSegmentedFirstBlock {
                        LocalMessageInteractions(messageID: messageHexID, showsQuote: true, onToggle: nil)
                    }
                    if !awaitingSegmentedFirstBlock, headerPresentation.showsVariantSwitcher {
                        variantSwitcher
                    }
                    messagePartsWithAnchorHighlight(
                        isLiveStream: isLiveStream,
                        streamingFrontendArtifacts: streamingFrontendArtifacts
                    )
                    .environment(\.chatLiveEntranceKey, contentIdentity.hasVoiceClip &&
                        (isLiveStream || (allowsDeferredStreamedEntrance && hasEverStreamed && frozenMarkdownSnapshot == nil))
                        ? messageHexID : nil)
                    if !awaitingSegmentedFirstBlock {
                        LocalMessageInteractions(messageID: messageHexID, showsQuote: false, isUserBubble: false, onToggle: onToggleLocalReaction)
                        annotationsBlock
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: awaitingSegmentedFirstBlock ? 0 : nil, alignment: .top)
                .opacity(awaitingSegmentedFirstBlock ? 0 : 1)
                // Only attach clipShape on active/last rows that can await the first segmented block;
                // finalized historical bubbles avoid persistent offscreen clip masks altogether.
                .modifier(ChatSegmentedCollapseClipModifier(
                    awaitingSegmentedFirstBlock: awaitingSegmentedFirstBlock,
                    isLiveOrLast: isLiveStream || isLastMessage
                ))
                .allowsHitTesting(!awaitingSegmentedFirstBlock)
                .accessibilityHidden(awaitingSegmentedFirstBlock)
                .contextMenu { messageActions }
            }
        }
        .onChange(of: imageAccessibilityFocusToolCallID) { _, toolCallID in
            guard let toolCallID,
                  cachedParts.contains(where: { part in
                    guard let tool = part as? UIMessagePart.Tool else { return false }
                    return tool.toolName == "generate_image" && tool.toolCallId == toolCallID
                  }) else { return }
            Task { @MainActor in
                await Task.yield()
                focusedGeneratedImageToolCallID = toolCallID
            }
        }
        .alert(item: $workspaceSaveAlert) { alert in
            Alert(
                title: Text(alert.title),
                message: Text(alert.message),
                dismissButton: .default(Text("好"))
            )
        }
        .environment(\.markdownLayoutInvalidationID, messageHexID)
        .environment(\.chatArtifactMessageID, hasArtifactPinAction ? messageHexID : nil)
        .environment(\.swiftStreamingMarkdownCodeCopyHitOutset, 13)
        .environment(
            \.swiftStreamingMarkdownCodeBlockHeaderAccessory,
            hasArtifactPinAction ? ChatCodeBlockHeaderAccessory.streamingHeaderProvider : nil
        )
    }

    // MARK: - Annotations (URL citations)

    /// Renders URL-citation annotations the provider attaches to an assistant
    /// message (Android MessageAnnotations parity). The provider already parses
    /// these into `message.annotations`; iOS was just never rendering them.
    @ViewBuilder
    private var annotationsBlock: some View {
        let citations = Self.urlCitations(in: message)
        if !citations.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(citations.enumerated()), id: \.offset) { index, citation in
                    if let url = Self.safeExternalURL(from: citation.url) {
                        Link(destination: url) {
                            HStack(spacing: 4) {
                                Image(systemName: "link")
                                    .font(.caption2)
                                Text("[\(index + 1)] \(citation.title)")
                                    .font(.caption)
                                    .lineLimit(1)
                            }
                            .foregroundStyle(AmberTheme.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(AmberTheme.accentTint, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.top, 2)
        }
    }

    /// Extracts URL-citation annotations from a message. `annotations` is a
    /// Kotlin `List<UIMessageAnnotation>` bridged as NSArray; each URL citation
    /// is a `UIMessageAnnotation.UrlCitation` sealed subclass instance.
    private static func urlCitations(in message: UIMessage) -> [(title: String, url: String)] {
        message.annotations.compactMap { annotation in
            // The sealed subclass UrlCitation bridges as
            // UIMessageAnnotation.UrlCitation in Swift.
            if let citation = annotation as? UIMessageAnnotation.UrlCitation {
                return (title: citation.title, url: citation.url)
            }
            return nil
        }
    }

    private static func safeExternalURL(from raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }

    // MARK: - Branching controls

    private func mailboxSourceTitle(_ sender: String) -> String {
        let source = sender == "/root" ? "主会话" : String(sender.split(separator: "/").last ?? Substring(sender))
        switch IosMailboxMessageBridge.shared.kind(message: message) {
        case "NEW_TASK": return "来自\(source)的任务"
        case "FINAL_ANSWER": return "来自\(source)的结果"
        default: return "来自\(source)的消息"
        }
    }

    @ViewBuilder
    private var variantSwitcher: some View {
        if let info = variantInfo, info.hasMultipleVariants, canBranch {
            HStack(spacing: 4) {
                Button {
                    let next = info.selectedIndex - 1
                    if next >= 0 { onSelectVariant(next) }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.plain)
                .disabled(info.selectedIndex <= 0)

                Text("\(info.selectedIndex + 1)/\(info.variantCount)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(AmberTheme.muted)

                Button {
                    let next = info.selectedIndex + 1
                    if next < info.variantCount { onSelectVariant(next) }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.plain)
                .disabled(info.selectedIndex >= info.variantCount - 1)
            }
            .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
        }
    }

    private var variantBadge: some View {
        Text("\((variantInfo?.selectedIndex ?? 0) + 1)/\(variantInfo?.variantCount ?? 1)")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(AmberTheme.muted2)
    }

    @ViewBuilder
    private var messageActions: some View {
        if let onQuoteReply {
            Button {
                let msgId = ChatMessageProjector.messageId(for: message)
                let reply = MacGatewayCloudDialogueReplyTo(
                    conversationId: "local",
                    originLedgerId: "local:chat",
                    eventId: msgId,
                    role: isUser ? "user" : "assistant",
                    preview: MacGatewayCloudDialogueReplyTo.sanitizedPreview(from: MessageBubbleView.copyText(for: message))
                )
                onQuoteReply(reply)
            } label: {
                Label("引用回复", systemImage: "arrowshape.turn.up.left")
            }
        }
        if isUser, onQuoteReply != nil, MacGatewayStore.shared.slot(for: .cloud).connection != nil {
            Button { showingStoryline = true } label: {
                Label("跟进公开消息", systemImage: "bookmark")
            }
        }
        if !isUser, let onToggleLocalReaction {
            Menu {
                ForEach(MacGatewayMessageReactionConstants.regularWhitelist, id: \.self) { emoji in
                    Button {
                        onToggleLocalReaction(emoji)
                    } label: {
                        Text(verbatim: emoji)
                    }
                }
            } label: {
                Label("表情回应", systemImage: "face.smiling")
            }
        }
        if canBranch {
            if isUser {
                Button {
                    onRequestEdit(message.toText())
                } label: {
                    Label("编辑", systemImage: "pencil")
                }
            } else {
                Button {
                    onRegenerate()
                } label: {
                    Label("重新生成", systemImage: "arrow.clockwise")
                }
                if hasVisibleAssistantText {
                    Button {
                        saveAssistantMessageToWorkspace()
                    } label: {
                        Label("保存到 Workspace", systemImage: "tray.and.arrow.down")
                    }
                }
            }
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("删除", systemImage: "trash")
            }
            Divider()
        }
        if let artifactPinAction {
            Button {
                artifactPinAction(ChatMessageProjector.messageId(for: message), MessageBubbleView.copyText(for: message), .message, nil)
            } label: {
                Label("收进产物架", systemImage: "pin")
            }
        }
        Button {
            UIPasteboard.general.string = MessageBubbleView.copyText(for: message)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } label: {
            Label("复制", systemImage: "doc.on.doc")
        }
        if !(isGenerating && isLastMessage && !isUser) {
            MessageBubbleSpeakContextMenuButton(message: message)
        }
        // contextMenu 的内容在每次 body 求值时构建；文本只在点击时取，避免流式期间逐帧拼全文。
        // 正在流式生成的消息不提供分享：内容未完成，也避免每个 chunk 多构建菜单项。
        if !(isGenerating && isLastMessage && !isUser) {
            Button {
                shareMessage(asImage: false)
            } label: {
                Label("分享", systemImage: "square.and.arrow.up")
            }
            Button {
                shareMessage(asImage: true)
            } label: {
                Label("分享为图片", systemImage: "photo.on.rectangle")
            }
        }
    }

    private func shareMessage(asImage: Bool) {
        let text = IOSConversationExporter.shareText(for: message)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isUser = isUser
        Task { @MainActor in
            let activity = IOSShareActivity.shared
            guard !text.isEmpty else {
                activity.notify("这条消息没有可分享的文字。")
                return
            }
            // 与整段导出共用同一状态：避免两个分享面板相互顶掉，进行中时排队提示而不是静默忽略。
            // 分享文本是瞬时操作，不显示进度，只占住互斥。
            guard activity.begin(asImage ? "正在生成分享图片…" : nil) else {
                activity.notify(IOSConversationExporter.busyMessage)
                return
            }
            let item: Any
            if asImage {
                guard let image = IOSMessageImageRenderer.render(text: text, isUser: isUser) else {
                    activity.end(failure: "生成分享图片失败，请稍后重试。")
                    return
                }
                item = image
            } else {
                item = text
            }
            let presented = await IOSShareSheet.present([item])
            activity.end(failure: presented ? nil : "当前无法弹出分享面板，请稍后重试。")
        }
    }

    // MARK: - Subviews

    @ViewBuilder
    private func messageParts(
        isLiveStream: Bool,
        streamingFrontendArtifacts: [Int: IOSStreamingFrontendArtifact]
    ) -> some View {
        Group {
            if !isUser {
                assistantTaskGroupedRows(
                    isLiveStream: isLiveStream,
                    streamingFrontendArtifacts: streamingFrontendArtifacts
                )
            } else {
                messagePartRows(
                    isLiveStream: isLiveStream,
                    streamingFrontendArtifacts: streamingFrontendArtifacts
                )
            }
        }
        .sheet(isPresented: $showingStoryline) {
            CloudStorylineSheet(message: message, gateway: MacGatewayStore.shared.slot(for: .cloud))
        }
        .sheet(item: $toolDetailTarget) { target in
            let currentTool = toolPart(toolCallId: target.toolCallId) ?? target.initialTool
            ChatToolDetailSheet(
                tool: currentTool,
                live: currentTool.toolName.contains("subagent_dispatch")
                    ? SubAgentLiveRegistry.shared.model(forToolCallId: currentTool.toolCallId)
                    : nil,
                onOpenSubagentConversation: onOpenSubagentConversation
            )
        }
    }

    private func displayText(for part: UIMessagePart.Text, at index: Int) -> String {
        if let projected = displayTexts[index] { return projected }
        return IOSSubAgentOutputProjection.unpreparedDisplayText(
            part, role: message.role, skipMetadataBridge: part.metadata == nil
        )
    }

    @ViewBuilder
    private func assistantTextBubblesView(
        sanitizedText: String,
        partIndex: Int,
        messageHexID: String,
        isSourceComplete: Bool
    ) -> some View {
        let isTextPartStreaming = isGenerating && isLastMessage && !hasFollowingPart(after: partIndex)
        ChatStreamingGraphBoundary(
            isStreaming: isTextPartStreaming,
            messageID: messageHexID,
            contentSignature: streamingBoundarySignature(
                text: sanitizedText,
                partIndex: partIndex,
                isLiveStreaming: isTextPartStreaming,
                nonEmptyTextPartCount: nonEmptyTextPartCount,
                isSourceMessageComplete: isSourceComplete
            )
        ) {
            ChatStreamingRevealPacer(
                text: sanitizedText,
                isStreaming: isTextPartStreaming,
                reduceMotion: reduceMotion,
                liveRenderingEnabled: liveMarkdownRenderingEnabled,
                completionFeedback: completionFeedback,
                messageID: messageHexID,
                textPartIndex: partIndex
            ) { revealedText, isPacingReveal in
                let isActivelyStreaming = isTextPartStreaming || isPacingReveal
                let isSegmented = IOSChatRenderPreferences.shared.isSegmentedReplyDelivery
                let sourceIsStreaming = isGenerating && isLastMessage
                let previewsNative = sourceIsStreaming && generativeUiSetting?.enabled == true
                    && generativeUiSetting?.enableSemanticGeneration == true
                let displayText = isSegmented && !previewsNative
                    ? GenUISegmentedFenceFilter.displayText(revealedText, streaming: sourceIsStreaming)
                    : revealedText
                let bubbles = splitExplicitAssistantBubbles(
                    text: displayText,
                    stripIncompleteStreamingTail: isActivelyStreaming
                )
                let usesMultiBubbleLayout = bubbles.count > 1
                let animatesLiveBubbleEntrance = isActivelyStreaming && liveMarkdownRenderingEnabled && !isSegmented
                let animatesSegmentedCardEntrance = isActivelyStreaming && liveMarkdownRenderingEnabled && isSegmented
                let readiness = ChatSegmentedBubbleReadiness.shared
                VStack(alignment: .leading, spacing: ChatLayout.assistantPartSpacing) {
                    if isActivelyStreaming && bubbles.isEmpty {
                        // Measure the empty tail before its first line grows, without painting a bubble.
                        Color.clear
                            .frame(height: 2 * ChatLayout.assistantTextPadding)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    ForEach(Array(bubbles.enumerated()), id: \.offset) { bubbleIndex, bubbleText in
                        let isTailBubble = bubbleIndex == bubbles.count - 1
                        let entranceKey = isSegmented
                            ? "\(message.id):text:\(partIndex):segmented-card:\(bubbleIndex)"
                            : "\(message.id):text:\(partIndex):bubble:\(bubbleIndex)"
                        let alternateEntranceKey = isSegmented
                            ? "\(message.id):text:\(partIndex):bubble:\(bubbleIndex)"
                            : "\(message.id):text:\(partIndex):segmented-card:\(bubbleIndex)"
                        let hasRevealedBubble = ChatLiveEntranceRegistry.hasRevealed(entranceKey)
                            || ChatLiveEntranceRegistry.hasRevealed(alternateEntranceKey)
                        let needsDeferredStreamedEntrance = allowsDeferredStreamedEntrance
                            && hasEverStreamed
                            && frozenMarkdownSnapshot == nil
                            && !hasRevealedBubble
                        let entranceLive = (isSegmented ? animatesSegmentedCardEntrance : animatesLiveBubbleEntrance)
                            || needsDeferredStreamedEntrance
                        let ownsInitialTextFade = !isSegmented && entranceLive
                        // The inner Markdown can still be empty after a preceding bubble is ready.
                        // Observe each card's content, before ChatAssistantText adds its padding.
                        let waitsForContent = entranceLive && !ChatLiveEntranceRegistry.hasRevealed(entranceKey)
                            && !readiness.isCardReady(entranceKey)
                        ChatAssistantText {
                            ChatAssistantMarkdownView(
                                markdown: bubbleText,
                                renderCacheNamespace: bubbleIndex == 0
                                    ? "\(message.id):text:\(partIndex)"
                                    : "\(message.id):text:\(partIndex):bubble:\(bubbleIndex)",
                                displaySetting: displaySetting,
                                generativeUiSetting: generativeUiSetting,
                                isStreaming: isActivelyStreaming && isTailBubble,
                                hasEverStreamed: hasEverStreamed,
                                liveRenderingEnabled: liveMarkdownRenderingEnabled,
                                frozenMarkdownSnapshot: (!usesMultiBubbleLayout && nonEmptyTextPartCount == 1)
                                    ? frozenMarkdownSnapshot.map {
                                        isSegmented
                                            ? GenUISegmentedFenceFilter.displayText($0, streaming: sourceIsStreaming)
                                            : $0
                                    }
                                    : nil,
                                onGenerativeWidgetAction: onGenerativeWidgetAction,
                                isSourceMessageComplete: isSourceComplete || !isTailBubble,
                                sourceMessageID: messageHexID,
                                sourceTextPartIndex: partIndex
                            )
                            .modifier(ChatBubbleContentReadinessModifier(
                                waitsForContent: waitsForContent,
                                onReady: {
                                    readiness.markCardReady(entranceKey)
                                    if isSegmented {
                                        readiness.markReady(messageID: messageHexID)
                                    }
                                }
                            ))
                        }
                        .chatLiveEntrance(
                            key: entranceKey,
                            isLive: entranceLive,
                            ready: !waitsForContent
                        )
                        .environment(\.chatBubbleOwnsInitialTextFade, ownsInitialTextFade)
                        .environment(\.chatSegmentedCardEntranceKey, entranceLive ? entranceKey : nil)
                        .modifier(ChatMultiBubbleTailCoordinatorModifier(disablesCoordinator: usesMultiBubbleLayout))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func assistantTaskGroupedRows(
        isLiveStream: Bool,
        streamingFrontendArtifacts: [Int: IOSStreamingFrontendArtifact]
    ) -> some View {
        let messageID = contentIdentity.messageId
        let currentTools: [UIMessagePart.Tool] = {
            var tools = cachedParts.compactMap { $0 as? UIMessagePart.Tool }
            if let turnTools = assistantTurn?.progress?.tools, !turnTools.isEmpty {
                if tools.isEmpty {
                    tools = turnTools
                } else if turnTools.count != tools.count || turnTools.last !== tools.last {
                    var seen = Set(tools.map(ObjectIdentifier.init))
                    for tool in turnTools where seen.insert(ObjectIdentifier(tool)).inserted {
                        tools.append(tool)
                    }
                }
            }
            return tools
        }()
        let _ = taskStepCache.prepare(
            tools: currentTools,
            languageKey: "\(appLanguage)|\(locale.identifier)"
        )
        let segments = ChatTaskStreamGrouping.segments(
            for: message,
            messageID: messageID,
            isGeneratingTail: isLiveStream,
            stepCache: taskStepCache,
            usesTurnProgress: true,
            cachedParts: cachedParts
        )
        let firstMediaSegmentID: String? = segments.first(where: {
            switch $0 {
            case .taskGroup(let s): !s.mediaBearingTools.isEmpty
            case .groupedTools(_, let tools): !tools.isEmpty
            default: false
            }
        })?.id
        ForEach(segments) { segment in
            switch segment {
            case .text(_, let partIndex, let textPart):
                if let artifact = streamingFrontendArtifacts[partIndex] {
                    ChatMiniAppStreamingCard(text: textPart.text, artifact: artifact)
                    .transition(.opacity)
                } else if (generativeUiSetting?.enabled ?? true),
                          let rawSurface = IOSGenUIWave2Runtime.textSurfaceJSON(in: textPart),
                          let surface = GenUINativeSurface.decodeValidated(from: rawSurface) {
                    GenUINativeSurfaceView(
                        surface: surface,
                        isPreview: isLiveStream,
                        isSourceMessageComplete: !isLiveStream,
                        sourceMessageID: messageID
                    )
                    .environment(\.genUILiveWidgetsEnabled, generativeUiSetting?.enableLiveWidgets ?? true)
                    .environment(\.genUIMaxLiveChars, GenUILiveSandbox.budget(generativeUiSetting?.maxWidgetCodeChars))
                    .environment(\.genUIMaxLiveHeight, CGFloat(generativeUiSetting?.maxWidgetHeightDp ?? 720))
                    .id("genui-surface:\(messageID):\(surface.surfaceId):\(surface.revision)")
                } else {
                    // 逐字平滑吐字：上游 delta 成块到达，直接整块上屏会一次撑高多行，
                    // 观感是「黑框先跳、文字后亮」。按帧小步推进让折行自然逐行上推。
                    let isSourceComplete = IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: IOSIntelligentUITerminal.completedKey) == "completed"
                    let sanitizedText = displayText(for: textPart, at: partIndex)
                    assistantTextBubblesView(
                        sanitizedText: sanitizedText,
                        partIndex: partIndex,
                        messageHexID: messageID,
                        isSourceComplete: isSourceComplete
                    )
                }
            case .taskGroup(let taskSegment):
                toolSegmentMediaViews(
                    tools: taskSegment.mediaBearingTools,
                    segmentID: taskSegment.id,
                    isFirstMediaSegment: firstMediaSegmentID == segment.id
                )
            case .groupedTools(let segID, let mediaBearingTools):
                toolSegmentMediaViews(
                    tools: mediaBearingTools,
                    segmentID: segID,
                    isFirstMediaSegment: firstMediaSegmentID == segment.id
                )
            case .imageGallery(_, let startIndex, let images):
                ChatMediaGallery(items: images.enumerated().map { offset, image in
                    .image(image, id: "\(message.id):image:\(startIndex + offset)")
                }, compact: false)
                .frame(maxWidth: .infinity, alignment: .leading)
            case .video(_, let partIndex, let video):
                ChatVideoCard(video: ChatVideoDescriptor(part: video, id: "\(message.id):video:\(partIndex)"))
            case .audio(_, let partIndex, let audio):
                ChatAudioAttachmentCard(audio: ChatAudioDescriptor(part: audio, id: "\(message.id):audio:\(partIndex)"))
            case .miniApp(_, _, let miniApp):
                IOSMiniAppChatCard(
                    part: miniApp,
                    onRun: { onOpenMiniApp(miniApp.appId) },
                    onOpenList: onOpenMiniApps,
                    onModify: { prompt in
                        guard messageEditingAllowed && !isChatGenerationActive else { return false }
                        onGenerativeWidgetAction(prompt)
                        return true
                    }
                )
            }
        }
        .animation(
            reduceMotion ? nil : .easeInOut(duration: 0.28),
            value: Self.partsAnimationKey(
                for: cachedParts,
                isLiveStream: isLiveStream,
                streamingFrontendArtifacts: streamingFrontendArtifacts
            )
        )
    }

    @ViewBuilder
    private func toolSegmentMediaViews(
        tools: [UIMessagePart.Tool],
        segmentID: String,
        isFirstMediaSegment: Bool
    ) -> some View {
        let messageID = contentIdentity.messageId
        let nonAutomationTools = tools.filter {
            !NativeTimelineToolFactsCache.facts(for: $0).isAutomationScreenshotTool
        }
        if let batch = automationScreenshotGroup {
            if isFirstMediaSegment {
                ChatAutomationScreenshotAlbumView(
                    items: batch.items,
                    toggleID: batch.toggleID,
                    controlledExpanded: batch.isExpanded
                )
            }
        } else {
            let inlineShots = ChatAutomationScreenshotGrouping.uniqueShots(tools.flatMap {
                ChatAutomationScreenshotGrouping.screenshotItems(for: $0, messageID: messageID, allowDiskLookup: false)
            })
            if !inlineShots.isEmpty {
                ChatAutomationScreenshotAlbumView(
                    items: inlineShots,
                    toggleID: "automation-shots-\(messageID)-\(segmentID)"
                )
            }
        }
        ForEach(nonAutomationTools, id: \.toolCallId) { tool in
            toolMediaView(for: tool)
        }
    }

    @ViewBuilder
    private func toolMediaView(for tool: UIMessagePart.Tool) -> some View {
        let messageHexID = ChatMessageProjector.messageId(for: message)
        if tool.toolName != "generate_image" {
            if (generativeUiSetting?.enabled ?? true),
               let surface = IOSGenUIWave2Runtime.toolSurface(in: tool, messageID: messageHexID,
                   preview: isGenerating && isLastMessage && generativeUiSetting?.enableSemanticGeneration == true) {
                GenUINativeSurfaceView(
                    surface: surface,
                    isPreview: isGenerating && isLastMessage,
                    isSourceMessageComplete: !(isGenerating && isLastMessage),
                    sourceMessageID: messageHexID
                )
                .environment(\.genUILiveWidgetsEnabled, generativeUiSetting?.enableLiveWidgets ?? true)
                .environment(\.genUIMaxLiveChars, GenUILiveSandbox.budget(generativeUiSetting?.maxWidgetCodeChars))
                .environment(\.genUIMaxLiveHeight, CGFloat(generativeUiSetting?.maxWidgetHeightDp ?? 720))
                .id("genui-tool-surface:\(messageHexID):\(tool.toolCallId):\(surface.surfaceId):\(surface.revision)")
            }
            ChatToolMediaGallery(tool: tool).equatable()
            ForEach(Array(tool.output.enumerated()), id: \.offset) { index, output in
                if let video = output as? UIMessagePart.Video {
                    ChatVideoCard(video: ChatVideoDescriptor(part: video, id: "\(tool.toolCallId):video:\(index)"))
                } else if let audio = output as? UIMessagePart.Audio {
                    ChatAudioAttachmentCard(audio: ChatAudioDescriptor(part: audio, id: "\(tool.toolCallId):audio:\(index)"))
                }
            }
        } else {
            let images = tool.output.compactMap { $0 as? UIMessagePart.Image }
            if !images.isEmpty {
                ChatGeneratedImageGrid(
                    images: images,
                    toolCallID: tool.toolCallId,
                    toolInput: tool.input,
                    onModify: onModifyGeneratedImage,
                    allowsModify: !isChatGenerationActive
                )
                .id(ChatImageGenerationAnchorTarget.id(
                    messageID: ChatMessageProjector.messageId(for: message),
                    toolCallID: tool.toolCallId
                ))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("图片已生成")
                .accessibilityFocused($focusedGeneratedImageToolCallID, equals: tool.toolCallId)
                .transition(.opacity)
            } else if tool.output.isEmpty {
                ChatGeneratedImageLoadingPlaceholder(
                    toolInput: tool.input,
                    isAnimating: isGenerating && isLastMessage,
                    toolCallID: tool.toolCallId
                )
                .id(ChatImageGenerationAnchorTarget.id(
                    messageID: ChatMessageProjector.messageId(for: message),
                    toolCallID: tool.toolCallId
                ))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("正在生成图片")
                .accessibilityFocused($focusedGeneratedImageToolCallID, equals: tool.toolCallId)
                .transition(.opacity)
            } else {
                ChatGeneratedImageFailureCard(
                    reason: ChatToolOutputFormatter.imageFailureReason(from: tool.output)
                        ?? "图片生成工具没有返回图片。",
                    toolCallID: tool.toolCallId
                )
                .id(ChatImageGenerationAnchorTarget.id(
                    messageID: ChatMessageProjector.messageId(for: message),
                    toolCallID: tool.toolCallId
                ))
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                    "图片生成失败：" + (
                        ChatToolOutputFormatter.imageFailureReason(from: tool.output)
                            ?? "图片生成工具没有返回图片。"
                    )
                )
                .accessibilityFocused($focusedGeneratedImageToolCallID, equals: tool.toolCallId)
                .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private func messagePartRows(
        isLiveStream: Bool,
        streamingFrontendArtifacts: [Int: IOSStreamingFrontendArtifact]
    ) -> some View {
        let parts = cachedParts
        let messageHexID = ChatMessageProjector.messageId(for: message)
        ForEach(Array(parts.enumerated()), id: \.offset) { partIndex, part in
            if let textPart = part as? UIMessagePart.Text, !textPart.text.isEmpty {
                if isUser {
                    // 气泡现在是内容尺寸(已移除其内部的 300pt 框),contextMenu 的高亮平台贴合气泡。
                    // 再用 .contentShape(.contextMenuPreview, 气泡圆角) 把平台裁成气泡形状,消除灰角。
                    ChatUserBubble(
                        text: GenerativeUiPlanner.shared.stripVisualRouteTagsForDisplay(
                            text: displayText(for: textPart, at: partIndex)
                        )
                    )
                        .contentShape(
                            .contextMenuPreview,
                            ChatUserBubble.bubbleShape
                        )
                        .contextMenu { messageActions }
                } else if let artifact = streamingFrontendArtifacts[partIndex] {
                    ChatMiniAppStreamingCard(text: textPart.text, artifact: artifact)
                    .transition(.opacity)
                } else if (generativeUiSetting?.enabled ?? true),
                          let rawSurface = IOSGenUIWave2Runtime.textSurfaceJSON(in: textPart),
                          let surface = GenUINativeSurface.decodeValidated(from: rawSurface) {
                    GenUINativeSurfaceView(
                        surface: surface,
                        isPreview: isLiveStream,
                        isSourceMessageComplete: !isLiveStream,
                        sourceMessageID: messageHexID
                    )
                    .environment(\.genUILiveWidgetsEnabled, generativeUiSetting?.enableLiveWidgets ?? true)
                    .environment(\.genUIMaxLiveChars, GenUILiveSandbox.budget(generativeUiSetting?.maxWidgetCodeChars))
                    .environment(\.genUIMaxLiveHeight, CGFloat(generativeUiSetting?.maxWidgetHeightDp ?? 720))
                    .id("genui-surface:\(messageHexID):\(surface.surfaceId):\(surface.revision)")
                } else {
                    // 逐字平滑吐字：上游 delta 成块到达，直接整块上屏会一次撑高多行，
                    // 观感是「黑框先跳、文字后亮」。按帧小步推进让折行自然逐行上推。
                    let isSourceComplete = IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: IOSIntelligentUITerminal.completedKey) == "completed"
                    let sanitizedText = displayText(for: textPart, at: partIndex)
                    assistantTextBubblesView(
                        sanitizedText: sanitizedText,
                        partIndex: partIndex,
                        messageHexID: messageHexID,
                        isSourceComplete: isSourceComplete
                    )
                }
            } else if part is UIMessagePart.Reasoning {
                EmptyView()
            } else if part is UIMessagePart.Image {
                if partIndex == 0 || !(parts[partIndex - 1] is UIMessagePart.Image) {
                    let images = parts[partIndex...].prefix { $0 is UIMessagePart.Image }
                    ChatMediaGallery(items: images.enumerated().compactMap { offset, part in
                        guard let image = part as? UIMessagePart.Image else { return nil }
                        return .image(image, id: "\(message.id):image:\(partIndex + offset)")
                    }, compact: isUser)
                    .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
                }
            } else if let video = part as? UIMessagePart.Video {
                ChatVideoCard(video: ChatVideoDescriptor(part: video, id: "\(message.id):video:\(partIndex)"))
                    .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
            } else if let audio = part as? UIMessagePart.Audio {
                ChatAudioAttachmentCard(audio: ChatAudioDescriptor(part: audio, id: "\(message.id):audio:\(partIndex)"))
                    .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
            } else if let miniApp = part as? UIMessagePart.MiniApp {
                IOSMiniAppChatCard(
                    part: miniApp,
                    onRun: { onOpenMiniApp(miniApp.appId) },
                    onOpenList: onOpenMiniApps,
                    onModify: { prompt in
                        guard messageEditingAllowed && !isChatGenerationActive else { return false }
                        onGenerativeWidgetAction(prompt)
                        return true
                    }
                )
            } else if let tool = part as? UIMessagePart.Tool {
                if !GenUiNativeContract.shared.isRenderToolName(name: tool.toolName) {
                    ChatToolPartRow(tool: tool, localeIdentifier: locale.identifier,
                        onTap: { toolDetailTarget = ToolDetailTarget(tool: tool) })
                        .equatable()
                        .id(ChatToolCallAnchorTarget.id(
                            messageID: ChatMessageProjector.messageId(for: message),
                            toolCallID: tool.toolCallId
                        ))
                        .chatLiveEntrance(key: "tool:\(tool.toolCallId)", isLive: isLiveTail)
                }
                if tool.toolName != "generate_image" {
                    if (generativeUiSetting?.enabled ?? true),
                       let surface = IOSGenUIWave2Runtime.toolSurface(in: tool, messageID: messageHexID,
                           preview: isLiveStream && generativeUiSetting?.enableSemanticGeneration == true) {
                        GenUINativeSurfaceView(
                            surface: surface,
                            isPreview: isLiveStream,
                            isSourceMessageComplete: !isLiveStream,
                            sourceMessageID: messageHexID
                        )
                        .environment(\.genUILiveWidgetsEnabled, generativeUiSetting?.enableLiveWidgets ?? true)
                        .environment(\.genUIMaxLiveChars, GenUILiveSandbox.budget(generativeUiSetting?.maxWidgetCodeChars))
                        .environment(\.genUIMaxLiveHeight, CGFloat(generativeUiSetting?.maxWidgetHeightDp ?? 720))
                        .id("genui-tool-surface:\(messageHexID):\(tool.toolCallId):\(surface.surfaceId):\(surface.revision)")
                    }
                    ChatToolMediaGallery(tool: tool).equatable()
                    ForEach(Array(tool.output.enumerated()), id: \.offset) { index, output in
                        if let video = output as? UIMessagePart.Video {
                            ChatVideoCard(video: ChatVideoDescriptor(part: video, id: "\(tool.toolCallId):video:\(index)"))
                        } else if let audio = output as? UIMessagePart.Audio {
                            ChatAudioAttachmentCard(audio: ChatAudioDescriptor(part: audio, id: "\(tool.toolCallId):audio:\(index)"))
                        }
                    }
                } else {
                    let images = tool.output.compactMap { $0 as? UIMessagePart.Image }
                    if !images.isEmpty {
                        ChatGeneratedImageGrid(
                            images: images,
                            toolCallID: tool.toolCallId,
                            toolInput: tool.input,
                            onModify: onModifyGeneratedImage,
                            allowsModify: !isChatGenerationActive
                        )
                            .id(ChatImageGenerationAnchorTarget.id(
                                messageID: ChatMessageProjector.messageId(for: message),
                                toolCallID: tool.toolCallId
                            ))
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel("图片已生成")
                            .accessibilityFocused(
                                $focusedGeneratedImageToolCallID,
                                equals: tool.toolCallId
                            )
                            .transition(.opacity)
                    } else if tool.output.isEmpty {
                        ChatGeneratedImageLoadingPlaceholder(
                            toolInput: tool.input,
                            isAnimating: isGenerating && isLastMessage,
                            toolCallID: tool.toolCallId
                        )
                            .id(ChatImageGenerationAnchorTarget.id(
                                messageID: ChatMessageProjector.messageId(for: message),
                                toolCallID: tool.toolCallId
                            ))
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("正在生成图片")
                            .accessibilityFocused(
                                $focusedGeneratedImageToolCallID,
                                equals: tool.toolCallId
                            )
                            .transition(.opacity)
                    } else {
                        ChatGeneratedImageFailureCard(
                            reason: ChatToolOutputFormatter.imageFailureReason(from: tool.output)
                                ?? "图片生成工具没有返回图片。",
                            toolCallID: tool.toolCallId
                        )
                        .id(ChatImageGenerationAnchorTarget.id(
                            messageID: ChatMessageProjector.messageId(for: message),
                            toolCallID: tool.toolCallId
                        ))
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(
                            "图片生成失败：" + (
                                ChatToolOutputFormatter.imageFailureReason(from: tool.output)
                                    ?? "图片生成工具没有返回图片。"
                            )
                        )
                        .accessibilityFocused(
                            $focusedGeneratedImageToolCallID,
                            equals: tool.toolCallId
                        )
                        .transition(.opacity)
                    }
                }
            }
        }
        .animation(
            reduceMotion ? nil : .easeInOut(duration: 0.28),
            value: Self.partsAnimationKey(
                for: parts,
                isLiveStream: isLiveStream,
                streamingFrontendArtifacts: streamingFrontendArtifacts
            )
        )
    }

    private func messagePartsWithAnchorHighlight(
        isLiveStream: Bool,
        streamingFrontendArtifacts: [Int: IOSStreamingFrontendArtifact]
    ) -> some View {
        messageParts(
            isLiveStream: isLiveStream,
            streamingFrontendArtifacts: streamingFrontendArtifacts
        )
            .overlay {
                if chatMessageAnchorHighlighted {
                    Group {
                        if isUser {
                            ChatUserBubble.bubbleShape
                                .stroke(AmberTheme.accentAmber, lineWidth: 2)
                        } else {
                            RoundedRectangle(cornerRadius: AmberTheme.radiusMedium, style: .continuous)
                                .stroke(AmberTheme.accentAmber, lineWidth: 2)
                        }
                    }
                    .shadow(color: AmberTheme.accentAmber.opacity(0.5), radius: 7)
                    .allowsHitTesting(false)
                }
            }
            .animation(
                reduceMotion ? nil : .easeOut(duration: 0.18),
                value: chatMessageAnchorHighlighted
            )
    }

    private var isLiveTail: Bool { isGenerating && isLastMessage }

    /// 占位思考卡与首个真实思考卡共用 key：占位被真实卡替换时不重播入场。
    private var thinkingEntranceKey: String { "\(message.id):thinking" }

    private func reasoningEntranceKey(partIndex: Int) -> String {
        let firstReasoningIndex = Self.firstVisibleReasoningIndex(in: cachedParts)
        return partIndex == firstReasoningIndex ? thinkingEntranceKey : "\(message.id):reasoning:\(partIndex)"
    }

    private var hasVisibleAssistantContent: Bool {
        Self.hasVisibleAssistantContent(in: cachedParts)
    }

    /// O(1) non-allocating visibility check used by `.contextMenu` instead of building
    /// `assistantArtifactText` on every bubble body evaluation.
    private var hasVisibleAssistantText: Bool {
        guard !isUser else { return false }
        return cachedParts.contains { part in
            guard let textPart = part as? UIMessagePart.Text else { return false }
            let raw = textPart.text
            guard raw.contains(where: { !$0.isWhitespace }) else { return false }
            if !raw.utf8.contains(0x3C) { return true }
            return stripAssistantBubbleSplitMarkers(text: raw).contains(where: { !$0.isWhitespace })
        }
    }

    static func shouldRenderReasoningCard(_ reasoning: UIMessagePart.Reasoning) -> Bool {
        !ReasoningMetadataKt.isEmptyProtocolReasoning(reasoning: reasoning)
    }

    static func firstVisibleReasoningIndex(in parts: [UIMessagePart]) -> Int? {
        parts.firstIndex { part in
            guard let reasoning = part as? UIMessagePart.Reasoning else { return false }
            return shouldRenderReasoningCard(reasoning)
        }
    }

    static func hasVisibleAssistantContent(in parts: [UIMessagePart]) -> Bool {
        parts.contains { part in
            if let text = part as? UIMessagePart.Text {
                return text.text.contains { !$0.isWhitespace }
                    && stripAssistantBubbleSplitMarkers(text: text.text).contains { !$0.isWhitespace }
            }
            if let reasoning = part as? UIMessagePart.Reasoning {
                return shouldRenderReasoningCard(reasoning)
            }
            return true
        }
    }

    private var nonEmptyTextPartCount: Int {
        cachedParts.reduce(0) { count, part in
            guard let text = part as? UIMessagePart.Text, !text.text.isEmpty else { return count }
            return count + 1
        }
    }

    private func toolPart(toolCallId: String) -> UIMessagePart.Tool? {
        cachedParts.lazy
            .compactMap { $0 as? UIMessagePart.Tool }
            .first { $0.toolCallId == toolCallId }
    }

    private static func partsAnimationKey(
        for parts: [UIMessagePart],
        isLiveStream: Bool,
        streamingFrontendArtifacts: [Int: IOSStreamingFrontendArtifact]
    ) -> String {
        parts.enumerated().map { index, part in
            partAnimationKey(
                part,
                partIndex: index,
                isLiveStream: isLiveStream,
                streamingFrontendArtifacts: streamingFrontendArtifacts
            )
        }.joined(separator: "|")
    }

    private static func partAnimationKey(
        _ part: UIMessagePart,
        partIndex: Int,
        isLiveStream: Bool,
        streamingFrontendArtifacts: [Int: IOSStreamingFrontendArtifact]
    ) -> String {
        if let tool = part as? UIMessagePart.Tool {
            let toolFacts = NativeTimelineToolFactsCache.facts(for: tool)
            return "tool:\(toolFacts.toolCallId):\(toolFacts.outputIsEmpty):\(toolFacts.directImageCount)"
        }
        if let miniApp = part as? UIMessagePart.MiniApp {
            return "mini_app:\(miniApp.appId):\(miniApp.version):\(miniApp.htmlHash ?? "")"
        }
        if isLiveStream,
           let text = part as? UIMessagePart.Text,
           let artifact = streamingFrontendArtifacts[partIndex] {
            // Coarse key so streaming length growth does not thrash every token.
            return "frontend_stream:\(artifact.rawValue):\(text.text.count / 64)"
        }
        return String(describing: type(of: part))
    }

    private var assistantArtifactText: String? {
        guard !isUser else { return nil }
        let text = cachedParts.compactMap { part -> String? in
            guard let textPart = part as? UIMessagePart.Text else { return nil }
            let cleaned = stripAssistantBubbleSplitMarkers(text: textPart.text)
            let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : cleaned
        }
        .joined(separator: "\n\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private func saveAssistantMessageToWorkspace() {
        guard let text = assistantArtifactText else { return }
        do {
            _ = try workspaceStore.saveArtifact(
                title: artifactTitle(for: text),
                content: text,
                type: .chat,
                sourceKind: "chat_message",
                sourceId: String(describing: message.id)
            )
            workspaceSaveAlert = .saved
        } catch {
            workspaceSaveAlert = .failed(error.localizedDescription)
        }
    }

    private func artifactTitle(for text: String) -> String {
        let firstLine = text
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let firstLine, !firstLine.isEmpty else { return "Chat Artifact" }
        return String(firstLine.prefix(80))
    }

    private static func reasoningDurationSeconds(_ reasoning: UIMessagePart.Reasoning) -> Double? {
        guard let end = reasoning.finishedAt else { return nil }
        let start = instantToDate(reasoning.createdAt)
        let endDate = instantToDate(end)
        return max(0, endDate.timeIntervalSince(start))
    }

    static func instantToDate(_ instant: KotlinInstant) -> Date {
        Date(timeIntervalSince1970:
            Double(instant.epochSeconds) + Double(instant.nanosecondsOfSecond) / 1_000_000_000)
    }
}

private enum WorkspaceSaveAlert: Identifiable {
    case saved
    case failed(String)

    var id: String {
        switch self {
        case .saved: "saved"
        case .failed(let message): "failed-\(message)"
        }
    }

    var title: String {
        switch self {
        case .saved: "已保存"
        case .failed: "保存失败"
        }
    }

    var message: String {
        switch self {
        case .saved:
            "助手回复已保存到 Workspace。"
        case .failed(let message):
            message
        }
    }
}

/// Avoids `.transformEnvironment` closure allocation (which dirties all descendant
/// Markdown blocks on every delta) by publishing an Equatable `ChatStreamingTailCoordinator?`.
private struct ChatMultiBubbleTailCoordinatorModifier: ViewModifier {
    let disablesCoordinator: Bool
    @Environment(\.chatStreamingTailCoordinator) private var coordinator

    func body(content: Content) -> some View {
        content.environment(\.chatStreamingTailCoordinator, disablesCoordinator ? nil : coordinator)
    }
}

private struct ChatSegmentedHeaderEntranceModifier: ViewModifier {
    let key: String
    let enabled: Bool
    var ready: Bool = true

    func body(content: Content) -> some View {
        content.chatLiveEntrance(key: key, isLive: enabled, ready: ready)
    }
}

/// Keeps finalized historical bubbles free of persistent `.clipShape` masks while preserving
/// exact view identity for active/last bubbles that transition out of `awaitingSegmentedFirstBlock`.
private struct ChatSegmentedCollapseClipModifier: ViewModifier {
    let awaitingSegmentedFirstBlock: Bool
    let isLiveOrLast: Bool
    @State private var needsClipHost: Bool

    init(awaitingSegmentedFirstBlock: Bool, isLiveOrLast: Bool) {
        self.awaitingSegmentedFirstBlock = awaitingSegmentedFirstBlock
        self.isLiveOrLast = isLiveOrLast
        _needsClipHost = State(initialValue: awaitingSegmentedFirstBlock || isLiveOrLast)
    }

    func body(content: Content) -> some View {
        Group {
            if needsClipHost || awaitingSegmentedFirstBlock {
                content
                    .clipShape(Rectangle().inset(by: awaitingSegmentedFirstBlock ? 0 : -24))
            } else {
                content
            }
        }
        .onChange(of: awaitingSegmentedFirstBlock, initial: true) { _, awaiting in
            if awaiting && !needsClipHost { needsClipHost = true }
        }
        .onChange(of: isLiveOrLast, initial: true) { _, liveOrLast in
            if liveOrLast && !needsClipHost { needsClipHost = true }
        }
    }
}

/// Keeps finalized historical bubbles free of `.onGeometryChange` while latching live/segmented
/// bubbles onto a stable observer branch for `616bac5e` fade-in readiness.
private struct ChatBubbleContentReadinessModifier: ViewModifier {
    let waitsForContent: Bool
    let onReady: () -> Void
    @State private var needsObserverHost: Bool

    init(waitsForContent: Bool, onReady: @escaping () -> Void) {
        self.waitsForContent = waitsForContent
        self.onReady = onReady
        _needsObserverHost = State(initialValue: waitsForContent)
    }

    func body(content: Content) -> some View {
        Group {
            if needsObserverHost || waitsForContent {
                content
                    .onGeometryChange(for: Bool.self) { proxy in
                        waitsForContent && proxy.size.height > 0.5
                    } action: { hasContent in
                        guard hasContent else { return }
                        onReady()
                    }
            } else {
                content
            }
        }
        .onChange(of: waitsForContent, initial: true) { _, waiting in
            if waiting && !needsObserverHost { needsObserverHost = true }
        }
    }
}

/// Isolated context-menu leaf so historical message bubbles never subscribe to
/// `IOSTTSPlayer.shared` or `VoiceCallRuntimeRegistry.shared`.
private struct MessageBubbleSpeakContextMenuButton: View {
    let message: UIMessage

    var body: some View {
        if !VoiceCallRuntimeRegistry.shared.hasActiveCall {
            let currentMessageId = ChatMessageProjector.messageId(for: message)
            let isSpeakingThis = IOSTTSPlayer.shared.isSpeaking && IOSTTSPlayer.shared.speakingMessageId == currentMessageId
            Button {
                IOSTTSPlayer.shared.toggleSpeakMessage(
                    messageId: currentMessageId,
                    text: MessageBubbleView.copyText(for: message)
                )
            } label: {
                Label(
                    isSpeakingThis ? "停止朗读" : "朗读",
                    systemImage: isSpeakingThis ? "stop.circle" : "speaker.wave.2"
                )
            }
        }
    }
}


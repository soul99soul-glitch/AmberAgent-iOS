import Foundation
import CryptoKit
import Observation
import OSLog
import SwiftUI
@preconcurrency import Shared

extension Model {
    var withoutBuiltInTools: Model {
        guard !tools.isEmpty else { return self }
        return Model(modelId: modelId, displayName: displayName, id: id, type: type,
                     customHeaders: customHeaders, customBodies: customBodies,
                     inputModalities: inputModalities, outputModalities: outputModalities,
                     abilities: abilities, tools: Set<BuiltInTools>(), contextWindowTokens: contextWindowTokens,
                     maxOutputTokens: maxOutputTokens, metadataLabel: metadataLabel,
                     supportedReasoningLevels: supportedReasoningLevels, providerOverwrite: providerOverwrite,
                     abilitiesExplicit: abilitiesExplicit)
    }

    var taskAbilities: [ModelAbility] {
        guard type == .chat else { return [] }
        if abilitiesExplicit { return abilities }
        return ModelRegistry.shared.chatAbilities(modelId: modelId, stored: abilities)
    }

    var supportsToolCalls: Bool { taskAbilities.contains(.tool) }

    var resolvingTaskAbilities: Model {
        let inferred = taskAbilities
        guard inferred != abilities else { return self }
        return Model(modelId: modelId, displayName: displayName, id: id, type: type,
                     customHeaders: customHeaders, customBodies: customBodies,
                     inputModalities: inputModalities, outputModalities: outputModalities,
                     abilities: inferred, tools: tools, contextWindowTokens: contextWindowTokens,
                     maxOutputTokens: maxOutputTokens, metadataLabel: metadataLabel,
                     supportedReasoningLevels: supportedReasoningLevels, providerOverwrite: providerOverwrite,
                     abilitiesExplicit: abilitiesExplicit)
    }
}

enum TaskModelSlot: String, CaseIterable {
    case voice, compression, vision, automation

    static let automationModelKey = "app.amber.ios.automationModelID"
    static let voiceModelKey = "app.amber.ios.voiceChatModelID"
    static let follow = "follow"
    var key: String { "app.amber.ios.reasoning." + rawValue }
    var initial: String { self == .voice || self == .automation ? Self.follow : ComposerReasoningOption.off.rawValue }

    static func options(_ model: Model, _ provider: ProviderSetting) -> [ComposerReasoningOption] {
        let resolved = model.resolvingTaskAbilities
        guard resolved.abilities.contains(.reasoning) else { return [] }
        return resolved.reasoningOptions(provider: provider).map { ComposerReasoningOption(reasoningLevel: $0.level) }
    }

    // Keep the stored preference across model switches. Display and send only a supported level.
    func choice(_ saved: String, options: [ComposerReasoningOption]) -> String {
        if saved == Self.follow || options.contains(where: { $0.rawValue == saved }) { return saved }
        if self == .voice || self == .automation { return Self.follow }
        return Self.minimum(options).rawValue
    }

    private static func minimum(_ options: [ComposerReasoningOption]) -> ComposerReasoningOption {
        [.off, .low, .medium, .high, .xhigh, .max, .auto].first(where: options.contains) ?? .off
    }

    @MainActor
    func options(in settings: Settings, defaults: UserDefaults) -> [ComposerReasoningOption] {
        if self == .automation {
            guard let target = IOSAutomationModel.target(in: settings, defaults: defaults) else { return [] }
            return Self.options(target.model, target.provider)
        }
        if self == .voice {
            guard let target = VoiceChatTarget.current(in: settings, defaults: defaults) else { return [] }
            return Self.options(target.model, target.provider)
        }
        let id = self == .vision ? settings.ocrModelId : settings.compressModelId
        return ModelDefaultsView.levels(for: id, in: settings)
    }

    func level(settings: Settings, model: Model, provider: ProviderSetting, defaults: UserDefaults = .standard) -> ReasoningLevel {
        let options = Self.options(model, provider)
        guard !options.isEmpty else { return .off }
        let raw = choice(defaults.string(forKey: key) ?? initial, options: options)
        if let explicit = ComposerReasoningOption(rawValue: raw) { return explicit.reasoningLevel }
        let chat = IosSettingsMutations.shared.currentAssistantReasoningLevel(settings: settings)
        return options.contains(where: { $0.reasoningLevel == chat }) ? chat : Self.minimum(options).reasoningLevel
    }
}

@MainActor
struct VoiceChatTarget {
    let model: Model
    let provider: ProviderSetting

    static func resolve(in settings: Settings, selectedID: String) -> VoiceChatTarget? {
        func target(_ model: Model?) -> VoiceChatTarget? {
            guard let model, model.type == .chat,
                  let provider = ChatProviderConfiguration.provider(for: model, providers: settings.providers),
                  ChatProviderConfiguration.issue(for: model, provider: provider) == nil else { return nil }
            return VoiceChatTarget(model: model.resolvingTaskAbilities, provider: provider)
        }
        if !selectedID.isEmpty, let id = IOSOrchestrationLaunchPolicy.parseKotlinUuid(selectedID),
           let selected = target(settings.findModelById(uuid: id)) { return selected }
        return target(settings.getCurrentChatModel())
    }

    static func current(in settings: Settings, defaults: UserDefaults = .standard) -> VoiceChatTarget? {
        resolve(in: settings, selectedID: defaults.string(forKey: TaskModelSlot.voiceModelKey) ?? "")
    }
}

/// Suggestions have a single cancellable request for the visible composer.
@MainActor
final class ChatSuggestionRequestOwner {
    private(set) var token: UUID?
    var task: Task<Void, Never>?
    var host = "local"
    var source: ChatSuggestionSource?
    var sourceIsCurrent: (@MainActor () -> Bool)?
    var cached: (source: ChatSuggestionSource, suggestions: [String], modelID: String)?
    var feedback = ChatSuggestionFeedbackSession()

    func begin(source: ChatSuggestionSource? = nil) -> UUID {
        task?.cancel()
        let next = UUID()
        token = next
        self.source = source
        return next
    }

    func invalidate() {
        task?.cancel()
        task = nil
        token = nil
        source = nil
        sourceIsCurrent = nil
    }

    func finish(ifCurrent requestToken: UUID) -> Bool {
        guard token == requestToken else { return false }
        task = nil
        token = nil
        return true
    }
}

extension ChatViewModel {

    // MARK: - Auxiliary generation (title + chat suggestions + list preview)

    /// 一轮生成完成后触发:总是尝试生成对话建议与列表浓缩预览;首轮(仅 1 条用户消息)再生成标题。
    /// 工具审批暂停期间(有 pending approval)不触发;最后一条非助手消息也不触发。
    func onGenerationCompleted(state: ChatConversationRunState) {
        guard state.pendingMemoryApproval == nil, state.pendingSearchApproval == nil,
              state.pendingWebMountApproval == nil, state.pendingWorkspaceApproval == nil,
              state.pendingIshHandoffApproval == nil,
              state.pendingMcpApproval == nil,
              state.pendingCouncilApproval == nil,
              state.pendingAskUser == nil,
              state.pendingRecipeApproval == nil else { return }
        if let conversationId = state.conversationId {
            let compactSummary = state.contextCompactState.status == .completed
                ? state.contextCompactState.summary
                : nil
            conversationStore?.recapGenerator.schedule(
                conversationID: conversationId,
                messages: state.messages,
                settings: sharedSettings,
                compactSummary: compactSummary
            )
        }
        guard let last = state.messages.last, last.role == MessageRole.assistant,
              !last.toText().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        syncSoulFromCompletedTurnIfNeeded(state: state)

        if isCurrentConversation(state.conversationId) { generateChatSuggestions(state: state) }
        let userMessageCount = state.messages.filter { $0.role == MessageRole.user }.count
        if userMessageCount >= 1 { generateConversationTitle(state: state) }
        // 与标题共用 titleModelId；后台成功路径走同一 generator。
        generateConversationListPreview(state: state)
    }

    func finishCompletionFeedback(
        state: ChatConversationRunState,
        runID: String,
        succeeded: Bool,
        messages: [UIMessage],
        isVoiceCall: Bool = false
    ) {
        guard succeeded, !isVoiceCall, isCurrentConversation(state.conversationId),
              !state.isOrchestratedChild, state.waitingForChildRunId == nil,
              let last = messages.last, last.role == MessageRole.assistant,
              ChatMessageProjector.isVisibleInTimeline(last) else {
            state.completionFeedback.finishWithoutFeedback(runID: runID)
            return
        }
        let projectedDisplayTexts = IOSSubAgentOutputProjection.displayTexts(in: last)
        let genUIEnabled = sharedSettings.snapshot.agentRuntime.generativeUi.enabled
        let textParts: [Int: String] = Dictionary(uniqueKeysWithValues: last.parts.enumerated().compactMap { index, part in
            guard let text = part as? UIMessagePart.Text else { return nil }
            if genUIEnabled,
               let rawSurface = IOSGenUIWave2Runtime.textSurfaceJSON(in: text),
               GenUINativeSurface.decodeValidated(from: rawSurface) != nil {
                return nil
            }
            let displayed = projectedDisplayTexts[index] ?? text.text
            guard !displayed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return (index, displayed)
        })
        state.completionFeedback.complete(
            runID: runID, messageID: last.id.toHexDashString(), textParts: textParts
        )
    }

    /// 兜底：若用户在本轮明确要求改人设/写入 soul，但模型仅在回复中答应而漏调 `agent_soul_update`，
    /// 自动把新设定同步进 `AgentSoulStore.shared`，确保顶部形象人设立即生效。
    private func syncSoulFromCompletedTurnIfNeeded(state: ChatConversationRunState) {
        let conversationId = state.conversationId?.toHexDashString()
        guard !state.isOrchestratedChild,
              AmberHubStore.shared.allowsGlobalMemory(conversationId: conversationId) else {
            return
        }
        let messages = state.messages
        guard let lastUserIdx = messages.lastIndex(where: { $0.role == MessageRole.user }) else { return }
        let trailingSlice = messages[lastUserIdx...]
        let didCallSoulUpdateTool = trailingSlice.contains { msg in
            msg.parts.contains { part in
                guard let tool = part as? UIMessagePart.Tool else { return false }
                return tool.toolName == AgentSoulToolCatalog.updateToolName
            }
        }
        guard !didCallSoulUpdateTool else { return }
        let userText = messages[lastUserIdx].toText().trimmingCharacters(in: .whitespacesAndNewlines)
        let assistantText = trailingSlice
            .filter { $0.role == MessageRole.assistant }
            .map { $0.toText().trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        let recentContext = messages.prefix(lastUserIdx).suffix(4)
            .map { $0.toText().trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        _ = AgentSoulCloudBridge.syncFromTurnIfNeeded(
            userText: userText,
            assistantText: assistantText,
            recentConversationContext: recentContext,
            isOrchestratedChild: state.isOrchestratedChild,
            conversationId: conversationId,
            store: AgentSoulStore.shared
        )
    }

    /// 辅助模型:优先用指定的辅助模型,未设置时回退当前聊天模型(对齐 Android resolveTaskChatModel)。
    func resolveAuxModel(_ auxId: KotlinUuid) -> Model? {
        sharedSettings.snapshot.findModelById(uuid: auxId) ?? sharedSettings.snapshot.getCurrentChatModel()
    }

    /// 最近 [maxMessages] 条消息拼成带角色前缀的文本,填入提示词的 {content}。
    private func auxConversationText(maxMessages: Int, messages source: [UIMessage]? = nil) -> String {
        (source ?? messages).suffix(maxMessages).compactMap { message -> String? in
            let text = message.toText().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let role: String
            switch message.role {
            case MessageRole.user: role = "User"
            case MessageRole.assistant: role = "Assistant"
            default: return nil
            }
            return "\(role): \(text)"
        }.joined(separator: "\n\n")
    }

    func auxLocaleName() -> String {
        Locale.current.localizedString(forIdentifier: Locale.current.identifier) ?? Locale.current.identifier
    }

    /// 用辅助模型跑一次单轮文本生成(OpenAIKmpProviderAdapter 内部按服务商类型分发 OpenAI/Claude)。
    func runAuxModel(model: Model, prompt: String, conversationId: KotlinUuid?, maxTokens: KotlinInt? = nil, temperature: KotlinFloat? = nil,
                     reasoningLevel: ReasoningLevel = .off) async -> String? {
        let snapshot = sharedSettings.snapshot
        guard let provider = ChatProviderConfiguration.provider(
            for: model,
            providers: snapshot.providers
        ), ChatProviderConfiguration.issue(for: model, provider: provider) == nil else { return nil }
        let assistant = snapshot.getCurrentAssistant()
        let params = Self.makeAuxiliaryTextGenerationParams(
            model: model,
            assistantHeaders: ChatProviderConfiguration.requestHeaders(
                for: provider,
                assistant: assistant.customHeaders,
                model: model.customHeaders,
                conversationId: conversationId?.toHexDashString()
            ),
            assistantBodies: assistant.customBodies, maxTokens: maxTokens, temperature: temperature, reasoningLevel: reasoningLevel
        )
        do {
            let chunk = try await auxiliaryTextProvider.generateText(
                providerSetting: provider,
                messages: [UIMessage.companion.user(prompt: prompt)],
                params: params
            )
            return chunk.choices.first?.message?.toText().trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return nil
        }
    }

    static func refreshPersonaStatus(_ owner: PersonaStatusOwner, settings: IOSSharedSettingsStore,
                                    soul: AgentSoulStore, recent: [String], latest: String, addition: Bool,
                                    conversationId: KotlinUuid?, fallbackModel: Model?,
                                    provider client: any IOSAgentTextProvider) {
        let snapshot = settings.snapshot
        guard let model = snapshot.findModelById(uuid: snapshot.titleModelId) ?? fallbackModel else {
            owner.clear()
            return
        }
        let assistant = snapshot.getCurrentAssistant()
        let persona = [soul.tagline, soul.soulPrompt, assistant.systemPrompt].joined(separator: "\n")
        owner.refresh(assistant: soul.isDefault ? assistant.name : soul.displayName,
                      persona: persona, recent: recent, latest: latest, isAddition: addition) { prompt in
            guard let provider = ChatProviderConfiguration.provider(for: model, providers: snapshot.providers),
                  ChatProviderConfiguration.issue(for: model, provider: provider) == nil else { return nil }
            let headers = ChatProviderConfiguration.requestHeaders(for: provider, assistant: assistant.customHeaders,
                model: model.customHeaders, conversationId: conversationId?.toHexDashString())
            let params = model.personaStatusParams(headers: headers)
            let step = IOSAgentProviderStep(provider: client)
            guard let request = try? await step.prepareStepRequest(providerSetting: provider, params: params),
                  !Task.isCancelled else { return nil }
            return await Self.streamPersonaStatusText(
                step: step,
                request: request,
                prompt: prompt
            )
        }
    }

    /// Stream at most one non-empty line or 32 characters, cancelling the transport early when providers ignore max_tokens.
    static func streamPersonaStatusText(
        step: IOSAgentProviderStep,
        request: IOSAgentProviderStep.PreparedStepRequest,
        prompt: String
    ) async -> String? {
        let (stream, continuation) = AsyncStream<String?>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let streamTask = Task {
            let chunk = try? await step.streamStep(
                request: request,
                messages: [.companion.user(prompt: prompt)],
                citationTracker: nil,
                onAssistantStage: nil,
                onAssistantText: { text in
                    if let early = PersonaStatusOwner.earlyStopChunk(from: text) {
                        continuation.yield(early)
                        continuation.finish()
                    }
                },
                onAssistantReasoning: nil,
                onAssistantMessageSnapshot: nil
            )
            continuation.yield(chunk?.choices.first?.message?.toText())
            continuation.finish()
        }
        defer {
            streamTask.cancel()
            continuation.finish()
        }
        return await withTaskCancellationHandler {
            for await value in stream {
                return value
            }
            return nil
        } onCancel: {
            streamTask.cancel()
            continuation.finish()
        }
    }

    /// Resolves the model, provider, and lowest reasoning level for the parallel immediate-ack bypass.
    /// Prefers the existing `titleModelId` auxiliary slot; falls back to the active session model with
    /// `reasoning = OFF` (or lowest supported level when the model cannot disable reasoning).
    static func resolveImmediateAckTarget(
        settings: Settings,
        fallbackModel: Model?
    ) -> (model: Model, provider: ProviderSetting, reasoningLevel: ReasoningLevel)? {
        let candidates = [settings.findModelById(uuid: settings.titleModelId), fallbackModel].compactMap { $0 }
        for model in candidates {
            guard let provider = ChatProviderConfiguration.provider(for: model, providers: settings.providers),
                  ChatProviderConfiguration.issue(for: model, provider: provider) == nil else { continue }
            let supported = model.reasoningOptions(provider: provider).map(\.level)
            let level: ReasoningLevel
            if !model.abilities.contains(.reasoning) || supported.isEmpty || supported.contains(.off) {
                level = .off
            } else {
                level = [ReasoningLevel.low, .auto_, .medium].first { supported.contains($0) } ?? supported[0]
            }
            return (model, provider, level)
        }
        return nil
    }

    static func refreshImmediateAck(
        _ owner: PersonaStatusOwner,
        settings: IOSSharedSettingsStore,
        soul: AgentSoulStore,
        recent: [String],
        latest: String,
        enabledCapabilityDomains: [String],
        addition: Bool,
        conversationId: KotlinUuid?,
        fallbackModel: Model?,
        provider client: any IOSAgentTextProvider,
        onPublish: @escaping @MainActor (String) -> Void
    ) {
        let snapshot = settings.snapshot
        guard let target = Self.resolveImmediateAckTarget(settings: snapshot, fallbackModel: fallbackModel) else {
            return
        }
        let assistant = snapshot.getCurrentAssistant()
        let persona = [soul.tagline, soul.soulPrompt, assistant.systemPrompt].joined(separator: "\n")
        owner.refreshImmediateAck(
            contract: SoulPromptV2Catalog.shared.IMMEDIATE_ACK_CONTRACT,
            assistant: soul.isDefault ? assistant.name : soul.displayName,
            persona: persona,
            recent: recent,
            latest: latest,
            enabledCapabilityDomains: enabledCapabilityDomains,
            isAddition: addition,
            onPublish: onPublish
        ) { prompt in
            let headers = ChatProviderConfiguration.requestHeaders(
                for: target.provider,
                assistant: assistant.customHeaders,
                model: target.model.customHeaders,
                conversationId: conversationId?.toHexDashString()
            )
            let params = target.model.immediateAckParams(
                headers: headers,
                reasoningLevel: target.reasoningLevel
            )
            let step = IOSAgentProviderStep(provider: client)
            guard let request = try? await step.prepareStepRequest(providerSetting: target.provider, params: params),
                  !Task.isCancelled else { return nil }
            return await Self.streamImmediateAckText(step: step, request: request, prompt: prompt)
        }
    }

    /// Wait for the terminal reason before publishing. A newline can precede a length stop.
    static func streamImmediateAckText(
        step: IOSAgentProviderStep,
        request: IOSAgentProviderStep.PreparedStepRequest,
        prompt: String
    ) async -> String? {
        let (stream, continuation) = AsyncStream<String?>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let streamTask = Task {
            let chunk = try? await step.streamStep(
                request: request,
                messages: [.companion.user(prompt: prompt)],
                citationTracker: nil,
                onAssistantStage: nil,
                onAssistantText: { text in
                    if text.count >= 96 {
                        continuation.yield(nil)
                        continuation.finish()
                    }
                },
                onAssistantReasoning: nil,
                onAssistantMessageSnapshot: nil
            )
            if let chunk, !ChatGenerationSupport.reachedOutputLimit(chunk) {
                continuation.yield(chunk.choices.first?.message?.toText())
            }
            continuation.finish()
        }
        defer {
            streamTask.cancel()
            continuation.finish()
        }
        return await withTaskCancellationHandler {
            for await value in stream {
                return value
            }
            return nil
        } onCancel: {
            streamTask.cancel()
            continuation.finish()
        }
    }

    func refreshPersonaStatus(for slot: ChatAsyncTaskSlot, latest: String, addition: Bool) {
        let messages = addition ? slot.currentTranscript[...] : slot.baselineMessages.dropLast()
        let recent = messages.reversed().lazy.compactMap { message -> String? in
            guard message.role == .user || message.role == .assistant else { return nil }
            let text = message.parts.compactMap { ($0 as? UIMessagePart.Text)?.text }
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return "\(message.role == .user ? "user" : "assistant"): \(text)"
        }.prefix(4).reversed()
        let recentList = Array(recent)
        Self.refreshPersonaStatus(slot.personaStatus, settings: sharedSettings, soul: agentSoulStore,
                                 recent: recentList, latest: latest, addition: addition,
                                 conversationId: slot.conversationId, fallbackModel: slot.params.model,
                                 provider: auxiliaryTextProvider)
        let isVoiceDelegation = slot.onVoiceUpdate != nil
            || slot.baselineMessages.last(where: { $0.role == .user }).map(ChatMessageProjector.isVoiceDelegationTrigger) == true
        guard !slot.suppressTools, slot.voiceCallId == nil, !isVoiceDelegation, slot.handoffAutoGreetKey == nil else { return }
        let capabilityDomains = Self.immediateAckCapabilityDomains(for: slot, settings: sharedSettings)
        Self.refreshImmediateAck(
            slot.personaStatus,
            settings: sharedSettings,
            soul: agentSoulStore,
            recent: recentList,
            latest: latest,
            enabledCapabilityDomains: capabilityDomains,
            addition: addition,
            conversationId: slot.conversationId,
            fallbackModel: slot.params.model,
            provider: auxiliaryTextProvider
        ) { [weak self, weak slot] ackText in
            guard let self, let slot, !slot.isTerminal else { return }
            self.publishImmediateAckBubble(ackText, for: slot, isAddition: addition)
        }
    }

    private func publishImmediateAckBubble(_ ackText: String, for slot: ChatAsyncTaskSlot, isAddition: Bool) {
        guard !slot.isTerminal else { return }
        if !isAddition, slot.hasMainVisibleBodyArrived { return }
        guard let run = runRegistry.existingRun(for: slot.conversationId) else { return }
        let state = run.state
        if isAddition {
            guard slot.personaFollowupID != nil else { return }
            // Interjection ack updates the single-line status cleanly without colliding with Round 0 Step 0 text.
            slot.personaStatus.publishPhrase(ackText)
            if isCurrentConversation(state.conversationId) {
                runActivityRevision &+= 1
            }
            return
        }
        guard slot.emittedImmediateAckText == nil else { return }
        slot.emittedImmediateAckText = ackText
        slot.personaStatus.clearPhraseOnly()
        let messageId = slot.emittedImmediateAckMessageId ?? KotlinUuid.companion.random()
        slot.emittedImmediateAckMessageId = messageId
        let ackMessage = UIMessage(
            id: messageId,
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: ackText, metadata: nil)],
            annotations: [],
            createdAt: IOSAgentToolEngine.nowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        slot.currentRoundAssistantMessageId = ChatMessageProjector.messageId(for: ackMessage)
        spliceTaskProvisionalAssistant(ackMessage, for: slot, into: state)
        if isCurrentConversation(state.conversationId) {
            bumpMessageRevision(reason: .streamDelta, lagAllowance: 1)
            runActivityRevision &+= 1
        }
    }

    private static func immediateAckCapabilityDomains(
        for slot: ChatAsyncTaskSlot,
        settings: IOSSharedSettingsStore
    ) -> [String] {
        let names = Set(slot.toolExposureBridge?.fullToolDeclarations().map(\.name) ?? slot.params.tools.map(\.name))
        guard !names.isEmpty else { return [] }
        var domains: [String] = []
        if names.contains(where: { IOSShortcutAuthoringToolCatalog.toolNames.contains($0) }) { domains.append("快捷指令") }
        if names.contains(where: { IOSWakeToolCatalog.toolNames.contains($0) }) { domains.append("定时监控") }
        if names.contains("generate_image") || settings.snapshot.enableWebSearch { domains.append("媒体") }
        if names.contains(IOSRelayToolCatalog.deviceListToolName) { domains.append("跨端") }
        if settings.isCapabilityGateEnabled(.workspace)
            && names.contains(where: { IOSWorkspaceToolCatalog.supportedToolNames.contains($0) }) { domains.append("工作区") }
        if names.contains(where: { IOSPhoneControlToolCatalog.isPhoneTool(name: $0) }) { domains.append("手机控制") }
        return domains
    }

    static func makeAuxiliaryTextGenerationParams(
        model: Model,
        assistantHeaders: [CustomHeader],
        assistantBodies: [CustomBody],
        maxTokens: KotlinInt? = nil, temperature: KotlinFloat? = nil, reasoningLevel: ReasoningLevel = .off
    ) -> TextGenerationParams {
        TextGenerationParams(
            model: model,
            temperature: temperature,
            topP: nil,
            maxTokens: maxTokens,
            tools: [],
            reasoningLevel: reasoningLevel,
            customHeaders: assistantHeaders,
            customBody: assistantBodies + model.customBodies
        )
    }

    private func generateConversationTitle(state: ChatConversationRunState) {
        let snapshot = sharedSettings.snapshot
        guard let model = resolveAuxModel(snapshot.titleModelId),
              let conversationId = state.conversationId,
              let conversationStore,
              let expectedTitle = (conversationStore.currentConversation?.id == conversationId
                  ? conversationStore.currentConversation?.title
                  : nil) ?? conversationStore.summaries.first(where: { $0.id == conversationId })?.title else { return }
        let activeMessages = ChatEpisodeStore.shared.unsealedNonSystemMessages(
            for: conversationId.toHexDashString(),
            in: state.messages
        )
        let sourceMessages = activeMessages.isEmpty ? state.messages : activeMessages
        let content = auxConversationText(maxMessages: 4, messages: sourceMessages)
        guard !content.isEmpty else { return }
        let baseline = conversationStore.writeBaseline(for: conversationId)
        // 标题 LLM 顺带选 icon key：列表优先用它，避免事后猜标题关键词。
        let prompt = snapshot.titlePrompt
            .replacingOccurrences(of: "{locale}", with: auxLocaleName())
            .replacingOccurrences(of: "{content}", with: content)
            + HomeConversationIcon.llmIconInstructionBlock()
        Task { [weak self] in
            guard let self else { return }
            guard let raw = await self.runAuxModel(model: model, prompt: prompt, conversationId: conversationId) else { return }
            guard conversationStore.canApplyAuxiliaryResult(since: baseline) else { return }
            let parsed = Self.parseTitleAndIcon(raw)
            let title = Self.sanitizeTitle(parsed.title)
            // Title rename is optional (LLM may return only icon:). Icon write follows
            // rename success when a title is present — never after user rename mismatch.
            if !title.isEmpty {
                let renamed = await conversationStore.renameConversation(
                    id: conversationId,
                    title: title,
                    ifCurrentTitleMatches: expectedTitle
                )
                guard renamed else { return }
            }
            guard conversationStore.canApplyAuxiliaryResult(since: baseline) else { return }
            if let iconKey = parsed.iconKey {
                conversationStore.setListIconKey(id: conversationId, key: iconKey)
            }
        }
    }

    /// 列表浓缩预览：复用标题辅助模型（titleModelId → 当前聊天模型回退）。
    private func generateConversationListPreview(state: ChatConversationRunState) {
        guard let conversationId = state.conversationId,
              let conversationStore else { return }
        ConversationListPreviewGenerator.schedule(
            conversationId: conversationId,
            messages: state.messages,
            store: conversationStore,
            settings: sharedSettings
        )
    }

    func fillInputFromSuggestion(_ suggestion: String) {
        recordSuggestionFeedback(suggestionRequests.feedback.accept(suggestion))
        suggestionRequests.invalidate()
        inputText = suggestion
        chatSuggestions = []
    }

    func beginSuggestionRequest() -> UUID {
        suggestionRequests.begin()
    }

    func invalidateSuggestionRequest(reason: String = "context_changed", preserveCached: Bool = false) {
        recordSuggestionFeedback(suggestionRequests.feedback.dismiss(reason: reason))
        suggestionRequests.invalidate()
        if !preserveCached { suggestionRequests.cached = nil }
        chatSuggestions = []
    }

    func applySuggestions(
        _ suggestions: [String],
        requestToken: UUID,
        conversationId: KotlinUuid?
    ) {
        guard suggestionRequests.token == requestToken,
              inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let source = suggestionRequests.source
        if let source {
            guard source.host == suggestionRequests.host else { return }
            if source.host == "local" {
                guard isCurrentConversation(conversationId), !isGenerationActive,
                      messages.last.map({ String(describing: $0.id) }) == source.turn else { return }
            } else {
                guard suggestionRequests.sourceIsCurrent?() == true else { return }
            }
        } else {
            guard isCurrentConversation(conversationId), !isGenerationActive else { return }
        }
        _ = suggestionRequests.finish(ifCurrent: requestToken)
        publishSuggestions(Array(suggestions.prefix(ChatSuggestionFilter.maximumCount)), source: source,
                           modelID: suggestionRequests.cached?.modelID ?? "")
    }

    /// 清洗标题:取首行、去引号/首尾标点、限长。
    static func sanitizeTitle(_ raw: String) -> String {
        var title = raw
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty && !$0.lowercased().hasPrefix("icon:") })
            ?? ""
        title = title.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”『』「」《》 "))
        if title.count > 24 { title = String(title.prefix(24)) }
        return title
    }

    /// 解析标题 LLM 两行输出：`标题` + 可选 `icon:<key>`。
    static func parseTitleAndIcon(_ raw: String) -> (title: String, iconKey: String?) {
        let lines = raw
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var iconKey: String?
        var titleLines: [String] = []
        for line in lines {
            let lower = line.lowercased()
            if lower.hasPrefix("icon:") {
                let key = String(line.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                // 只存 catalog 规范化 slug，避免 lower 后的 camelCase 回读失败。
                if let canonical = HomeConversationIcon.canonicalLLMKey(key) {
                    iconKey = canonical
                }
                continue
            }
            titleLines.append(line)
        }
        return (titleLines.first ?? "", iconKey)
    }

    /// 清洗列表浓缩预览：与 `ConversationListPreviewGenerator.sanitize` 同源。
    static func sanitizeListPreview(_ raw: String) -> String {
        ConversationListPreviewGenerator.sanitize(raw)
    }

}

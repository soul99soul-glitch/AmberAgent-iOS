import SwiftUI
@preconcurrency import Shared

extension ChatView {
    /// Builds the pure boolean signal snapshot for the 7-state top-bar 40pt liquid glass dock.
    /// Evaluated inside `ChatTopBarTrailingDockLeaf` so scroll-off-bottom, typing, and gateway updates
    /// never invalidate `ChatView.body`.
    static func resolveTopBarDockSignals(context: ChatTopBarDynamicDockContext) -> ChatTopBarDockSignals {
        let store = MacGatewayStore.shared
        let signalsController = context.topBarDynamicSignals
        let viewModel = context.viewModel
        let dismissed = signalsController.dismissedIDs
        let isLocalTimelineActive = !context.isCloudHostActive

        // L1-1: Approval
        let tasks = isLocalTimelineActive
            ? store.tasksForDock(conversationId: viewModel.currentConversationId?.toHexDashString()) : []
        let deviceTask = tasks.first { $0.id == signalsController.selectedDeviceTaskID } ?? tasks.first
        let pendingCrossDevice = store.allPendingCrossDeviceApprovals.first { item in
            !dismissed.contains("approval:\(item.id)") && deviceTask?.matches(item) != true
        }
        let offscreenAskUserID = (isLocalTimelineActive && signalsController.isViewportScrolledOffBottom)
            ? viewModel.pendingAskUser?.id
            : nil
        let awaitingNotice = context.conversationActivityCenter.notices.first {
            $0.kind == .awaitingUser && !dismissed.contains("approval:notice:\($0.conversationId)")
        }

        // L1-2: Emergency Stop (local phone control takeover or active WebMount takeover outside live control)
        let phoneOwner = isLocalTimelineActive ? viewModel.phoneControl.ownerRunID : nil
        let phoneTakeoverActive = phoneOwner != nil && [.starting, .ready, .pairing].contains(viewModel.phoneControl.phase)
        let webMountTakeoverActive = isLocalTimelineActive && context.isWebMountTakeoverActive
        let isTakeoverActive = phoneTakeoverActive || webMountTakeoverActive
        let takeoverLabel: String? = phoneTakeoverActive
            ? "急停本机代操作"
            : (webMountTakeoverActive ? "急停浏览器接管" : nil)

        // L1-3: Recoverable Retry (auth / 429 / network)
        var recoverableFailureID: String? = nil
        var recoverableFailureReason: String? = nil
        if isLocalTimelineActive,
           let failID = context.failureMessageID,
           !viewModel.isGenerationActive,
           let reason = context.recoverableFailureReason {
            recoverableFailureID = failID
            recoverableFailureReason = reason
        }
        let hasRetried = recoverableFailureID.map { signalsController.retriedFailureIDs.contains($0) } ?? false

        // L2-4: Cross-Device Continuity
        let continuityCandidate = ChatTopBarDynamicSignalController.resolveContinuityCandidate(
            handoffs: store.allIncomingHandoffs,
            checkpoints: store.remoteSessionCheckpoints,
            relays: store.relayInboxItems.filter { $0.sourceDeviceId != store.connection?.deviceId },
            capabilities: store.pairedDevicesCapabilities,
            dismissedIDs: dismissed
        )

        // L2-6: Amber Whisper
        let whisperCandidate = ChatTopBarDynamicSignalController.resolveWhisperCandidate(
            proactiveWhispers: store.pendingProactiveWhispers,
            notices: context.conversationActivityCenter.notices,
            voiceRecap: VoiceCallRuntimeRegistry.shared.lastCompletedRecapCandidate,
            dismissedIDs: dismissed
        )

        // L2-7: Conversation Afterglow
        let afterglowCandidate = isLocalTimelineActive ? signalsController.activeAfterglow : nil

        // L3-8: Offscreen High-Value Artifact from the current local turn
        let offscreenArtifact = (isLocalTimelineActive && signalsController.isLatestTurnArtifactOffscreen)
            ? signalsController.latestTurnArtifact
            : nil

        return ChatTopBarDockSignals(
            deviceTask: deviceTask,
            pendingCrossDeviceApproval: pendingCrossDevice,
            offscreenAskUserID: offscreenAskUserID,
            awaitingUserNotice: awaitingNotice,
            isTakeoverActiveOutsideLiveControl: isTakeoverActive,
            activeTakeoverID: phoneTakeoverActive ? phoneOwner : context.webMountTakeoverOwnerRunID,
            activeTakeoverLabel: takeoverLabel,
            recoverableFailureID: recoverableFailureID,
            recoverableFailureReason: recoverableFailureReason,
            hasRetriedFailure: hasRetried,
            continuityCandidate: continuityCandidate,
            dewdrop: signalsController.activeDewdrop,
            isUserTyping: viewModel.hasDraftText,
            whisperCandidate: whisperCandidate,
            afterglowCandidate: afterglowCandidate,
            offscreenArtifact: offscreenArtifact
        )
    }

    var resolvedTopBarDockSignals: ChatTopBarDockSignals {
        Self.resolveTopBarDockSignals(
            context: ChatTopBarDynamicDockContext(
                viewModel: viewModel,
                topBarDynamicSignals: topBarDynamicSignals,
                conversationActivityCenter: conversationActivityCenter,
                isCloudHostActive: isCloudHostActive,
                isWebMountTakeoverActive: displayedWebMountSession?.controlOwner == .agent
                    && !browserState.showWebMountDesktopBackends,
                webMountTakeoverOwnerRunID: displayedWebMountSession?.ownerRunId,
                failureMessageID: failureMessageID,
                recoverableFailureReason: topBarRecoverableFailureReason
            )
        )
    }

    /// Selects the latest high-value artifact produced in the current turn while excluding
    /// automation / remote-screen process screenshots (`ChatAutomationScreenshotGrouping.isAutomationScreenshotTool`).
    static func latestTurnOffscreenArtifact(
        messages: [UIMessage],
        index: ConversationArtifactIndex
    ) -> ChatTopBarOffscreenArtifact? {
        guard let lastUserIdx = messages.lastIndex(where: { $0.role == MessageRole.user }) else {
            return nil
        }
        let tailMessages = Array(messages[lastUserIdx...])
        let tailIds = Set(tailMessages.map(ChatMessageProjector.messageId(for:)))

        if let html = index.htmlPages.last(where: { tailIds.contains($0.source.messageID) }) {
            return ChatTopBarOffscreenArtifact(id: "artifact:\(html.id)", title: html.title, source: html.source)
        }
        if let file = index.files.last(where: { group in
            group.versions.last.map { tailIds.contains($0.source.messageID) } ?? false
        }), let version = file.versions.last {
            let name = (file.path as NSString).lastPathComponent
            return ChatTopBarOffscreenArtifact(id: "artifact:\(file.id)", title: name.isEmpty ? file.path : name, source: version.source)
        }

        // Build lookup of automation/process-screenshot tool calls in this turn so they never trigger the dock.
        var automationScreenshotToolIDs: Set<String> = []
        for message in tailMessages {
            for part in message.parts {
                guard let tool = part as? UIMessagePart.Tool else { continue }
                if ChatAutomationScreenshotGrouping.isAutomationScreenshotTool(tool, allowDiskLookup: false) {
                    automationScreenshotToolIDs.insert(tool.toolCallId)
                }
            }
        }
        if let img = index.images.last(where: { image in
            guard tailIds.contains(image.source.messageID) else { return false }
            if let toolCallID = image.source.toolCallID,
               automationScreenshotToolIDs.contains(toolCallID) {
                return false
            }
            return true
        }) {
            return ChatTopBarOffscreenArtifact(id: "artifact:\(img.id)", title: "生成的图片", source: img.source)
        }
        return nil
    }

    func updateLatestTurnArtifactForDynamicDock() {
        let artifact = Self.latestTurnOffscreenArtifact(
            messages: viewModel.messages,
            index: artifactShelf.index
        )
        topBarDynamicSignals.recordLatestTurnArtifact(artifact)
    }

    func updateAfterglowForDynamicDock() {
        guard scenePhase == .active, !isCloudHostActive, viewModel.inputText.isEmpty,
              let candidate = ChatTopBarDynamicSignalController.makeAfterglowCandidate(from: viewModel.messages) else {
            topBarDynamicSignals.clearAfterglow()
            return
        }
        topBarDynamicSignals.scheduleAfterglow(candidate)
    }

    func handleTopBarEmergencyStop() {
        if let runID = viewModel.phoneControl.ownerRunID, [.starting, .ready, .pairing].contains(viewModel.phoneControl.phase) {
            Task { @MainActor in
                _ = await viewModel.phoneControl.stop(runID: runID, returnToAmber: true)
                _ = viewModel.cancelGeneration(runId: runID)
            }
        } else if let runID = displayedWebMountSession?.ownerRunId {
            if !viewModel.cancelGeneration(runId: runID) {
                webMountController.releaseAgentOwnership(runId: runID)
            }
        }
        AmberHaptics.triggerCompletion(.warning)
    }

    func handleTopBarFallbackRetry() {
        guard let failID = failureMessageID else { return }
        topBarDynamicSignals.markFailureRetried(failID)
        // Switch to an available alternative configured chat model when possible, then regenerate in place.
        let currentModelId = settingsStore.modelId
        if let alt = sharedSettings.chatModelIds.first(where: { $0 != currentModelId }) {
            sharedSettings.selectChatModelAsDefault(alt)
            settingsStore.modelId = alt
        }
        if let errIndex = viewModel.messages.lastIndex(where: { ChatMessageProjector.messageId(for: $0) == failID }) {
            viewModel.regenerate(atMessageIndex: errIndex)
        } else if let lastAssistantIdx = viewModel.messages.lastIndex(where: { $0.role == MessageRole.assistant }) {
            viewModel.regenerate(atMessageIndex: lastAssistantIdx)
        }
        AmberHaptics.trigger(.selection)
    }

    func handleTopBarFocusLocalAskUser() {
        composerState.gateHighlightRequest = UUID()
        scrollToBottomSource = .button
        scrollToBottomTrigger &+= 1
    }

    func handleTopBarAcceptContinuity(_ candidate: ChatTopBarContinuityCandidate) {
        let store = MacGatewayStore.shared
        Task { @MainActor in
            switch candidate.source {
            case .handoff(let handoff):
                let ok = handoff.isUnifiedRoundtripRequest
                    ? await viewModel.ingestCrossDeviceRoundtripMessage(handoff, triggerReplyImmediately: true)
                    : await viewModel.continueFromCrossDeviceHandoffInCurrentConversation(handoff)
                if ok {
                    _ = await store.dismissIncomingHandoff(handoff)
                    topBarDynamicSignals.dismiss(id: candidate.id)
                    scrollToBottomSource = .button
                    scrollToBottomTrigger &+= 1
                }
            case .checkpoint(let checkpoint):
                if await viewModel.continueFromRemoteCheckpointInCurrentConversation(checkpoint) {
                    store.dismissRemoteSessionCheckpoint(deviceId: checkpoint.deviceId)
                    topBarDynamicSignals.dismiss(id: candidate.id)
                    scrollToBottomSource = .button
                    scrollToBottomTrigger &+= 1
                }
            case .relay(let relay):
                let originConversationID = currentConversationIdString
                if relay.kind == "clipboard" {
                    guard let client = store.client else { return }
                    do {
                        let received = try await client.getRelayItem(id: relay.id)
                        guard store.client === client, currentConversationIdString == originConversationID else { return }
                        guard let text = received.text?.nilIfBlank else { throw MacGatewayError.invalidResponse }
                        let prefix = viewModel.inputText.isEmpty ? "" : "\n"
                        viewModel.inputText += "\(prefix)\(text)"
                        composerState.isInputFocused = true
                    } catch {
                        store.notice = .init(text: "暂时无法接收剪贴板，请重试", isError: true)
                        return
                    }
                } else {
                    let card = MacGatewayStore.makeIncomingRelayCard(for: relay, cardId: "file:in:\(relay.id)")
                    guard await viewModel.appendOrUpdateCrossDeviceCard(card, targetConversationIdHex: originConversationID) else { return }
                    CrossDeviceInboxCardHistory.recordRelayCard(
                        relay.id, defaults: store.defaults, deviceId: store.connection?.deviceId, expiresAt: relay.expiresAtMs
                    )
                }
                topBarDynamicSignals.dismiss(id: candidate.id)
            }
        }
    }

    func handleTopBarImportScreenshotDewdrop() {
        topBarDynamicSignals.clearDewdrop()
        presentPhotosPicker()
    }

    func handleTopBarApplyDewdropAction(_ card: ChatTopBarDewdropCardContent, primary: Bool) {
        guard topBarDynamicSignals.activeDewdrop?.dismissID == card.dismissID else { return }
        topBarDynamicSignals.dismiss(id: card.dismissID)
        if let dataUrl = card.screenshotDataUrl,
           let previewData = card.screenshotPreviewData {
            let previousCount = viewModel.pendingImages.count
            viewModel.addPendingImage(dataUrl: dataUrl, previewData: previewData)
            guard viewModel.pendingImages.count > previousCount else { return }
        }
        if let prefill = card.intent.prefillText(rawText: card.rawText, primary: primary),
           !prefill.isEmpty {
            prefillComposerDraft(prefill)
        }
        composerState.isInputFocused = true
        AmberHaptics.trigger(.selection)
    }

    func handleTopBarAfterglowExtractTodos(_ candidate: ChatTopBarAfterglowCandidate) {
        guard topBarDynamicSignals.activeAfterglow?.id == candidate.id else { return }
        topBarDynamicSignals.dismiss(id: candidate.id)
        prefillComposerDraft("把刚才这段内容里要做的事提炼成几条简短待办")
        composerState.isInputFocused = true
        AmberHaptics.trigger(.selection)
    }

    func handleTopBarAfterglowSaveMemory(_ candidate: ChatTopBarAfterglowCandidate) {
        guard topBarDynamicSignals.activeAfterglow?.id == candidate.id else { return }
        topBarDynamicSignals.dismiss(id: candidate.id)
        prefillComposerDraft("把刚才的关键结论和偏好帮我记进记忆里")
        composerState.isInputFocused = true
        AmberHaptics.trigger(.selection)
    }

    private func prefillComposerDraft(_ text: String) {
        if viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            viewModel.inputText = text
        } else {
            viewModel.inputText += "\n\(text)"
        }
    }

    func handleTopBarExpandWhisper(_ candidate: ChatTopBarWhisperCandidate) {
        handleTopBarDismissWhisper(candidate)
        switch candidate.source {
        case .proactive:
            prefillComposerDraft(ChatTopBarDynamicSignalController.whisperContinuationPrefill(for: candidate))
            composerState.isInputFocused = true
            AmberHaptics.trigger(.selection)
        case .backgroundNotice(let notice):
            Task { @MainActor in
                _ = await openActivityConversation(notice.conversationId)
            }
        case .voiceCallRecap(_, _, let conversationID):
            Task { @MainActor in
                if let conversationID, conversationID != currentConversationIdString {
                    guard await openActivityConversation(conversationID) else { return }
                }
                prefillComposerDraft(ChatTopBarDynamicSignalController.whisperContinuationPrefill(for: candidate))
                composerState.isInputFocused = true
                AmberHaptics.trigger(.selection)
            }
        }
    }

    func handleTopBarAddWhisperToTodo(_ candidate: ChatTopBarWhisperCandidate) {
        _ = try? PersonalTodoStore.shared.add(
            title: candidate.title,
            note: candidate.summary,
            conversationId: currentConversationIdString,
            sourceLabel: candidate.sourceLabel
        )
        handleTopBarDismissWhisper(candidate)
        AmberHaptics.triggerCompletion(.lightImpact)
    }

    func handleTopBarDismissWhisper(_ candidate: ChatTopBarWhisperCandidate) {
        topBarDynamicSignals.dismiss(id: candidate.id)
        switch candidate.source {
        case .proactive(let event):
            MacGatewayStore.shared.dismissProactiveWhisper(signalId: event.signalId)
        case .backgroundNotice(let notice):
            conversationActivityCenter.dismiss(conversationId: notice.conversationId)
        case .voiceCallRecap(let id, _, _):
            VoiceCallRuntimeRegistry.shared.clearRecapCandidate(id: id)
        }
    }

    func handleTopBarOpenOffscreenArtifact(_ artifact: ChatTopBarOffscreenArtifact) {
        topBarDynamicSignals.dismiss(id: artifact.id)
        topBarDynamicSignals.updateArtifactOffscreen(false)
        guard let conversationID = currentConversationIdString,
              let anchor = ConversationArtifactIndex.anchor(
                for: artifact.source,
                conversationID: conversationID,
                messages: viewModel.messages,
                requestToken: UUID()
              ) else { return }
        requestedMessageAnchor = anchor
    }
}

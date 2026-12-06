import SwiftUI
@preconcurrency import Shared

extension ChatView {
    /// Builds the pure boolean signal snapshot for the 7-state top-bar 40pt liquid glass dock.
    var resolvedTopBarDockSignals: ChatTopBarDockSignals {
        let store = MacGatewayStore.shared
        let dismissed = topBarDynamicSignals.dismissedIDs

        // L1-1: Approval
        let pendingCrossDevice = store.allPendingCrossDeviceApprovals.first { !dismissed.contains("approval:\($0.id)") }
        let offscreenAskUserID = topBarDynamicSignals.isViewportScrolledOffBottom ? viewModel.pendingAskUser?.id : nil
        let awaitingNotice = conversationActivityCenter.notices.first {
            $0.kind == .awaitingUser && !dismissed.contains("approval:notice:\($0.conversationId)")
        }

        // L1-2: Emergency Stop (local phone control takeover or active WebMount takeover outside live control)
        let phoneOwner = viewModel.phoneControl.ownerRunID
        let phoneTakeoverActive = phoneOwner != nil && [.starting, .ready, .pairing].contains(viewModel.phoneControl.phase)
        let webMountTakeoverActive = displayedWebMountSession?.controlOwner == .agent
            && !browserState.showWebMountDesktopBackends
        let isTakeoverActive = phoneTakeoverActive || webMountTakeoverActive
        let takeoverLabel: String? = phoneTakeoverActive
            ? "急停本机代操作"
            : (webMountTakeoverActive ? "急停浏览器接管" : nil)

        // L1-3: Recoverable Retry (auth / 429 / network)
        var recoverableFailureID: String? = nil
        var recoverableFailureReason: String? = nil
        if let failID = failureMessageID,
           !viewModel.isGenerationActive,
           let reason = topBarRecoverableFailureReason {
            recoverableFailureID = failID
            recoverableFailureReason = reason
        }
        let hasRetried = recoverableFailureID.map { topBarDynamicSignals.retriedFailureIDs.contains($0) } ?? false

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
            notices: conversationActivityCenter.notices,
            voiceRecap: VoiceCallRuntimeRegistry.shared.lastCompletedRecapCandidate,
            dismissedIDs: dismissed
        )

        // L3-7: Offscreen High-Value Artifact from the current turn
        let offscreenArtifact = topBarDynamicSignals.isLatestTurnArtifactOffscreen
            ? topBarDynamicSignals.latestTurnArtifact
            : nil

        return ChatTopBarDockSignals(
            pendingCrossDeviceApproval: pendingCrossDevice,
            offscreenAskUserID: offscreenAskUserID,
            awaitingUserNotice: awaitingNotice,
            isTakeoverActiveOutsideLiveControl: isTakeoverActive,
            activeTakeoverID: phoneTakeoverActive ? phoneOwner : displayedWebMountSession?.ownerRunId,
            activeTakeoverLabel: takeoverLabel,
            recoverableFailureID: recoverableFailureID,
            recoverableFailureReason: recoverableFailureReason,
            hasRetriedFailure: hasRetried,
            continuityCandidate: continuityCandidate,
            dewdrop: topBarDynamicSignals.activeDewdrop,
            isUserTyping: !viewModel.inputText.isEmpty,
            whisperCandidate: whisperCandidate,
            offscreenArtifact: offscreenArtifact
        )
    }

    func updateLatestTurnArtifactForDynamicDock() {
        let msgs = viewModel.messages
        guard let lastUserIdx = msgs.lastIndex(where: { $0.role == MessageRole.user }) else {
            topBarDynamicSignals.recordLatestTurnArtifact(nil)
            return
        }
        let tailIds = Set(msgs[lastUserIdx...].map(ChatMessageProjector.messageId(for:)))
        let index = artifactShelf.index
        if let html = index.htmlPages.last(where: { tailIds.contains($0.source.messageID) }) {
            topBarDynamicSignals.recordLatestTurnArtifact(
                ChatTopBarOffscreenArtifact(id: "artifact:\(html.id)", title: html.title, source: html.source)
            )
            return
        }
        if let file = index.files.last(where: { group in
            group.versions.last.map { tailIds.contains($0.source.messageID) } ?? false
        }), let version = file.versions.last {
            let name = (file.path as NSString).lastPathComponent
            topBarDynamicSignals.recordLatestTurnArtifact(
                ChatTopBarOffscreenArtifact(id: "artifact:\(file.id)", title: name.isEmpty ? file.path : name, source: version.source)
            )
            return
        }
        if let img = index.images.last(where: { tailIds.contains($0.source.messageID) }) {
            topBarDynamicSignals.recordLatestTurnArtifact(
                ChatTopBarOffscreenArtifact(id: "artifact:\(img.id)", title: "生成的图片", source: img.source)
            )
            return
        }
        topBarDynamicSignals.recordLatestTurnArtifact(nil)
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
        Task { @MainActor in
            if let captured = await ChatTopBarDynamicSignalController.fetchLatestScreenshotImageIfAuthorized() {
                if viewModel.pendingImages.count < ChatViewModel.maxImagesPerMessage {
                    viewModel.pendingImages.append(
                        ChatViewModel.PendingChatImage(dataUrl: captured.dataUrl, previewData: captured.previewData)
                    )
                }
                composerState.isInputFocused = true
                AmberHaptics.trigger(.selection)
            } else {
                presentPhotosPicker()
            }
        }
    }

    func handleTopBarPasteClipboardDewdrop(_ strings: [String]) {
        topBarDynamicSignals.clearDewdrop()
        let pasted = strings
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard !pasted.isEmpty else { return }
        if viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            viewModel.inputText = pasted
        } else {
            viewModel.inputText += "\n\(pasted)"
        }
        composerState.isInputFocused = true
        AmberHaptics.trigger(.selection)
    }

    func handleTopBarExpandWhisper(_ candidate: ChatTopBarWhisperCandidate) {
        handleTopBarDismissWhisper(candidate)
        switch candidate.source {
        case .proactive(let event):
            let body = (event.markdownBody ?? event.summary).trimmingCharacters(in: .whitespacesAndNewlines)
            viewModel.inputText = "聊聊刚才的提醒「\(event.title)」：\(String(body.prefix(240)))"
            composerState.isInputFocused = true
        case .backgroundNotice(let notice):
            Task { @MainActor in
                _ = await openActivityConversation(notice.conversationId)
            }
        case .voiceCallRecap(_, _, let conversationID):
            Task { @MainActor in
                if let conversationID, conversationID != currentConversationIdString {
                    guard await openActivityConversation(conversationID) else { return }
                }
                let prefix = viewModel.inputText.isEmpty ? "" : "\n"
                viewModel.inputText += "\(prefix)帮我把刚才那通语音通话的重点整理成简短纪要和待办事项。"
                composerState.isInputFocused = true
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
        guard let conversationID = currentConversationIdString,
              let anchor = ConversationArtifactIndex.anchor(
                for: artifact.source,
                conversationID: conversationID,
                messages: viewModel.messages,
                requestToken: UUID()
              ) else { return }
        requestedMessageAnchor = anchor
        topBarDynamicSignals.updateArtifactOffscreen(false)
    }
}

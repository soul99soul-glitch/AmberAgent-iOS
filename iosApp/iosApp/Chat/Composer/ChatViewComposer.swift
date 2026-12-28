import SwiftUI
import Shared
import UIKit
import UniformTypeIdentifiers
import PhotosUI

extension ChatView {

    // MARK: - Input Bar

    var collapsesComposerForSiteMemoryApproval: Bool {
        guard let id = composerState.collapsedSiteMemoryComposerRequestId else { return false }
        return viewModel.pendingWebMountApproval?.id == id
    }

    var collapsesComposerForDuetPanel: Bool {
        composerState.activeDuetTab != .chat
    }

    func collapseSiteMemoryComposerIfNeeded() {
        guard let request = viewModel.pendingWebMountApproval, request.siteMemoryChanges != nil,
              composerState.collapsedSiteMemoryComposerRequestId == nil, composerState.approvalContainerHeight > 0,
              let minimumHeight = composerState.siteMemoryApprovalMinimumHeights[request.id], minimumHeight > 0,
              siteMemoryApprovalMaximumHeight + 1 < minimumHeight else { return }
        // Keep the text view mounted and the draft intact. The request owns the collapsed state;
        // releasing space must not immediately expand the dock and start a layout feedback loop.
        composerState.collapsedSiteMemoryComposerRequestId = request.id
    }

    var siteMemoryApprovalLayoutSignal: SiteMemoryApprovalLayoutSignal {
        let id = viewModel.pendingWebMountApproval?.id
        return .init(requestID: id, availableHeight: siteMemoryApprovalMaximumHeight,
                     minimumHeight: id.flatMap { composerState.siteMemoryApprovalMinimumHeights[$0] } ?? 0)
    }

    private var siteMemoryApprovalMaximumHeight: CGFloat {
        guard composerState.approvalContainerHeight > 0 else { return .infinity }
        // Measure the non-approval area directly. Subtracting total/card measurements from
        // separate layout callbacks feeds an animating card's height back into its own budget.
        let composerChrome: CGFloat = 6 + (composerState.isSubAgentBarVisible ? 4 : 8) + 8
        let topControls = ChatTopBarLayout.controlsHeight + ChatTopBarLayout.softEdgeExtension + artifactShelfStripHeight
        return max(0, composerState.approvalContainerHeight - topControls - composerState.composerAuxiliaryHeight - composerChrome - composerState.subAgentActivityBarHeight)
    }

    private var pendingUserGateCards: some View {
        ChatComposerApprovalCards(
            viewModel: viewModel,
            onOpenSession: { webMountSessionAction(sessionId: $0) },
            maximumHeight: siteMemoryApprovalMaximumHeight,
            webMountApprovalTransition: webMountApprovalTransition,
            ishApprovalTransition: ishApprovalTransition,
            ishApprovalVisibilityAnimation: ishApprovalVisibilityAnimation,
            gateHighlightRequest: Binding(
                get: { composerState.gateHighlightRequest },
                set: { composerState.gateHighlightRequest = $0 }
            ),
            siteMemoryApprovalMinimumHeights: Binding(
                get: { composerState.siteMemoryApprovalMinimumHeights },
                set: { composerState.siteMemoryApprovalMinimumHeights = $0 }
            )
        )
    }

    private var inlineDuetPanelMaximumHeight: CGFloat? {
        guard collapsesComposerForDuetPanel, composerState.approvalContainerHeight > 0 else { return nil }
        let topChrome = ChatTopBarLayout.controlsHeight + ChatTopBarLayout.softEdgeExtension + artifactShelfStripHeight
        return max(0, composerState.approvalContainerHeight - topChrome - composerState.subAgentActivityBarHeight)
    }

    var inputBar: some View {
        ChatComposerContent { inputBarContent }
            .background { IdeaRingChatBinding(chat: self) }
            .onChange(of: viewModel.currentRun.state.agentFocusRequest) { _, focus in
                guard let focus else { return }
                composerState.isInputFocused = focus
                viewModel.currentRun.state.agentFocusRequest = nil
            }
    }

    private var inputBarContent: some View {
        let _ = ChatRenderProbe.record("composer-body")
        return VStack(alignment: .leading, spacing: 6) {
            Group {
                if viewModel.hasPendingUserGate {
                    pendingUserGateCards
                        .padding(.horizontal, ChatLayout.contentHorizontalInset)
                        .padding(.top, composerState.isSubAgentBarVisible ? 4 : 8)
                        .transition(webMountApprovalTransition)
                }
            }
            .animation(webMountApprovalVisibilityAnimation, value: viewModel.pendingWebMountApproval?.id)

            // Keep auxiliary cards and the UIKit input mounted while making room for
            // a short approval viewport. Their state and attachment controls return together.
            VStack(spacing: 0) {
                ZStack(alignment: .bottom) {
                    // Base chat composer upper stack stays stationary in its .chat position
                    // so inline Duet panels directly overlay it instead of pushing chips up.
                    VStack(alignment: .leading, spacing: 6) {
                        if viewModel.showsJevCompletionNotice {
                            JevCompletionCheckNotice {
                                viewModel.requestCompletionVerification()
                            }
                            .transition(.opacity)
                        }

                        if let record = displayedWebMountSession,
                           !webMountSessionIsCompact(record) {
                            AgentBrowserTaskCard(
                                record: record,
                                onCollapse: {
                                    browserState.collapsedWebMountSessionId = record.id
                                    browserState.expandedWebMountSessionId = nil
                                },
                                onHide: {
                                    webMountController.sessionStore.hideCard(sessionId: record.id)
                                    browserState.collapsedWebMountSessionId = nil
                                    browserState.expandedWebMountSessionId = nil
                                },
                                showsStatus: false
                            ) {
                                openWebMountSession(sessionId: record.id)
                            }
                            .id(record.id)
                            .transition(browserTaskTransition)
                        }

                        if !viewModel.pendingImages.isEmpty || !viewModel.pendingMedia.isEmpty {
                            ComposerPendingMediaStrip(
                                images: viewModel.pendingImages.map {
                                    .init(id: $0.id, previewData: $0.previewData)
                                },
                                media: viewModel.pendingMedia,
                                onRemoveImage: { viewModel.removePendingImage($0) },
                                onRemoveMedia: { viewModel.removePendingMedia($0) },
                                status: chatImageAttachmentStatus
                            )
                        }

                        ForEach(Array((viewModel.pendingSelectedFilePreview?.composerFiles ?? []).enumerated()), id: \.offset) { index, preview in
                            ComposerPendingFileCard(
                                fileName: preview.fileName,
                                byteSummary: preview.byteSummary,
                                isTruncated: preview.isTruncated,
                                footnote: IOSAppLocalization.string(
                                    "发送后，已解析文本会保存进此会话上下文。",
                                    defaultValue: "发送后，已解析文本会保存进此会话上下文。"
                                ),
                                onRemove: { viewModel.removeComposerFile(at: index) }
                            )
                        }

                        if let error = viewModel.selectedFileContextError {
                            ComposerAttachmentStatusLabel(status: .error(error))
                        }

                        if viewModel.currentConversationIsOrchestratedChild,
                           let message = ChatComposerSendBlockReason.orchestratedThread.userVisibleMessage {
                            ComposerAttachmentStatusLabel(
                                status: .muted(message, systemImage: "arrow.triangle.branch")
                            )
                        }

                        if let error = viewModel.configurationError {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(AmberTheme.accentAmber)
                                .lineLimit(3)
                        }

                        if composerState.isAttachExpanded {
                            attachmentGlassPanel
                                .transition(.scale(scale: 0.75, anchor: .bottomLeading).combined(with: .opacity))
                        }

                        if !viewModel.chatSuggestions.isEmpty, isCloudMainDialogueActive || !viewModel.isGenerationActive {
                            ChatSuggestionStrip(suggestions: viewModel.chatSuggestions) { suggestion in
                                viewModel.fillInputFromSuggestion(suggestion)
                                composerState.isInputFocused = true
                            }
                            .onAppear { viewModel.suggestionDidAppear() }
                            .onChange(of: viewModel.chatSuggestions) { _, _ in viewModel.suggestionDidAppear() }
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }

                        if !isCloudMainDialogueActive,
                           let followupId = composerState.unifiedMacFollowupWorkItemId {
                            HStack(alignment: .center, spacing: 8) {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.turn.down.right")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(AmberTheme.accent)
                                    Text(verbatim: macGatewayL("向 \(activeUnifiedDelegationRole?.displayName ?? "Mac") 任务点名补充修改"))
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(AmberTheme.foreground)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Button {
                                        composerState.unifiedMacFollowupWorkItemId = nil
                                        composerState.unifiedFollowupTargetRole = nil
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(AmberTheme.muted)
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 4)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(macGatewayL("取消点名补充"))
                                }
                                .padding(.leading, 11)
                                .padding(.trailing, 7)
                                .frame(minHeight: 30)
                                .background(AmberTheme.surface, in: Capsule(style: .continuous))
                                .overlay {
                                    Capsule(style: .continuous)
                                        .stroke(AmberTheme.accent.opacity(0.35), lineWidth: 0.75)
                                }
                                .accessibilityIdentifier("chat.composer.macFollowupChip.\(followupId)")

                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 2)
                        }

                        if !isCloudMainDialogueActive,
                           let shareNotice = composerState.sharePrefillNotice,
                           !shareNotice.isEmpty {
                            Text(verbatim: shareNotice)
                                .font(.caption2)
                                .foregroundStyle(AmberTheme.muted)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 4)
                        }

                        if let cloudTarget = effectiveCloudDialogueTarget {
                            let targetTitle = MacGatewayStore.shared.cloudDialogueWorkItemDisplayTitle(for: cloudTarget.workItemId)
                            HStack(spacing: 8) {
                                Image(systemName: "arrow.turn.down.right")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(AmberTheme.accent)
                                Text(
                                    composerState.isSubmittingCloudDialogue
                                        ? "正在补充到「\(targetTitle)」…"
                                        : "补充到「\(targetTitle)」"
                                )
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AmberTheme.foreground)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                Spacer(minLength: 4)
                                Button {
                                    var selectedId = MacGatewayStore.shared.selectedCloudDialogueWorkItemId
                                    composerState.switchCloudDialogueToNewMessage(
                                        currentTargetWorkItemId: cloudTarget.workItemId,
                                        selectedWorkItemId: &selectedId
                                    )
                                    if MacGatewayStore.shared.selectedCloudDialogueWorkItemId != selectedId {
                                        MacGatewayStore.shared.selectedCloudDialogueWorkItemId = selectedId
                                    }
                                } label: {
                                    Text("改为新消息")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(AmberTheme.accent)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("chat.composer.cloudSwitchToNewMessage")
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(AmberTheme.surface, in: Capsule(style: .continuous))
                            .overlay {
                                Capsule(style: .continuous)
                                    .stroke(AmberTheme.accent.opacity(0.28), lineWidth: 0.75)
                            }
                            .accessibilityIdentifier("chat.composer.cloudFollowupBar.\(cloudTarget.workItemId)")
                        }

                        if isCloudMainDialogueActive,
                           effectiveCloudDialogueTarget == nil,
                           let notice = composerState.cloudDialogueTaskNotice {
                            Text(verbatim: notice)
                                .font(.caption)
                                .foregroundStyle(AmberTheme.muted)
                        }

                        if let activeReply = composerQuotePreview {
                            HStack(spacing: 8) {
                                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                    .fill(AmberTheme.accent)
                                    .frame(width: 3, height: 26)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: activeReply.role == "user" ? macGatewayL("引用原问题") : macGatewayL("引用原回复"))
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(AmberTheme.muted)
                                    Text(verbatim: activeReply.preview.isEmpty ? macGatewayL("原消息不可用") : activeReply.preview)
                                        .font(.caption)
                                        .foregroundStyle(AmberTheme.foreground2)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                Button {
                                    if isCloudMainDialogueActive {
                                        MacGatewayStore.shared.cancelCloudReply()
                                    }
                                    composerState.scopedCloudReply = nil
                                    composerState.localPendingReplyTo = nil
                                    composerState.cloudDialogueErrorMessage = nil
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(AmberTheme.muted)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(Text(verbatim: macGatewayL("取消引用")))
                                .accessibilityIdentifier("chat.composer.cancelReplyDraft")
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(AmberTheme.borderSoft, lineWidth: 0.75)
                            }
                            .accessibilityIdentifier("chat.composer.replyDraftBar")
                        }

                        if let cloudError = composerState.cloudDialogueErrorMessage {
                            Text(verbatim: cloudError)
                                .font(.caption)
                                .foregroundStyle(MacDelegationSemanticInk.warning)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 4)
                        }

                        IdeaRingStatusBar()

                        // Apple Music dock：左侧输入胶囊 + 右侧发送键；
                        // 通话激活且处于默认内联态时，输入栏原位平滑变身为 TalkBar（参考 Poki PR #250），
                        // 让用户边通话边直接浏览上方时间线、卡片与工具产物。
                        // 打开「任务」或「动态」面板时由面板直接覆盖在其上层，保持原位与草稿不变。
                        Group {
                            if voiceCallSession.keepsCallSurfaceVisible
                                && voiceCallSession.presentationMode == .inlineTalkBar {
                                VoiceCallTalkBarView(
                                    session: voiceCallSession,
                                    viewModel: viewModel,
                                    onPickFile: presentFileImporter,
                                    ttsLevelMeter: IOSTTSPlayer.shared.levelMeter,
                                    onTakePhoto: presentCamera,
                                    onPickPhoto: presentPhotosPicker,
                                    onConfigureGemini: {
                                        voiceCallSession.dismissFailedState()
                                        router.navigate(to: .ttsSettings)
                                    }
                                )
                                .transition(.asymmetric(
                                    insertion: .opacity.combined(with: .scale(scale: 0.96)),
                                    removal: .opacity.combined(with: .scale(scale: 0.96))
                                ))
                            } else {
                                ChatComposerInputDockRow(
                                    viewModel: viewModel,
                                    sharedSettings: sharedSettings,
                                    composerInputController: composerInputController,
                                    isAttachExpanded: composerState.isAttachExpanded,
                                    hasPendingComposerGate: hasPendingComposerGate,
                                    isRunActive: isCurrentConversationRunActive,
                                    isStopping: isCurrentComposerStopInFlight,
                                    isCloudMainDialogueActive: isCloudMainDialogueActive,
                                    isRemoteSendTarget: isCloudMainDialogueActive || isUnifiedMacDelegationTargeted,
                                    isSubmittingCloudDialogue: composerState.isSubmittingCloudDialogue,
                                    cloudStopTargetWorkItemId: isCloudMainDialogueActive
                                        ? effectiveCloudDialogueTargetWorkItemId
                                        : activeUnifiedRemoteStopTarget?.workItemId,
                                    collapsesComposerForDuetPanel: collapsesComposerForDuetPanel,
                                    inputPlaceholder: inputPlaceholder,
                                    isInputFocused: inputFocusBinding,
                                    onToggleAttach: {
                                        withAnimation(.bouncy(duration: 0.42, extraBounce: 0.14)) {
                                            composerState.isAttachExpanded.toggle()
                                        }
                                    },
                                    isVoiceCallActive: voiceCallSession.isActive,
                                    onStartVoiceCall: {
                                        dismissKeyboard()
                                        Task { @MainActor in
                                            await voiceCallSession.startInChat(
                                                viewModel: viewModel,
                                                sharedSettings: sharedSettings
                                            )
                                        }
                                    },
                                    onSendMessage: sendComposerMessage,
                                    onStopGeneration: {
                                        switch Self.resolvedComposerStopAction(
                                            isCloudMainDialogueActive: isCloudMainDialogueActive,
                                            isRecognizingImages: viewModel.isRecognizingImages,
                                            isLocalRunActive: isCurrentConversationRunActive,
                                            unifiedRemoteTarget: activeUnifiedRemoteStopTarget
                                        ) {
                                        case .cloudMainDialogue:
                                            stopActiveCloudWorkItemFromComposer()
                                        case .visionRecognition:
                                            viewModel.cancelVisionRecognition()
                                        case .localGeneration:
                                            viewModel.cancelGeneration()
                                        case .unifiedRemote(let role, let workItemId):
                                            stopRemoteWorkItemFromComposer(role: role, workItemId: workItemId)
                                        case .none:
                                            viewModel.cancelGeneration()
                                        }
                                    }
                                )
                                .transition(.opacity.combined(with: .scale(scale: 0.98)))
                            }
                        }
                        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: voiceCallSession.keepsCallSurfaceVisible)
                    }
                    .padding(.horizontal, ChatLayout.contentHorizontalInset)
                    .padding(.top, viewModel.hasPendingUserGate ? 0 : (composerState.isSubAgentBarVisible ? 4 : 8))
                    .padding(.bottom, 6)
                    .allowsHitTesting(!collapsesComposerForDuetPanel)
                    .accessibilityHidden(collapsesComposerForDuetPanel)
                    .zIndex(0)

                    // Inline Argon Panels (02 Tasks / 03 Hubs) overlay the composer and suggestion strip directly.
                    if collapsesComposerForDuetPanel {
                        let availableHeight = chatSize.height > 0 ? chatSize.height : 778
                        let topClearance = ChatTopBarLayout.controlsHeight + ChatTopBarLayout.softEdgeExtension + artifactShelfStripHeight + 28
                        let panelHeight = min(
                            max(360, availableHeight - topClearance),
                            availableHeight * 0.78
                        )
                        let panelShape = UnevenRoundedRectangle(
                            topLeadingRadius: 28,
                            bottomLeadingRadius: 0,
                            bottomTrailingRadius: 0,
                            topTrailingRadius: 28,
                            style: .continuous
                        )
                        InlineDuetPanelDragScope { dragState in
                            let handlePanelDragTranslationChanged: (CGSize) -> Void = { translation in
                                dragState.update(translation: translation)
                            }
                            let handlePanelDragTranslationEnded: (CGFloat, CGFloat) -> Void = { translationY, predictedEndTranslationY in
                                dragState.end(
                                    translationY: translationY,
                                    predictedEndTranslationY: predictedEndTranslationY
                                ) {
                                    composerState.activeDuetTab = .chat
                                }
                            }
                            let handlePanelDragCancelled: () -> Void = {
                                dragState.cancel()
                            }
                            let handleHeaderDragChanged: (DragGesture.Value) -> Void = { value in
                                handlePanelDragTranslationChanged(value.translation)
                            }
                            let handleHeaderDragEnded: (DragGesture.Value) -> Void = { value in
                                handlePanelDragTranslationEnded(
                                    value.translation.height,
                                    value.predictedEndTranslation.height
                                )
                            }

                            AmberDuetSlidingPanels(selection: composerState.activeDuetTab) { tab in
                                if tab == .tasks {
                                    AmberDuetTaskCenterCard(
                                        gateway: MacGatewayStore.shared,
                                        subAgentStore: activityStore,
                                        hubStore: AmberHubStore.shared,
                                        onOpenFullTaskBoard: {
                                            composerState.activeDuetTab = .chat
                                            router.navigate(to: .macTasks)
                                        },
                                        onOpenTask: { task in
                                            composerState.activeDuetTab = .chat
                                            openUnifiedTask(task)
                                        },
                                        onFollowupTask: { task in
                                            withAnimation(.snappy(duration: 0.22)) {
                                                followupTaskInChat(task)
                                            }
                                        },
                                        onOpenConversation: { convId in
                                            composerState.activeDuetTab = .chat
                                            if MacGatewayStore.shared.isCloudMainDialogueSelected {
                                                MacGatewayStore.shared.setCloudMainDialogueSelected(false)
                                            }
                                            Task { @MainActor in
                                                _ = await openSubAgentSourceConversation(convId)
                                            }
                                        },
                                        onDelegateSuggestion: { prompt in
                                            await delegatePromptToMainChat(prompt)
                                        },
                                        onDismissPanel: {
                                            withAnimation(.snappy(duration: 0.22)) {
                                                composerState.activeDuetTab = .chat
                                            }
                                        },
                                        onHeaderDragChanged: handleHeaderDragChanged,
                                        onHeaderDragEnded: handleHeaderDragEnded
                                    )
                                    .equatable()
                                    .transition(
                                        AmberDuetPanelTransitionPolicy.transition(
                                            for: .tasks,
                                            reduceMotion: reduceMotion
                                        )
                                    )
                                    .zIndex(0)
                                } else if tab == .hubs {
                                    PersonalNotesWallPanel(
                                        notesStore: AgentNotesStore.shared,
                                        gateway: MacGatewayStore.shared,
                                        agentSoulStore: AgentSoulStore.shared,
                                        specialistBotStore: SpecialistBotStore.shared,
                                        onContinueInChat: { entry in
                                            withAnimation(.snappy(duration: 0.22)) {
                                                continueNoteInChat(entry)
                                            }
                                        },
                                        onOpenProactiveSettings: {
                                            composerState.activeDuetTab = .chat
                                            router.navigate(to: .proactiveAutomationSettings)
                                        },
                                        onDismissPanel: {
                                            withAnimation(.snappy(duration: 0.22)) {
                                                composerState.activeDuetTab = .chat
                                            }
                                        },
                                        onHeaderDragChanged: handleHeaderDragChanged,
                                        onHeaderDragEnded: handleHeaderDragEnded
                                    )
                                    .equatable()
                                    .transition(
                                        AmberDuetPanelTransitionPolicy.transition(
                                            for: .hubs,
                                            reduceMotion: reduceMotion
                                        )
                                    )
                                    .zIndex(1)
                                }
                            }
                            .padding(.bottom, 64)
                            .frame(maxWidth: .infinity)
                            .frame(maxHeight: panelHeight, alignment: .top)
                            .background {
                                #if DEBUG
                                if ChatTopBarLayout.onPanelFrameForTesting != nil {
                                    Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                                        ChatTopBarLayout.onPanelFrameForTesting?($0)
                                    }
                                }
                                #endif
                            }
                            .clipShape(panelShape)
                            .background(AmberTheme.background, in: panelShape)
                            .overlay {
                                // The dock continues into the safe area; its lower edge is open.
                                panelShape.stroke(AmberTheme.border, lineWidth: 0.8)
                                    .mask { Rectangle().padding(.bottom, 0.8) }
                                    .allowsHitTesting(false)
                            }
                            .modifier(
                                AmberInlinePanelDragCallbacksHost(
                                    onChanged: handlePanelDragTranslationChanged,
                                    onEnded: handlePanelDragTranslationEnded,
                                    onCancelled: handlePanelDragCancelled
                                )
                            )
                        }
                        .padding(.bottom, -66)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                        .zIndex(1)
                    }
                }
                .zIndex(0)

                ZStack(alignment: .center) {
                    if !collapsesComposerForDuetPanel {
                        AmberGlassGroup(spacing: 8) {
                            HStack {
                                let modelTitle = composerModelLabel
                                let canChangeModel = composerModelPickerEnabled
                                Button {
                                    openComposerModelSheet()
                                } label: {
                                    Text(modelTitle)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(AmberTheme.foreground2)
                                        .lineLimit(1)
                                        .padding(.horizontal, 12)
                                        .frame(height: 30)
                                        .composerDockGlass(cornerRadius: 15)
                                }
                                .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.96, haptic: .selection))
                                .disabled(!canChangeModel)
                                .frame(minHeight: 44)
                                .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                                .accessibilityLabel(canChangeModel ? "切换模型，当前 \(modelTitle)" : "当前目标模型 \(modelTitle)")

                                Spacer()

                                HStack(spacing: 8) {
                                    ComposerIconButton(
                                        koboyo: .solidThoughtCloud,
                                        accessibilityLabel: "设置思考等级",
                                        size: 34,
                                        symbolSize: 15
                                    ) {
                                        toggleComposerPanel(.thinking)
                                    }
                                    .accessibilityValue(reasoningAccessibilityValue)
                                    .popover(isPresented: popoverBinding(for: .thinking), arrowEdge: .bottom) {
                                        ComposerThinkingPanel(
                                            selectedOption: selectedReasoningBinding,
                                            options: availableReasoningOptions,
                                            isAvailable: reasoningIsAvailable
                                        ) { _ in composerState.activeComposerPanel = nil }
                                        .presentationCompactAdaptation(.popover)
                                        .presentationCornerRadius(16)
                                    }

                                    ChatContextControl(
                                        viewModel: viewModel,
                                        isPresented: popoverBinding(for: .context),
                                        jevSummaryRunId: jevSummaryRunId,
                                        isVisible: showsComposerMeta,
                                        onOpen: { toggleComposerPanel(.context) }
                                    )
                                }
                            }
                        }
                        .padding(.horizontal, 2)
                        .padding(.top, 10)
                        .opacity(showsComposerMeta ? 1 : 0)
                        .allowsHitTesting(showsComposerMeta)
                        .accessibilityHidden(!showsComposerMeta)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: showsComposerMeta)
                    }

                    AmberDuetBottomSwitcher(
                        selectedTab: composerState.activeDuetTab,
                        gateway: MacGatewayStore.shared,
                        subAgentStore: activityStore,
                        hubStore: AmberHubStore.shared,
                        onSelectTab: { tab in
                            animateDuetTabSelection(tab)
                        },
                        onOpenTasks: {
                            animateDuetTabSelection(.tasks)
                        },
                        onOpenWorkspace: {
                            animateDuetTabSelection(.hubs)
                        },
                        selectedExecutionTarget: effectiveExecutionTarget,
                        onSelectExecutionTarget: { target in
                            // Local Specialist Bots always execute locally without overwriting
                            // the main persona's persisted Cloud/Mac host choice.
                            guard activeSpecialistBot == nil else { return }
                            withAnimation(.snappy(duration: 0.2)) {
                                if MacGatewayStore.shared.isCloudMainDialogueSelected {
                                    MacGatewayStore.shared.setCloudMainDialogueSelected(false)
                                }
                                if composerState.activeDuetTab != .chat {
                                    selectDuetTab(.chat)
                                }
                                MacGatewayStore.shared.composerExecutionTarget = target
                                composerStopRequestId = nil
                                composerState.unifiedMacFollowupWorkItemId = nil
                                composerState.unifiedFollowupTargetRole = nil
                                composerState.cloudDialogueErrorMessage = nil
                            }
                            if let role = target.endpointRole {
                                let slot = MacGatewayStore.shared.slot(for: role)
                                if slot.isReachable == nil {
                                    Task { @MainActor in
                                        await slot.refresh(role: role)
                                    }
                                }
                            }
                        },
                        onExitCloudMainDialogue: {
                            withAnimation(.snappy(duration: 0.24)) {
                                selectMainDialogueHost(useCloud: false)
                            }
                        },
                        onOpenMultiDeviceSettings: { tab in
                            multiDeviceSettingsInitialTab = tab
                            isPresentingCloudGatewaySettings = true
                        }
                    )
                    .padding(.top, 8)
                    .opacity(!collapsesComposerForDuetPanel && showsComposerMeta ? 0 : 1)
                    .allowsHitTesting(collapsesComposerForDuetPanel || !showsComposerMeta)
                    .accessibilityHidden(!collapsesComposerForDuetPanel && showsComposerMeta)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: showsComposerMeta)
                }
                .padding(.horizontal, ChatLayout.contentHorizontalInset)
                .padding(.bottom, 16)
                .zIndex(1)
            }
            .fixedSize(horizontal: false, vertical: viewModel.pendingWebMountApproval?.siteMemoryChanges != nil)
            .frame(height: collapsesComposerForSiteMemoryApproval ? 0 : nil, alignment: .top)
            // 只在折叠时贴边裁切；展开时不得加 .clipShape，否则父层 masksToBounds 会形成离屏组，导致后台恢复前台时 iOS 26 .glassEffect 失去 CABackdropLayer 采样约 1s。
            .modifier(ComposerCollapseClipModifier(isCollapsed: collapsesComposerForSiteMemoryApproval))
            .opacity(collapsesComposerForSiteMemoryApproval ? 0 : 1)
            .allowsHitTesting(!collapsesComposerForSiteMemoryApproval)
            .accessibilityHidden(collapsesComposerForSiteMemoryApproval)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                guard viewModel.hasPendingUserGate else { return }
                let auxiliaryHeight = max(0, height - 16)
                if abs(composerState.composerAuxiliaryHeight - auxiliaryHeight) > 0.5 {
                    composerState.composerAuxiliaryHeight = auxiliaryHeight
                }
            }
        }
        .padding(.bottom, collapsesComposerForSiteMemoryApproval ? 16 : 0)
        // Budget the panel and its mode bar together so the bottom inset cannot squeeze the top chrome.
        .frame(maxHeight: inlineDuetPanelMaximumHeight, alignment: .bottom)
        .background(alignment: .bottom) {
            // Keep the same backdrop through the Home Indicator inset for every tab.
            LinearGradient(
                colors: [
                    AmberTheme.background.opacity(0),
                    AmberTheme.background.opacity(0.95),
                    AmberTheme.background
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .padding(.top, -18)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
        // 完成瞬间建议条插入会让 composer 长高一截：旧实现里转场动画只管建议条
        // 自己，时间轴可用高度一帧被吃掉 → 底部锚定内容跳一下。给建议条显隐加
        // 布局动画，高度连续变化，滚动层逐帧重锚，内容平滑上移。
        .animation(.easeOut(duration: 0.2), value: viewModel.chatSuggestions.isEmpty)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: viewModel.showsJevCompletionNotice)
        .animation(browserTaskVisibilityAnimation, value: displayedWebMountSession?.id)
    }

    var browserTaskTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .opacity
                .combined(with: .offset(y: 12))
                .combined(with: .scale(scale: 0.98, anchor: .bottom)),
            removal: .opacity
                .combined(with: .offset(y: 6))
                .combined(with: .scale(scale: 0.99, anchor: .bottom))
        )
    }

    var browserTaskVisibilityAnimation: Animation? {
        reduceMotion ? nil : .timingCurve(0.22, 1, 0.36, 1, duration: 0.24)
    }

    private var ishApprovalTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .opacity
                .combined(with: .offset(y: 10))
                .combined(with: .scale(scale: 0.985, anchor: .bottom)),
            removal: .opacity
                .combined(with: .offset(y: 4))
                .combined(with: .scale(scale: 0.995, anchor: .bottom))
        )
    }

    private var webMountApprovalTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(y: 10)),
            removal: .opacity.combined(with: .offset(y: 4))
        )
    }

    private var webMountApprovalVisibilityAnimation: Animation {
        if reduceMotion { return .easeOut(duration: 0.12) }
        return viewModel.pendingWebMountApproval == nil
            ? .easeIn(duration: 0.16)
            : .timingCurve(0.22, 1, 0.36, 1, duration: 0.24)
    }

    private var ishApprovalVisibilityAnimation: Animation? {
        if reduceMotion { return .easeOut(duration: 0.12) }
        if viewModel.pendingIshHandoffApproval == nil {
            return .easeIn(duration: 0.16)
        }
        return .timingCurve(0.22, 1, 0.36, 1, duration: 0.24)
    }

    private var sendEnabled: Bool {
        sendEnabled(for: viewModel.inputText)
    }

    func currentConversationTaskSegments() -> [ChatTaskRunSegment] {
        taskCountCache.taskSegments(messages: viewModel.messages, isGenerationActive: viewModel.isGenerationActive)
    }

    /// A task card always opens the surface that already owns that work: the
    /// child transcript, the execution record, or the Mac board. Never a chat
    /// invented for it.
    @MainActor
    func openUnifiedTask(_ task: AmberUnifiedTaskItem) {
        switch task.destination {
        case .subAgentConversation(let conversationId):
            router.navigate(to: .subAgentConversation(id: conversationId))
        case .wakeConversation(let conversationId):
            if MacGatewayStore.shared.isCloudMainDialogueSelected {
                MacGatewayStore.shared.setCloudMainDialogueSelected(false)
            }
            router.navigate(to: .chat)
            Task { @MainActor in
                _ = await openSubAgentSourceConversation(conversationId)
            }
        case .cloudDialogueWorkItem(let workItemId):
            if let committed = composerInputController.committedText(), committed != viewModel.inputText {
                viewModel.inputText = committed
            }
            if MacGatewayStore.shared.connection != nil {
                let acceptsInput = MacGatewayStore.shared.prepareCloudDialogueTaskInput(workItemId: workItemId)
                if acceptsInput {
                    composerState.cloudDialogueBypassedAutoTargetWorkItemId = nil
                }
                MacGatewayStore.shared.setCloudMainDialogueSelected(true)
                composerState.activeDuetTab = .chat
                composerState.isInputFocused = true
                composerState.cloudDialogueTaskNotice = acceptsInput ? nil : "原任务已结束；填写说明后发送，将新建云端请求（尚未发送）"
                if !acceptsInput, viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    viewModel.inputText = "请重新处理「\(task.title)」。"
                }
            }
            router.navigate(to: .chat)
        case .executionRecord(let recordId):
            router.navigate(to: .executionTask(id: recordId))
        case .gatewayBoard(let role):
            router.navigate(to: .gatewayTasks(role))
        case .cloudTaskDetail(let requestId):
            let resolvedId = MacGatewayStore.shared.cloudTasks.first(where: { $0.requestId == requestId })?.workItemId ?? requestId
            MacGatewayStore.shared.pendingCloudTaskWorkItemId = resolvedId
            router.navigate(to: .macTasks)
        case .none:
            break
        }
    }

    var isCloudMainDialogueActive: Bool {
        activeSpecialistBot == nil && MacGatewayStore.shared.connection != nil && MacGatewayStore.shared.isCloudMainDialogueSelected
    }

    var effectiveCloudDialogueTarget: ChatComposerLocalState.CloudDialogueComposerTarget? {
        guard isCloudMainDialogueActive else { return nil }
        return Self.resolvedCloudDialogueTarget(
            composerState: composerState.localStateSnapshot,
            store: MacGatewayStore.shared
        )
    }

    var effectiveCloudDialogueTargetWorkItemId: String? {
        effectiveCloudDialogueTarget?.workItemId
    }

    @MainActor
    static func resolvedCloudDialogueTarget(
        composerState: ChatComposerLocalState,
        store: MacGatewayStore
    ) -> ChatComposerLocalState.CloudDialogueComposerTarget? {
        let explicitId = store.selectedCloudDialogueWorkItemId
        let explicitAcceptsInput = explicitId.map { store.cloudDialogueWorkItemAcceptsInput($0) } ?? false
        return composerState.resolvedCloudDialogueTarget(
            explicitSelectedWorkItemId: explicitId,
            activeWorkItemIds: store.activeCloudDialogueTargetWorkItemIds,
            explicitSelectionAcceptsInput: explicitAcceptsInput
        )
    }

    var effectiveExecutionTarget: AmberComposerExecutionTarget {
        Self.resolvedEffectiveExecutionTarget(
            isSpecialistBotActive: activeSpecialistBot != nil,
            mainHostTarget: MacGatewayStore.shared.effectiveComposerTarget
        )
    }

    /// Pure routing helper tested directly: local Specialist Bots always route locally even
    /// while the main persona is bound to Cloud or Mac, leaving the main host selection intact.
    static func resolvedEffectiveExecutionTarget(
        isSpecialistBotActive: Bool,
        mainHostTarget: AmberComposerExecutionTarget
    ) -> AmberComposerExecutionTarget {
        isSpecialistBotActive ? .local : mainHostTarget
    }

    struct ComposerDestination: Equatable {
        let role: MacGatewayEndpointRole?
        let workItemId: String?

        var allowsModelChange: Bool { role != .mac && workItemId == nil }

        static func unified(
            target: AmberComposerExecutionTarget, state: ChatComposerLocalState, hasMacConnection: Bool
        ) -> Self {
            guard let workItemId = state.unifiedMacFollowupWorkItemId else {
                return Self(role: target.endpointRole, workItemId: nil)
            }
            let role = state.unifiedFollowupTargetRole ?? target.endpointRole ?? (hasMacConnection ? .mac : .cloud)
            return Self(role: role, workItemId: workItemId)
        }
    }

    private var composerDestination: ComposerDestination {
        if isCloudMainDialogueActive {
            return ComposerDestination(role: .cloud, workItemId: effectiveCloudDialogueTargetWorkItemId)
        }
        guard activeSpecialistBot == nil else { return ComposerDestination(role: nil, workItemId: nil) }
        return .unified(
            target: effectiveExecutionTarget,
            state: composerState.localStateSnapshot,
            hasMacConnection: MacGatewayStore.shared.hasMacConnection
        )
    }

    var activeUnifiedDelegationRole: MacGatewayEndpointRole? {
        isCloudMainDialogueActive ? nil : composerDestination.role
    }

    var isUnifiedMacDelegationTargeted: Bool {
        activeUnifiedDelegationRole != nil
    }

    private func sendEnabled(for text: String) -> Bool {
        if isCloudMainDialogueActive || isUnifiedMacDelegationTargeted {
            let hasContent = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                !viewModel.pendingImages.isEmpty || !viewModel.pendingMedia.isEmpty || viewModel.pendingSelectedFilePreview != nil
            return hasContent && !viewModel.isAttachingSelectedFile && !composerState.isSubmittingCloudDialogue
        }
        _ = sharedSettings.revision
        return viewModel.composerSendBlockReason(for: text) == nil
    }

    private var composerQuotePreview: MacGatewayCloudDialogueReplyTo? {
        if let draft = composerState.scopedCloudReply {
            var preview = draft.reply
            if activeUnifiedDelegationRole != .cloud || draft.scope != MacGatewayDialogueReadScope(store: .shared, conversationId: currentConversationIdString) {
                preview.preview = ""
                preview.unavailable = true
            }
            return preview
        }
        return isCloudMainDialogueActive
            ? (MacGatewayStore.shared.cloudDialoguePendingReplyTo ?? composerState.localPendingReplyTo)
            : composerState.localPendingReplyTo
    }

    // Bind automation to the same endpoint and reply as a manual send, across client reconnects.
    var ringSendTarget: IdeaRingDictation.SendTarget {
        let destination = composerDestination
        let store = MacGatewayStore.shared
        return .init(destination: destination,
                     gatewayID: destination.role.flatMap { store.slot(for: $0).connection?.gatewayId },
                     cloudScope: isCloudMainDialogueActive ? store.cloudMainConversationScope : nil,
                     reply: composerQuotePreview?.originRef)
    }

    func sendComposerMessage() {
        IdeaRingSession.shared.dictation.cancelChat()
        RingReadout.shared.withVoiceReply {
            submitCommittedComposerMessage(composerInputController.committedText() ?? viewModel.inputText)
        }
    }

    func submitCommittedComposerMessage(_ committedText: String, fromRing: Bool = false) {
        if committedText != viewModel.inputText {
            viewModel.inputText = committedText
        }
        guard sendEnabled(for: committedText) else {
            if fromRing && (isCloudMainDialogueActive || isUnifiedMacDelegationTargeted) {
                IdeaRingDictation.trace("blocked: remote composer unavailable")
            } else if fromRing {
                switch viewModel.composerSendBlockReason(for: committedText) {
                case .configuration: IdeaRingDictation.trace("blocked: configuration")
                case .pendingApproval: IdeaRingDictation.trace("blocked: approval")
                case .orchestratedThread: IdeaRingDictation.trace("blocked: read-only conversation")
                default: IdeaRingDictation.trace("blocked: composer unavailable")
                }
            }
            return
        }
        if let draft = composerState.scopedCloudReply {
            guard !isCloudMainDialogueActive, activeUnifiedDelegationRole == .cloud, composerState.unifiedMacFollowupWorkItemId == nil,
                  draft.scope == MacGatewayDialogueReadScope(store: .shared, conversationId: currentConversationIdString) else {
                if fromRing { IdeaRingDictation.trace("blocked: reply unavailable") }
                composerState.cloudDialogueErrorMessage = macGatewayL("请在原会话使用原云端配对发送，或取消引用")
                return
            }
            sendCloudDialogueFromComposer(text: committedText, scopedDraft: draft, fromRing: fromRing)
            return
        }
        if isCloudMainDialogueActive {
            sendCloudDialogueFromComposer(text: committedText, fromRing: fromRing)
            return
        }
        if isUnifiedMacDelegationTargeted {
            if composerState.localPendingReplyTo != nil {
                if fromRing { IdeaRingDictation.trace("blocked: reply unavailable") }
                composerState.cloudDialogueErrorMessage = macGatewayL("这条引用来自未同步的本地消息，请先取消引用再发送")
                return
            }
            delegateToMacFromUnifiedTimeline(text: committedText, fromRing: fromRing)
            return
        }
        composerState.sharePrefillNotice = nil
        composerState.cloudDialogueErrorMessage = nil
        let pendingLocalReply = composerState.localPendingReplyTo
        if let pendingLocalReply, pendingLocalReply.conversationId != currentConversationIdString ||
            !viewModel.messages.contains(where: { ChatMessageProjector.messageId(for: $0) == pendingLocalReply.eventId }) {
            composerState.localPendingReplyTo = nil
            if fromRing { IdeaRingDictation.trace("blocked: reply unavailable") }
            composerState.cloudDialogueErrorMessage = macGatewayL("原消息已不可用，草稿已保留")
            return
        }
        latestViewportState.value.followPaused = false
        if viewModel.sendMessage(startsGenerationAfterInsertion: true, fromRing: fromRing) {
            if let pendingLocalReply,
               let convId = currentConversationIdString,
               let latestUser = viewModel.messages.last(where: { $0.role == MessageRole.user }) {
                let msgId = ChatMessageProjector.messageId(for: latestUser)
                let localOrigin = MacGatewayMessageOriginRef(
                    conversationId: convId,
                    originLedgerId: "local:\(convId)",
                    eventId: msgId
                )
                conversationStore.interactionStore.recordOriginAndReply(
                    originRef: localOrigin,
                    replyTo: pendingLocalReply,
                    for: msgId,
                    in: convId
                )
                composerState.localPendingReplyTo = nil
            }
            if fromRing { IdeaRingDictation.trace("local send accepted") }
            dismissKeyboard()
        } else if fromRing {
            IdeaRingDictation.trace("blocked: local send rejected")
        }
    }

    // An immediate ring submission can complete before UIKit receives the programmatic draft.
    private func ringRemoteDraft(after result: Result<MacGatewayCloudDialogueReceipt, Error>) -> String {
        switch result {
        case .failure: IdeaRingDictation.trace("remote submission failed")
        case .success(let receipt) where receipt.state == .cancelled: IdeaRingDictation.trace("remote task cancelled")
        case .success: IdeaRingDictation.trace("remote send accepted")
        }
        return viewModel.inputText
    }

    /// Explicit single-owner delegation to either Cloud or Mac from the unified main timeline.
    /// Routes directly to the selected slot's `MacGatewayClient`, preserves the pending submission
    /// on weak network / receipt loss, and NEVER silently falls back to local execution.
    private func delegateToMacFromUnifiedTimeline(text: String, fromRing: Bool) {
        let store = MacGatewayStore.shared
        guard let targetRole = activeUnifiedDelegationRole else { return }
        if targetRole == .mac, store.shouldRouteMacThroughCloud, let cloudMac = store.onlineCloudMacDevice,
           let conversationId = currentConversationIdString, store.client != nil,
           composerState.unifiedMacFollowupWorkItemId == nil {
            delegateToMacViaCloudDeviceCall(text: text, macDevice: cloudMac, conversationId: conversationId, fromRing: fromRing)
            return
        }
        let targetSlot = store.slot(for: targetRole)
        if targetRole == .mac, targetSlot.client == nil, store.hasCloudConnection {
            composerState.cloudDialogueErrorMessage = store.macTaskUnavailableReason + "，草稿已保留"
            return
        }
        guard let conversationId = currentConversationIdString, let targetClient = targetSlot.client else {
            if fromRing { IdeaRingDictation.trace("blocked: remote not connected") }
            composerState.cloudDialogueErrorMessage = macGatewayL("会话或 \(targetRole.displayName) 配对尚未就绪，草稿已保留")
            return
        }
        let pendingImages = viewModel.pendingImages
        let pendingMedia = viewModel.pendingMedia
        let pendingFile = viewModel.pendingSelectedFilePreview
        let payload = viewModel.composerPayload(text)
        let hasAttachments = !pendingImages.isEmpty || !pendingMedia.isEmpty || payload.file != nil
        let validationDraft = MacGatewayCloudDialogueInputRequest(
            text: payload.text,
            conversationId: conversationId,
            attachments: hasAttachments ? [MacGatewayDialogueAttachmentInput(mimeType: "application/octet-stream")] : nil
        )
        if let error = validationDraft.validationError {
            if fromRing { IdeaRingDictation.trace("blocked: invalid remote request") }
            composerState.cloudDialogueErrorMessage = error
            return
        }

        let workItemId = composerState.unifiedMacFollowupWorkItemId
        let submission = composerState.beginCloudDialogueSubmit(text: text, targetWorkItemId: workItemId,
            context: remoteSubmissionContext(client: targetClient, conversationId: conversationId))
        let requestId = submission.requestId
        ChatUserSendEntranceGate.arm("unified-user:\(requestId)")
        dismissKeyboard()
        scrollToBottomSource = .button
        scrollToBottomTrigger &+= 1
        // Start on the current actor so the validated pairing and draft are still the ones selected at tap.
        let ringTime = fromRing ? IdeaRingBackgroundTime() : nil
        Task.immediate { @MainActor in
            defer { ringTime?.finish() }
            defer {
                if composerState.cloudDialogueSubmitGeneration == submission.generation {
                    composerState.isSubmittingCloudDialogue = false
                }
            }
            let preparedAttachments: [MacGatewayDialogueAttachmentInput]?
            do {
                preparedAttachments = try await prepareRemoteDialogueAttachments(
                    requestId: requestId, images: pendingImages, media: pendingMedia, file: payload.file, slot: targetSlot, client: targetClient
                )
            } catch {
                if currentConversationIdString == conversationId {
                    if fromRing { IdeaRingDictation.trace("blocked: attachment preparation") }
                    composerState.cloudDialogueErrorMessage = error.localizedDescription
                }
                return
            }
            guard targetSlot.client === targetClient, currentConversationIdString == conversationId,
                  activeUnifiedDelegationRole == targetRole else { return }
            let result = await targetSlot.delegateToMacInUnifiedTimeline(
                text: payload.text,
                conversationId: conversationId,
                requestId: requestId,
                targetWorkItemId: workItemId,
                attachments: preparedAttachments
            )
            RingReadout.shared.track(result, on: targetSlot)
            guard currentConversationIdString == conversationId,
                  composerState.cloudDialogueSubmitGeneration == submission.generation else { return }
            var currentDraft = fromRing ? ringRemoteDraft(after: result) : (composerInputController.currentText() ?? viewModel.inputText)
            var currentTarget = composerState.unifiedMacFollowupWorkItemId
            composerState.finishCloudDialogueSubmit(
                generation: submission.generation, submittedText: text, submittedTargetWorkItemId: workItemId,
                submittedFingerprint: submission.fingerprint,
                currentContext: remoteSubmissionContext(client: targetClient, conversationId: conversationId),
                currentInputText: &currentDraft, selectedWorkItemId: &currentTarget, result: result
            )
            if viewModel.inputText != currentDraft { viewModel.inputText = currentDraft }
            if case .success(let receipt) = result, receipt.state != .cancelled {
                clearSentDialogueAttachments(images: pendingImages, media: pendingMedia, file: pendingFile)
                if activeUnifiedDelegationRole == targetRole, composerState.unifiedMacFollowupWorkItemId == workItemId {
                    _ = composerState.takeUnifiedRemoteTarget(executionTarget: effectiveExecutionTarget)
                }
            } else if currentTarget == nil && composerState.unifiedMacFollowupWorkItemId == workItemId {
                composerState.unifiedMacFollowupWorkItemId = nil
                composerState.unifiedFollowupTargetRole = nil
            }
        }
    }

    private func remoteSubmissionContext(client: MacGatewayClient, conversationId: String?) -> String {
        let imageIDs = viewModel.pendingImages.map { $0.id.uuidString }.joined(separator: ",")
        let mediaIDs = viewModel.pendingMedia.map { $0.id.uuidString }.joined(separator: ",")
        let file = viewModel.pendingSelectedFilePreview.map { String($0.hashValue) } ?? ""
        let defaults = viewModel.sharedSettings.defaults
        let threshold = defaults.bool(forKey: IOSDisplayPreferenceKeys.pasteLongTextAsFile)
            ? IOSChatRenderPreferences.textThreshold(in: defaults) : 0
        return "\(ObjectIdentifier(client))|\(conversationId ?? "")|\(imageIDs)|\(mediaIDs)|\(file)|\(threshold)"
    }

    private func prepareRemoteDialogueAttachments(
        requestId: String, images: [ChatViewModel.PendingChatImage], media: [ChatViewModel.PendingChatMedia] = [], file: SelectedDocumentReadResult?,
        slot: MacGatewayStore, client: MacGatewayClient
    ) async throws -> [MacGatewayDialogueAttachmentInput]? {
        guard !images.isEmpty || !media.isEmpty || file != nil else { return nil }
        if let prepared = composerState.preparedDialogueAttachments, prepared.requestId == requestId { return prepared.items }
        do {
            let items = try await IOSDialogueAttachmentUploader.prepareAttachments(
                imageDataURLs: images.map(\.dataUrl), mediaItems: media, selectedFile: file, client: client
            )
            guard slot.client === client, composerState.activeCloudDialogueRequestId == requestId else { throw CancellationError() }
            composerState.preparedDialogueAttachments = (requestId, items)
            return items
        } catch {
            _ = slot.forgetIfRevoked(error, for: client)
            throw error
        }
    }

    private func clearSentDialogueAttachments(images: [ChatViewModel.PendingChatImage], media: [ChatViewModel.PendingChatMedia] = [], file: SelectedDocumentReadResult?) {
        let ids = Set(images.map(\.id))
        if !ids.isEmpty { viewModel.pendingImages.removeAll { ids.contains($0.id) } }
        let mediaIDs = Set(media.map(\.id))
        if !mediaIDs.isEmpty { viewModel.pendingMedia.removeAll { mediaIDs.contains($0.id) } }
        if let file, viewModel.pendingSelectedFilePreview == file { viewModel.pendingSelectedFilePreview = nil }
    }

    /// Phase 2 §3.2 / §3.4: When Cloud has an online Mac device, routes "交给 Mac" through Cloud `device_call(mac, "mac_run_task")`
    /// and writes the result back to the local conversation as a `crossDeviceCard(kind: .result)`.
    private func delegateToMacViaCloudDeviceCall(
        text: String,
        macDevice: IOSPairedDeviceCapabilitiesSnapshot,
        conversationId: String, fromRing: Bool
    ) {
        let store = MacGatewayStore.shared
        guard let cloudClient = store.client else {
            if fromRing { IdeaRingDictation.trace("blocked: remote not connected") }
            composerState.cloudDialogueErrorMessage = macGatewayL("云端连接尚未就绪，草稿已保留")
            return
        }
        let pendingImages = viewModel.pendingImages
        let pendingMedia = viewModel.pendingMedia
        let pendingFile = viewModel.pendingSelectedFilePreview
        let payload = viewModel.composerPayload(text)
        composerState.isSubmittingCloudDialogue = true
        composerState.cloudDialogueErrorMessage = nil
        dismissKeyboard()
        scrollToBottomSource = .button
        scrollToBottomTrigger &+= 1

        let ringTime = fromRing ? IdeaRingBackgroundTime() : nil
        Task { @MainActor in
            defer { ringTime?.finish() }
            defer { composerState.isSubmittingCloudDialogue = false }
            let inputRelayIds: [CrossDeviceJSONValue]
            do {
                let prepared = try await IOSDialogueAttachmentUploader.prepareAttachments(
                    imageDataURLs: pendingImages.map(\.dataUrl),
                    mediaItems: pendingMedia,
                    selectedFile: payload.file,
                    client: cloudClient,
                    targetDeviceId: macDevice.deviceId
                )
                inputRelayIds = prepared.compactMap { $0.relayId.map(CrossDeviceJSONValue.string) }
            } catch {
                if currentConversationIdString == conversationId {
                    if fromRing { IdeaRingDictation.trace("blocked: attachment preparation") }
                    composerState.cloudDialogueErrorMessage = error.localizedDescription
                }
                return
            }
            guard store.client === cloudClient, currentConversationIdString == conversationId else { return }

            var callArgs: [String: CrossDeviceJSONValue] = [
                "task": .string(payload.text.isEmpty && payload.file != nil ? "请处理随附的文件。" : payload.text),
                "conversationId": .string(conversationId)
            ]
            if fromRing, let hint = RingReadout.submission?.hint { callArgs["turnContext"] = .string(hint) }
            if !inputRelayIds.isEmpty {
                callArgs["inputRelayIds"] = .array(inputRelayIds)
            }
            let result = await store.invokeRemoteDeviceCall(
                deviceId: macDevice.deviceId,
                tool: "mac_run_task",
                arguments: callArgs,
                waitSeconds: 0,
                conversationId: conversationId
            )
            if fromRing { RingReadout.shared.trackRelay(result, on: store) }
            if fromRing, case .failure = result { IdeaRingDictation.trace("Mac relay failed") }
            switch result {
            case .success(let response):
                let isCurrent = currentConversationIdString == conversationId
                guard response.status == "pending" || response.status == "completed" || response.status == "ok" else {
                    if isCurrent {
                        if fromRing { IdeaRingDictation.trace("blocked: Mac rejected request") }
                        composerState.cloudDialogueErrorMessage = (response.error?.message ?? macGatewayL("Mac 暂时无法接手任务")) + "，草稿已保留"
                    }
                    return
                }
                if fromRing { IdeaRingDictation.trace("remote send accepted") }
                if isCurrent, store.client === cloudClient {
                    let currentDraft = fromRing ? viewModel.inputText : (composerInputController.currentText() ?? viewModel.inputText)
                    if currentDraft.trimmingCharacters(in: .whitespacesAndNewlines) == text {
                        viewModel.inputText = ""
                    }
                    clearSentDialogueAttachments(images: pendingImages, media: pendingMedia, file: pendingFile)
                }
                let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
                let accepted = response.result?.objectValue?["accepted"] == .bool(true)
                let status: CrossDeviceCard.Status = response.status == "pending" || accepted ? .running : .done
                let output = response.error?.message
                    ?? ["output", "summary", "text", "message"]
                        .lazy
                        .compactMap { response.result?.objectValue?[$0]?.stringValue }
                        .first
                    ?? (status == .running ? "已交给 \(macDevice.deviceName) 执行" : "Mac 已完成任务")
                let outputFields = response.result?.objectValue
                let card = CrossDeviceCard(
                    kind: .result,
                    cardId: "device-call:\(response.callId)",
                    sourceDeviceId: macDevice.deviceId,
                    sourceDeviceName: macDevice.deviceName,
                    title: String(payload.text.prefix(60)),
                    status: status,
                    createdAt: nowMs,
                    payload: CrossDeviceCardPayload(
                        targetLabel: macDevice.deviceName,
                        summary: String(output.prefix(160)),
                        detailText: outputFields?["detailText"]?.stringValue ?? output,
                        attachments: CrossDeviceCardAttachment.deviceCallAttachments(from: outputFields)
                    )
                )
                _ = await viewModel.appendOrUpdateCrossDeviceCard(card, targetConversationIdHex: conversationId)
            case .failure(MacGatewayError.notFound):
                if currentConversationIdString == conversationId {
                    composerState.cloudDialogueErrorMessage = macGatewayL("当前云端暂不支持交给 Mac，草稿已保留")
                }
            case .failure(let error):
                if currentConversationIdString == conversationId {
                    composerState.cloudDialogueErrorMessage = error.localizedDescription + "，草稿已保留"
                }
            }
        }
    }

    func beginMacModificationFromApproval(_ approval: MacGatewayApprovalCardItem) {
        guard let workItemId = approval.workItemId else { return }
        composerState.activeDuetTab = .chat
        composerState.unifiedMacFollowupWorkItemId = workItemId
        composerState.unifiedFollowupTargetRole = approval.endpointRole
        if viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            viewModel.inputText = "修改「\(approval.summary)」："
        }
        composerState.isInputFocused = true
    }

    private func sendCloudDialogueFromComposer(text: String, scopedDraft: ScopedCloudReplyDraft? = nil, fromRing: Bool) {
        let store = MacGatewayStore.shared
        // §5.1: local-only unmirrored quote must NOT silently upload raw text to cloud;
        // keep draft and ask the user to explicitly cancel the quote first.
        if let localReply = composerState.localPendingReplyTo, localReply.originRef.isLocalLedger {
            if fromRing { IdeaRingDictation.trace("blocked: reply unavailable") }
            composerState.cloudDialogueErrorMessage = macGatewayL("这条引用来自未同步的本地消息，请先点击取消引用再发送到云端")
            return
        }
        let pendingReply = scopedDraft?.reply ?? store.cloudDialoguePendingReplyTo
        if let pendingReply, pendingReply.originRef.isLocalLedger {
            if fromRing { IdeaRingDictation.trace("blocked: reply unavailable") }
            composerState.cloudDialogueErrorMessage = macGatewayL("这条引用来自未同步的本地消息，请先点击取消引用再发送到云端")
            return
        }
        if scopedDraft == nil, let pendingReply, pendingReply.conversationId != store.cloudMainConversationScope {
            if fromRing { IdeaRingDictation.trace("blocked: reply unavailable") }
            composerState.cloudDialogueErrorMessage = macGatewayL("请回到原会话引用这条消息")
            return
        }
        if pendingReply != nil, !store.cloudDialogueFeatureSupport.replyRef {
            if fromRing { IdeaRingDictation.trace("blocked: reply unavailable") }
            composerState.cloudDialogueErrorMessage = macGatewayL("当前云端版本不支持引用回复，请先取消引用后再发送")
            return
        }
        guard let submittedClient = store.client else {
            if fromRing { IdeaRingDictation.trace("blocked: remote not connected") }
            composerState.cloudDialogueErrorMessage = macGatewayL("云端配对尚未就绪，草稿已保留")
            return
        }
        let submittedConversationId = currentConversationIdString
        let submittedCloudScope = store.cloudMainConversationScope
        let submissionScope = scopedDraft?.scope.conversationId ?? submittedCloudScope
        let pendingImages = viewModel.pendingImages
        let pendingMedia = viewModel.pendingMedia
        let pendingFile = viewModel.pendingSelectedFilePreview
        let payload = viewModel.composerPayload(text)
        let resolvedTarget = scopedDraft == nil ? effectiveCloudDialogueTarget : nil
        let targetWorkItemId = resolvedTarget?.workItemId
        let wasAutoSelected = resolvedTarget?.isAutoSelected == true
        let submission = composerState.beginCloudDialogueSubmit(
            text: text,
            targetWorkItemId: targetWorkItemId,
            reply: pendingReply?.originRef,
            context: remoteSubmissionContext(client: submittedClient, conversationId: submissionScope)
        )
        ChatUserSendEntranceGate.arm("\(scopedDraft == nil ? "cloud" : "unified")-user:\(submission.requestId)")
        dismissKeyboard()
        if scopedDraft == nil { viewModel.suggestionDraftChanged(text) }

        let ringTime = fromRing ? IdeaRingBackgroundTime() : nil
        Task { @MainActor in
            defer { ringTime?.finish() }
            defer {
                if composerState.cloudDialogueSubmitGeneration == submission.generation {
                    composerState.isSubmittingCloudDialogue = false
                }
            }
            guard store.client === submittedClient else { return }
            let preparedAttachments: [MacGatewayDialogueAttachmentInput]?
            do {
                preparedAttachments = try await prepareRemoteDialogueAttachments(
                    requestId: submission.requestId, images: pendingImages, media: pendingMedia, file: payload.file, slot: store, client: submittedClient
                )
            } catch {
                if currentConversationIdString == submittedConversationId {
                    if fromRing { IdeaRingDictation.trace("blocked: attachment preparation") }
                    composerState.cloudDialogueErrorMessage = error.localizedDescription
                }
                return
            }
            guard store.client === submittedClient, currentConversationIdString == submittedConversationId else { return }
            let result: Result<MacGatewayCloudDialogueReceipt, Error>
            if let scopedDraft {
                guard composerState.scopedCloudReply == scopedDraft else { return }
                result = await scopedDraft.send(text: payload.text, requestId: submission.requestId, store: store,
                    conversationId: submittedConversationId, target: activeUnifiedDelegationRole, attachments: preparedAttachments)
            } else if let targetWorkItemId {
                result = await store.sendCloudWorkItemInput(
                    workItemId: targetWorkItemId,
                    text: payload.text,
                    requestId: submission.requestId,
                    replyTo: pendingReply,
                    attachments: preparedAttachments
                )
            } else {
                result = await store.sendCloudDialogueMessage(
                    text: payload.text,
                    requestId: submission.requestId,
                    conversationId: submittedCloudScope,
                    replyTo: pendingReply,
                    attachments: preparedAttachments
                )
            }
            RingReadout.shared.track(result, on: store)
            guard currentConversationIdString == submittedConversationId,
                  composerState.cloudDialogueSubmitGeneration == submission.generation else { return }
            var currentDraft = fromRing ? ringRemoteDraft(after: result) : (composerInputController.currentText() ?? viewModel.inputText)
            let currentEffectiveTargetId = effectiveCloudDialogueTargetWorkItemId
            var selectedWorkItemId = scopedDraft == nil ? (store.selectedCloudDialogueWorkItemId ?? currentEffectiveTargetId) : nil
            let isSubmittedTargetStillActive = targetWorkItemId.map {
                store.cloudDialogueWorkItemAcceptsInput($0)
            } ?? false
            composerState.finishCloudDialogueSubmit(
                generation: submission.generation,
                submittedText: text,
                submittedTargetWorkItemId: targetWorkItemId,
                submittedFingerprint: submission.fingerprint,
                currentReply: scopedDraft == nil ? store.cloudDialoguePendingReplyTo?.originRef : composerState.scopedCloudReply?.reply.originRef,
                currentContext: remoteSubmissionContext(client: submittedClient, conversationId: submissionScope),
                isSubmittedTargetStillActive: isSubmittedTargetStillActive,
                currentInputText: &currentDraft,
                selectedWorkItemId: &selectedWorkItemId,
                result: result
            )
            if viewModel.inputText != currentDraft {
                viewModel.inputText = currentDraft
            }
            if case .success(let receipt) = result, receipt.state != .cancelled {
                clearSentDialogueAttachments(images: pendingImages, media: pendingMedia, file: pendingFile)
            }
            if let scopedDraft {
                if case let .success(receipt) = result, receipt.state != .cancelled, composerState.scopedCloudReply == scopedDraft {
                    composerState.scopedCloudReply = nil
                }
                return
            }
            if selectedWorkItemId == nil {
                if store.selectedCloudDialogueWorkItemId != nil {
                    store.selectedCloudDialogueWorkItemId = nil
                }
            } else if !wasAutoSelected, store.selectedCloudDialogueWorkItemId != selectedWorkItemId {
                store.selectedCloudDialogueWorkItemId = selectedWorkItemId
            }
            if case .success(let receipt) = result {
                if receipt.state != .cancelled {
                    if store.cloudDialoguePendingReplyTo == pendingReply { store.cancelCloudReply() }
                    composerState.cloudDialogueTaskNotice = nil
                    viewModel.suggestionMessageSubmitted(text)
                }
                _ = await store.pollCloudDialogueEvents()
                viewModel.refreshCloudSuggestions(gateway: store)
            }
        }
    }

    enum ComposerStopAction: Equatable {
        case cloudMainDialogue
        case visionRecognition
        case localGeneration
        case unifiedRemote(role: MacGatewayEndpointRole, workItemId: String)
        case none
    }

    static func resolvedComposerStopMode(
        isCloudMainDialogueActive: Bool,
        isRemoteSendTarget: Bool,
        isRunActive: Bool,
        isRecognizingImages: Bool,
        hasSendableContent: Bool,
        sendEnabled: Bool,
        remoteStopTargetWorkItemId: String?,
        isSubmittingCloudDialogue: Bool
    ) -> Bool {
        if isCloudMainDialogueActive {
            return cloudComposerSendButtonIsStopMode(
                hasTrimmedInput: hasSendableContent,
                activeTargetWorkItemId: remoteStopTargetWorkItemId,
                isSubmittingCloudDialogue: isSubmittingCloudDialogue
            )
        }
        if isRunActive || isRecognizingImages {
            return composerSendButtonIsStopMode(
                isRunActive: isRunActive,
                isRecognizingImages: isRecognizingImages,
                hasSendableContent: hasSendableContent,
                sendEnabled: sendEnabled
            )
        }
        if isRemoteSendTarget {
            return cloudComposerSendButtonIsStopMode(
                hasTrimmedInput: hasSendableContent,
                activeTargetWorkItemId: remoteStopTargetWorkItemId,
                isSubmittingCloudDialogue: isSubmittingCloudDialogue
            )
        }
        return false
    }

    static func resolvedComposerStopAction(
        isCloudMainDialogueActive: Bool,
        isRecognizingImages: Bool,
        isLocalRunActive: Bool,
        unifiedRemoteTarget: (role: MacGatewayEndpointRole, workItemId: String)?
    ) -> ComposerStopAction {
        if isCloudMainDialogueActive {
            return .cloudMainDialogue
        }
        if isRecognizingImages {
            return .visionRecognition
        }
        if isLocalRunActive {
            return .localGeneration
        }
        if let unifiedRemoteTarget,
           !unifiedRemoteTarget.workItemId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .unifiedRemote(role: unifiedRemoteTarget.role, workItemId: unifiedRemoteTarget.workItemId)
        }
        return .none
    }

    private var activeUnifiedRemoteStopTarget: (role: MacGatewayEndpointRole, workItemId: String)? {
        guard !isCloudMainDialogueActive, let role = activeUnifiedDelegationRole else { return nil }
        let slot = MacGatewayStore.shared.slot(for: role)
        if let followupId = composerState.unifiedMacFollowupWorkItemId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !followupId.isEmpty,
           slot.cloudDialogueWorkItemAcceptsInput(followupId) {
            return (role, followupId)
        }
        guard let workItemId = slot.latestStoppableUnifiedWorkItemId(for: currentConversationIdString) else {
            return nil
        }
        return (role, workItemId)
    }

    private var isCurrentComposerStopInFlight: Bool {
        if isCloudMainDialogueActive {
            let store = MacGatewayStore.shared
            return store.hasInFlightStopWorkItemRequest(forConversationId: store.cloudMainConversationScope)
        }
        if isCurrentConversationRunActive {
            return viewModel.isCancellingCurrentConversation
        }
        if let role = activeUnifiedDelegationRole, let conversationId = currentConversationIdString {
            return MacGatewayStore.shared.slot(for: role).hasInFlightStopWorkItemRequest(forConversationId: conversationId)
        }
        return false
    }

    struct ComposerStopContext {
        let requestId: String?
        let conversationId: String?
        let cloudScope: String?
        let destination: ComposerDestination
        let submitGeneration: Int

        @MainActor
        func stop(workItemId: String, on slot: MacGatewayStore, current: () -> Self) async -> String? {
            guard let requestId else { return nil }
            let client = slot.client
            let result = await slot.stopCloudWorkItem(
                workItemId: workItemId, requestId: requestId, conversationId: cloudScope == nil ? conversationId : nil
            )
            guard case .failure(let error) = result, slot.client === client else { return nil }
            let visible = current()
            guard visible.requestId == requestId, visible.submitGeneration == submitGeneration,
                  visible.conversationId == conversationId, visible.cloudScope == cloudScope,
                  visible.destination.role == destination.role else { return nil }
            // Staging a stop clears the main dialogue selection. A different task, however,
            // must not inherit this operation's error.
            if cloudScope != nil {
                if let selected = visible.destination.workItemId, selected != workItemId { return nil }
            } else if visible.destination.workItemId != destination.workItemId {
                return nil
            }
            return slot.cloudDialogueFriendlyErrorMessage(for: error)
        }
    }

    private var composerStopContext: ComposerStopContext {
        ComposerStopContext(
            requestId: composerStopRequestId, conversationId: currentConversationIdString,
            cloudScope: isCloudMainDialogueActive ? MacGatewayStore.shared.cloudMainConversationScope : nil,
            destination: composerDestination, submitGeneration: composerState.cloudDialogueSubmitGeneration
        )
    }

    private func stopRemoteWorkItemFromComposer(role: MacGatewayEndpointRole, workItemId: String) {
        let slot = MacGatewayStore.shared.slot(for: role)
        composerState.cloudDialogueErrorMessage = nil
        composerState.cloudDialogueTaskNotice = nil
        composerStopRequestId = UUID().uuidString.lowercased()
        let operation = composerStopContext
        Task.immediate { @MainActor in
            if let message = await operation.stop(workItemId: workItemId, on: slot, current: { composerStopContext }) {
                composerState.cloudDialogueErrorMessage = message
            }
        }
    }

    private func stopActiveCloudWorkItemFromComposer() {
        let store = MacGatewayStore.shared
        let committedText = composerInputController.currentText() ?? viewModel.inputText
        let hasTrimmedInput = !committedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard let targetWorkItemId = Self.cloudComposerStopTargetWorkItemId(
            hasTrimmedInput: hasTrimmedInput,
            isSubmittingCloudDialogue: composerState.isSubmittingCloudDialogue,
            composerState: composerState.localStateSnapshot,
            store: store
        ) else {
            return
        }
        stopRemoteWorkItemFromComposer(role: .cloud, workItemId: targetWorkItemId)
    }

    @MainActor
    static func cloudComposerStopTargetWorkItemId(
        hasTrimmedInput: Bool,
        isSubmittingCloudDialogue: Bool,
        composerState: ChatComposerLocalState,
        store: MacGatewayStore
    ) -> String? {
        let candidate = resolvedCloudDialogueTarget(composerState: composerState, store: store)?.workItemId
        guard cloudComposerSendButtonIsStopMode(
            hasTrimmedInput: hasTrimmedInput,
            activeTargetWorkItemId: candidate,
            isSubmittingCloudDialogue: isSubmittingCloudDialogue
        ) else {
            return nil
        }
        return candidate
    }

    @MainActor
    @discardableResult
    static func triggerCloudComposerStop(
        hasTrimmedInput: Bool,
        isSubmittingCloudDialogue: Bool,
        composerState: ChatComposerLocalState,
        store: MacGatewayStore
    ) async -> Result<MacGatewayCloudDialogueReceipt, Error>? {
        guard let workItemId = cloudComposerStopTargetWorkItemId(
            hasTrimmedInput: hasTrimmedInput,
            isSubmittingCloudDialogue: isSubmittingCloudDialogue,
            composerState: composerState,
            store: store
        ) else {
            return nil
        }
        return await store.stopCloudWorkItem(workItemId: workItemId)
    }

    private func openComposerModelSheet() {
        guard composerModelPickerEnabled else { return }
        composerState.activeComposerPanel = nil
        if let currentText = composerInputController.currentText(),
           currentText != viewModel.inputText {
            viewModel.inputText = currentText
        }
        if isCloudModelTargetActive {
            let cloudStore = MacGatewayStore.shared
            if cloudStore.cloudConfig == nil, !cloudStore.cloudConfigLoading {
                Task { @MainActor in
                    await cloudStore.refreshCloudConfig()
                }
            }
        }
        composerState.isModelSheetPresented = true
        Task { @MainActor in
            await Task.yield()
            dismissKeyboard()
        }
    }

    var configurationIssue: ChatConfigurationIssue? {
        _ = sharedSettings.revision
        return viewModel.configurationIssue
    }

    private var inputPlaceholder: String {
        if let targetRole = activeUnifiedDelegationRole {
            let placeholderKey: String = if composerState.unifiedMacFollowupWorkItemId != nil {
                "补充给 \(targetRole.displayName)任务..."
            } else {
                "发消息给 \(targetRole.displayName)..."
            }
            return IOSAppLocalization.string(placeholderKey, defaultValue: placeholderKey)
        }
        if isCloudMainDialogueActive {
            let cloudKey = effectiveCloudDialogueTarget == nil
                ? "发消息给 云端..."
                : "补充当前云端任务..."
            return IOSAppLocalization.string(cloudKey, defaultValue: cloudKey)
        }
        let key: String = switch configurationIssue {
        case .some(.missingAPIKey):
            "先添加 API Key"
        case .some(.invalidBaseURL):
            "先修正服务商地址"
        case .some(.missingModel):
            "先选择模型"
        case .some(.missingProvider):
            "先配置服务商"
        case .some(.unsupportedProvider):
            "先切换服务商"
        case .some(.codexNotSignedIn):
            "先登录 Codex"
        case .some(.chatGptSiwcNotSignedIn):
            "先登录 ChatGPT"
        case .some(.grokNotSignedIn):
            "先登录 Grok"
        case .some(.geminiNotSignedIn):
            "先登录 Antigravity"
        case .some(.providerDisabled):
            "先启用服务商"
        case .none:
            "发消息给 Amber..."
        }
        return IOSAppLocalization.string(key, defaultValue: key)
    }

    private var hasPendingToolApproval: Bool {
        viewModel.pendingMemoryApproval != nil ||
            viewModel.pendingSearchApproval != nil ||
            viewModel.pendingWebMountApproval != nil ||
            viewModel.pendingWorkspaceApproval != nil ||
            viewModel.pendingIshHandoffApproval != nil ||
            viewModel.pendingMcpApproval != nil ||
            viewModel.pendingCouncilApproval != nil ||
            viewModel.pendingAskUser != nil ||
            viewModel.pendingRecipeApproval != nil
    }

    var hasPendingComposerGate: Bool {
        hasPendingToolApproval || viewModel.pendingToolOutcomeUnknown != nil
    }

    private var isCurrentConversationRunActive: Bool {
        viewModel.isGenerationActiveForCurrentConversation ||
            hasPendingToolApproval ||
            viewModel.isLoading
    }

    /// P1-a: 生成中且有可入队内容（文本/图/文件）时，发送键翻转为「发送（加入队列）」；
    /// 无内容时保持「停止」。run 激活但发送被拦截（队列满）时保持停止键。
    private var isComposerStopMode: Bool {
        Self.composerSendButtonIsStopMode(
            isRunActive: isCurrentConversationRunActive,
            isRecognizingImages: viewModel.isRecognizingImages,
            hasSendableContent: hasComposerSendableContent,
            sendEnabled: sendEnabled
        )
    }

    static func composerSendButtonIsStopMode(
        isRunActive: Bool,
        isRecognizingImages: Bool,
        hasSendableContent: Bool,
        sendEnabled: Bool
    ) -> Bool {
        guard isRunActive || isRecognizingImages else { return false }
        if isRecognizingImages { return true }
        return !hasSendableContent || !sendEnabled
    }

    static func cloudComposerSendButtonIsStopMode(
        hasTrimmedInput: Bool,
        activeTargetWorkItemId: String?,
        isSubmittingCloudDialogue: Bool
    ) -> Bool {
        guard !hasTrimmedInput, !isSubmittingCloudDialogue else { return false }
        guard let id = activeTargetWorkItemId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty else {
            return false
        }
        return true
    }

    private var hasComposerSendableContent: Bool {
        !viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !viewModel.pendingImages.isEmpty
            || !viewModel.pendingMedia.isEmpty
            || viewModel.pendingSelectedFilePreview != nil
    }

    private var showsComposerMeta: Bool {
        composerState.isInputFocused ||
            composerState.activeComposerPanel != nil ||
            composerState.isModelSheetPresented
    }

    var isCloudModelTargetActive: Bool {
        isCloudMainDialogueActive || activeUnifiedDelegationRole == .cloud
    }

    private var isMacModelTargetActive: Bool {
        activeUnifiedDelegationRole == .mac
    }

    var composerModelPickerEnabled: Bool {
        composerDestination.allowsModelChange
    }

    static func composerModelDisplayLabel(
        isCloudTarget: Bool,
        isMacTarget: Bool,
        cloudModelId: String?,
        cloudLoading: Bool,
        macModelId: String?,
        localModelId: String
    ) -> String {
        if isCloudTarget {
            if let modelId = cloudModelId?.trimmingCharacters(in: .whitespacesAndNewlines), !modelId.isEmpty {
                return modelId
            }
            return IOSAppLocalization.string(
                cloudLoading ? "云端模型…" : "未配置云端模型",
                defaultValue: cloudLoading ? "云端模型…" : "未配置云端模型"
            )
        }
        if isMacTarget {
            if let modelId = macModelId?.trimmingCharacters(in: .whitespacesAndNewlines), !modelId.isEmpty {
                return modelId
            }
            return IOSAppLocalization.string("Mac 端模型", defaultValue: "Mac 端模型")
        }
        let trimmed = localModelId.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未选择模型" : trimmed
    }

    private var composerModelLabel: String {
        let cloudStore = MacGatewayStore.shared
        return Self.composerModelDisplayLabel(
            isCloudTarget: isCloudModelTargetActive,
            isMacTarget: isMacModelTargetActive,
            cloudModelId: cloudStore.cloudComposerModelLabel,
            cloudLoading: cloudStore.cloudConfigLoading,
            macModelId: cloudStore.macSlot?.cloudComposerModelLabel,
            localModelId: composerCurrentModelID
        )
    }

    private var composerCurrentModelID: String {
        let modelId = sharedSettings.snapshot.getCurrentChatModel()?.modelId ?? settingsStore.modelId
        return modelId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var composerCurrentModelSelection: String {
        _ = sharedSettings.revision
        return sharedSettings.snapshot.getCurrentChatModel()?.id.description() ?? composerCurrentModelID
    }

    private var composerQuickModels: [ComposerModelOption] {
        _ = sharedSettings.revision
        return ComposerProviderGroup.currentConfiguration(
            sharedSettings: sharedSettings,
            currentModel: composerCurrentModelSelection
        ).flatMap(\.models)
    }

    private func selectComposerQuickModel(_ model: ComposerModelOption) {
        sharedSettings.setCurrentAssistantChatModelId(model.id)
        sharedSettings.syncLegacySettingsStoreForCurrentChat(settingsStore)
        viewModel.reasoningLevel = sharedSettings.currentAssistantReasoningLevel()
        viewModel.bumpMessageRevision(reason: .settingsRefresh)
    }

    private var selectedReasoningOption: ComposerReasoningOption {
        _ = sharedSettings.revision
        return ComposerReasoningOption(reasoningLevel: sharedSettings.currentAssistantReasoningLevel())
    }

    private var availableReasoningOptions: [ComposerReasoningOption] {
        _ = sharedSettings.revision
        let options = sharedSettings.currentAssistantReasoningLevels().map(ComposerReasoningOption.init)
        var seen = Set<ComposerReasoningOption>()
        let unique = options.filter { seen.insert($0).inserted }
        return unique.isEmpty ? [.off] : unique
    }

    private var reasoningIsAvailable: Bool {
        availableReasoningOptions.contains { $0 != .off }
    }

    // Reasoning effort shown on the thinking pill (e.g. "Auto"); nil when reasoning is off.
    var composerReasoningLabel: String? {
        let option = selectedReasoningOption
        guard option != .off else { return nil }
        return option.title
    }

    private var selectedReasoningBinding: Binding<ComposerReasoningOption> {
        Binding(
            get: { selectedReasoningOption },
            set: { option in
                sharedSettings.updateCurrentAssistantReasoningLevel(option.reasoningLevel)
                viewModel.reasoningLevel = sharedSettings.currentAssistantReasoningLevel()
            }
        )
    }

    private var inputFocusBinding: Binding<Bool> {
        Binding(
            get: { composerState.isInputFocused },
            set: { composerState.isInputFocused = $0 }
        )
    }

    private var reasoningAccessibilityValue: String {
        reasoningIsAvailable
            ? selectedReasoningOption.title
            : IOSAppLocalization.string(
                "当前模型未标记 Reasoning",
                defaultValue: "当前模型未标记 Reasoning"
            )
    }

    private func toggleComposerPanel(_ panel: ComposerPanel) {
        composerState.activeComposerPanel = composerState.activeComposerPanel == panel ? nil : panel
    }

    // MARK: - Argon 3+1 Mode & Host Switcher Actions

    private func animateDuetTabSelection(_ tab: AmberDuetModeTab) {
        let current = composerState.activeDuetTab
        guard current != tab else { return }
        let opensOrClosesPanel = current == .chat || tab == .chat
        withAnimation(opensOrClosesPanel && !reduceMotion ? .snappy(duration: 0.24) : nil) {
            selectDuetTab(tab)
        }
    }

    func selectDuetTab(_ tab: AmberDuetModeTab) {
        ChatRenderProbe.record("panel-select-tab")
        ChatRenderProbe.measureUs("us:panel-select-tab") {
            if let committed = composerInputController.committedText(), committed != viewModel.inputText {
                viewModel.inputText = committed
            }
            if tab != .chat {
                composerState.activeComposerPanel = nil
                composerState.isAttachExpanded = false
                dismissKeyboard()
            }
            composerState.activeDuetTab = tab
        }
    }

    func selectMainDialogueHost(useCloud: Bool) {
        let store = MacGatewayStore.shared
        guard store.connection != nil || !useCloud else {
            isPresentingCloudGatewaySettings = true
            return
        }
        store.setCloudMainDialogueSelected(useCloud)
        composerStopRequestId = nil
        if useCloud {
            composerState.unifiedMacFollowupWorkItemId = nil
            composerState.unifiedFollowupTargetRole = nil
        }
        composerState.cloudDialogueErrorMessage = nil
        if composerState.activeDuetTab != .chat {
            composerState.activeDuetTab = .chat
        }
        syncIslandPresentation()
        if useCloud {
            Task { @MainActor in
                await store.refresh()
                _ = await store.pollCloudDialogueEvents()
            }
        }
    }

    func followupTaskInChat(_ followupTask: AmberUnifiedTaskItem) {
        if let committed = composerInputController.committedText(), committed != viewModel.inputText {
            viewModel.inputText = committed
        }
        composerState.exitBackgroundHandoffModePreservingDraft()
        composerState.activeDuetTab = .chat
        if viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let actionTitle = followupTask.actionTitle {
                viewModel.inputText = "请继续处理「\(followupTask.title)」（\(actionTitle)）："
            } else {
                viewModel.inputText = "跟进任务「\(followupTask.title)」："
            }
        }
        composerState.isInputFocused = true
    }

    func delegatePromptToMainChat(_ prompt: String) async -> String? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let committed = composerInputController.committedText(), committed != viewModel.inputText {
            viewModel.inputText = committed
        }
        let sourceId = currentConversationIdString
        if sourceId == nil || activeSpecialistBot != nil
            || sourceId.map({ IOSPhoneAutomationLines.shared.isDedicated(conversationID: $0) }) == true {
            await selectMainPersonaConversation()
            guard let selected = currentConversationIdString, selected != sourceId,
                  !SpecialistBotStore.shared.isSpecialistBotConversation(selected),
                  !IOSPhoneAutomationLines.shared.isDedicated(conversationID: selected) else { return nil }
            handleConversationSwitch()
        }
        guard let destination = currentConversationIdString,
              viewModel.sendInboxSuggestion(trimmed) else { return nil }
        composerState.exitBackgroundHandoffModePreservingDraft()
        if MacGatewayStore.shared.isCloudMainDialogueSelected {
            MacGatewayStore.shared.setCloudMainDialogueSelected(false)
        }
        latestViewportState.value.followPaused = false
        return destination
    }

    func continueNoteInChat(_ entry: NotesWallEntry) {
        if let committed = composerInputController.committedText(), committed != viewModel.inputText {
            viewModel.inputText = committed
        }
        composerState.exitBackgroundHandoffModePreservingDraft()
        composerState.activeDuetTab = .chat
        Task { @MainActor in
            let cloud = MacGatewayStore.shared
            if entry.isCloudCard {
                if cloud.connection == nil {
                    if activeSpecialistBot != nil {
                        await selectMainPersonaConversation()
                    }
                    if cloud.isCloudMainDialogueSelected { selectMainDialogueHost(useCloud: false) }
                } else if let event = entry.cloudEvent, event.isWallEligibleFollowup,
                   let conversationId = event.conversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !conversationId.isEmpty,
                   conversationId != cloud.cloudMainConversationScope {
                    if cloud.isCloudMainDialogueSelected { selectMainDialogueHost(useCloud: false) }
                    guard await openSubAgentSourceConversation(conversationId) else {
                        viewModel.configurationError = "暂时无法打开这条动态的原对话。"
                        return
                    }
                    guard currentConversationIdString?.caseInsensitiveCompare(conversationId) == .orderedSame else {
                        return
                    }
                } else {
                    if activeSpecialistBot != nil {
                        await selectMainPersonaConversation()
                        guard activeSpecialistBot == nil else {
                            viewModel.configurationError = "暂时无法打开主对话。"
                            return
                        }
                    }
                    selectMainDialogueHost(useCloud: true)
                    if let event = entry.cloudEvent, cloud.cloudDialogueFeatureSupport.replyRef,
                       event.timelineOrigin.conversationId == cloud.cloudMainConversationScope {
                        cloud.startCloudReply(to: event)
                    }
                }
            } else {
                if cloud.isCloudMainDialogueSelected { selectMainDialogueHost(useCloud: false) }
                if let conversationId = entry.conversationId {
                    guard await openSubAgentSourceConversation(conversationId) else {
                        viewModel.configurationError = "暂时无法打开这条动态的原对话。"
                        return
                    }
                    // A child conversation opens its own read-only transcript.
                    guard currentConversationIdString?.caseInsensitiveCompare(conversationId) == .orderedSame else {
                        return
                    }
                }
            }
            if viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                viewModel.inputText = entry.continueInChatPrompt
            }
            composerState.isInputFocused = true
        }
    }
}

// Evaluate the composer after the parent page has returned its body. Building both
// trees on the same call stack exhausts the physical device's main stack in Debug.
private struct ChatComposerContent<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

private struct ChatComposerInputDockRow: View {
    let viewModel: ChatViewModel
    let sharedSettings: IOSSharedSettingsStore
    let composerInputController: ComposerInputController
    let isAttachExpanded: Bool
    let hasPendingComposerGate: Bool
    let isRunActive: Bool
    let isStopping: Bool
    let isCloudMainDialogueActive: Bool
    let isRemoteSendTarget: Bool
    let isSubmittingCloudDialogue: Bool
    let cloudStopTargetWorkItemId: String?
    let collapsesComposerForDuetPanel: Bool
    let inputPlaceholder: String
    @Binding var isInputFocused: Bool
    let onToggleAttach: () -> Void
    let isVoiceCallActive: Bool
    let onStartVoiceCall: () -> Void
    let onSendMessage: () -> Void
    let onStopGeneration: () -> Void

    @State private var composerInputHeight: CGFloat = 40

    var body: some View {
        let _ = ChatRenderProbe.record("composer-dock-row")
        let runState = viewModel.currentRun.state
        let hasDraftText = runState.hasDraftText
        let trimmedNonEmpty = runState.hasTrimmedDraftText
        let externalDraftToken = ComposerExternalDraftToken(
            runStateID: ObjectIdentifier(runState),
            revision: runState.externalDraftRevision
        )
        let hasPendingAttachments = !viewModel.pendingImages.isEmpty || !viewModel.pendingMedia.isEmpty || viewModel.pendingSelectedFilePreview != nil
        let hasSendableContent = trimmedNonEmpty || hasPendingAttachments
        let _ = sharedSettings.revision
        let isSendEnabled = isRemoteSendTarget
            ? (hasSendableContent && !viewModel.isAttachingSelectedFile && !isSubmittingCloudDialogue)
            : (viewModel.composerSendBlockReason(hasTrimmedText: trimmedNonEmpty) == nil)
        let isStopMode = ChatView.resolvedComposerStopMode(
            isCloudMainDialogueActive: isCloudMainDialogueActive,
            isRemoteSendTarget: isRemoteSendTarget,
            isRunActive: isRunActive,
            isRecognizingImages: viewModel.isRecognizingImages,
            hasSendableContent: hasSendableContent,
            sendEnabled: isSendEnabled,
            remoteStopTargetWorkItemId: cloudStopTargetWorkItemId,
            isSubmittingCloudDialogue: isSubmittingCloudDialogue
        )

        // 发送/停止圆钮与左侧输入胶囊独立分离，不包入 GlassEffectContainer，避免 tint 切换叠加键盘收起时玻璃层延迟 morph。
        HStack(alignment: .bottom, spacing: 8) {
            HStack(alignment: .center, spacing: 6) {
                ComposerAttachToggleButton(
                    isExpanded: isAttachExpanded,
                    isBusy: viewModel.isAttachingSelectedFile,
                    // 生成中允许加附件以便入队；识图中/审批中/读文件中仍禁用。
                    isDisabled: viewModel.isRecognizingImages
                        || viewModel.isAttachingSelectedFile
                        || hasPendingComposerGate
                        || viewModel.currentConversationIsOrchestratedChild,
                    action: onToggleAttach
                )

                ZStack(alignment: .leading) {
                    ComposerInputTextView(
                        externalDraftToken: externalDraftToken,
                        readDraft: { runState.untrackedInputText },
                        writeDraft: { newValue in
                            guard viewModel.currentRun.state === runState,
                                  runState.externalDraftRevision == externalDraftToken.revision else { return }
                            runState.updateInputTextFromEditor(newValue)
                            viewModel.suggestionDraftChanged(newValue)
                        },
                        height: $composerInputHeight,
                        isFocused: $isInputFocused,
                        isEnabled: !hasPendingComposerGate
                            && !viewModel.currentConversationIsOrchestratedChild
                            && !collapsesComposerForDuetPanel,
                        sendOnEnter: sharedSettings.displaySetting.sendOnEnter,
                        controller: composerInputController,
                        attachLongText: { text in
                            guard viewModel.currentRun.state === runState,
                                  runState.externalDraftRevision == externalDraftToken.revision else { return false }
                            return viewModel.attachLongTextIfNeeded(text)
                        },
                        onSubmit: onSendMessage
                    )
                    .frame(height: composerInputHeight)

                    if !hasDraftText {
                        ComposerPlaceholderText(text: inputPlaceholder)
                    }
                }
                .frame(minHeight: 40)

                if !hasPendingComposerGate && !viewModel.currentConversationIsOrchestratedChild {
                    Button(action: onStartVoiceCall) {
                        Image(systemName: isVoiceCallActive ? "waveform.circle.fill" : "waveform")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(isVoiceCallActive ? AmberTheme.accent : AmberTheme.muted)
                            .frame(width: 32, height: 32)
                            .contentShape(Circle())
                    }
                    .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.92, haptic: .lightImpact))
                    .accessibilityLabel(isVoiceCallActive ? "返回语音通话" : "给 Agent 打电话")
                    .accessibilityIdentifier("chat.composer.voiceCallButton")
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 10)
            .padding(.vertical, 5)
            .composerDockGlass(cornerRadius: 27)

            ComposerDockSendButton(
                isLoading: isStopMode,
                isStopping: isStopping,
                sendEnabled: isSendEnabled,
                diameter: 54,
                onSend: onSendMessage,
                onStop: onStopGeneration
            )
        }
        // 将输入胶囊与右侧 54pt 圆钮锁在同一几何组，确保键盘 safeArea 下移时同步位移无滞后。
        .geometryGroup()
    }
}


private struct ComposerCollapseClipModifier: ViewModifier {
    let isCollapsed: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isCollapsed {
            content.clipped()
        } else {
            content
        }
    }
}

/// Reference-typed callback holder with identity equality so updating drag closures
/// does not publish a new SwiftUI environment value on every drag frame.
@MainActor
final class AmberInlinePanelDragCallbacks: Equatable {
    nonisolated static func == (lhs: AmberInlinePanelDragCallbacks, rhs: AmberInlinePanelDragCallbacks) -> Bool {
        lhs === rhs
    }

    var onChanged: (@MainActor (CGSize) -> Void)?
    var onEnded: (@MainActor (CGFloat, CGFloat) -> Void)?
    var onCancelled: (@MainActor () -> Void)?
}

private struct AmberInlinePanelDragCallbacksKey: EnvironmentKey {
    static let defaultValue: AmberInlinePanelDragCallbacks? = nil
}

extension EnvironmentValues {
    var amberInlinePanelDragCallbacks: AmberInlinePanelDragCallbacks? {
        get { self[AmberInlinePanelDragCallbacksKey.self] }
        set { self[AmberInlinePanelDragCallbacksKey.self] = newValue }
    }
}

private struct AmberInlinePanelDragCallbacksHost: ViewModifier {
    let onChanged: @MainActor (CGSize) -> Void
    let onEnded: @MainActor (CGFloat, CGFloat) -> Void
    let onCancelled: @MainActor () -> Void
    @State private var owner = AmberInlinePanelDragCallbacks()

    func body(content: Content) -> some View {
        owner.onChanged = onChanged
        owner.onEnded = onEnded
        owner.onCancelled = onCancelled
        return content.environment(\.amberInlinePanelDragCallbacks, owner)
    }
}

struct AmberInlinePanelScrollDismissBridge: UIViewRepresentable {
    @Environment(\.amberInlinePanelDragCallbacks) private var callbacks

    func makeCoordinator() -> Coordinator {
        Coordinator(callbacks: callbacks)
    }

    func makeUIView(context: Context) -> UIView {
        let view = InlinePanelScrollProbeView(frame: .zero)
        view.isHidden = true
        view.isUserInteractionEnabled = false
        let coordinator = context.coordinator
        view.onAttach = { [weak view] in
            guard let view else { return }
            coordinator.attachIfNeeded(from: view)
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.callbacks = callbacks
        context.coordinator.attachIfNeeded(from: uiView)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject {
        var callbacks: AmberInlinePanelDragCallbacks?
        private weak var attachedScrollView: UIScrollView?
        private var startedAtTop = true
        private var pullScrollLock: NSKeyValueObservation?

        init(callbacks: AmberInlinePanelDragCallbacks? = nil) {
            self.callbacks = callbacks
        }

        func attach(to scrollView: UIScrollView) {
            scrollView.alwaysBounceVertical = true
            guard attachedScrollView !== scrollView else { return }
            detach()
            attachedScrollView = scrollView
            scrollView.panGestureRecognizer.addTarget(self, action: #selector(handlePan(_:)))
        }

        func detach() {
            pullScrollLock = nil
            attachedScrollView?.panGestureRecognizer.removeTarget(self, action: #selector(handlePan(_:)))
            attachedScrollView = nil
        }

        func attachIfNeeded(from probeView: UIView) {
            var current = probeView.superview
            var found: UIScrollView?
            while let view = current {
                if let sv = view as? UIScrollView {
                    found = sv
                    break
                }
                current = view.superview
            }
            guard let scrollView = found else { return }
            attach(to: scrollView)
        }

        @objc func handlePan(_ pan: UIPanGestureRecognizer) {
            guard let scrollView = attachedScrollView, let callbacks, callbacks.onChanged != nil else { return }
            let referenceView = scrollView.window ?? scrollView
            let translation = pan.translation(in: referenceView)
            let topOffset = -scrollView.adjustedContentInset.top

            switch pan.state {
            case .began:
                startedAtTop = scrollView.contentOffset.y <= topOffset + 0.5
                pullScrollLock = nil
            case .changed:
                if pullScrollLock == nil {
                    if scrollView.contentOffset.y > topOffset + 0.5 || translation.y < -0.5 {
                        startedAtTop = false
                    } else if startedAtTop, translation.y > 0, abs(translation.y) > abs(translation.x) {
                        // Keep UIKit's pan alive (including on short lists), but give all
                        // vertical movement to the outer panel until this gesture ends.
                        pullScrollLock = scrollView.observe(\.contentOffset, options: [.initial, .new]) { scrollView, _ in
                            MainActor.assumeIsolated {
                                let top = -scrollView.adjustedContentInset.top
                                if scrollView.contentOffset.y != top {
                                    scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: top), animated: false)
                                }
                            }
                        }
                    }
                }
                guard pullScrollLock != nil else { return }
                callbacks.onChanged?(CGSize(width: translation.x, height: max(0, translation.y)))
            case .ended:
                guard pullScrollLock != nil else { return }
                pullScrollLock = nil
                let velocityY = pan.velocity(in: referenceView).y
                let predictedEndY = translation.y + velocityY * 0.18
                callbacks.onEnded?(max(0, translation.y), predictedEndY)
            case .cancelled, .failed:
                guard pullScrollLock != nil else { return }
                pullScrollLock = nil
                callbacks.onCancelled?()
            default:
                break
            }
        }
    }

    private final class InlinePanelScrollProbeView: UIView {
        var onAttach: (() -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            onAttach?()
            DispatchQueue.main.async { [weak self] in
                self?.onAttach?()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            onAttach?()
        }
    }
}

extension View {
    func amberInlinePanelScrollDismiss() -> some View {
        background {
            AmberInlinePanelScrollDismissBridge()
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

import SwiftUI
import UIKit
@preconcurrency import Shared

enum ChatTopBarPanel: Equatable {
    case shelf
    case shelfCollapsed
    case notices
    case recap
    case approval(id: String)
    case deviceTask(id: String)
    case continuity(ChatTopBarContinuityCandidate)
    case whisper(ChatTopBarWhisperCandidate)
    case dewdrop(ChatTopBarDewdropCardContent)
    case afterglow(ChatTopBarAfterglowCandidate)

    var dockSignalID: String? {
        switch self {
        case .approval(let id), .deviceTask(let id): id
        case .continuity(let candidate): candidate.id
        case .whisper(let candidate): candidate.id
        case .dewdrop(let card): card.dismissID
        case .afterglow(let candidate): candidate.id
        case .shelf, .shelfCollapsed, .notices, .recap: nil
        }
    }

    var transientSignalID: String? {
        switch self {
        case .dewdrop, .afterglow: dockSignalID
        default: nil
        }
    }

    var blocksAfterglowCue: Bool {
        if case .afterglow = self { return false }
        return true
    }
}

struct ChatTopBarView<Dialogue: View>: View {
    let presentation: ChatIslandPresentation
    let conversationID: String?
    let hasMessages: Bool
    let isGenerating: Bool
    let notices: [ConversationActivityNotice]
    let shelfHeight: CGFloat
    let onBack: () -> Void
    let onIslandTap: (ChatIslandPresentation) -> Void
    let onCancel: () -> Void
    let onOpenConversation: (String) async -> Bool
    let onDismiss: (String) -> Void
    let onNewConversation: () -> Void
    let loadPreview: (String) async -> String?
    let previewRevision: (String) -> String?
    var artifacts = ConversationArtifactIndex(images: [], files: [], webPages: [])
    /// Optional observable shelf state; when supplied, only the trailing dock badge,
    /// arrival flight overlay, and open shelf panel subscribe to artifact updates,
    /// avoiding full `ChatTopBarView` / `ChatView` invalidation on every tool result.
    var artifactShelfState: ChatArtifactShelfBox? = nil
    var onArtifactShelfVisibilityChanged: (Bool) -> Void = { _ in }
    /// 双栏详情根（iPhone Duo 展开）没有上一页，返回键改为切换会话侧栏。
    var backSystemImage = "chevron.left"
    var backAccessibilityLabel = "返回"
    /// iPhone Duo 外屏：返回已搬到右侧竖条时隐藏顶栏的返回键。
    var showsBackButton = true
    var snippets: [IOSPinnedSnippet] = []
    var adoptedVersions: [String: String] = [:]
    var conversationTitle = "对话成果"
    var onExportConversation: (IOSConversationExportFormat) -> Void = { _ in }
    var onLocateSnippet: (IOSPinnedSnippet) -> Bool = { _ in false }
    var onUnpinSnippet: (String) -> Void = { _ in }
    var onAdoptVersion: (String, String) -> Void = { _, _ in }
    var onContinueArtifact: (ChatArtifactContinuation) async -> Bool = { _ in false }
    var generativeUiSetting: GenerativeUiSetting? = nil
    var onOpenMiniApp: (String) -> Void = { _ in }
    var artifactArrival: ChatArtifactArrival? = nil
    var onLocateArtifact: (ConversationArtifactIndex.Source) -> Bool = { _ in false }
    var dismissShelfRevision = 0
    var onShelfStripHeightChange: (CGFloat) -> Void = { _ in }
    var tapRegions = ChatDockTapRegions()

    var recapEligible = false
    var recap: ConversationRecap? = nil
    var recapLoading = false
    var recapFailure: String? = nil
    var recapStale = false
    var onOpenRecap: () -> Void = {}
    var onRefreshRecap: () -> Void = {}
    var onLocateRecapNode: (ConversationRecap.Node) -> Bool = { _ in false }
    var onRecapNextStep: (String) -> Bool = { _ in false }
    var backgroundRunningCount: Int = 0
    var isModalSheetPresented: Bool = false
    var hasUnreadOtherBots: Bool = false
    var activeSpecialistBot: SpecialistBot? = nil
    var botSlotCount: Int = 1
    var activeBotSlotIndex: Int = 0
    var onSwipeBot: ((Int) -> Void)? = nil
    var personaAvatarState: AmberPersonaAvatarRuntimeState? = nil
    var personaAvatarContext: ChatTopBarPersonaAvatarContext? = nil
    var onAvatarTap: (() -> Void)? = nil
    var onAvatarFrameChange: ((CGRect) -> Void)? = nil

    // Plan A Phase 1: 7-state unified top-bar dynamic dock signals & actions
    var dynamicDockContext: ChatTopBarDynamicDockContext? = nil
    var dynamicDockSignals: ChatTopBarDockSignals? = nil
    var dismissedDockIDs: Set<String> = []
    var onDismissDynamicDock: (String) -> Void = { _ in }
    var onTriggerEmergencyStop: () -> Void = {}
    var onTriggerFallbackRetry: () -> Void = {}
    var onFocusLocalAskUser: () -> Void = {}
    var onAcceptContinuity: (ChatTopBarContinuityCandidate) -> Void = { _ in }
    var onOpenRemoteScreenPeek: (String?) -> Void = { _ in }
    var onImportScreenshotDewdrop: () -> Void = {}
    var onApplyDewdropAction: (ChatTopBarDewdropCardContent, Bool) -> Void = { _, _ in }
    var onDewdropUnavailable: (String) -> Void = { _ in }
    var onAfterglowExtractTodos: (ChatTopBarAfterglowCandidate) -> Void = { _ in }
    var onAfterglowSaveMemory: (ChatTopBarAfterglowCandidate) -> Void = { _ in }
    var onExpandWhisperToChat: (ChatTopBarWhisperCandidate) -> Void = { _ in }
    var onAddWhisperToTodo: (ChatTopBarWhisperCandidate) -> Void = { _ in }
    var onDismissWhisper: (ChatTopBarWhisperCandidate) -> Void = { _ in }
    var onOpenOffscreenArtifact: (ChatTopBarOffscreenArtifact) -> Void = { _ in }

    var dialogue: Dialogue? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.amberIsUnderlyingSheetPresented) private var isUnderlyingSheetPresented
    @State private var pressedPresentation: ChatIslandPresentation?
    @State var panel: ChatTopBarPanel? = nil
    @State private var requestedDewdrop: ChatTopBarDewdropKind?
    @State var arrivalState = ChatTopBarArrivalState()
    @State private var pressedAnnouncementID: String?
    @State private var islandScale: CGFloat = 1
    @State private var locatedArtifactTitle = "产物架"
    @State private var noticeHeaderHeight: CGFloat = 0
    @State private var noticeRowsHeight: CGFloat?
    @State private var avatarDragExceededSlop = false
    @State private var isAvatarPressed = false
    @State private var chromeWidth: CGFloat = 0

    private var arrivalInput: ChatTopBarArrivalState.Input {
        .init(conversationID: conversationID,
              isAwaitingUser: presentation.displayedState.kind == .awaitingUser,
              isGenerating: isGenerating, notices: notices)
    }

    private var announcement: ConversationActivityNotice? {
        isGenerating ? nil : arrivalState.announcement
    }

    private var resolvedArtifacts: ConversationArtifactIndex {
        artifactShelfState?.index ?? artifacts
    }

    private var resolvedDockSignals: ChatTopBarDockSignals {
        if let dynamicDockContext {
            return ChatView.resolveTopBarDockSignals(context: dynamicDockContext)
        }
        if let dynamicDockSignals {
            return dynamicDockSignals
        }
        return ChatTopBarDockSignals(
            awaitingUserNotice: notices.first(where: { $0.kind == .awaitingUser }),
            whisperCandidate: notices.first(where: { $0.kind == .completed }).map {
                ChatTopBarWhisperCandidate(
                    id: "whisper:notice:\($0.conversationId)",
                    title: $0.title,
                    summary: $0.preview ?? "后台任务已完成",
                    sourceLabel: "后台已完成",
                    source: .backgroundNotice($0)
                )
            }
        )
    }

    private var dockState: ChatTopBarDockState {
        let dismissed = dynamicDockContext?.topBarDynamicSignals.dismissedIDs ?? dismissedDockIDs
        return .resolve(
            signals: resolvedDockSignals,
            dismissedIDs: dismissed,
            suppressAfterglow: panel?.blocksAfterglowCue == true
        )
    }

    var body: some View {
        let _ = ChatRenderProbe.record("top-bar-body")
        let activeArrival = arrivalState.arrival
        return Group {
            if let dialogue {
                dialogue
                    .safeAreaBar(edge: .top, spacing: 0) {
                        toolbarButtons
                            .frame(height: ChatTopBarLayout.toolbarHeight, alignment: .top)
                            .padding(.horizontal, ChatTopBarLayout.horizontalInset)
                    }
                    .overlay(alignment: .top) {
                        chrome(includesToolbar: false)
                    }
            } else {
                chrome(includesToolbar: true)
            }
        }
        .onChange(of: panel, initial: true) { oldPanel, panel in
            if case .deviceTask = oldPanel, panel?.dockSignalID?.hasPrefix("device-task:") != true {
                dynamicDockContext?.topBarDynamicSignals.selectedDeviceTaskID = nil
            }
            tapRegions.isPanelOpen = panel != nil
            if !tapRegions.isPanelOpen { tapRegions.panel = .null }
            if panel != nil { requestedDewdrop = nil }
            if oldPanel?.transientSignalID != panel?.transientSignalID {
                if let closedID = oldPanel?.transientSignalID { onDismissDynamicDock(closedID) }
                if let openedID = panel?.transientSignalID {
                    dynamicDockContext?.topBarDynamicSignals.keepOpenedCardVisible(id: openedID)
                }
            }
        }
        .task(id: requestedDewdrop) {
            guard let requestedDewdrop else { return }
            await openDewdropCard(requestedDewdrop)
        }
        .onChange(of: arrivalInput, initial: true) { old, input in
            if old.conversationID != input.conversationID {
                requestedDewdrop = nil
                panel = nil
                resetArrivalMotion()
                pressedPresentation = nil
                pressedAnnouncementID = nil
            }
            let arrived = withAnimation(.easeInOut(duration: 0.18)) { arrivalState.update(input) }
            guard let notice = arrived else { return }
            if arrivalState.announcement != nil {
                UIAccessibility.post(notification: .announcement,
                                     argument: "\(notice.title)，\(notice.kind.statusTitle)")
            }
            guard !input.isGenerating, notice.conversationId != input.conversationID else { return }
            if notice.kind == .awaitingUser {
                AmberHaptics.triggerCompletion(.warning)
            } else if notice.kind == .completed {
                AmberHaptics.triggerCompletion(.lightImpact)
            }
        }
        .task(id: activeArrival.map(ChatTopBarArrivalState.Key.init)) {
            guard !Task.isCancelled else { return }
            resetArrivalMotion()
            guard let arrival = activeArrival else { return }
            let key = ChatTopBarArrivalState.Key(arrival)
            defer {
                if arrivalState.arrival.map(ChatTopBarArrivalState.Key.init) == key {
                    resetArrivalMotion()
                    arrivalState.arrival = nil
                    withAnimation(.easeInOut(duration: 0.18)) { arrivalState.announcement = nil }
                }
            }
            if !reduceMotion {
                withAnimation(.spring(response: 0.2, dampingFraction: 0.65)) { islandScale = 1.06 }
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) { islandScale = 1 }
            }
            do { try await Task.sleep(for: .seconds(reduceMotion ? 2.5 : 1.94)) } catch { return }
        }
        .task(id: arrivalState.recapHintDeadline) {
            guard let deadline = arrivalState.recapHintDeadline else { return }
            if !reduceMotion {
                withAnimation(.spring(response: 0.2, dampingFraction: 0.65)) { islandScale = 1.06 }
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                guard arrivalState.recapHintDeadline == deadline else { return }
                withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) { islandScale = 1 }
            }
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) } catch { return }
            arrivalState.expireRecapHint()
        }
        .animation(reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.3, dampingFraction: 0.85), value: panel)
        .onChange(of: isGenerating) { _, generating in
            if generating {
                if panel == .recap { panel = nil }
                islandScale = 1
            }
        }
        .onChange(of: presentation.displayedState.kind) { _, kind in
            if kind != .title {
                arrivalState.recapHintDeadline = nil
                if arrivalState.arrival == nil { islandScale = 1 }
            }
        }
        .onChange(of: dismissShelfRevision) { _, _ in
            panel = nil
        }
        .onDisappear {
            requestedDewdrop = nil
            if panel?.dockSignalID != nil { panel = nil }
            resetArrivalMotion()
            arrivalState.arrival = nil
            arrivalState.announcement = nil
            arrivalState.recapHintDeadline = nil
            pressedPresentation = nil
            pressedAnnouncementID = nil
        }
        .onChange(of: notices.isEmpty) { _, empty in
            if empty && panel == .notices { panel = nil }
        }
        .onChange(of: hasMessages) { _, hasMessages in
            if !hasMessages && (panel == .shelf || panel == .shelfCollapsed) { panel = nil }
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced { islandScale = 1 }
        }
        .onChange(of: dynamicDockContext == nil ? dockState.dismissID : nil) { _, newID in
            guard dynamicDockContext == nil else { return }
            handleDockSignalChange(newID)
        }
    }

    private var toolbarButtons: some View {
        HStack {
            if showsBackButton {
                ZStack(alignment: .topTrailing) {
                    ChatToolbarIconButton(
                        systemImage: backSystemImage, accessibilityLabel: backAccessibilityLabel,
                        size: ChatTopBarLayout.toolbarButtonDiameter, symbolSize: 18, action: onBack
                    )
                    .accessibilityIdentifier("topbar-back")

                    if hasUnreadOtherBots {
                        Circle()
                            .fill(AmberTheme.accentRed)
                            .frame(width: 9, height: 9)
                            .overlay {
                                Circle().stroke(AmberTheme.background, lineWidth: 1.5)
                            }
                            .offset(x: -1, y: 1)
                            .allowsHitTesting(false)
                            .accessibilityIdentifier("topbar-unread-dot")
                    }
                }
            }
            Spacer()
            if let dynamicDockContext {
                ChatTopBarTrailingDockLeaf(
                    context: dynamicDockContext,
                    panel: $panel,
                    tapRegions: tapRegions,
                    isModalSheetPresented: isUnderlyingSheetPresented || isModalSheetPresented,
                    onTapState: tapDock(state:),
                    onDismissState: handleDismissDock(dismissID:state:),
                    onSignalChange: handleDockSignalChange,
                    onNewConversation: onNewConversation,
                    loadPreview: loadPreview,
                    previewRevision: previewRevision,
                    onOpenShelf: { panel = .shelf },
                    onExportConversation: onExportConversation
                )
            } else {
                ChatTopBarTrailingDock(
                    state: dockState,
                    onTap: { tapDock(state: dockState) },
                    onDismiss: { handleDismissDock(dismissID: $0, state: dockState) },
                    onNewConversation: onNewConversation,
                    loadPreview: loadPreview,
                    previewRevision: previewRevision,
                    onOpenShelf: { panel = .shelf },
                    onExportConversation: onExportConversation
                )
                .onGeometryChange(for: CGRect.self) {
                    [isOpen = panel != nil, isCovered = isUnderlyingSheetPresented || isModalSheetPresented] proxy in
                    ChatSheetDismissSmoothnessPolicy.effectiveGlobalTapFrame(
                        proxy.frame(in: .global),
                        isPanelOpen: isOpen,
                        isModalSheetPresented: isCovered
                    )
                } action: { rect in
                    guard !dockState.isHidden, !rect.isNull else { return }
                    tapRegions.dock = rect
                }
            }
        }
        .padding(.top, ChatTopBarLayout.toolbarTopPadding)
    }

    private func chrome(includesToolbar: Bool) -> some View {
        let width = chromeWidth > 0
            ? max(0, chromeWidth - 2 * ChatTopBarLayout.horizontalInset)
            : ChatTopBarLayout.islandMaxWidth * 1.06 + 2 * ChatTopBarLayout.islandSideGutter
        let panelWidthBudget = max(0, width - (44 - ChatTopBarLayout.toolbarButtonDiameter))
        return ZStack(alignment: .top) {
            if includesToolbar {
                toolbarButtons
            }
            island(maxWidth: ChatTopBarLayout.availableIslandWidth(in: width))
                .padding(.top, ChatTopBarLayout.islandTopOffset)
                .onGeometryChange(for: CGRect.self) {
                    [isOpen = panel != nil, isCovered = isUnderlyingSheetPresented || isModalSheetPresented] proxy in
                    ChatSheetDismissSmoothnessPolicy.effectiveGlobalTapFrame(
                        proxy.frame(in: .global),
                        isPanelOpen: isOpen,
                        isModalSheetPresented: isCovered
                    )
                } action: { rect in
                    guard !rect.isNull else { return }
                    tapRegions.island = rect
                }
        }
        .frame(maxWidth: .infinity)
        .frame(height: ChatTopBarLayout.controlsHeight, alignment: .top)
        .overlay(alignment: .topTrailing) {
            if panel == .shelf || panel == .notices {
                panelChrome(dockPanel)
                    .frame(width: min(340, panelWidthBudget))
                    .frame(height: shelfHeight, alignment: .top)
                    .padding(.trailing, (44 - ChatTopBarLayout.toolbarButtonDiameter) / 2)
                    .padding(.top, ChatTopBarLayout.controlsHeight + 8)
                    .transition(panelTransition(anchor: .topTrailing))
            } else if let panel, panel.dockSignalID != nil {
                let maxCardWidth: CGFloat = if case .approval = panel { 344 } else { 316 }
                panelChrome(contextualFloatingPanel)
                    .frame(width: min(maxCardWidth, panelWidthBudget))
                    .padding(.trailing, (44 - ChatTopBarLayout.toolbarButtonDiameter) / 2)
                    .padding(.top, ChatTopBarLayout.controlsHeight + 8)
                    .transition(panelTransition(anchor: .topTrailing))
            } else if panel == .shelfCollapsed {
                ChatArtifactShelfStrip(
                    title: locatedArtifactTitle,
                    onExpand: { panel = .shelf }, onClose: { panel = nil }
                )
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    onShelfStripHeightChange(height)
                }
                .onDisappear { onShelfStripHeightChange(0) }
                .frame(width: min(340, panelWidthBudget))
                .onGeometryChange(for: CGRect.self) {
                    [isOpen = panel != nil, isCovered = isUnderlyingSheetPresented || isModalSheetPresented] proxy in
                    ChatSheetDismissSmoothnessPolicy.effectiveGlobalTapFrame(
                        proxy.frame(in: .global),
                        isPanelOpen: isOpen,
                        isModalSheetPresented: isCovered
                    )
                } action: { rect in
                    guard !rect.isNull else { return }
                    tapRegions.panel = rect
                }
                .padding(.trailing, (44 - ChatTopBarLayout.toolbarButtonDiameter) / 2)
                .padding(.top, ChatTopBarLayout.controlsHeight + 8)
                .transition(.opacity)
            }
        }
        .overlay(alignment: .top) {
            if panel == .recap {
                // 与停靠位面板同一套外观；左右与两侧按钮外缘对齐，从岛下方展开。
                panelChrome(recapPanel)
                    .frame(width: panelWidthBudget)
                    .frame(height: shelfHeight, alignment: .top)
                    .padding(.top, ChatTopBarLayout.controlsHeight + 8)
                    .transition(panelTransition(anchor: .top))
            }
        }
        .padding(.horizontal, ChatTopBarLayout.horizontalInset)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { measuredWidth in
            if abs(chromeWidth - measuredWidth) > 0.5 {
                chromeWidth = measuredWidth
            }
        }
    }

    private func island(maxWidth: CGFloat) -> some View {
        let supportsBotSwipe = botSlotCount > 1 && onSwipeBot != nil
        return ChatActivityIslandView(
            presentation: arrivalState.islandPresentation(presentation),
            maxWidth: maxWidth,
            conversationKey: conversationID,
            announcement: announcement,
            backgroundRunningCount: backgroundRunningCount,
            capsuleScale: reduceMotion ? 1 : islandScale,
            activeSpecialistBot: activeSpecialistBot,
            botSlotCount: botSlotCount,
            activeBotSlotIndex: activeBotSlotIndex,
            personaAvatarState: personaAvatarState,
            personaAvatarContext: personaAvatarContext,
            onAvatarTap: onAvatarTap,
            onAvatarFrameChange: onAvatarFrameChange
        )
            .frame(width: maxWidth, height: ChatTopBarLayout.islandHeight, alignment: .top)
            .onTapGesture {
                let held = pressedPresentation
                let announcedID = pressedAnnouncementID
                pressedPresentation = nil
                pressedAnnouncementID = nil
                if let announcedID { open(announcedID) }
                else if let held { tapIsland(held) }
            }
            .onLongPressGesture(minimumDuration: 0.45, pressing: { pressing in
                if pressing {
                    pressedPresentation = presentation
                    pressedAnnouncementID = announcement?.conversationId
                }
            }, perform: {
                pressedPresentation = nil
                pressedAnnouncementID = nil
                if isGenerating {
                    onCancel()
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                } else {
                    panel = .shelf
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            })
            .overlay(alignment: .top) {
                if let onAvatarTap {
                    let avatarTarget = Circle()
                        .fill(AmberTheme.foreground.opacity(isAvatarPressed ? 0.08 : 0))
                        .frame(width: ChatTopBarLayout.avatarDiameter, height: ChatTopBarLayout.avatarDiameter)
                        .contentShape(Circle())
                        .scaleEffect(isAvatarPressed ? 0.94 : 1.0)
                        .animation(.easeOut(duration: 0.12), value: isAvatarPressed)

                    Group {
                        if supportsBotSwipe {
                            avatarTarget
                                .gesture(
                                    DragGesture(minimumDistance: 0)
                                        .onChanged { value in
                                            let dist = hypot(value.translation.width, value.translation.height)
                                            if dist > 10 {
                                                avatarDragExceededSlop = true
                                                if isAvatarPressed { isAvatarPressed = false }
                                            } else if !avatarDragExceededSlop && !isAvatarPressed {
                                                isAvatarPressed = true
                                            }
                                        }
                                        .onEnded { value in
                                            let exceeded = avatarDragExceededSlop
                                            avatarDragExceededSlop = false
                                            isAvatarPressed = false
                                            if let delta = ChatTopBarView<AnyView>.shouldTriggerHorizontalBotSwipe(
                                                dx: value.translation.width,
                                                dy: value.translation.height
                                            ) {
                                                AmberHaptics.trigger(.selection)
                                                onSwipeBot?(delta)
                                            } else if !exceeded {
                                                // Only trigger tap when user did NOT drag horizontally or vertically past touch slop.
                                                AmberHaptics.trigger(.selection)
                                                onAvatarTap()
                                            }
                                        }
                                )
                                .accessibilityAction { onAvatarTap() }
                        } else {
                            Button {
                                AmberHaptics.trigger(.selection)
                                onAvatarTap()
                            } label: {
                                Color.clear
                                    .frame(width: ChatTopBarLayout.avatarDiameter, height: ChatTopBarLayout.avatarDiameter)
                                    .clipShape(Circle())
                                    .contentShape(Circle())
                            }
                            .buttonStyle(AmberCircularAvatarPressStyle())
                            .simultaneousGesture(
                                LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                                    if !isGenerating {
                                        panel = .shelf
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    }
                                }
                            )
                        }
                    }
                    .frame(width: maxWidth, height: ChatTopBarLayout.avatarDiameter, alignment: .top)
                    .transaction { $0.animation = nil }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityIdentifier("chat.topBar.personaAvatarButton")
                    .accessibilityLabel(activeSpecialistBot != nil ? "编辑专职 Bot" : "形象人设")
                    .accessibilityHint(
                        activeSpecialistBot != nil
                            ? "轻点编辑专职 Bot，左右滑动可切换主化身与其他 Bot"
                            : "轻点查看或编辑形象人设、记忆与灵感"
                    )
                }
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("topbar-island")
            .accessibilityHint(announcement != nil ? "轻点进入播报的对话"
                                : (presentation.displayedState.kind == .title ? (recapEligible ? "轻点展开对话回顾" : "再聊几轮后可展开对话回顾")
                                   : (isGenerating ? "轻点定位当前活动，长按停止生成" : "轻点定位当前活动")))
            .accessibilityAction {
                if let announcement { open(announcement.conversationId) }
                else { tapIsland(presentation) }
            }
            .accessibilityActions {
                if let onAvatarTap {
                    Button("形象人设") {
                        onAvatarTap()
                    }
                }
                Button("打开产物架") {
                    panel = .shelf
                }
                if isGenerating {
                    Button("停止生成") {
                        onCancel()
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    }
                }
            }
    }

    private func tapIsland(_ held: ChatIslandPresentation) {
        if held.displayedState.kind == .title, panel == .recap {
            panel = nil
        } else if held.displayedState.kind == .title, recapEligible {
            panel = .recap
            onOpenRecap()
        } else if held.displayedState.kind == .title, !isGenerating {
            if arrivalState.didTapIneligibleTitle() {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                UIAccessibility.post(notification: .announcement, argument: ChatTopBarArrivalState.recapHintTitle)
            }
        } else {
            onIslandTap(held)
        }
    }

    private var noticeList: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("对话提醒").font(.headline)
                Spacer()
                Button("清除") {
                    for notice in notices { onDismiss(notice.conversationId) }
                    arrivalState.arrival = nil
                    arrivalState.announcement = nil
                    panel = nil
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .frame(minHeight: 44)
                .accessibilityIdentifier("topbar-notices-clear")
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { noticeHeaderHeight = $0 }
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(notices) { notice in
                        ChatTopBarNoticeRow(notice: notice, onOpen: { open(notice.conversationId) },
                                            onDismiss: { onDismiss(notice.conversationId) })
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { noticeRowsHeight = $0 }
            }
            .frame(height: min(noticeRowsHeight ?? noticeAvailableHeight, noticeAvailableHeight))
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(16)
        .foregroundStyle(AmberTheme.foreground)
        .accessibilityIdentifier("topbar-notice-list")
    }

    private var noticeAvailableHeight: CGFloat {
        max(0, shelfHeight - noticeHeaderHeight - 12 - 32)
    }

    private var recapPanel: some View {
        ChatRecapPanel(
            recap: recap, isLoading: recapLoading, failure: recapFailure,
            isStale: recapStale, maxHeight: shelfHeight, onRefresh: onRefreshRecap,
            onLocate: { node in
                if onLocateRecapNode(node) { panel = nil }
            },
            onNextStep: { step in
                if onRecapNextStep(step) { panel = nil }
            }
        )
    }

    private var artifactShelf: some View {
        ChatArtifactShelfPanel(
            artifacts: resolvedArtifacts, maxHeight: shelfHeight,
            onLocate: locateArtifact, onClose: { panel = nil },
            snippets: snippets, adoptedVersions: adoptedVersions,
            conversationTitle: conversationTitle,
            onLocateSnippet: { snippet in
                guard onLocateSnippet(snippet) else { return }
                locatedArtifactTitle = "产物架 · 第 \(snippet.turn) 轮"
                panel = .shelfCollapsed
            },
            onUnpinSnippet: onUnpinSnippet,
            onAdoptVersion: onAdoptVersion,
            onContinue: onContinueArtifact,
            generativeUiSetting: generativeUiSetting,
            onOpenMiniApp: onOpenMiniApp
        )
        .onAppear { onArtifactShelfVisibilityChanged(true) }
        .onDisappear { onArtifactShelfVisibilityChanged(false) }
    }

    private var dockPanel: some View {
        Group {
            if panel == .shelf { artifactShelf }
            else { noticeList }
        }
    }

    @ViewBuilder
    private var contextualFloatingPanel: some View {
        switch panel {
        case .deviceTask:
            if let dynamicDockContext {
                ChatDeviceTaskPanel(store: .shared, conversationID: conversationID,
                                    controller: dynamicDockContext.topBarDynamicSignals, close: { panel = nil })
            }
        case .approval:
            inPlaceApprovalFloatingCard
        case .continuity(let candidate):
            continuityPreviewFloatingCard(candidate)
        case .whisper(let candidate):
            whisperFloatingCard(candidate)
        case .dewdrop(let card):
            dewdropFloatingCard(card)
        case .afterglow(let candidate):
            afterglowFloatingCard(candidate)
        default:
            EmptyView()
        }
    }

    private var inPlaceApprovalFloatingCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("就地确认", systemImage: "checkmark.shield")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
                Spacer()
                Button {
                    panel = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AmberTheme.muted)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            IOSCrossDeviceApprovalsBanner(store: MacGatewayStore.shared)
                .padding(.bottom, 6)
        }
        .accessibilityIdentifier("topbar-approval-floating-card")
    }

    private func dewdropFloatingCard(_ card: ChatTopBarDewdropCardContent) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: card.intent.symbolName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.muted)
                Text(card.intent.categoryLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.muted)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    panel = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AmberTheme.muted)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }

            HStack(alignment: .center, spacing: 10) {
                if let data = card.screenshotPreviewData {
                    DewdropDownsampledThumbnail(data: data, pointSize: 44)
                }
                Text(card.previewText)
                    .font(.footnote)
                    .foregroundStyle(AmberTheme.foreground.opacity(0.9))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button(card.intent.primaryActionTitle) {
                    panel = nil
                    onApplyDewdropAction(card, true)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(AmberTheme.accent)
                .controlSize(.small)

                Button(card.intent.secondaryActionTitle) {
                    panel = nil
                    onApplyDewdropAction(card, false)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)

                Spacer(minLength: 0)
            }
        }
        .padding(14)
        .accessibilityIdentifier("topbar-dewdrop-floating-card")
    }

    private func afterglowFloatingCard(_ candidate: ChatTopBarAfterglowCandidate) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "bookmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.muted)
                Text(candidate.isSubAgentReport ? "刚收到归队报告" : "顺手收下刚才的要点")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.muted)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    panel = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AmberTheme.muted)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }

            Text(candidate.previewSummary)
                .font(.footnote)
                .foregroundStyle(AmberTheme.foreground.opacity(0.88))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button("提炼待办") {
                    panel = nil
                    onAfterglowExtractTodos(candidate)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(AmberTheme.accent)
                .controlSize(.small)

                Button("记入记忆") {
                    panel = nil
                    onAfterglowSaveMemory(candidate)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)

                Spacer(minLength: 0)
            }
        }
        .padding(14)
        .accessibilityIdentifier("topbar-afterglow-floating-card")
    }

    private func continuityPreviewFloatingCard(_ candidate: ChatTopBarContinuityCandidate) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: candidate.deviceSymbolName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.muted)
                Text(candidate.sourceDeviceName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.muted)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    panel = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AmberTheme.muted)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }

            Text(ChatTopBarDynamicSignalController.continuityHumanSentence(for: candidate))
                .font(.subheadline)
                .foregroundStyle(AmberTheme.foreground.opacity(0.92))
                .lineSpacing(2)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button("接着聊") {
                    panel = nil
                    onAcceptContinuity(candidate)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(AmberTheme.accent)
                .controlSize(.small)

                if candidate.supportsRemoteScreen {
                    Button("远程看屏") {
                        panel = nil
                        onOpenRemoteScreenPeek(candidate.sourceDeviceId)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(14)
        .accessibilityIdentifier("topbar-continuity-floating-card")
    }

    private func whisperFloatingCard(_ candidate: ChatTopBarWhisperCandidate) -> some View {
        let agentName = AgentSoulStore.shared.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = agentName.isEmpty ? "Amber" : agentName
        let sourceNote = candidate.sourceLabel.contains(resolvedName)
            ? candidate.sourceLabel
            : "\(resolvedName) · \(candidate.sourceLabel)"
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                WhisperPersonaAvatarBadge(size: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(sourceNote)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(AmberTheme.muted)
                        .lineLimit(1)
                    Text(candidate.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button {
                    panel = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AmberTheme.muted)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }
            Text(candidate.summary)
                .font(.footnote)
                .foregroundStyle(AmberTheme.foreground.opacity(0.9))
                .lineSpacing(2)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("顺嘴接一句") {
                    panel = nil
                    onExpandWhisperToChat(candidate)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(AmberTheme.accent)
                .controlSize(.small)

                Button("记待办") {
                    panel = nil
                    onAddWhisperToTodo(candidate)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)

                Button("知道了") {
                    panel = nil
                    onDismissWhisper(candidate)
                }
                .buttonStyle(.plain)
                .font(.footnote)
                .foregroundStyle(AmberTheme.muted)
                Spacer(minLength: 0)
            }
        }
        .padding(14)
        .accessibilityIdentifier("topbar-whisper-floating-card")
    }

    private func panelChrome(_ content: some View) -> some View {
        let shape = RoundedRectangle(cornerRadius: ChatTopBarLayout.dockPanelCornerRadius, style: .continuous)
        return content
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape) { panel = nil }
            .task {
                await Task.yield()
                UIAccessibility.post(notification: .screenChanged, argument: nil)
            }
            .clipShape(shape)
            .background {
                shape
                    .fill(AmberTheme.elevatedPanel)
                    .allowedDynamicRange(.high)
                    .overlay { shape.strokeBorder(AmberTheme.border, lineWidth: 0.5) }
                    .shadow(color: .black.opacity(0.12), radius: 12, x: 0, y: 5)
            }
            .contentShape(shape)
            // Blank panel space must not activate the timeline underneath.
            .onTapGesture { }
            .onGeometryChange(for: CGRect.self) {
                [isOpen = panel != nil, isCovered = isUnderlyingSheetPresented || isModalSheetPresented] proxy in
                ChatSheetDismissSmoothnessPolicy.effectiveGlobalTapFrame(
                    proxy.frame(in: .global),
                    isPanelOpen: isOpen,
                    isModalSheetPresented: isCovered
                )
            } action: { rect in
                guard !rect.isNull else { return }
                tapRegions.panel = rect
            }
    }

    private func panelTransition(anchor: UnitPoint) -> AnyTransition {
        reduceMotion ? .opacity : .asymmetric(
            insertion: .scale(scale: 0.92, anchor: anchor).combined(with: .opacity),
            // 收起用缓出而非展开的弹簧，避免末段骤然消失。
            removal: .scale(scale: 0.96, anchor: anchor).combined(with: .opacity)
                .animation(.easeOut(duration: 0.22))
        )
    }

    private func resetArrivalMotion() {
        islandScale = 1
    }

    private func locateArtifact(_ source: ConversationArtifactIndex.Source) {
        guard onLocateArtifact(source) else { return }
        locatedArtifactTitle = "产物架 · 第 \(source.turn) 轮"
        panel = .shelfCollapsed
    }

    private func handleDismissDock(dismissID: String, state: ChatTopBarDockState) {
        if case let .approval(_, _, _, .some(notice)) = state {
            onDismiss(notice.conversationId)
        }
        if case let .whisper(candidate) = state {
            onDismissWhisper(candidate)
        }
        onDismissDynamicDock(dismissID)
        if panel?.dockSignalID == dismissID || panel == .notices {
            panel = nil
        }
    }

    private func handleDockSignalChange(_ newID: String?) {
        if newID == nil { tapRegions.dock = .null }
        if let requestedDewdrop, requestedDewdrop.dismissID != newID {
            self.requestedDewdrop = nil
        }
        if case .deviceTask = panel, let newID, newID.hasPrefix("device-task:") {
            panel = .deviceTask(id: newID)
        } else if let openedID = panel?.dockSignalID, openedID != newID {
            panel = nil
        }
    }

    private func tapDock(state: ChatTopBarDockState) {
        switch state {
        case .hidden:
            panel = nil
        case .deviceTask(let task):
            if panel?.dockSignalID == task.signalID {
                panel = nil
            } else {
                dynamicDockContext?.topBarDynamicSignals.selectedDeviceTaskID = task.id
                panel = .deviceTask(id: task.signalID)
            }
        case .approval(let id, _, let isCrossDevice, let notice):
            if isCrossDevice {
                panel = panel?.dockSignalID == id ? nil : .approval(id: id)
            } else if notice != nil {
                panel = (panel == .notices) ? nil : .notices
            } else {
                panel = nil
                onFocusLocalAskUser()
            }
        case .emergencyStop:
            panel = nil
            onTriggerEmergencyStop()
        case .retry:
            panel = nil
            onTriggerFallbackRetry()
        case .crossDeviceContinuity(let candidate):
            panel = panel?.dockSignalID == candidate.id ? nil : .continuity(candidate)
        case .dewdrop(let kind):
            if panel?.dockSignalID == kind.dismissID {
                panel = nil
            } else {
                panel = nil
                requestedDewdrop = kind
            }
        case .whisper(let candidate):
            panel = panel?.dockSignalID == candidate.id ? nil : .whisper(candidate)
        case .afterglow(let candidate):
            panel = panel?.dockSignalID == candidate.id ? nil : .afterglow(candidate)
        case .offscreenArtifact(let artifact):
            panel = nil
            onOpenOffscreenArtifact(artifact)
        }
    }

    private func canOpenDewdrop(_ kind: ChatTopBarDewdropKind) -> Bool {
        !Task.isCancelled && requestedDewdrop == kind && panel == nil
            && UIApplication.shared.applicationState == .active && dockState == .dewdrop(kind)
    }

    private func openDewdropCard(_ kind: ChatTopBarDewdropKind) async {
        defer {
            if !Task.isCancelled, requestedDewdrop == kind { requestedDewdrop = nil }
        }
        guard canOpenDewdrop(kind) else { return }

        switch kind {
        case .screenshot:
            let captured = await ChatTopBarDynamicSignalController.fetchLatestScreenshotImageIfAuthorized()
            guard canOpenDewdrop(kind) else { return }
            if let captured {
                panel = .dewdrop(ChatTopBarDynamicSignalController.makeScreenshotDewdropCard(
                    dismissID: kind.dismissID,
                    dataUrl: captured.dataUrl,
                    previewData: captured.previewData
                ))
            } else {
                onImportScreenshotDewdrop()
            }
        case .clipboard(let changeCount, let isURL):
            let pasteboard = UIPasteboard.general
            guard pasteboard.changeCount == changeCount else {
                onDismissDynamicDock(kind.dismissID)
                onDewdropUnavailable("剪贴板内容已更新，可在输入框粘贴。")
                return
            }
            let strings = isURL ? (pasteboard.urls ?? []).map(\.absoluteString) : pasteboard.strings ?? []
            guard canOpenDewdrop(kind) else { return }
            guard pasteboard.changeCount == changeCount,
                  let card = ChatTopBarDynamicSignalController.makeClipboardDewdropCard(
                    dismissID: kind.dismissID, strings: strings, hintedIsURL: isURL
                  ) else {
                onDismissDynamicDock(kind.dismissID)
                onDewdropUnavailable("暂时读不到剪贴板，可在输入框粘贴。")
                return
            }
            panel = .dewdrop(card)
        }
    }

    private func open(_ id: String) {
        let wasAwaiting = notices.first { $0.conversationId == id }?.kind == .awaitingUser
        Task {
            if await onOpenConversation(id) {
                panel = nil
                if wasAwaiting { arrivalState.justLeftConversationID = id }
            }
        }
    }
}

extension ChatTopBarView where Dialogue == AnyView {
    static func shouldTriggerHorizontalBotSwipe(dx: CGFloat, dy: CGFloat, threshold: CGFloat = 32) -> Int? {
        guard abs(dx) >= threshold, abs(dx) > abs(dy) else { return nil }
        return dx < 0 ? 1 : -1
    }

    /// Default compatibility initializer when callers omit `dialogue:` (infers `Dialogue == AnyView`).
    init(
        presentation: ChatIslandPresentation,
        conversationID: String?,
        hasMessages: Bool,
        isGenerating: Bool,
        notices: [ConversationActivityNotice],
        shelfHeight: CGFloat,
        onBack: @escaping () -> Void,
        onIslandTap: @escaping (ChatIslandPresentation) -> Void,
        onCancel: @escaping () -> Void,
        onOpenConversation: @escaping (String) async -> Bool,
        onDismiss: @escaping (String) -> Void,
        onNewConversation: @escaping () -> Void,
        loadPreview: @escaping (String) async -> String?,
        previewRevision: @escaping (String) -> String?,
        artifacts: ConversationArtifactIndex = ConversationArtifactIndex(images: [], files: [], webPages: []),
        artifactShelfState: ChatArtifactShelfBox? = nil,
        onArtifactShelfVisibilityChanged: @escaping (Bool) -> Void = { _ in },
        backSystemImage: String = "chevron.left",
        backAccessibilityLabel: String = "返回",
        showsBackButton: Bool = true,
        snippets: [IOSPinnedSnippet] = [],
        adoptedVersions: [String: String] = [:],
        conversationTitle: String = "对话成果",
        onExportConversation: @escaping (IOSConversationExportFormat) -> Void = { _ in },
        onLocateSnippet: @escaping (IOSPinnedSnippet) -> Bool = { _ in false },
        onUnpinSnippet: @escaping (String) -> Void = { _ in },
        onAdoptVersion: @escaping (String, String) -> Void = { _, _ in },
        onContinueArtifact: @escaping (ChatArtifactContinuation) async -> Bool = { _ in false },
        generativeUiSetting: GenerativeUiSetting? = nil,
        onOpenMiniApp: @escaping (String) -> Void = { _ in },
        artifactArrival: ChatArtifactArrival? = nil,
        onLocateArtifact: @escaping (ConversationArtifactIndex.Source) -> Bool = { _ in false },
        dismissShelfRevision: Int = 0,
        onShelfStripHeightChange: @escaping (CGFloat) -> Void = { _ in },
        tapRegions: ChatDockTapRegions = ChatDockTapRegions(),
        recapEligible: Bool = false,
        recap: ConversationRecap? = nil,
        recapLoading: Bool = false,
        recapFailure: String? = nil,
        recapStale: Bool = false,
        onOpenRecap: @escaping () -> Void = {},
        onRefreshRecap: @escaping () -> Void = {},
        onLocateRecapNode: @escaping (ConversationRecap.Node) -> Bool = { _ in false },
        onRecapNextStep: @escaping (String) -> Bool = { _ in false },
        backgroundRunningCount: Int = 0,
        isModalSheetPresented: Bool = false,
        hasUnreadOtherBots: Bool = false,
        activeSpecialistBot: SpecialistBot? = nil,
        botSlotCount: Int = 1,
        activeBotSlotIndex: Int = 0,
        onSwipeBot: ((Int) -> Void)? = nil,
        personaAvatarState: AmberPersonaAvatarRuntimeState? = nil,
        personaAvatarContext: ChatTopBarPersonaAvatarContext? = nil,
        onAvatarTap: (() -> Void)? = nil,
        onAvatarFrameChange: ((CGRect) -> Void)? = nil,
        dynamicDockContext: ChatTopBarDynamicDockContext? = nil,
        dynamicDockSignals: ChatTopBarDockSignals? = nil,
        dismissedDockIDs: Set<String> = [],
        onDismissDynamicDock: @escaping (String) -> Void = { _ in },
        onTriggerEmergencyStop: @escaping () -> Void = {},
        onTriggerFallbackRetry: @escaping () -> Void = {},
        onFocusLocalAskUser: @escaping () -> Void = {},
        onAcceptContinuity: @escaping (ChatTopBarContinuityCandidate) -> Void = { _ in },
        onOpenRemoteScreenPeek: @escaping (String?) -> Void = { _ in },
        onImportScreenshotDewdrop: @escaping () -> Void = {},
        onApplyDewdropAction: @escaping (ChatTopBarDewdropCardContent, Bool) -> Void = { _, _ in },
        onDewdropUnavailable: @escaping (String) -> Void = { _ in },
        onAfterglowExtractTodos: @escaping (ChatTopBarAfterglowCandidate) -> Void = { _ in },
        onAfterglowSaveMemory: @escaping (ChatTopBarAfterglowCandidate) -> Void = { _ in },
        onExpandWhisperToChat: @escaping (ChatTopBarWhisperCandidate) -> Void = { _ in },
        onAddWhisperToTodo: @escaping (ChatTopBarWhisperCandidate) -> Void = { _ in },
        onDismissWhisper: @escaping (ChatTopBarWhisperCandidate) -> Void = { _ in },
        onOpenOffscreenArtifact: @escaping (ChatTopBarOffscreenArtifact) -> Void = { _ in },
        panel: ChatTopBarPanel? = nil,
        arrivalState: ChatTopBarArrivalState = ChatTopBarArrivalState()
    ) {
        self.init(
            presentation: presentation,
            conversationID: conversationID,
            hasMessages: hasMessages,
            isGenerating: isGenerating,
            notices: notices,
            shelfHeight: shelfHeight,
            onBack: onBack,
            onIslandTap: onIslandTap,
            onCancel: onCancel,
            onOpenConversation: onOpenConversation,
            onDismiss: onDismiss,
            onNewConversation: onNewConversation,
            loadPreview: loadPreview,
            previewRevision: previewRevision,
            artifacts: artifacts,
            artifactShelfState: artifactShelfState,
            onArtifactShelfVisibilityChanged: onArtifactShelfVisibilityChanged,
            backSystemImage: backSystemImage,
            backAccessibilityLabel: backAccessibilityLabel,
            showsBackButton: showsBackButton,
            snippets: snippets,
            adoptedVersions: adoptedVersions,
            conversationTitle: conversationTitle,
            onExportConversation: onExportConversation,
            onLocateSnippet: onLocateSnippet,
            onUnpinSnippet: onUnpinSnippet,
            onAdoptVersion: onAdoptVersion,
            onContinueArtifact: onContinueArtifact,
            generativeUiSetting: generativeUiSetting,
            onOpenMiniApp: onOpenMiniApp,
            artifactArrival: artifactArrival,
            onLocateArtifact: onLocateArtifact,
            dismissShelfRevision: dismissShelfRevision,
            onShelfStripHeightChange: onShelfStripHeightChange,
            tapRegions: tapRegions,
            recapEligible: recapEligible,
            recap: recap,
            recapLoading: recapLoading,
            recapFailure: recapFailure,
            recapStale: recapStale,
            onOpenRecap: onOpenRecap,
            onRefreshRecap: onRefreshRecap,
            onLocateRecapNode: onLocateRecapNode,
            onRecapNextStep: onRecapNextStep,
            backgroundRunningCount: backgroundRunningCount,
            isModalSheetPresented: isModalSheetPresented,
            hasUnreadOtherBots: hasUnreadOtherBots,
            activeSpecialistBot: activeSpecialistBot,
            botSlotCount: botSlotCount,
            activeBotSlotIndex: activeBotSlotIndex,
            onSwipeBot: onSwipeBot,
            personaAvatarState: personaAvatarState,
            personaAvatarContext: personaAvatarContext,
            onAvatarTap: onAvatarTap,
            onAvatarFrameChange: onAvatarFrameChange,
            dynamicDockContext: dynamicDockContext,
            dynamicDockSignals: dynamicDockSignals,
            dismissedDockIDs: dismissedDockIDs,
            onDismissDynamicDock: onDismissDynamicDock,
            onTriggerEmergencyStop: onTriggerEmergencyStop,
            onTriggerFallbackRetry: onTriggerFallbackRetry,
            onFocusLocalAskUser: onFocusLocalAskUser,
            onAcceptContinuity: onAcceptContinuity,
            onOpenRemoteScreenPeek: onOpenRemoteScreenPeek,
            onImportScreenshotDewdrop: onImportScreenshotDewdrop,
            onApplyDewdropAction: onApplyDewdropAction,
            onDewdropUnavailable: onDewdropUnavailable,
            onAfterglowExtractTodos: onAfterglowExtractTodos,
            onAfterglowSaveMemory: onAfterglowSaveMemory,
            onExpandWhisperToChat: onExpandWhisperToChat,
            onAddWhisperToTodo: onAddWhisperToTodo,
            onDismissWhisper: onDismissWhisper,
            onOpenOffscreenArtifact: onOpenOffscreenArtifact,
            dialogue: nil,
            panel: panel,
            arrivalState: arrivalState
        )
    }
}

extension ConversationActivityNotice.Kind {
    var statusTitle: String {
        switch self {
        case .awaitingUser: "需要确认"
        case .failed: "未完成"
        case .completed: "已完成"
        }
    }

    var tint: Color {
        switch self {
        case .awaitingUser: AmberTheme.accentAmber
        case .failed: AmberTheme.accentRed
        case .completed: AmberTheme.accentGreen
        }
    }
}

private struct ChatTopBarNoticeRow: View {
    let notice: ConversationActivityNotice
    let onOpen: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .top, spacing: 10) {
                Circle().fill(notice.kind.tint).frame(width: 7, height: 7).padding(.top, 6)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(notice.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(notice.kind.statusTitle).font(.caption).foregroundStyle(notice.kind.tint)
                            .fixedSize().layoutPriority(1)
                    }
                    if let preview = notice.preview {
                        Text(preview).font(.caption).foregroundStyle(AmberTheme.muted).lineLimit(1)
                    }
                }
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(notice.title)，\(notice.kind.statusTitle)，\(notice.preview ?? "")")
        .accessibilityAction(named: Text("清除提醒"), onDismiss)
    }
}

/// 停靠位与其面板的屏幕区域，只在点按时读取。不作为视图状态，
/// 面板展开/收起动画的逐帧几何变化不会触发聊天页重算。
final class ChatDockTapRegions {
    var dock = CGRect.null
    var island = CGRect.null
    var panel = CGRect.null
    var isPanelOpen = false

    func contains(_ point: CGPoint) -> Bool {
        dock.contains(point) || island.contains(point) || panel.contains(point)
    }
}

/// Isolated trailing-dock leaf so observing `topBarDynamicSignals`, `viewModel.inputText.isEmpty`,
/// and `MacGatewayStore` updates never invalidates `ChatView` or `ChatTopBarView`.
private struct ChatTopBarTrailingDockLeaf: View {
    let context: ChatTopBarDynamicDockContext
    @Binding var panel: ChatTopBarPanel?
    let tapRegions: ChatDockTapRegions
    let isModalSheetPresented: Bool
    let onTapState: (ChatTopBarDockState) -> Void
    let onDismissState: (String, ChatTopBarDockState) -> Void
    let onSignalChange: (String?) -> Void
    let onNewConversation: () -> Void
    let loadPreview: (String) async -> String?
    let previewRevision: (String) -> String?
    let onOpenShelf: () -> Void
    let onExportConversation: (IOSConversationExportFormat) -> Void

    var body: some View {
        let signals = ChatView.resolveTopBarDockSignals(context: context)
        let state = ChatTopBarDockState.resolve(
            signals: signals,
            dismissedIDs: context.topBarDynamicSignals.dismissedIDs,
            suppressAfterglow: panel?.blocksAfterglowCue == true
        )
        let isInputEmpty = context.viewModel.inputText.isEmpty

        ChatTopBarTrailingDock(
            state: state,
            dewdropExpiresAt: context.topBarDynamicSignals.activeDewdropExpiresAt,
            onTap: { onTapState(state) },
            onDismiss: { onDismissState($0, state) },
            onNewConversation: onNewConversation,
            loadPreview: loadPreview,
            previewRevision: previewRevision,
            onOpenShelf: onOpenShelf,
            onExportConversation: onExportConversation
        )
        .onGeometryChange(for: CGRect.self) {
            [isOpen = panel != nil, isCovered = isModalSheetPresented] proxy in
            ChatSheetDismissSmoothnessPolicy.effectiveGlobalTapFrame(
                proxy.frame(in: .global),
                isPanelOpen: isOpen,
                isModalSheetPresented: isCovered
            )
        } action: { rect in
            guard !state.isHidden, !rect.isNull else { return }
            tapRegions.dock = rect
        }
        .onChange(of: state.dismissID) { _, newID in
            onSignalChange(newID)
        }
        .onChange(of: isInputEmpty) { _, isEmpty in
            context.topBarDynamicSignals.noteUserTypingChanged(isTyping: !isEmpty)
        }
    }
}

/// Lightweight static persona avatar badge for the "活人小纸条" whisper card (zero timers / animation overhead).
private struct WhisperPersonaAvatarBadge: View {
    var size: CGFloat = 24

    var body: some View {
        let store = AmberPersonaStore.shared
        let customImage = store.resolvedMotionSlot(for: .idle)?.thumbnail
            ?? store.customAvatarImage ?? store.frames(for: .idle).first
        Group {
            if store.preset == .customPortrait, let customImage {
                Image(uiImage: customImage)
                    .resizable()
                    .scaledToFill()
            } else {
                AmberAgentPersonaCanvasView(
                    preset: store.preset,
                    mood: .idle,
                    frame: 0,
                    accentColor: AmberTheme.accent
                )
                .background(AmberTheme.surface2)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay {
            Circle()
                .strokeBorder(AmberTheme.border.opacity(0.45), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
    }
}

private struct DewdropDownsampledThumbnail: View {
    let data: Data
    let pointSize: CGFloat

    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?

    var body: some View {
        let maxPixels = max(64, Int(ceil(pointSize * max(displayScale, 1))))
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Color.clear
            }
        }
        .frame(width: pointSize, height: pointSize)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(AmberTheme.border.opacity(0.4), lineWidth: 0.5)
        }
        .task(id: "\(data.count)|\(data.hashValue)|\(maxPixels)") {
            let decoded = await Task.detached(priority: .userInitiated) {
                ChatImageEncoder.downsampledImage(from: data, maxPixelSize: maxPixels)
                    ?? UIImage(data: data)
            }.value
            guard !Task.isCancelled else { return }
            image = decoded
        }
    }
}

import SwiftUI
import UIKit
@preconcurrency import Shared

enum ChatTopBarPanel: Hashable, Identifiable {
    case shelf
    case shelfCollapsed
    case notices
    case recap

    var id: Self { self }
}

struct ChatTopBarView: View {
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
    var onAvatarTap: (() -> Void)? = nil
    var onAvatarFrameChange: ((CGRect) -> Void)? = nil

    var dialogue: AnyView? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.amberIsUnderlyingSheetPresented) private var isUnderlyingSheetPresented
    @State private var pressedPresentation: ChatIslandPresentation?
    @State var panel: ChatTopBarPanel? = nil
    @State var arrivalState = ChatTopBarArrivalState()
    @State private var pressedAnnouncementID: String?
    @State private var islandScale: CGFloat = 1
    @State private var flightProgress: CGFloat = 0
    @State private var flightVisible = false
    @State private var locatedArtifactTitle = "产物架"
    @State private var noticeHeaderHeight: CGFloat = 0
    @State private var noticeRowsHeight: CGFloat?
    @State private var avatarDragExceededSlop = false
    @State private var isAvatarPressed = false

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

    private var dockState: ChatTopBarDockState {
        .resolve(
            hasMessages: hasMessages || !snippets.isEmpty || backgroundRunningCount > 0,
            notices: notices,
            artifactCount: resolvedArtifacts.count + snippets.count + backgroundRunningCount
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
        .onChange(of: panel, initial: true) { _, panel in
            tapRegions.isPanelOpen = panel != nil
            if !tapRegions.isPanelOpen { tapRegions.panel = .null }
        }
        .onChange(of: arrivalInput, initial: true) { old, input in
            if old.conversationID != input.conversationID {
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
                flightVisible = true
                withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) { islandScale = 1 }
                withAnimation(.easeInOut(duration: 0.4)) { flightProgress = 1 }
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                flightVisible = false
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
            if reduced { islandScale = 1; flightVisible = false }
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
            ChatTopBarTrailingDockSlot(
                artifactShelfState: artifactShelfState,
                fallbackArtifactsCount: artifacts.count,
                fallbackArrival: artifactArrival,
                hasMessages: hasMessages,
                snippetsCount: snippets.count,
                backgroundRunningCount: backgroundRunningCount,
                notices: notices,
                reduceMotion: reduceMotion,
                onTap: tapDock,
                onDismiss: onDismiss,
                onNewConversation: onNewConversation,
                loadPreview: loadPreview,
                previewRevision: previewRevision,
                onOpenShelf: { panel = .shelf },
                onExportConversation: onExportConversation
            )
            .onGeometryChange(for: CGRect.self) {
                ChatSheetDismissSmoothnessPolicy.effectiveGlobalTapFrame(
                    $0.frame(in: .global),
                    isPanelOpen: panel != nil,
                    isModalSheetPresented: isUnderlyingSheetPresented || isModalSheetPresented
                )
            } action: { rect in
                guard !rect.isNull else { return }
                tapRegions.dock = rect
            }
        }
        .padding(.top, ChatTopBarLayout.toolbarTopPadding)
    }

    private func chrome(includesToolbar: Bool) -> some View {
        GeometryReader { geometry in
            let width = max(0, geometry.size.width - 2 * ChatTopBarLayout.horizontalInset)
            ZStack(alignment: .top) {
                if includesToolbar {
                    toolbarButtons
                }
                island(maxWidth: ChatTopBarLayout.availableIslandWidth(in: width))
                    .padding(.top, ChatTopBarLayout.islandTopOffset)
                    .onGeometryChange(for: CGRect.self) {
                        ChatSheetDismissSmoothnessPolicy.effectiveGlobalTapFrame(
                            $0.frame(in: .global),
                            isPanelOpen: panel != nil,
                            isModalSheetPresented: isUnderlyingSheetPresented || isModalSheetPresented
                        )
                    } action: { rect in
                        guard !rect.isNull else { return }
                        tapRegions.island = rect
                    }

                if flightVisible, !reduceMotion {
                    Circle()
                        .fill(arrivalState.arrival?.kind.tint ?? AmberTheme.accent)
                        .frame(width: 5, height: 5)
                        .shadow(color: arrivalState.arrival?.kind.tint ?? AmberTheme.accent, radius: 5)
                        .position(
                            x: width / 2 + (width / 2 - 22) * flightProgress,
                            y: ChatTopBarLayout.controlsHeight - 22 - sin(flightProgress * .pi) * 12
                        )
                        .opacity(1 - flightProgress * 0.5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: width, height: ChatTopBarLayout.controlsHeight, alignment: .top)
            .overlay(alignment: .topTrailing) {
                if panel == .shelf || panel == .notices {
                    panelChrome(dockPanel)
                        .frame(width: min(340, width - (44 - ChatTopBarLayout.toolbarButtonDiameter)))
                        .frame(height: shelfHeight, alignment: .top)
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
                    .frame(width: min(340, width - (44 - ChatTopBarLayout.toolbarButtonDiameter)))
                    .onGeometryChange(for: CGRect.self) {
                        ChatSheetDismissSmoothnessPolicy.effectiveGlobalTapFrame(
                            $0.frame(in: .global),
                            isPanelOpen: panel != nil,
                            isModalSheetPresented: isUnderlyingSheetPresented || isModalSheetPresented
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
                        .frame(width: width - (44 - ChatTopBarLayout.toolbarButtonDiameter))
                        .frame(height: shelfHeight, alignment: .top)
                        .padding(.top, ChatTopBarLayout.controlsHeight + 8)
                        .transition(panelTransition(anchor: .top))
                }
            }
            .overlay(alignment: .topTrailing) {
                ChatTopBarArtifactFlightOverlay(
                    artifactShelfState: artifactShelfState,
                    fallbackArrival: artifactArrival,
                    reduceMotion: reduceMotion
                )
            }
            .padding(.horizontal, ChatTopBarLayout.horizontalInset)
        }
    }

    static func shouldTriggerHorizontalBotSwipe(dx: CGFloat, dy: CGFloat, threshold: CGFloat = 32) -> Int? {
        guard abs(dx) >= threshold, abs(dx) > abs(dy) else { return nil }
        return dx < 0 ? 1 : -1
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
                guard isGenerating, pressedPresentation != nil else { return }
                pressedPresentation = nil
                pressedAnnouncementID = nil
                onCancel()
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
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
                                            if let delta = Self.shouldTriggerHorizontalBotSwipe(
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
    }

    private var dockPanel: some View {
        Group {
            if panel == .shelf { artifactShelf }
            else { noticeList }
        }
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
                ChatSheetDismissSmoothnessPolicy.effectiveGlobalTapFrame(
                    $0.frame(in: .global),
                    isPanelOpen: panel != nil,
                    isModalSheetPresented: isUnderlyingSheetPresented || isModalSheetPresented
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
        flightProgress = 0
        flightVisible = false
    }

    private func locateArtifact(_ source: ConversationArtifactIndex.Source) {
        guard onLocateArtifact(source) else { return }
        locatedArtifactTitle = "产物架 · 第 \(source.turn) 轮"
        panel = .shelfCollapsed
    }

    private func tapDock() {
        if panel == .shelf || panel == .notices {
            panel = nil
            return
        }
        switch dockState {
        case .hidden, .shelf: panel = .shelf
        case .satellite(let notice, let extraCount):
            if extraCount == 0 { open(notice.conversationId) }
            else { panel = .notices }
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

private struct ChatTopBarTrailingDockSlot: View {
    let artifactShelfState: ChatArtifactShelfBox?
    let fallbackArtifactsCount: Int
    let fallbackArrival: ChatArtifactArrival?
    let hasMessages: Bool
    let snippetsCount: Int
    let backgroundRunningCount: Int
    let notices: [ConversationActivityNotice]
    let reduceMotion: Bool
    let onTap: () -> Void
    let onDismiss: (String) -> Void
    let onNewConversation: () -> Void
    let loadPreview: (String) async -> String?
    let previewRevision: (String) -> String?
    let onOpenShelf: () -> Void
    let onExportConversation: (IOSConversationExportFormat) -> Void

    @State private var dockScale: CGFloat = 1
    @State private var activeArrivalID: String?

    private var resolvedArrival: ChatArtifactArrival? {
        artifactShelfState?.arrival ?? fallbackArrival
    }

    private var dockState: ChatTopBarDockState {
        let count = artifactShelfState?.index.count ?? fallbackArtifactsCount
        return .resolve(
            hasMessages: hasMessages || snippetsCount > 0 || backgroundRunningCount > 0,
            notices: notices,
            artifactCount: count + snippetsCount + backgroundRunningCount
        )
    }

    var body: some View {
        ChatTopBarTrailingDock(
            state: dockState,
            onTap: onTap,
            onDismiss: onDismiss,
            onNewConversation: onNewConversation,
            loadPreview: loadPreview,
            previewRevision: previewRevision,
            onOpenShelf: onOpenShelf,
            onExportConversation: onExportConversation
        )
        .scaleEffect(reduceMotion ? 1 : dockScale)
        .task(id: resolvedArrival?.id) {
            guard !Task.isCancelled else { return }
            activeArrivalID = resolvedArrival?.id
            dockScale = 1
            guard let arrival = resolvedArrival, !reduceMotion else { return }
            defer {
                if activeArrivalID == arrival.id {
                    dockScale = 1
                    activeArrivalID = nil
                }
            }
            do { try await Task.sleep(for: .milliseconds(420)) } catch { return }
            withAnimation(.spring(response: 0.18, dampingFraction: 0.6)) { dockScale = 1.12 }
            do { try await Task.sleep(for: .milliseconds(130)) } catch { return }
            withAnimation(.spring(response: 0.24, dampingFraction: 0.7)) { dockScale = 1 }
        }
    }
}

private struct ChatTopBarArtifactFlightOverlay: View {
    let artifactShelfState: ChatArtifactShelfBox?
    let fallbackArrival: ChatArtifactArrival?
    let reduceMotion: Bool

    @State private var flightProgress: CGFloat = 0
    @State private var flightVisible = false
    @State private var activeArrivalID: String?

    private var resolvedArrival: ChatArtifactArrival? {
        artifactShelfState?.arrival ?? fallbackArrival
    }

    var body: some View {
        ZStack {
            if flightVisible, !reduceMotion, let arrival = resolvedArrival {
                Image(systemName: arrival.systemImage)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(AmberTheme.accent)
                    .frame(width: 36, height: 36)
                    .background(AmberTheme.background, in: RoundedRectangle(cornerRadius: AmberTheme.radiusMedium))
                    .scaleEffect(1 - flightProgress * 0.55)
                    .offset(x: -4 - (1 - flightProgress) * 32,
                            y: 4 + (1 - flightProgress) * 84)
                    .opacity(1 - flightProgress * 0.5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .task(id: resolvedArrival?.id) {
            guard !Task.isCancelled else { return }
            activeArrivalID = resolvedArrival?.id
            flightVisible = false
            flightProgress = 0
            guard let arrival = resolvedArrival, !reduceMotion else { return }
            defer {
                if activeArrivalID == arrival.id {
                    flightVisible = false
                    activeArrivalID = nil
                }
            }
            flightVisible = true
            withAnimation(.easeInOut(duration: 0.42)) { flightProgress = 1 }
            do { try await Task.sleep(for: .milliseconds(420)) } catch { return }
            flightVisible = false
        }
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

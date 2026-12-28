import Shared
import SwiftUI

// MARK: - Argon 3+1 Bottom Mode Switcher & Inline Panels (Tasks / Hubs / Secondary Drawer)

enum AmberDuetModeTab: String, CaseIterable, Identifiable {
    case chat
    case tasks
    case hubs

    static var workspace: AmberDuetModeTab { .hubs }
    static var notes: AmberDuetModeTab { .hubs }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chat:
            return IOSAppLocalization.string("对话", defaultValue: "对话")
        case .tasks:
            return IOSAppLocalization.string("任务", defaultValue: "任务")
        case .hubs:
            return IOSAppLocalization.string("动态", defaultValue: "动态")
        }
    }
}

/// Directional horizontal slide transition contract between the inline "任务" and "动态" panels.
/// Because `.tasks` sits to the left of `.hubs` ("动态") in the bottom switcher, using intrinsic
/// edges (`.leading` for `.tasks`, `.trailing` for `.hubs`) yields:
/// - `tasks -> hubs`: new "动态" slides in from `.trailing`, old "任务" slides out to `.leading`.
/// - `hubs -> tasks`: new "任务" slides in from `.leading`, old "动态" slides out to `.trailing`.
/// Stateless intrinsic edges also reverse cleanly mid-flight under rapid repeated taps.
enum AmberDuetPanelTransitionPolicy {
    enum Direction: Equatable, Sendable {
        case forward
        case backward
        case none
    }

    static func direction(from previous: AmberDuetModeTab, to next: AmberDuetModeTab) -> Direction {
        switch (previous, next) {
        case (.tasks, .hubs):
            return .forward
        case (.hubs, .tasks):
            return .backward
        default:
            return .none
        }
    }

    static func slideEdge(for tab: AmberDuetModeTab) -> Edge {
        switch tab {
        case .tasks:
            return .leading
        case .hubs:
            return .trailing
        case .chat:
            return .bottom
        }
    }

    static func transition(for tab: AmberDuetModeTab, reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .move(edge: slideEdge(for: tab))
    }

    static func animation(reduceMotion: Bool) -> Animation {
        reduceMotion
            ? .easeOut(duration: 0.16)
            : .easeOut(duration: 0.22)
    }
}

/// The dock owns its vertical presentation. A newly mounted dock starts with
/// the selected panel and only animates later changes between its two tabs.
struct AmberDuetSlidingPanels<Content: View>: View {
    let selection: AmberDuetModeTab
    @ViewBuilder let content: (AmberDuetModeTab) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var presentedTab: AmberDuetModeTab

    init(selection: AmberDuetModeTab, @ViewBuilder content: @escaping (AmberDuetModeTab) -> Content) {
        self.selection = selection
        self.content = content
        _presentedTab = State(initialValue: selection)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            content(presentedTab)
        }
        .clipped()
        .onChange(of: selection) { _, next in
            guard AmberDuetPanelTransitionPolicy.direction(from: presentedTab, to: next) != .none else { return }
            withAnimation(AmberDuetPanelTransitionPolicy.animation(reduceMotion: reduceMotion)) {
                presentedTab = next
            }
        }
    }
}

enum AmberHandoffExecutionTarget: String, CaseIterable, Identifiable {
    case cloud
    case cloudMainDialogue
    case localBackground

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .cloud:
            return IOSAppLocalization.string("云端", defaultValue: "云端")
        case .cloudMainDialogue:
            return IOSAppLocalization.string("已配对云主对话", defaultValue: "已配对云主对话")
        case .localBackground:
            return IOSAppLocalization.string("本机", defaultValue: "本机")
        }
    }

    var menuTitle: String {
        switch self {
        case .cloud:
            return IOSAppLocalization.string("云端后台 (Amber Cloud)", defaultValue: "云端后台 (Amber Cloud)")
        case .cloudMainDialogue:
            return IOSAppLocalization.string("已配对云主对话 (Cloud Dialogue)", defaultValue: "已配对云主对话 (Cloud Dialogue)")
        case .localBackground:
            return IOSAppLocalization.string("本机后台子代理", defaultValue: "本机后台子代理")
        }
    }
}

struct AmberDuetTaskBadgeView: View, Equatable {
    let activeTaskCount: Int
    let needsAttentionCount: Int
    let gateway: MacGatewayStore
    let subAgentStore: IOSSubAgentActivityStore?
    let todoStore: PersonalTodoStore

    @MainActor
    init(
        activeTaskCount: Int = 0,
        needsAttentionCount: Int = 0,
        gateway: MacGatewayStore = .shared,
        subAgentStore: IOSSubAgentActivityStore? = nil,
        todoStore: PersonalTodoStore = .shared
    ) {
        self.activeTaskCount = activeTaskCount
        self.needsAttentionCount = needsAttentionCount
        self.gateway = gateway
        self.subAgentStore = subAgentStore
        self.todoStore = todoStore
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.activeTaskCount == rhs.activeTaskCount
            && lhs.needsAttentionCount == rhs.needsAttentionCount
            && lhs.gateway === rhs.gateway
            && lhs.subAgentStore === rhs.subAgentStore
            && lhs.todoStore === rhs.todoStore
    }

    private var resolvedCounts: AmberUnifiedTaskBuilder.BadgeCounts {
        _ = todoStore.revision
        if let subAgentStore {
            return PersonalTasksInboxBuilder.liveBadgeCounts(
                todoStore: todoStore,
                gateway: gateway,
                subAgentStore: subAgentStore
            )
        }
        return AmberUnifiedTaskBuilder.BadgeCounts(
            active: activeTaskCount,
            needsAttention: needsAttentionCount
        )
    }

    var body: some View {
        let _ = ChatRenderProbe.record("duet-task-badge-body")
        let counts = resolvedCounts
        let total = counts.total
        if total > 0 {
            Text("\(total)")
                .font(.system(size: 10, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                    counts.needsAttention > 0 ? AmberTheme.accentRed : AmberTheme.accent,
                    in: Capsule(style: .continuous)
                )
        }
    }
}

private struct AmberDuetNotesUnreadDotView: View, Equatable {
    let notesStore: AgentNotesStore
    let gateway: MacGatewayStore

    @MainActor
    init(
        notesStore: AgentNotesStore = .shared,
        gateway: MacGatewayStore = .shared
    ) {
        self.notesStore = notesStore
        self.gateway = gateway
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.notesStore === rhs.notesStore && lhs.gateway === rhs.gateway
    }

    var body: some View {
        let _ = notesStore.revision
        let unread = AgentNotesWallBuilder.liveProjection(
            notesStore: notesStore,
            gateway: gateway
        ).unreadCount
        if unread > 0 {
            Text(unread > 9 ? "9+" : "\(unread)")
                .font(.system(size: 10, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(AmberTheme.accent, in: Capsule(style: .continuous))
                .accessibilityIdentifier("chat.duet.notes.unreadDot")
        }
    }
}

struct AmberDuetBottomSwitcher: View {
    var selectedTab: AmberDuetModeTab = .chat
    var activeTaskCount: Int = 0
    var needsAttentionCount: Int = 0
    var gateway: MacGatewayStore = .shared
    var subAgentStore: IOSSubAgentActivityStore? = nil
    var hubStore: AmberHubStore? = nil
    var onSelectTab: ((AmberDuetModeTab) -> Void)? = nil
    let onOpenTasks: () -> Void
    let onOpenWorkspace: () -> Void
    var selectedExecutionTarget: AmberComposerExecutionTarget = .local
    var onSelectExecutionTarget: ((AmberComposerExecutionTarget) -> Void)? = nil
    var onExitCloudMainDialogue: (() -> Void)? = nil
    var onOpenMultiDeviceSettings: ((AmberMultiDeviceTab) -> Void)? = nil

    @Namespace private var glassNamespace
    @State private var tabFrames: [AmberDuetModeTab: CGRect] = [:]
    @State private var dragLocationX: CGFloat? = nil
    @State private var dragVelocityX: CGFloat = 0

    var body: some View {
        let _ = ChatRenderProbe.record("duet-chrome-body")
        AmberGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                // Left (3): Native Liquid Glass segmented pill (对话 | 任务 [N] | 中心)
                modeSegmentedTrack

                Spacer(minLength: 4)

                // Right (+1): 统一主时间线三向执行去向胶囊（本机 / 云端 / Mac，单手循环直切，无 .contextMenu）
                AmberHostSwitcherPill(
                    gateway: gateway,
                    selectedTarget: selectedExecutionTarget,
                    onSelectExecutionTarget: { target in
                        onSelectExecutionTarget?(target)
                    },
                    onExitCloudMainDialogue: {
                        if let onExitCloudMainDialogue {
                            onExitCloudMainDialogue()
                        } else {
                            gateway.setCloudMainDialogueSelected(false)
                            if selectedTab != .chat {
                                onSelectTab?(.chat)
                            }
                        }
                    },
                    onOpenPairingSettings: { tab in
                        onOpenMultiDeviceSettings?(tab)
                    }
                )
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.duet.bottomSwitcher")
    }

    private var modeSegmentedTrack: some View {
        HStack(spacing: 2) {
            modeButton(
                tab: .chat,
                isSelected: selectedTab == .chat,
                showsTaskBadge: false
            ) {
                if let onSelectTab {
                    onSelectTab(.chat)
                }
            }

            modeButton(
                tab: .tasks,
                isSelected: selectedTab == .tasks,
                showsTaskBadge: true
            ) {
                if let onSelectTab {
                    onSelectTab(selectedTab == .tasks ? .chat : .tasks)
                } else {
                    onOpenTasks()
                }
            }

            modeButton(
                tab: .hubs,
                isSelected: selectedTab == .hubs,
                showsTaskBadge: false
            ) {
                if let onSelectTab {
                    onSelectTab(selectedTab == .hubs ? .chat : .hubs)
                } else {
                    onOpenWorkspace()
                }
            }
        }
        .padding(3.5)
        .modifier(DuetBottomTrackWellSurface())
        .contentShape(Capsule(style: .continuous))
        .highPriorityGesture(modeScrubGesture)
        .coordinateSpace(name: "duetModeTrack")
    }

    private func scrubLensDeformation(for tab: AmberDuetModeTab, isSelected: Bool) -> (offsetX: CGFloat, scaleX: CGFloat, scaleY: CGFloat) {
        guard isSelected, let locationX = dragLocationX, let frame = tabFrames[tab], frame.width > 0 else {
            return (0, 1, 1)
        }
        let rawDelta = locationX - frame.midX
        let clampedOffset = min(max(rawDelta * 0.45, -10), 10)
        let edgeStretch = min(abs(rawDelta) / max(1, frame.width * 0.5), 1.0) * 0.05
        let speedFactor = min(abs(dragVelocityX) / 900.0, 1.0)
        let scaleX = 1.0 + edgeStretch + 0.06 * speedFactor
        let scaleY = 1.03 - 0.02 * speedFactor
        return (clampedOffset, scaleX, scaleY)
    }

    private var modeScrubGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .named("duetModeTrack"))
            .onChanged { value in
                guard abs(value.translation.width) >= abs(value.translation.height) else { return }
                dragLocationX = value.location.x
                dragVelocityX = value.velocity.width
                if let hoveredTab = resolvedTab(at: value.location.x), hoveredTab != selectedTab {
                    withAnimation(.interactiveSpring(response: 0.24, dampingFraction: 0.82)) {
                        activateTabFromScrub(hoveredTab)
                    }
                }
            }
            .onEnded { value in
                defer {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.80)) {
                        dragLocationX = nil
                        dragVelocityX = 0
                    }
                }
                guard abs(value.translation.width) >= abs(value.translation.height) else { return }
                if let finalTab = resolvedTab(at: value.location.x), finalTab != selectedTab {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.80)) {
                        activateTabFromScrub(finalTab)
                    }
                }
            }
    }


    static func resolvedTab(atX x: CGFloat, in frames: [AmberDuetModeTab: CGRect]) -> AmberDuetModeTab? {
        guard !frames.isEmpty else { return nil }
        if let containing = frames.first(where: { $0.value.insetBy(dx: -2, dy: -16).contains(CGPoint(x: x, y: $0.value.midY)) }) {
            return containing.key
        }
        return frames.min(by: { abs($0.value.midX - x) < abs($1.value.midX - x) })?.key
    }

    static func interpolatedLensRect(
        atX x: CGFloat,
        in frames: [AmberDuetModeTab: CGRect],
        fallbackTab: AmberDuetModeTab
    ) -> CGRect? {
        let ordered = AmberDuetModeTab.allCases.compactMap { tab -> (AmberDuetModeTab, CGRect)? in
            guard let rect = frames[tab], rect.width > 0 else { return nil }
            return (tab, rect)
        }
        guard !ordered.isEmpty else { return frames[fallbackTab] }
        let minMidX = ordered.first!.1.midX
        let maxMidX = ordered.last!.1.midX
        let clampedX = min(max(x, minMidX), maxMidX)

        for idx in 0..<(ordered.count - 1) {
            let lhs = ordered[idx].1
            let rhs = ordered[idx + 1].1
            if clampedX >= lhs.midX && clampedX <= rhs.midX {
                let span = max(1, rhs.midX - lhs.midX)
                let t = (clampedX - lhs.midX) / span
                let width = lhs.width + (rhs.width - lhs.width) * t
                let height = lhs.height + (rhs.height - lhs.height) * t
                let midY = lhs.midY + (rhs.midY - lhs.midY) * t
                return CGRect(x: clampedX - width / 2, y: midY - height / 2, width: width, height: height)
            }
        }
        let target = frames[fallbackTab] ?? ordered.first!.1
        return CGRect(x: clampedX - target.width / 2, y: target.minY, width: target.width, height: target.height)
    }

    private func resolvedTab(at x: CGFloat) -> AmberDuetModeTab? {
        var bestTab: AmberDuetModeTab?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for tab in AmberDuetModeTab.allCases {
            guard let frame = tabFrames[tab], frame.width > 0 else { continue }
            if x >= frame.minX && x <= frame.maxX {
                return tab
            }
            let distance = abs(frame.midX - x)
            if distance < bestDistance {
                bestDistance = distance
                bestTab = tab
            }
        }
        return bestTab
    }

    private func activateTabFromScrub(_ tab: AmberDuetModeTab) {
        if let onSelectTab {
            onSelectTab(tab)
        } else {
            switch tab {
            case .chat:
                break
            case .tasks:
                onOpenTasks()
            case .hubs:
                onOpenWorkspace()
            }
        }
    }

    private func modeButton(
        tab: AmberDuetModeTab,
        isSelected: Bool,
        showsTaskBadge: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let deformation = scrubLensDeformation(for: tab, isSelected: isSelected)
        return Button(action: action) {
            HStack(spacing: 4) {
                Text(tab.title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)

                if showsTaskBadge {
                    AmberDuetTaskBadgeView(
                        activeTaskCount: activeTaskCount,
                        needsAttentionCount: needsAttentionCount,
                        gateway: gateway,
                        subAgentStore: subAgentStore
                    )
                    .equatable()
                } else if tab == .hubs {
                    AmberDuetNotesUnreadDotView(gateway: gateway)
                        .equatable()
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(isSelected ? AmberTheme.foreground : AmberTheme.foreground2)
            .padding(.horizontal, tab == .tasks ? 13 : 14)
            .padding(.vertical, 6)
            .modifier(
                DuetActiveModeLensModifier(
                    namespace: isSelected ? glassNamespace : nil,
                    isActive: isSelected
                )
            )
            .scaleEffect(x: deformation.scaleX, y: deformation.scaleY)
            .offset(x: deformation.offsetX)
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("duetModeTrack"))
        } action: { rect in
            if tabFrames[tab] != rect {
                tabFrames[tab] = rect
            }
        }
        .accessibilityIdentifier("chat.duet.tab.\(tab.rawValue)")
    }
}

/// Recessed translucent capsule track well for the 3-tab mode switcher (`对话 | 任务 | 中心`).
/// Uses a distinct recessed glass well fill (`AmberTheme.surface2`) + vertical glass sheen +
/// dual-layer contour (outer hairline + inner specular Liquid Glass rim highlight) so the
/// 3-segment container has a clear, continuous outer silhouette on warm-paper and dark canvases,
/// while avoiding nested `.glassEffect` SDF union so the active lens inside refracts and glides cleanly.
private struct DuetBottomTrackWellSurface: ViewModifier {
    func body(content: Content) -> some View {
        let shape = Capsule(style: .continuous)
        content
            .background {
                shape
                    .fill(.ultraThinMaterial)
                    .overlay {
                        shape.fill(AmberTheme.surface2.opacity(0.68))
                    }
                    .overlay {
                        shape.fill(
                            LinearGradient(
                                colors: [
                                    AmberTheme.homeGlassTop.opacity(0.54),
                                    AmberTheme.homeGlassBottom.opacity(0.18),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    }
                    .overlay {
                        shape
                            .inset(by: 0.75)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        AmberTheme.homeGlassHighlight.opacity(0.88),
                                        AmberTheme.homeGlassEdge.opacity(0.28),
                                        AmberTheme.homeGlassHighlight.opacity(0.46),
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 0.65
                            )
                    }
                    .overlay {
                        shape.strokeBorder(AmberTheme.border.opacity(0.64), lineWidth: 0.75)
                    }
            }
            .shadow(color: AmberTheme.homeGlassShadowContact, radius: 2, x: 0, y: 1)
            .shadow(color: AmberTheme.homeGlassShadowAmbient, radius: 9, x: 0, y: 4)
    }
}

/// Native iOS 26 Liquid Glass selection lens modifier for the active mode tab (`对话 | 任务 | 中心`).
/// Applied directly to the tab label so the label text is rendered on top of the `.glassEffect`
/// backdrop layer rather than occluded behind it.
private struct DuetActiveModeLensModifier: ViewModifier {
    var namespace: Namespace.ID?
    var isActive: Bool = true

    @ViewBuilder
    func body(content: Content) -> some View {
        if !isActive {
            content
        } else {
            let shape = Capsule(style: .continuous)
            let backed = content
                .background {
                    shape
                        .fill(AmberTheme.surfaceElevated.opacity(0.82))
                        .shadow(color: Color.black.opacity(0.08), radius: 3.5, x: 0, y: 1.5)
                }
                .overlay {
                    shape
                        .strokeBorder(AmberTheme.homeGlassHighlight.opacity(0.88), lineWidth: 0.65)
                        .allowsHitTesting(false)
                }

            if #available(iOS 26.0, *) {
                if let namespace {
                    backed
                        .glassEffect(
                            .regular.tint(AmberTheme.surfaceElevated.opacity(0.46)).interactive(),
                            in: shape
                        )
                        .glassEffectID("duetActiveTabLens", in: namespace)
                        .glassEffectTransition(.matchedGeometry)
                } else {
                    backed
                        .glassEffect(
                            .regular.tint(AmberTheme.surfaceElevated.opacity(0.46)).interactive(),
                            in: shape
                        )
                }
            } else {
                if let namespace {
                    backed
                        .background(.thinMaterial, in: shape)
                        .matchedGeometryEffect(id: "duetActiveTabLens", in: namespace)
                } else {
                    backed
                        .background(.thinMaterial, in: shape)
                }
            }
        }
    }
}

struct DuetBottomCapsuleGlass: ViewModifier {
    var isHighlighted: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = Capsule(style: .continuous)
        if #available(iOS 26.0, *) {
            content
                .background(AmberTheme.glass.opacity(0.16), in: shape)
                .glassEffect(.regular.interactive(), in: shape)
                .overlay {
                    shape
                        .strokeBorder(
                            isHighlighted ? AmberTheme.accent.opacity(0.42) : AmberTheme.border.opacity(0.32),
                            lineWidth: isHighlighted ? 0.9 : 0.6
                        )
                        .allowsHitTesting(false)
                }
        } else {
            content
                .background(.thinMaterial, in: shape)
                .overlay {
                    shape
                        .strokeBorder(
                            isHighlighted ? AmberTheme.accent.opacity(0.42) : AmberTheme.border,
                            lineWidth: 0.75
                        )
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.05), radius: 8, y: 3)
        }
    }
}

// MARK: - 02 Argon Tasks Panel (Real Delegated / Background / Scheduled Work)

/// The panel lists only work a durable owner actually holds. A normal assistant
/// turn that happens to call several tools keeps its single progress line inside
/// the conversation and never appears here.
private struct AmberCloudTaskSelection: Identifiable, Equatable {
    let requestId: String?
    let workItemId: String?
    var id: String { requestId ?? workItemId ?? "" }

    init(requestId: String? = nil, workItemId: String? = nil) {
        self.requestId = requestId
        self.workItemId = workItemId
    }
}

@MainActor
private final class AmberDuetTaskCenterActionBox {
    var onOpenFullTaskBoard: () -> Void = {}
    var onOpenTask: ((AmberUnifiedTaskItem) -> Void)? = nil
    var onFollowupTask: ((AmberUnifiedTaskItem) -> Void)? = nil
    var onOpenConversation: ((String) -> Void)? = nil
    var onDelegateSuggestion: ((String) async -> String?)? = nil
    var onDismissPanel: (() -> Void)? = nil
    var onHeaderDragChanged: ((DragGesture.Value) -> Void)? = nil
    var onHeaderDragEnded: ((DragGesture.Value) -> Void)? = nil

    func update(from card: AmberDuetTaskCenterCard) {
        onOpenFullTaskBoard = card.onOpenFullTaskBoard
        onOpenTask = card.onOpenTask
        onFollowupTask = card.onFollowupTask
        onOpenConversation = card.onOpenConversation
        onDelegateSuggestion = card.onDelegateSuggestion
        onDismissPanel = card.onDismissPanel
        onHeaderDragChanged = card.onHeaderDragChanged
        onHeaderDragEnded = card.onHeaderDragEnded
    }
}

struct AmberDuetTaskCenterCard: View, Equatable {
    let gateway: MacGatewayStore
    var subAgentStore: IOSSubAgentActivityStore = .shared
    var taskStore: IOSAdvancedTaskStore = .shared
    var wakeStore: IOSWakeTaskStore = .shared
    var hubStore: AmberHubStore = .shared
    var intentInboxStore: AmberIntentInboxStore = .shared
    var todoStore: PersonalTodoStore = .shared
    var isEmbeddedInModalSheet: Bool = false
    var onOpenFullTaskBoard: () -> Void = {}
    var onOpenTask: ((AmberUnifiedTaskItem) -> Void)? = nil
    var onFollowupTask: ((AmberUnifiedTaskItem) -> Void)? = nil
    var onOpenConversation: ((String) -> Void)? = nil
    var onDelegateSuggestion: ((String) async -> String?)? = nil
    var onDismissPanel: (() -> Void)? = nil
    var onHeaderDragChanged: ((DragGesture.Value) -> Void)? = nil
    var onHeaderDragEnded: ((DragGesture.Value) -> Void)? = nil

    @State private var actionBox = AmberDuetTaskCenterActionBox()

    static let initialRecentPreviewCount = 3

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.gateway === rhs.gateway
            && lhs.subAgentStore === rhs.subAgentStore
            && lhs.taskStore === rhs.taskStore
            && lhs.wakeStore === rhs.wakeStore
            && lhs.hubStore === rhs.hubStore
            && lhs.intentInboxStore === rhs.intentInboxStore
            && lhs.todoStore === rhs.todoStore
            && lhs.isEmbeddedInModalSheet == rhs.isEmbeddedInModalSheet
    }

    var body: some View {
        let _ = actionBox.update(from: self)
        AmberDuetTaskCenterEquatableBody(
            gateway: gateway,
            subAgentStore: subAgentStore,
            taskStore: taskStore,
            wakeStore: wakeStore,
            hubStore: hubStore,
            intentInboxStore: intentInboxStore,
            todoStore: todoStore,
            isEmbeddedInModalSheetFlag: isEmbeddedInModalSheet ? 1 : 0,
            actions: actionBox
        )
        .equatable()
    }

    func handleQuickDecision(
        _ decision: AmberTaskQuickDecision,
        for item: AmberUnifiedTaskItem,
        onSelectCloudTask: ((String) -> Void)? = nil
    ) async {
        await Self.handleQuickDecision(
            decision,
            for: item,
            gateway: gateway,
            onOpenTask: onOpenTask,
            onFollowupTask: onFollowupTask,
            onDismissPanel: onDismissPanel,
            onSelectCloudTask: onSelectCloudTask
        )
    }

    static func handleQuickDecision(
        _ decision: AmberTaskQuickDecision,
        for item: AmberUnifiedTaskItem,
        gateway: MacGatewayStore,
        onOpenTask: ((AmberUnifiedTaskItem) -> Void)?,
        onFollowupTask: ((AmberUnifiedTaskItem) -> Void)?,
        onDismissPanel: (() -> Void)?,
        onSelectCloudTask: ((String) -> Void)? = nil
    ) async {
        if decision.kind == .openDetail || decision.kind == .confirmApproval {
            openDestinationDirectly(
                item,
                onOpenTask: onOpenTask,
                onFollowupTask: onFollowupTask,
                onDismissPanel: onDismissPanel,
                onSelectCloudTask: onSelectCloudTask
            )
            return
        }
        if case .gatewayBoardItem = item.source {
            openDestinationDirectly(
                item,
                onOpenTask: onOpenTask,
                onFollowupTask: onFollowupTask,
                onDismissPanel: onDismissPanel,
                onSelectCloudTask: onSelectCloudTask
            )
            return
        }
        if case .gatewaySchedule = item.source {
            openDestinationDirectly(
                item,
                onOpenTask: onOpenTask,
                onFollowupTask: onFollowupTask,
                onDismissPanel: onDismissPanel,
                onSelectCloudTask: onSelectCloudTask
            )
            return
        }
        if decision.kind == .retry {
            switch item.source {
            case .cloudTask(let requestId):
                if let record = gateway.cloudTasks.first(where: { $0.requestId == requestId }),
                   !record.needsSubmissionRetry {
                    openDestinationDirectly(
                        item,
                        onOpenTask: onOpenTask,
                        onFollowupTask: onFollowupTask,
                        onDismissPanel: onDismissPanel,
                        onSelectCloudTask: onSelectCloudTask
                    )
                } else {
                    _ = await gateway.retryCloudTask(requestId: requestId)
                }
                return
            default:
                if item.destination != .none {
                    openDestinationDirectly(
                        item,
                        onOpenTask: onOpenTask,
                        onFollowupTask: onFollowupTask,
                        onDismissPanel: onDismissPanel,
                        onSelectCloudTask: onSelectCloudTask
                    )
                    return
                }
            }
        }
        if decision.kind == .approveAndContinue {
            switch item.source {
            case .cloudTask(let requestId):
                if let record = gateway.cloudTasks.first(where: { $0.requestId == requestId }),
                   let workItemId = record.workItemId,
                   !record.isTerminal {
                    let text = decision.followupInstruction ?? decision.title
                    let result = await gateway.sendCloudWorkItemInput(workItemId: workItemId, text: text)
                    if case .success = result {
                        await gateway.refreshCloudTask(workItemId: workItemId)
                    }
                } else {
                    openDestinationDirectly(
                        item,
                        onOpenTask: onOpenTask,
                        onFollowupTask: onFollowupTask,
                        onDismissPanel: onDismissPanel,
                        onSelectCloudTask: onSelectCloudTask
                    )
                }
                return
            case .cloudDialogueWorkItem(let workItemId):
                guard gateway.cloudDialogueProgressByWorkItem[workItemId]?.outcome == nil else {
                    openDestinationDirectly(
                        item,
                        onOpenTask: onOpenTask,
                        onFollowupTask: onFollowupTask,
                        onDismissPanel: onDismissPanel,
                        onSelectCloudTask: onSelectCloudTask
                    )
                    return
                }
                let text = decision.followupInstruction ?? decision.title
                _ = await gateway.sendCloudWorkItemInput(workItemId: workItemId, text: text)
                return
            case .localSubAgent, .executionRecord:
                if item.destination != .none {
                    openDestinationDirectly(
                        item.applyingQuickDecision(decision),
                        onOpenTask: onOpenTask,
                        onFollowupTask: onFollowupTask,
                        onDismissPanel: onDismissPanel,
                        onSelectCloudTask: onSelectCloudTask
                    )
                    return
                }
            default:
                break
            }
        }
        if decision.kind == .adjustDirection {
            switch item.source {
            case .localSubAgent, .executionRecord, .cloudDialogueWorkItem:
                if item.destination != .none {
                    openDestinationDirectly(
                        item.applyingQuickDecision(decision),
                        onOpenTask: onOpenTask,
                        onFollowupTask: onFollowupTask,
                        onDismissPanel: onDismissPanel,
                        onSelectCloudTask: onSelectCloudTask
                    )
                    return
                }
            default:
                break
            }
        }
        let updated = item.applyingQuickDecision(decision)
        if let onFollowupTask {
            onDismissPanel?()
            onFollowupTask(updated)
        } else {
            openDestinationDirectly(
                updated,
                onOpenTask: onOpenTask,
                onFollowupTask: onFollowupTask,
                onDismissPanel: onDismissPanel,
                onSelectCloudTask: onSelectCloudTask
            )
        }
    }

    static func openDestinationDirectly(
        _ item: AmberUnifiedTaskItem,
        onOpenTask: ((AmberUnifiedTaskItem) -> Void)?,
        onFollowupTask: ((AmberUnifiedTaskItem) -> Void)?,
        onDismissPanel: (() -> Void)?,
        onSelectCloudTask: ((String) -> Void)? = nil
    ) {
        switch item.destination {
        case .cloudTaskDetail(let requestId):
            onSelectCloudTask?(requestId)
        case .subAgentConversation, .executionRecord, .wakeConversation, .cloudDialogueWorkItem, .gatewayBoard:
            onDismissPanel?()
            onOpenTask?(item)
        case .none:
            onDismissPanel?()
            if let onFollowupTask {
                onFollowupTask(item)
            } else {
                onOpenTask?(item)
            }
        }
    }
}

private struct AmberDuetTaskCenterEquatableBody: View, Equatable {
    let gateway: MacGatewayStore
    let subAgentStore: IOSSubAgentActivityStore
    let taskStore: IOSAdvancedTaskStore
    let wakeStore: IOSWakeTaskStore
    let hubStore: AmberHubStore
    let intentInboxStore: AmberIntentInboxStore
    let todoStore: PersonalTodoStore
    // Use an 8-byte Int instead of Bool so the struct stays padding-free between pointer fields;
    // uninitialized alignment padding breaks SwiftUI/AttributeGraph bitwise short-circuiting.
    let isEmbeddedInModalSheetFlag: Int
    let actions: AmberDuetTaskCenterActionBox

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.gateway === rhs.gateway
            && lhs.subAgentStore === rhs.subAgentStore
            && lhs.taskStore === rhs.taskStore
            && lhs.wakeStore === rhs.wakeStore
            && lhs.hubStore === rhs.hubStore
            && lhs.intentInboxStore === rhs.intentInboxStore
            && lhs.todoStore === rhs.todoStore
            && lhs.isEmbeddedInModalSheetFlag == rhs.isEmbeddedInModalSheetFlag
            && lhs.actions === rhs.actions
    }

    var body: some View {
        PersonalTasksInboxPanel(
            gateway: gateway,
            subAgentStore: subAgentStore,
            taskStore: taskStore,
            wakeStore: wakeStore,
            hubStore: hubStore,
            intentInboxStore: intentInboxStore,
            todoStore: todoStore,
            isEmbeddedInModalSheet: isEmbeddedInModalSheetFlag != 0,
            onOpenFullTaskBoard: { actions.onOpenFullTaskBoard() },
            onOpenTask: actions.onOpenTask,
            onFollowupTask: actions.onFollowupTask,
            onOpenConversation: actions.onOpenConversation,
            onDelegateSuggestion: actions.onDelegateSuggestion,
            onDismissPanel: actions.onDismissPanel,
            onHeaderDragChanged: actions.onHeaderDragChanged,
            onHeaderDragEnded: actions.onHeaderDragEnded
        )
    }
}

struct AmberDuetTaskCenterSheet: View {
    let gateway: MacGatewayStore
    var subAgentStore: IOSSubAgentActivityStore = .shared
    var taskStore: IOSAdvancedTaskStore = .shared
    var wakeStore: IOSWakeTaskStore = .shared
    var hubStore: AmberHubStore = .shared
    var todoStore: PersonalTodoStore = .shared
    var onOpenFullTaskBoard: () -> Void = {}
    var onOpenTask: ((AmberUnifiedTaskItem) -> Void)? = nil
    var onFollowupTask: ((AmberUnifiedTaskItem) -> Void)? = nil
    var onOpenConversation: ((String) -> Void)? = nil
    var onDelegateSuggestion: ((String) async -> String?)? = nil

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                AmberDuetTaskCenterCard(
                    gateway: gateway,
                    subAgentStore: subAgentStore,
                    taskStore: taskStore,
                    wakeStore: wakeStore,
                    hubStore: hubStore,
                    todoStore: todoStore,
                    isEmbeddedInModalSheet: true,
                    onOpenFullTaskBoard: onOpenFullTaskBoard,
                    onOpenTask: onOpenTask,
                    onFollowupTask: onFollowupTask,
                    onOpenConversation: onOpenConversation,
                    onDelegateSuggestion: onDelegateSuggestion,
                    onDismissPanel: { dismiss() }
                )
                .padding(.vertical, 12)
                .amberSmoothSheetScrollDismiss()
            }
            .background(AmberTheme.background.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
        }
    }
}

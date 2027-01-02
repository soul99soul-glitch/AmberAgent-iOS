import SwiftUI

enum DesktopInspectorTab: String, CaseIterable, Identifiable {
    case activity
    case files
    case persona
    case runtime

    func updatedForApprovals(previous: Set<String>, current: Set<String>) -> Self {
        current.isSubset(of: previous) ? self : .activity
    }

    var id: String { rawValue }

    var order: Int {
        switch self {
        case .activity: 0
        case .files: 1
        case .persona: 2
        case .runtime: 3
        }
    }

    var symbol: String {
        switch self {
        case .activity: "calendar.badge.clock"
        case .files: "tray.2"
        case .persona: "brain"
        case .runtime: "gauge.with.needle"
        }
    }

    var title: String {
        switch self {
        case .activity: "任务与动态"
        case .files: "产物与文件"
        case .persona: "记忆与人设"
        case .runtime: "上下文与运行"
        }
    }
}

enum DesktopInspectorTabMotion {
    static let slideDistance: CGFloat = 16
    static let pillAnimation: Animation = .spring(response: 0.28, dampingFraction: 0.82)
    static let contentAnimation: Animation = .spring(response: 0.28, dampingFraction: 0.86)
    static let reducedMotionAnimation: Animation = .easeOut(duration: 0.16)

    static func isForward(from previous: DesktopInspectorTab, to next: DesktopInspectorTab) -> Bool {
        next.order >= previous.order
    }

    static func insertionOffset(forward: Bool, reduceMotion: Bool) -> CGFloat {
        guard !reduceMotion else { return 0 }
        return forward ? slideDistance : -slideDistance
    }

    static func switchAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion ? reducedMotionAnimation : pillAnimation
    }

    static func contentSwitchAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion ? reducedMotionAnimation : contentAnimation
    }

    static func contentTransition(forward: Bool, reduceMotion: Bool) -> AnyTransition {
        let offset = insertionOffset(forward: forward, reduceMotion: reduceMotion)
        if offset == 0 {
            return .opacity
        }
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(x: offset)),
            removal: .opacity
        )
    }
}

/// Right-hand persona-first companion stage for wide windows (and popover on narrow windows).
/// Top: centered circular persona portrait, name, live online status, and quick persona/settings entry.
/// Bottom: 4 clean icon tabs keeping default chrome serene while every power control remains one click away.
struct DesktopInspector: View {
    @Bindable var workspace: DesktopWorkspace
    let onLocate: (UUID) -> Void
    let onOpenFiles: () -> Void
    let onOpenTasks: () -> Void
    var onFocusComposer: () -> Void = {}
    var onOpenPersona: () -> Void = {}
    var onOpenKnowledge: () -> Void = {}
    var onOpenScheduleBoard: () -> Void = {}
    var onOpenNotesWall: () -> Void = {}
    var onOpenSearchSettings: () -> Void = {}
    var onCreateSpecialistBot: () -> Void = {}
    var onOpenCollaborations: (UUID?) -> Void = { _ in }
    var avatarHandoffActive = false
    var activityRequest = 0
    var initialTab: DesktopInspectorTab? = nil

    private static let storedTabKey = "desktop.inspector.tab"

    private static func loadStoredTab() -> DesktopInspectorTab {
        let raw = UserDefaults.standard.string(forKey: storedTabKey) ?? ""
        return DesktopInspectorTab(rawValue: raw) ?? .activity
    }

    @State private var selectedTab: DesktopInspectorTab
    @State private var transitionForward = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        workspace: DesktopWorkspace,
        onLocate: @escaping (UUID) -> Void,
        onOpenFiles: @escaping () -> Void,
        onOpenTasks: @escaping () -> Void,
        onFocusComposer: @escaping () -> Void = {},
        onOpenPersona: @escaping () -> Void = {},
        onOpenKnowledge: @escaping () -> Void = {},
        onOpenScheduleBoard: @escaping () -> Void = {},
        onOpenNotesWall: @escaping () -> Void = {},
        onOpenSearchSettings: @escaping () -> Void = {},
        onCreateSpecialistBot: @escaping () -> Void = {},
        onOpenCollaborations: @escaping (UUID?) -> Void = { _ in },
        avatarHandoffActive: Bool = false,
        activityRequest: Int = 0,
        initialTab: DesktopInspectorTab? = nil
    ) {
        self.workspace = workspace
        self.onLocate = onLocate
        self.onOpenFiles = onOpenFiles
        self.onOpenTasks = onOpenTasks
        self.onFocusComposer = onFocusComposer
        self.onOpenPersona = onOpenPersona
        self.onOpenKnowledge = onOpenKnowledge
        self.onOpenScheduleBoard = onOpenScheduleBoard
        self.onOpenNotesWall = onOpenNotesWall
        self.onOpenSearchSettings = onOpenSearchSettings
        self.onCreateSpecialistBot = onCreateSpecialistBot
        self.onOpenCollaborations = onOpenCollaborations
        self.avatarHandoffActive = avatarHandoffActive
        self.activityRequest = activityRequest
        self.initialTab = initialTab
        _selectedTab = State(initialValue: initialTab ?? Self.loadStoredTab())
    }

    private func selectTab(_ next: DesktopInspectorTab) {
        guard next != selectedTab else { return }
        transitionForward = DesktopInspectorTabMotion.isForward(from: selectedTab, to: next)
        UserDefaults.standard.set(next.rawValue, forKey: Self.storedTabKey)
        withAnimation(DesktopInspectorTabMotion.switchAnimation(reduceMotion: reduceMotion)) {
            selectedTab = next
        }
    }

    private var contentTransition: AnyTransition {
        DesktopInspectorTabMotion.contentTransition(
            forward: transitionForward,
            reduceMotion: reduceMotion
        )
    }

    @ViewBuilder
    private func tabContent(for tab: DesktopInspectorTab) -> some View {
        switch tab {
        case .activity:
            DesktopInspectorActivityTab(
                workspace: workspace,
                onOpenTasks: onOpenTasks,
                onOpenScheduleBoard: onOpenScheduleBoard,
                onOpenNotesWall: onOpenNotesWall,
                onFocusComposer: onFocusComposer,
                onOpenCollaborations: onOpenCollaborations
            )
        case .files:
            DesktopInspectorShelfFilesTab(
                workspace: workspace,
                onLocate: onLocate,
                onOpenFiles: onOpenFiles
            )
        case .persona:
            DesktopInspectorPersonaMemoryTab(
                workspace: workspace,
                onOpenPersona: onOpenPersona,
                onOpenKnowledge: onOpenKnowledge,
                onOpenSearchSettings: onOpenSearchSettings,
                onCreateSpecialistBot: onCreateSpecialistBot
            )
        case .runtime:
            DesktopInspectorRuntimeTab(
                workspace: workspace,
                onOpenTasks: onOpenTasks
            )
        }
    }

    var body: some View {
        let pendingIDs = Set(workspace.agentTasks.records.compactMap { run in
            run.approval.map { DesktopCloudMacBridge.canonicalApprovalId(runID: run.id, toolCallId: $0.id) }
        })
        VStack(spacing: 0) {
            DesktopInspectorPersonaHeader(
                workspace: workspace,
                avatarHandoffActive: avatarHandoffActive,
                onOpenPersona: onOpenPersona,
                onOpenKnowledge: onOpenKnowledge
            )
            .padding(.top, 18)
            .padding(.horizontal, 16)
            .padding(.bottom, 14)

            let hasActivePendingDecision = workspace.continuousWorkItems().contains(where: \.isWaitingDecision)
            DesktopInspectorTabBar(
                selected: selectedTab,
                activityDot: workspace.notesWallUnreadCount > 0 || !pendingIDs.isEmpty || hasActivePendingDecision,
                onSelect: selectTab
            )
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
            .onChange(of: pendingIDs) { previous, current in
                selectTab(selectedTab.updatedForApprovals(previous: previous, current: current))
            }
            .onChange(of: activityRequest, initial: true) { _, value in
                if value > 0, !workspace.inspectorRuns.isEmpty { selectTab(.activity) }
            }

            Rectangle()
                .fill(DesktopTheme.hairline)
                .frame(height: 1)
                .padding(.horizontal, 16)

            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(spacing: 0) {
                        Color.clear
                            .frame(height: 0)
                            .id("inspector-scroll-top")

                        ZStack(alignment: .top) {
                            tabContent(for: selectedTab)
                                .id(selectedTab)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .transition(contentTransition)
                        }
                        .padding(.top, 14)
                        .padding(.trailing, 18)
                        .padding(.leading, 12)
                        .padding(.bottom, 24)
                        .animation(
                            DesktopInspectorTabMotion.contentSwitchAnimation(reduceMotion: reduceMotion),
                            value: selectedTab
                        )
                    }
                }
                .scrollIndicators(.automatic)
                .clipped()
                .onChange(of: selectedTab) { _, _ in
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        scrollProxy.scrollTo("inspector-scroll-top", anchor: .top)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(DesktopTheme.hairline)
                .frame(width: 1)
                .allowsHitTesting(false)
        }
    }
}

// MARK: - Top Persona Stage Header

private struct DesktopInspectorPersonaHeader: View {
    @Bindable var workspace: DesktopWorkspace
    let avatarHandoffActive: Bool
    let onOpenPersona: () -> Void
    let onOpenKnowledge: () -> Void
    @Environment(\.colorScheme) private var scheme

    private var activeBot: DesktopSpecialistBot? {
        workspace.activeSpecialistBot
    }

    private var personaName: String {
        if let activeBot { return activeBot.name }
        return workspace.agentSoul.isDefault ? workspace.settings.assistantDisplayName : workspace.agentSoul.displayName
    }

    private var personaTagline: String {
        if let activeBot {
            return activeBot.tagline.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return workspace.agentSoul.tagline.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var avatarState: (slot: DesktopAvatarSlot, waitsForInput: Bool, blocked: Bool, isWorking: Bool) {
        let conversationID = workspace.selectedID
        let active = conversationID.map { workspace.activeTasks(in: $0) } ?? []
        let activities = active.compactMap { workspace.avatarToolActivities[$0.token] }
        let waitsForInput = conversationID != nil && workspace.agentTasks.records.contains {
            $0.conversationID == conversationID && $0.approval != nil
        }
        let blocked = workspace.errorMessage != nil
        let generating = conversationID.map(workspace.isConversationGenerating) == true
        let calling = workspace.voiceCall.isActive
        let slot: DesktopAvatarSlot = if waitsForInput || blocked {
            .idle
        } else if avatarHandoffActive || activities.contains(.handoff) {
            .handoff
        } else if activities.contains(.searching) {
            .searching
        } else if generating || calling {
            .working
        } else {
            .idle
        }
        return (slot, waitsForInput, blocked, generating || calling)
    }

    private var statusDescriptor: (text: String, tone: Color, pulsing: Bool) {
        let state = avatarState
        if state.blocked {
            return ("需要留意", DesktopTheme.danger, false)
        }
        if state.waitsForInput {
            return ("等待你确认", DesktopTheme.accent, true)
        }
        if workspace.voiceCall.isActive {
            return ("语音通话中", DesktopTheme.accent, true)
        }
        if state.slot == .searching {
            return ("正在检索资料", DesktopTheme.accent, true)
        }
        if state.slot == .handoff {
            return ("正在跨端接力", DesktopTheme.accent, true)
        }
        if state.isWorking {
            return ("正在思考", DesktopTheme.accent, true)
        }
        if let cloud = workspace.cloudSelf, cloud.connection != nil {
            if cloud.isReachable == true {
                return ("在线 · 云端已连", DesktopTheme.success, false)
            }
            if cloud.isReachable == false {
                return ("本地在线 · 云端离线", DesktopTheme.inkTertiary, false)
            }
            return ("在线 · 正在连接云端", DesktopTheme.success, false)
        }
        if activeBot != nil {
            return ("专职待命", DesktopTheme.success, false)
        }
        return ("在线 · 本地待命", DesktopTheme.success, false)
    }

    var body: some View {
        let status = statusDescriptor
        let state = avatarState
        VStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                if let activeBot {
                    Button(action: onOpenPersona) {
                        DesktopBotAvatar(bot: activeBot, size: 76)
                            .shadow(color: .black.opacity(scheme == .dark ? 0.25 : 0.05), radius: 10, y: 4)
                    }
                    .buttonStyle(.plain)
                    .help("编辑专职 Bot 职责")
                } else {
                    DesktopPersonaStageAvatar(
                        rawSlot: state.slot,
                        isExplicitHandoff: avatarHandoffActive,
                        waitsForInput: state.waitsForInput,
                        blocked: state.blocked,
                        size: 76,
                        onTap: onOpenPersona
                    )
                }

                Circle()
                    .fill(status.tone)
                    .frame(width: 12, height: 12)
                    .overlay(Circle().strokeBorder(DesktopTheme.paper, lineWidth: 2))
                    .offset(x: -2, y: -2)
                    .accessibilityHidden(true)
            }

            VStack(spacing: 4) {
                Text(personaName)
                    .font(DesktopTheme.serif(size: 19, weight: .semibold))
                    .foregroundStyle(DesktopTheme.ink)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    if status.pulsing {
                        DesktopPulse()
                    } else {
                        Circle()
                            .fill(status.tone)
                            .frame(width: 6, height: 6)
                    }
                    Text(status.text)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }

                if !personaTagline.isEmpty {
                    Text(personaTagline)
                        .font(.system(size: 11.5))
                        .foregroundStyle(DesktopTheme.inkTertiary.opacity(0.9))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.top, 2)
                }
            }

            HStack(spacing: 6) {
                Button(action: onOpenPersona) {
                    HStack(spacing: 4) {
                        Image(systemName: activeBot == nil ? "person.crop.circle" : "pencil")
                            .font(.system(size: 11))
                        Text(activeBot == nil ? "编辑人设" : "编辑职责")
                    }
                }
                .buttonStyle(.desktopActionPill)
                .help(activeBot == nil ? "编辑形象人设与动态头像" : "编辑当前专职 Bot")

                Button(action: onOpenKnowledge) {
                    HStack(spacing: 4) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 11))
                        Text("个性化")
                    }
                }
                .buttonStyle(.desktopActionPill)
                .help("管理核心记忆、人设规则与技能")
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Large circular companion portrait for the Persona stage; plays user-imported dynamic avatars with
/// window visibility gating, and falls back cleanly to a warm circular Amber portrait when none are imported.
private struct DesktopPersonaStageAvatar: View {
    let rawSlot: DesktopAvatarSlot
    let isExplicitHandoff: Bool
    let waitsForInput: Bool
    let blocked: Bool
    let size: CGFloat
    let onTap: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var stabilizer = DesktopAvatarStateStabilizer(
        initialSlot: .idle,
        now: ProcessInfo.processInfo.systemUptime
    )

    private struct Signal: Equatable {
        let slot: DesktopAvatarSlot
        let isExplicitHandoff: Bool
        let immediateIdle: Bool
    }

    var body: some View {
        let store = DesktopAvatarStore.shared
        let slot = (waitsForInput || blocked) ? .idle : stabilizer.displayedSlot
        let signal = Signal(
            slot: rawSlot,
            isExplicitHandoff: isExplicitHandoff,
            immediateIdle: waitsForInput || blocked
        )
        let ringColor: Color = blocked
            ? DesktopTheme.danger.opacity(0.8)
            : (waitsForInput ? DesktopTheme.accent.opacity(0.8) : DesktopTheme.honeyEdge)

        Button(action: onTap) {
            ZStack {
                if let asset = store.asset(for: slot) ?? ((waitsForInput || blocked) ? store.asset(for: .working) : nil) {
                    DesktopDynamicAvatarView(asset: asset, slot: slot, size: size, freeze: waitsForInput || blocked)
                        .clipShape(Circle())
                } else {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [DesktopTheme.card, DesktopTheme.paperDeep],
                                center: .topLeading,
                                startRadius: 4,
                                endRadius: size * 0.8
                            )
                        )
                        .frame(width: size, height: size)
                    DesktopAmberMark(size: size * 0.56, taps: .constant(0))
                }
            }
            .frame(width: size, height: size)
            .overlay(Circle().strokeBorder(ringColor, lineWidth: 1.25))
            .shadow(color: .black.opacity(scheme == .dark ? 0.28 : 0.06), radius: 10, y: 4)
        }
        .buttonStyle(.plain)
        .help("点击编辑形象人设与动态头像")
        .accessibilityLabel("形象人设头像")
        .accessibilityValue(blocked ? "需要留意" : waitsForInput ? "等待确认" : slot.title)
        .onChange(of: signal, initial: true) { _, next in
            stabilizer.update(
                raw: next.slot,
                isExplicitHandoff: next.isExplicitHandoff,
                immediateIdle: next.immediateIdle,
                now: ProcessInfo.processInfo.systemUptime
            )
        }
        .task(id: stabilizer.pending) {
            guard let pending = stabilizer.pending else { return }
            let remaining = pending.deadline - ProcessInfo.processInfo.systemUptime
            if remaining > 0 {
                try? await Task.sleep(for: .seconds(remaining))
            }
            guard !Task.isCancelled else { return }
            stabilizer.tick(now: ProcessInfo.processInfo.systemUptime)
        }
    }
}

// MARK: - 4-Icon Segmented Tab Bar

private struct DesktopInspectorTabBar: View {
    let selected: DesktopInspectorTab
    let activityDot: Bool
    let onSelect: (DesktopInspectorTab) -> Void
    @State private var hoveredTab: DesktopInspectorTab?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let slotSpacing: CGFloat = 3

    var body: some View {
        HStack(spacing: slotSpacing) {
            ForEach(DesktopInspectorTab.allCases) { tab in
                let isSelected = selected == tab
                let isHovered = hoveredTab == tab
                let showDot = tab == .activity && activityDot && !isSelected
                Button {
                    onSelect(tab)
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: tab.symbol)
                            .font(.system(size: 13.5, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(
                                isSelected
                                    ? DesktopTheme.accentInk
                                    : (isHovered ? DesktopTheme.ink : DesktopTheme.inkTertiary)
                            )
                            .animation(.easeOut(duration: 0.16), value: isSelected)
                            .animation(.easeOut(duration: 0.14), value: isHovered)
                            .frame(maxWidth: .infinity, minHeight: 30)
                        if showDot {
                            Circle()
                                .fill(DesktopTheme.accent)
                                .frame(width: 5, height: 5)
                                .padding(.top, 5)
                                .padding(.trailing, 8)
                                .transition(.opacity)
                                .accessibilityHidden(true)
                        }
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous))
                }
                .buttonStyle(.plain)
                .onHover { hoveredTab = $0 ? tab : (hoveredTab == tab ? nil : hoveredTab) }
                .help(tab.title)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("inspector-tab-\(tab.rawValue)")
            }
        }
        .background {
            GeometryReader { proxy in
                let tabs = DesktopInspectorTab.allCases
                let count = CGFloat(tabs.count)
                let slotWidth = max(0, (proxy.size.width - slotSpacing * (count - 1)) / count)
                let activeOffset = CGFloat(selected.order) * (slotWidth + slotSpacing)

                ZStack(alignment: .leading) {
                    HStack(spacing: slotSpacing) {
                        ForEach(tabs) { tab in
                            let isSelected = selected == tab
                            let isHovered = hoveredTab == tab
                            ZStack {
                                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                                    .fill(isHovered && !isSelected ? DesktopTheme.hover.opacity(0.65) : .clear)
                                    .animation(.easeOut(duration: 0.14), value: isHovered)

                                if reduceMotion && isSelected {
                                    selectionCapsule
                                        .transition(.opacity)
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }

                    if !reduceMotion {
                        selectionCapsule
                            .frame(width: slotWidth, height: proxy.size.height)
                            .offset(x: activeOffset)
                            .animation(DesktopInspectorTabMotion.pillAnimation, value: selected)
                    }
                }
            }
            .allowsHitTesting(false)
        }
        .padding(3)
        .background(DesktopTheme.paperDeep.opacity(0.85), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(DesktopTheme.hairline, lineWidth: 0.75)
        )
    }

    private var selectionCapsule: some View {
        RoundedRectangle(cornerRadius: 8.5, style: .continuous)
            .fill(DesktopTheme.card)
            .overlay(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 0.75)
            )
            .shadow(
                color: .black.opacity(scheme == .dark ? 0.22 : 0.05),
                radius: 4,
                y: 1
            )
    }
}

// MARK: - Tab 1: Scheduled Tasks & Autonomous Activity Timeline

struct DesktopInspectorActivityTab: View {
    @Bindable var workspace: DesktopWorkspace
    let onOpenTasks: () -> Void
    let onOpenScheduleBoard: () -> Void
    let onOpenNotesWall: () -> Void
    let onFocusComposer: () -> Void
    var onOpenCollaborations: (UUID?) -> Void = { _ in }
    @Environment(\.colorScheme) private var scheme

    private struct TimelineEntry: Identifiable {
        enum Kind {
            case toolTask(DesktopAgentStatus)
            case note(source: DesktopAgentNoteSourceKind, unread: Bool)
        }

        let id: String
        let date: Date
        let title: String
        let detail: String
        let kind: Kind
        let action: () -> Void
    }

    @State private var creatingSchedule = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var openedLetter: DesktopExternalLetter?

    private var timelineGroups: [(title: String, items: [TimelineEntry])] {
        var entries: [TimelineEntry] = []

        var scheduledRuns = Set<UUID>()
        for schedule in workspace.scheduler?.tasks ?? [] {
            guard let run = schedule.lastRun, let date = run.finishedAt,
                  run.status == .completed || run.status == .failed else { continue }
            if let id = run.agentRunID { scheduledRuns.insert(id) }
            let status: DesktopAgentStatus = run.status == .completed ? .completed : .failed
            entries.append(TimelineEntry(id: "schedule:\(run.id)", date: date, title: schedule.name,
                detail: "定时任务 · " + Self.taskStatusLabel(status), kind: .toolTask(status), action: onOpenScheduleBoard))
        }
        for task in workspace.agentTasks.records.lazy.filter(DesktopActivityModule.includes).prefix(16) {
            if scheduledRuns.contains(task.id) { continue }
            let detail = "\(Self.taskStatusLabel(task.status)) · \(task.transactions.count) 次调用"
            entries.append(
                TimelineEntry(
                    id: "task:\(task.id.uuidString)",
                    date: task.updatedAt,
                    title: task.title.isEmpty ? "工具执行任务" : task.title,
                    detail: detail,
                    kind: .toolTask(task.status),
                    action: {
                        if workspace.executionRecordIDs.contains(task.conversationID) {
                            workspace.openConversationRecord(task.conversationID)
                        } else { onOpenTasks() }
                    }
                )
            )
        }

        let notesProjection = workspace.notesWallProjection()
        let wallEntries = (notesProjection.focusNote.map { [$0] } ?? []) + notesProjection.gridNotes
        for note in wallEntries.prefix(12) {
            let date = note.createdAtMs > 0
                ? Date(timeIntervalSince1970: Double(note.createdAtMs) / 1_000.0)
                : Date.distantPast
            let cleanBody = DesktopNoteMarkdownPreview.stripSyntax(
                note.body.replacingOccurrences(of: "\r\n", with: "\n")
                    .split(separator: "\n", maxSplits: 1)
                    .first
                    .map(String.init) ?? ""
            )
            let sourceTag = Self.noteSourceLabel(note.sourceKind)
            let detail = cleanBody.isEmpty ? sourceTag : "\(sourceTag) · \(cleanBody)"
            entries.append(
                TimelineEntry(
                    id: "note:\(note.id)",
                    date: date,
                    title: note.title.isEmpty ? "自主动态" : note.title,
                    detail: detail,
                    kind: .note(source: note.sourceKind, unread: !note.read),
                    action: onOpenNotesWall
                )
            )
        }

        // Interval comparison avoids Xcode 27 `Date.>` trap.
        entries.sort { $0.date.timeIntervalSince($1.date) > 0 }
        let limited = Array(entries.prefix(18))
        let calendar = Calendar.current
        let today = limited.filter { calendar.isDateInToday($0.date) }
        let yesterday = limited.filter { calendar.isDateInYesterday($0.date) }
        let earlier = limited.filter { !calendar.isDateInToday($0.date) && !calendar.isDateInYesterday($0.date) }
        return [("今天", today), ("昨天", yesterday), ("更早", earlier)].filter { !$0.items.isEmpty }
    }

    var body: some View {
        let todos = workspace.personalTodos.list().filter { !$0.isDoneBucket && $0.kind == .todo }
        let schedules = workspace.scheduler?.tasks ?? []
        let groups = timelineGroups
        let executions = workspace.executionRecordIDs.subtracting(workspace.externalConversationIDs)
        let records = workspace.summaries.filter { executions.contains($0.id) }
        let letters = workspace.externalLetters + workspace.archivedExternalLetters
        let modules = DesktopActivityModule.ranked(
            todos: todos.map { Date(timeIntervalSince1970: Double($0.updatedAtMs) / 1000) }.max(),
            schedules: schedules.map { $0.lastRun?.finishedAt ?? $0.lastRun?.startedAt ?? $0.createdAt }.max(),
            activity: groups.first?.items.first?.date)
        VStack(alignment: .leading, spacing: 14) {
            if let error = workspace.scheduler?.taskWatches?.errorMessage ?? workspace.workDecisions.errorMessage ?? workspace.agentTasks.errorMessage {
                Text(error).foregroundStyle(DesktopTheme.danger).font(.callout)
            }
            DesktopInspectorContinuousWorkSection(
                workspace: workspace,
                focus: onFocusComposer,
                onOpenCollaborations: onOpenCollaborations
            )
            if !records.isEmpty || !letters.isEmpty {
                DesktopInspectorCard(title: "委派与来信", glyph: .botPlane, tone: .jade, badge: nil) {
                    DisclosureGroup("执行记录 · \(records.count + letters.count)") {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(records) { record in
                                Button { workspace.recordPreview = record } label: {
                                    Label(record.title, systemImage: "desktopcomputer")
                                }
                            }
                            ForEach(letters) { letter in
                                Button { openedLetter = letter } label: {
                                    Label(letter.sender + " · " + letter.text, systemImage: "envelope")
                                }
                            }
                        }.lineLimit(2).buttonStyle(.plain).padding(.top, 8)
                    }
                }
                .sheet(item: $openedLetter) { letter in
                    VStack(spacing: 12) {
                        HStack {
                            Text("外部来信").font(.headline)
                            Spacer()
                            Button("完成") { openedLetter = nil }.keyboardShortcut(.cancelAction)
                        }
                        ScrollView {
                            if let current = (workspace.externalLetters + workspace.archivedExternalLetters)
                                .first(where: { $0.id == letter.id }) {
                                DesktopExternalLetterDetail(workspace: workspace, letter: current)
                            } else { Text("来信已移除") }
                        }
                    }.padding().frame(width: 490, height: 400)
                }
            }
            ForEach(modules, id: \.self) { module in
                switch module {
                case .todos:
                    DesktopInspectorCard(title: "待办", glyph: .pinTack, tone: .terracotta, badge: "\(todos.count)") {
                        ForEach(todos) { todo in todoRow(todo) }
                    }
                case .schedules:
                    DesktopInspectorCard(title: "定时任务", glyph: .clockOrbit, tone: .amber, badge: scheduledTasksBadge) {
                        scheduledTasksContent
                    }
                case .activity:
                    DesktopInspectorCard(title: "自主动态与跟进", glyph: .botPlane, tone: .jade,
                        badge: workspace.notesWallUnreadCount > 0 ? "\(workspace.notesWallUnreadCount) 未读" : nil,
                        trailingActionTitle: "动态墙", trailingAction: onOpenNotesWall) {
                        autonomousTimelineContent(groups)
                    }
                }
            }
            // Live Plugin Agenda Islands (e.g. 今日飞书日程)
            ForEach(workspace.plugins.inspectorSnapshots) { snapshot in
                DesktopInspectorCard(
                    title: snapshot.title,
                    glyph: .calendar,
                    tone: .terracotta,
                    badge: snapshot.statusBadge
                ) {
                    DesktopInspectorPluginCardContent(
                        workspace: workspace,
                        snapshot: snapshot,
                        onFocusComposer: onFocusComposer
                    )
                }
            }

            // Custom WebView Inspector / Right Sidebar Views (amber.plugin.v3)
            ForEach(workspace.plugins.activeCustomViews.filter { $0.slot == .inspector || $0.slot == .rightSidebar }) { customView in
                DesktopInspectorCard(
                    title: customView.title,
                    glyph: .calendar,
                    tone: .amber,
                    badge: customView.pluginName
                ) {
                    DesktopPluginWebView(
                        store: workspace.plugins,
                        pluginID: customView.pluginID,
                        viewID: customView.viewID,
                        entryPath: customView.entryPath,
                        reloadRevision: workspace.plugins.pluginReloadRevisions[customView.pluginID] ?? 0,
                        isDark: scheme == .dark
                    )
                    .frame(height: max(180, customView.height ?? 240))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }

            HStack(spacing: 7) {
                if workspace.scheduler != nil && workspace.plugins.isCoreEnabled(.taskBoard) {
                    Button("+ 新建定时") { creatingSchedule = true }
                    Text("·")
                    Button("看板 ↗", action: onOpenScheduleBoard)
                    Text("·")
                }
                Button("动态墙 ↗", action: onOpenNotesWall)
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(DesktopTheme.inkSecondary)
            .frame(maxWidth: .infinity)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: modules)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: workspace.continuousWorkItems().map(\.id))
        .sheet(isPresented: $creatingSchedule) {
            if let scheduler = workspace.scheduler {
                DesktopScheduledTasksView(workspace: workspace, scheduler: scheduler,
                    initialSelection: DesktopScheduledTasksView.newTaskMarker)
            }
        }
    }

    private func todoRow(_ item: DesktopPersonalTodoItem) -> some View {
        HStack(spacing: 8) {
            Button {
                do { try workspace.personalTodos.setCompleted(id: item.id, completed: true) }
                catch { workspace.errorMessage = error.localizedDescription }
            } label: { Image(systemName: "checkmark.circle") }
                .accessibilityLabel("完成「\(item.title)」")
            Text(item.title).font(.system(size: 12.5, weight: .medium)).lineLimit(2)
            Spacer(minLength: 0)
            Button("开始处理") { Task { await workspace.startInspectorTodo(item); onFocusComposer() } }
                .foregroundStyle(DesktopTheme.accent)
            Button {
                do { try workspace.personalTodos.delete(id: item.id) }
                catch { workspace.errorMessage = error.localizedDescription }
            } label: { Image(systemName: "xmark") }
                .accessibilityLabel("取消待办「\(item.title)」")
        }
        .font(.system(size: 11.5))
        .buttonStyle(.plain)
    }

    private var scheduledTasksBadge: String? {
        guard let scheduler = workspace.scheduler, !scheduler.tasks.isEmpty else { return nil }
        let enabled = scheduler.enabledCount
        return enabled > 0 ? "\(enabled) 启用" : "\(scheduler.tasks.count)"
    }

    @ViewBuilder
    private var scheduledTasksContent: some View {
        if let scheduler = workspace.scheduler {
            let ordered = scheduler.tasks.sorted { lhs, rhs in
                let lActive = scheduler.running.contains(lhs.id) || lhs.enabled
                let rActive = scheduler.running.contains(rhs.id) || rhs.enabled
                if lActive != rActive { return lActive }
                let lNext = lhs.nextRunAt?.timeIntervalSinceReferenceDate ?? .greatestFiniteMagnitude
                let rNext = rhs.nextRunAt?.timeIntervalSinceReferenceDate ?? .greatestFiniteMagnitude
                if lNext != rNext { return lNext < rNext }
                return lhs.createdAt.timeIntervalSince(rhs.createdAt) < 0
            }
            VStack(alignment: .leading, spacing: 10) {
                ForEach(ordered.prefix(5)) { task in
                    scheduledTaskRow(task, scheduler: scheduler)
                }
                if scheduler.tasks.count > 5 {
                    Button("查看全部 \(scheduler.tasks.count) 个任务…", action: onOpenScheduleBoard)
                        .buttonStyle(.desktopActionPill)
                        .padding(.top, 2)
                }
            }
        }
    }

    private func scheduledTaskRow(_ task: DesktopScheduledTask, scheduler: DesktopScheduler) -> some View {
        let isRunning = scheduler.running.contains(task.id)
        let ruleText = DesktopScheduleText.rule(task)
        let subtitle: String = if isRunning {
            "正在运行…"
        } else if task.enabled, let next = task.nextRunAt {
            "\(ruleText) · 下次 \(DesktopScheduleText.clock(next))"
        } else if !task.enabled {
            "\(ruleText) · 已暂停"
        } else {
            ruleText
        }
        return HStack(alignment: .center, spacing: 8) {
            if isRunning {
                DesktopPulse()
            } else {
                Circle()
                    .fill(task.enabled ? DesktopTheme.success : DesktopTheme.inkTertiary.opacity(0.45))
                    .frame(width: 6, height: 6)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(task.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(task.enabled ? DesktopTheme.ink : DesktopTheme.inkTertiary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button {
                _ = scheduler.runNow(task.id)
            } label: {
                Image(systemName: "play.fill")
                    .font(.system(size: 9.5))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(DesktopQuietButtonStyle())
            .disabled(isRunning)
            .help("立即运行一次")
            .accessibilityLabel("立即运行 \(task.name)")

            Button {
                Task { await scheduler.setEnabled(task.id, !task.enabled) }
            } label: {
                DesktopSwitch(isOn: task.enabled)
            }
            .buttonStyle(.plain)
            .help(task.enabled ? "暂停定时任务" : "启用定时任务")
            .accessibilityLabel(task.enabled ? "暂停 \(task.name)" : "启用 \(task.name)")
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func autonomousTimelineContent(_ groups: [(title: String, items: [TimelineEntry])]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(groups, id: \.title) { group in
                VStack(alignment: .leading, spacing: 6) {
                    Text(group.title)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .padding(.leading, 2)
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(group.items) { entry in
                            timelineRow(entry)
                        }
                    }
                }
            }
        }
    }

    private func timelineRow(_ entry: TimelineEntry) -> some View {
        Button(action: entry.action) {
            HStack(alignment: .top, spacing: 9) {
                timelineIndicator(for: entry.kind)
                    .padding(.top, 5)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(entry.title)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(DesktopTheme.ink)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if entry.date.timeIntervalSince1970 > 0 {
                            Text(Self.shortClock(entry.date))
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundStyle(DesktopTheme.inkTertiary)
                        }
                    }
                    Text(entry.detail)
                        .font(.system(size: 11))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(DesktopQuietButtonStyle())
    }

    @ViewBuilder
    private func timelineIndicator(for kind: TimelineEntry.Kind) -> some View {
        switch kind {
        case .toolTask(let status):
            Circle()
                .fill(status == .completed ? DesktopTheme.success : (status == .failed ? DesktopTheme.danger : DesktopTheme.inkTertiary.opacity(0.6)))
                .frame(width: 6, height: 6)
        case .note(_, let unread):
            Circle()
                .fill(unread ? DesktopTheme.accent : DesktopTheme.honeyEdge)
                .frame(width: 6, height: 6)
        }
    }

    private static func taskStatusLabel(_ status: DesktopAgentStatus) -> String {
        switch status {
        case .running: "运行中"
        case .waiting: "等待确认"
        case .completed: "已完成"
        case .failed: "未完成"
        case .cancelled: "已取消"
        case .interrupted: "已中断"
        case .outcomeUnknown: "需核对"
        }
    }

    private static func noteSourceLabel(_ source: DesktopAgentNoteSourceKind) -> String {
        switch source {
        case .cron: "定时巡检"
        case .heartbeat: "自主心跳"
        case .cloudProactive: "主动发现"
        case .botNote: "便签"
        }
    }

    private static func shortClock(_ date: Date) -> String {
        let cal = Calendar.current
        let hour = cal.component(.hour, from: date)
        let minute = cal.component(.minute, from: date)
        return "\(hour):\(String(format: "%02d", minute))"
    }
}

// MARK: - Tab 2: Artifact Shelf & Session Files

private struct DesktopInspectorShelfFilesTab: View {
    @Bindable var workspace: DesktopWorkspace
    let onLocate: (UUID) -> Void
    let onOpenFiles: () -> Void

    private var shelfCount: Int? {
        guard let owner = workspace.selectedID, workspace.hasSelectedConversation else { return nil }
        let count = workspace.artifactShelf.pins(for: owner).count
        return count == 0 ? nil : count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            DesktopInspectorCard(
                title: "产物架",
                glyph: .pinTack,
                tone: .amber,
                badge: shelfCount.map(String.init)
            ) {
                DesktopArtifactShelfView(workspace: workspace, embedded: true, onLocate: onLocate)
            }

            DesktopInspectorCard(
                title: "会话文件",
                glyph: .folderArchive,
                tone: .terracotta,
                badge: workspace.selectedFiles.isEmpty ? nil : "\(workspace.selectedFiles.count)",
                trailingActionTitle: "管理",
                trailingAction: onOpenFiles
            ) {
                filesContent
            }
        }
    }

    @ViewBuilder
    private var filesContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let error = workspace.fileErrorMessage {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.accent)
                    .fixedSize(horizontal: false, vertical: true)
                Button("打开会话文件…", action: onOpenFiles)
                    .buttonStyle(.desktopActionPill)
            } else if workspace.isLoadingFiles {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text("正在读取文件…")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
            } else if workspace.selectedFiles.isEmpty {
                HStack(spacing: 8) {
                    Text("尚无工具写入或导入文件")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                    Spacer(minLength: 4)
                    Button("管理文件…", action: onOpenFiles)
                        .buttonStyle(.desktopActionPill)
                }
            } else {
                ForEach(workspace.selectedFiles.prefix(10)) { file in
                    Button(action: onOpenFiles) {
                        HStack(spacing: 8) {
                            Image(systemName: "doc.text")
                                .font(.system(size: 11))
                                .foregroundStyle(DesktopTheme.accent)
                            Text(file.id)
                                .font(.system(size: 12))
                                .foregroundStyle(DesktopTheme.inkSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text(ByteCountFormatter.string(fromByteCount: Int64(file.byteCount), countStyle: .file))
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(DesktopTheme.inkTertiary)
                        }
                        .padding(.horizontal, 6)
                        .frame(height: 26)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(DesktopQuietButtonStyle())
                }
                Button("打开会话文件…", action: onOpenFiles)
                    .buttonStyle(.desktopActionPill)
                    .padding(.top, 2)
            }
        }
    }
}

// MARK: - Tab 3: Memory, Persona & Personalization

private struct DesktopInspectorPersonaMemoryTab: View {
    @Bindable var workspace: DesktopWorkspace
    let onOpenPersona: () -> Void
    let onOpenKnowledge: () -> Void
    let onOpenSearchSettings: () -> Void
    let onCreateSpecialistBot: () -> Void

    private var activeMemories: [DesktopMemoryRecord] {
        workspace.knowledge.memories
            .filter { !$0.archived && !$0.deleted && $0.agentId == (workspace.activeSpecialistBot.map { "bot:" + $0.id } ?? "global") }
            .sorted { lhs, rhs in
                if lhs.pinned != rhs.pinned { return lhs.pinned }
                let lCore = lhs.scope == .core
                let rCore = rhs.scope == .core
                if lCore != rCore { return lCore }
                return lhs.updatedAt > rhs.updatedAt
            }
    }

    private var soulSummary: String {
        let lines = workspace.agentSoul.soulMarkdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n")
            .map { DesktopNoteMarkdownPreview.stripSyntax(String($0)) }
            .filter { !$0.isEmpty }
        if lines.isEmpty {
            return "当前使用 Amber 默认形象人设，可随时定义角色口吻、称呼与动态头像。"
        }
        return lines.prefix(2).joined(separator: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Persona & Rules Card
            DesktopInspectorCard(
                title: "人设与规则",
                glyph: .editorialPen,
                tone: .amber,
                badge: workspace.agentSoul.isDefault ? "默认" : "已自定义",
                trailingActionTitle: "编辑",
                trailingAction: onOpenPersona
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    if !workspace.agentSoul.userAddressing.isEmpty {
                        HStack(spacing: 6) {
                            Text("称呼你")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(DesktopTheme.inkTertiary)
                            Text(workspace.agentSoul.userAddressing)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(DesktopTheme.accentInk)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(DesktopTheme.honeySoft, in: Capsule())
                        }
                    }
                    Text(soulSummary)
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    if let rules = workspace.cloudSelf?.rules, !rules.isEmpty {
                        Text("已同步 \(rules.count) 条云端行为规则")
                            .font(.system(size: 11))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }
                    HStack(spacing: 6) {
                        Button("编辑形象人设", action: onOpenPersona)
                            .buttonStyle(.desktopActionPill)
                        Button("新建专职 Bot", action: onCreateSpecialistBot)
                            .buttonStyle(.desktopActionPill)
                    }
                    .padding(.top, 2)
                }
            }

            // Core Memories Card
            DesktopInspectorCard(
                title: "核心记忆",
                glyph: .ideaBulb,
                tone: .terracotta,
                badge: activeMemories.isEmpty ? nil : "\(activeMemories.count)",
                trailingActionTitle: "全部",
                trailingAction: onOpenKnowledge
            ) {
                if activeMemories.isEmpty {
                    HStack(spacing: 8) {
                        Text("尚无记录的个人记忆")
                            .font(.system(size: 12))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                        Spacer(minLength: 4)
                        Button("去管理…", action: onOpenKnowledge)
                            .buttonStyle(.desktopActionPill)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(activeMemories.prefix(5)) { record in
                            HStack(alignment: .top, spacing: 7) {
                                Text(record.scope == .core ? "核心" : record.kind.title)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(record.scope == .core ? DesktopTheme.accentInk : DesktopTheme.inkTertiary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        record.scope == .core ? DesktopTheme.honeySoft : DesktopTheme.paperDeep,
                                        in: Capsule()
                                    )
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(record.content)
                                        .font(.system(size: 12))
                                        .foregroundStyle(DesktopTheme.inkSecondary)
                                        .lineLimit(2)
                                        .fixedSize(horizontal: false, vertical: true)
                                    if let source = workspace.knowledge.sourceLabel(record) {
                                        Text("· \(source)")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(DesktopTheme.inkTertiary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Button("管理记忆与偏好…", action: onOpenKnowledge)
                            .buttonStyle(.desktopActionPill)
                            .padding(.top, 2)
                    }
                }
            }

            // Skills Card
            let allSkills = workspace.knowledge.allSkills
            let enabledSkillCount = allSkills.filter(\.enabled).count
            DesktopInspectorCard(
                title: "技能",
                glyph: .docLens,
                tone: .jade,
                badge: allSkills.isEmpty ? nil : "\(enabledSkillCount)/\(allSkills.count)",
                trailingActionTitle: "管理",
                trailingAction: onOpenKnowledge
            ) {
                if allSkills.isEmpty {
                    Text("暂未导入技能，可在知识与偏好中导入 SKILL.md。")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(allSkills.prefix(6)) { skill in
                            HStack(alignment: .center, spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(skill.name)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(DesktopTheme.ink)
                                        .lineLimit(1)
                                    if !skill.description.isEmpty {
                                        Text(skill.description)
                                            .font(.system(size: 11))
                                            .foregroundStyle(DesktopTheme.inkTertiary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 4)
                                Button {
                                    try? workspace.knowledge.setSkillEnabled(skill.name, enabled: !skill.enabled)
                                } label: {
                                    DesktopSwitch(isOn: skill.enabled)
                                }
                                .buttonStyle(.plain)
                                .help(skill.enabled ? "停用技能 \(skill.name)" : "启用技能 \(skill.name)")
                            }
                        }
                    }
                }
            }

            // Personalization Quick Preferences Card
            DesktopInspectorCard(
                title: "个性化偏好",
                glyph: .meridianGlobe,
                tone: .ocean,
                badge: nil
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    preferenceSwitchRow(
                        title: "隐藏对话中的工具细节",
                        isOn: workspace.settings.hidesToolCalls,
                        toggle: { workspace.settings.hidesToolCalls.toggle() }
                    )
                    preferenceSwitchRow(
                        title: "生成时自动跟随滚动",
                        isOn: workspace.settings.automaticallyFollowGeneration,
                        toggle: { workspace.settings.automaticallyFollowGeneration.toggle() }
                    )
                    HStack(spacing: 6) {
                        Button("联网搜索", action: onOpenSearchSettings)
                            .buttonStyle(.desktopActionPill)
                        SettingsLink {
                            Text("完整设置…")
                        }
                        .buttonStyle(.desktopActionPill)
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

    private func preferenceSwitchRow(title: String, isOn: Bool, toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                Spacer(minLength: 4)
                DesktopSwitch(isOn: isOn)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Tab 4: Context Budget & Runtime Telemetry (Full Amber Power Controls)

private struct DesktopInspectorRuntimeTab: View {
    @Bindable var workspace: DesktopWorkspace
    let onOpenTasks: () -> Void
    @State private var context: DesktopWorkspace.ContextPresentation?

    private var contextBadge: String? {
        guard workspace.hasSelectedConversation else { return nil }
        let tokens = (context?.owner == workspace.selectedID ? context?.historyTokens ?? 0 : 0) + workspace.contextInputTokens
        return tokens >= 1_000 ? String(format: "%.1fk", Double(tokens) / 1_000) : "\(tokens)"
    }

    private var ownerTasks: [DesktopAgentTask] {
        workspace.agentTasks.records.filter { $0.conversationID == workspace.selectedID }
    }

    private var pendingApprovals: Int {
        ownerTasks.filter { $0.approval != nil }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            DesktopInspectorCard(
                title: "上下文预算",
                glyph: .contextStack,
                tone: .amber,
                badge: contextBadge.map { "约 \($0) tok" }
            ) {
                DesktopConversationInsightsView(workspace: workspace, embedded: true)
            }

            DesktopInspectorCard(
                title: "工具与子代理运行时",
                glyph: .terminalTask,
                tone: .jade,
                badge: pendingApprovals > 0 ? "\(pendingApprovals) 待批准" : (ownerTasks.isEmpty ? nil : "\(ownerTasks.count)"),
                trailingActionTitle: "工作台",
                trailingAction: onOpenTasks
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    runtimeControls
                    Rectangle()
                        .fill(DesktopTheme.hairline)
                        .frame(height: 1)
                    ownerTasksList
                }
            }
        }
        .task(id: workspace.contextPresentationKey) {
            context = workspace.contextPresentationKey.flatMap(workspace.contextPresentation(for:))
        }
    }

    private var runtimeControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                workspace.agentTasks.toolsEnabled.toggle()
            } label: {
                HStack {
                    Text("启用本地工具")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                    Spacer()
                    DesktopSwitch(isOn: workspace.agentTasks.toolsEnabled)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                workspace.agentTasks.subagentsEnabled.toggle()
            } label: {
                HStack {
                    Text("允许派发只读子代理")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                    Spacer()
                    DesktopSwitch(isOn: workspace.agentTasks.subagentsEnabled)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!workspace.agentTasks.toolsEnabled)
            .opacity(workspace.agentTasks.toolsEnabled ? 1 : 0.45)

            HStack {
                Text("工具审批策略")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                Spacer()
                Text(approvalPolicyLabel)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(workspace.agentTasks.autoApproveHighRisk ? DesktopTheme.accent : DesktopTheme.inkSecondary)
            }
        }
    }

    private var approvalPolicyLabel: String {
        let tasks = workspace.agentTasks
        return (workspace.selectedID.map { tasks.effectiveProfile(for: $0) } ?? tasks.trustProfile).title
    }

    @ViewBuilder
    private var ownerTasksList: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let error = workspace.agentTasks.errorMessage {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.accent)
                    .fixedSize(horizontal: false, vertical: true)
            } else if ownerTasks.isEmpty {
                HStack(spacing: 8) {
                    Text("当前会话尚无工具调用记录")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("工作台…", action: onOpenTasks)
                        .buttonStyle(.desktopActionPill)
                }
            } else {
                ForEach(ownerTasks.prefix(8)) { task in
                    Button(action: onOpenTasks) {
                        HStack(spacing: 8) {
                            if task.approval != nil || task.status == .running {
                                DesktopPulse()
                            } else {
                                Image(systemName: task.status == .completed ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(task.status == .completed ? DesktopTheme.success : DesktopTheme.inkTertiary)
                            }
                            Text(task.title)
                                .font(.system(size: 12))
                                .foregroundStyle(DesktopTheme.inkSecondary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text("\(task.transactions.count) 次")
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(DesktopTheme.inkTertiary)
                        }
                        .padding(.horizontal, 6)
                        .frame(height: 26)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(DesktopQuietButtonStyle())
                }
                Button("打开任务工作台…", action: onOpenTasks)
                    .buttonStyle(.desktopActionPill)
                    .padding(.top, 2)
            }
        }
    }
}

// MARK: - Shared Inspector Card Chrome & Plugin Content

private struct DesktopInspectorCard<Content: View>: View {
    let title: String
    let glyph: DesktopCraftGlyph
    let tone: DesktopCraftTone
    let badge: String?
    var trailingActionTitle: String? = nil
    var trailingAction: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                DesktopCraftIcon(glyph: glyph, tone: tone, size: 22)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DesktopTheme.ink)
                Spacer(minLength: 4)
                if let badge {
                    Text(badge)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .contentTransition(.numericText())
                }
                if let trailingActionTitle, let trailingAction {
                    Button(action: trailingAction) {
                        HStack(spacing: 2) {
                            Text(trailingActionTitle)
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }

            content()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .desktopGlass(cornerRadius: 16)
    }
}

private struct DesktopInspectorPluginCardContent: View {
    @Bindable var workspace: DesktopWorkspace
    let snapshot: DesktopInspectorCardSnapshot
    let onFocusComposer: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if snapshot.items.isEmpty {
                Text(snapshot.emptyMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(snapshot.items.prefix(5)) { item in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(item.title)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(DesktopTheme.ink)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if let actionTitle = item.actionTitle, let prompt = item.prompt {
                                Button {
                                    workspace.openChatSurface()
                                    workspace.draft = prompt
                                    workspace.agentTasks.toolsEnabled = true
                                    onFocusComposer()
                                } label: {
                                    HStack(spacing: 2) {
                                        Text(actionTitle)
                                        Image(systemName: "arrow.down.left")
                                            .font(.system(size: 9, weight: .semibold))
                                    }
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(DesktopTheme.accentInk)
                                }
                                .buttonStyle(.plain)
                                .help("将此日程带入对话输入框")
                            }
                        }
                        HStack(alignment: .center, spacing: 6) {
                            if !item.badge.isEmpty {
                                Text(item.badge)
                                    .font(.system(size: 11.5, design: .monospaced).weight(.semibold))
                                    .foregroundStyle(DesktopTheme.accent)
                            }
                            if let subtitle = item.subtitle, !subtitle.isEmpty {
                                DesktopCraftIcon(
                                    glyph: subtitle.contains("视频") ? .videoCamera : .meetingRoom,
                                    tone: subtitle.contains("视频") ? .jade : .terracotta,
                                    size: 13,
                                    boxed: false
                                )
                                Text(subtitle)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(DesktopTheme.inkTertiary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
            if let footer = snapshot.footerActionTitle, let viewID = snapshot.opensWorkspaceViewID {
                Button {
                    workspace.openPluginView(pluginID: snapshot.pluginID, viewID: viewID)
                } label: {
                    HStack(spacing: 4) {
                        Text(footer)
                        Image(systemName: "arrow.up.right").font(.system(size: 9.5, weight: .semibold))
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
    }
}

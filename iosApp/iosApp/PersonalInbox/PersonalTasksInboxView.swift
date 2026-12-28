import SwiftUI
import UIKit

/// Redesigned Tab 2 ("任务") Action Inbox & Recap view:
/// 1. 进行中与待办 (active to-dos + delegated/running/attention external tasks)
/// 2. 为你发现 (Agent suggestions & casual intent candidates with 1-tap "交给 Amber")
/// 3. 最近做过 (compact collapsible recap with 1-line outcome summary & "清空已完成")
///
/// Visual & interaction rules:
/// - No top manual todo input bar; short subtitle "待办、建议与回顾".
/// - Top bar trailing has only a clean close button (zero developer debug links).
/// - Left circular checkbox for 1-tap complete/reopen; right-swipe to pin, left-swipe to delete/clean.
/// - Zero engineering debug fields and strictly no sparkles icons.
struct PersonalTasksInboxPanel: View {
    let gateway: MacGatewayStore
    let subAgentStore: IOSSubAgentActivityStore
    let taskStore: IOSAdvancedTaskStore
    let wakeStore: IOSWakeTaskStore
    let hubStore: AmberHubStore
    let intentInboxStore: AmberIntentInboxStore
    var todoStore: PersonalTodoStore = .shared
    var specialistBotStore: SpecialistBotStore = .shared
    var isEmbeddedInModalSheet: Bool = false
    var onOpenFullTaskBoard: () -> Void
    var onOpenTask: ((AmberUnifiedTaskItem) -> Void)? = nil
    var onFollowupTask: ((AmberUnifiedTaskItem) -> Void)? = nil
    var onOpenConversation: ((String) -> Void)? = nil
    var onDelegateSuggestion: ((String) async -> String?)? = nil
    var onDismissPanel: (() -> Void)? = nil
    var onHeaderDragChanged: ((DragGesture.Value) -> Void)? = nil
    var onHeaderDragEnded: ((DragGesture.Value) -> Void)? = nil

    @State private var markedActor: String?
    @State private var isDoneExpanded = false
    @State private var selectedCloudTaskId: String? = nil
    @State private var isDelegatingSuggestion = false
    @State private var showsDelegationError = false

    private var projection: TaskInboxProjection {
        _ = todoStore.revision
        let unifiedGroups = AmberUnifiedTaskBuilder.buildTasks(
            gateway: gateway,
            subAgentStore: subAgentStore,
            taskStore: taskStore,
            wakeStore: wakeStore,
            hubStore: hubStore,
            filterHubId: nil
        )
        return PersonalTasksInboxBuilder.buildProjection(
            todoState: todoStore.state,
            intentCandidates: intentInboxStore.pendingCandidates,
            unifiedGroups: unifiedGroups,
            mainConversationId: specialistBotStore.mainConversationId ?? "",
            specialistBots: specialistBotStore.bots
        )
    }

    var body: some View {
        let _ = ChatRenderProbe.record("panel-tasks-body")
        let current = ChatRenderProbe.measureUs("us:panel-tasks-groups") { projection }
        Group {
            if isEmbeddedInModalSheet {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    inboxBody(current)
                }
                .padding(.horizontal, 16)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    header
                        .padding(.horizontal, 18)
                        .padding(.bottom, 10)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(
                                minimumDistance: 8,
                                coordinateSpace: ChatSheetDismissSmoothnessPolicy.inlinePanelDragCoordinateSpace
                            )
                            .onChanged { onHeaderDragChanged?($0) }
                            .onEnded { onHeaderDragEnded?($0) }
                        )

                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 14) {
                            inboxBody(current)
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 2)
                        .padding(.bottom, 22)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .amberInlinePanelScrollDismiss()
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .accessibilityIdentifier("chat.duet.tasksPanel")
        .alert("暂时无法交给 Amber", isPresented: $showsDelegationError) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("建议已保留。请确认主对话可以发送后再试。")
        }
        .sheet(isPresented: Binding(
            get: { selectedCloudTaskId != nil },
            set: { if !$0 { selectedCloudTaskId = nil } }
        )) {
            if let requestId = selectedCloudTaskId {
                MacGatewayCloudTaskDetailSheet(
                    store: gateway,
                    requestId: requestId,
                    workItemId: nil
                )
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 10) {
            if !isEmbeddedInModalSheet {
                HStack {
                    Spacer()
                    Capsule()
                        .fill(AmberTheme.border)
                        .frame(width: 36, height: 4)
                    Spacer()
                }
                .padding(.top, 10)
            }

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(IOSAppLocalization.string("任务", defaultValue: "任务"))
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(AmberTheme.foreground)
                    Text(IOSAppLocalization.string("待办、建议与回顾", defaultValue: "待办、建议与回顾"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(AmberTheme.muted)
                }

                Spacer(minLength: 8)

                if let onDismissPanel {
                    Button(action: onDismissPanel) {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AmberTheme.muted)
                            .frame(width: 30, height: 30)
                            .background(AmberTheme.surface, in: Circle())
                            .overlay {
                                Circle().stroke(AmberTheme.borderSoft, lineWidth: 0.6)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(IOSAppLocalization.string("关闭任务面板", defaultValue: "关闭任务面板"))
                    .accessibilityIdentifier("chat.duet.tasks.closeButton")
                }
            }
        }
    }

    // MARK: - Content

    @ViewBuilder
    private func inboxBody(_ current: TaskInboxProjection) -> some View {
        let actor = gateway.connection?.deviceId
        let marked = !gateway.activeBoardSlots.isEmpty || (actor != nil && markedActor == actor)
        Button(action: onOpenFullTaskBoard) {
            HStack(spacing: 10) {
                Image(systemName: "checklist").foregroundStyle(AmberTheme.accent)
                Text("跨端任务看板").font(.subheadline.weight(.medium))
                Spacer()
                if marked { Circle().fill(Color.red).frame(width: 7, height: 7) }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(AmberTheme.muted)
            }
            .foregroundStyle(AmberTheme.foreground)
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("tasks.crossDeviceBoard")
        .accessibilityValue(marked ? "有进行中或未读任务" : "")
        .task(id: "\(actor ?? ""):\(gateway.collabBoardRevision)") {
            guard let actor, let store = gateway.collabModel?.conversationStore,
                  let items = try? await store.localCollabItems(actor: actor), !Task.isCancelled else { return }
            let next = items.contains { $0.showsUnread(actor: actor) || $0.needsAttention } ? actor : nil
            if markedActor != next { markedActor = next }
        }

        if current.isEmpty && !current.hasCompletedToClear {
            emptyState
        } else {
            let nowMs = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
            VStack(alignment: .leading, spacing: 14) {
                if !current.activeItems.isEmpty {
                    sectionHeader(
                        title: IOSAppLocalization.string("进行中与待办", defaultValue: "进行中与待办"),
                        count: current.activeItems.count,
                        leadingIcon: nil,
                        trailingActionTitle: nil,
                        onTrailingAction: nil
                    )
                    .accessibilityIdentifier("tasks-section-active")

                    LazyVStack(spacing: 8) {
                        ForEach(current.activeItems) { entry in
                            SwipeableTaskInboxCard(
                                entry: entry,
                                nowMs: nowMs,
                                isSuggestion: false,
                                onToggleComplete: { handleToggleComplete(entry) },
                                onTogglePin: { handleTogglePin(entry) },
                                onDelete: { handleDelete(entry) },
                                onOpen: { handleOpen(entry) },
                                onDelegateSuggestion: nil
                            )
                        }
                    }
                }

                if !current.suggestedItems.isEmpty {
                    sectionHeader(
                        title: IOSAppLocalization.string("为你发现", defaultValue: "为你发现"),
                        count: current.suggestedItems.count,
                        leadingIcon: "lightbulb",
                        trailingActionTitle: nil,
                        onTrailingAction: nil
                    )
                    .padding(.top, current.activeItems.isEmpty ? 0 : 4)
                    .accessibilityIdentifier("tasks-section-suggested")

                    LazyVStack(spacing: 8) {
                        ForEach(current.suggestedItems) { entry in
                            SwipeableTaskInboxCard(
                                entry: entry,
                                nowMs: nowMs,
                                isSuggestion: true,
                                onToggleComplete: { handleToggleComplete(entry) },
                                onTogglePin: { handleTogglePin(entry) },
                                onDelete: { handleDelete(entry) },
                                onOpen: { handleOpen(entry) },
                                onDelegateSuggestion: { handleDelegateSuggestion(entry) }
                            )
                        }
                    }
                }

                if !current.recentDoneItems.isEmpty || current.hasCompletedToClear {
                    let visibleDone: [TaskInboxEntry] = (isDoneExpanded || current.recentDoneItems.count <= TaskInboxProjection.recentDoneCompactLimit)
                        ? current.recentDoneItems
                        : Array(current.recentDoneItems.prefix(TaskInboxProjection.recentDoneCompactLimit))
                    let hiddenCount = max(0, current.recentDoneItems.count - visibleDone.count)

                    sectionHeader(
                        title: IOSAppLocalization.string("最近做过", defaultValue: "最近做过"),
                        count: current.recentDoneItems.count,
                        leadingIcon: nil,
                        trailingActionTitle: current.hasCompletedToClear
                            ? IOSAppLocalization.string("清空已完成", defaultValue: "清空已完成")
                            : nil,
                        onTrailingAction: {
                            withAnimation(.snappy(duration: 0.22)) {
                                _ = todoStore.clearCompleted(
                                    completedExternalIdsToDismiss: current.completedExternalIdsToDismiss
                                )
                            }
                        }
                    )
                    .padding(.top, (current.activeItems.isEmpty && current.suggestedItems.isEmpty) ? 0 : 4)
                    .accessibilityIdentifier("tasks-section-recap")

                    LazyVStack(spacing: 8) {
                        ForEach(visibleDone) { entry in
                            SwipeableTaskInboxCard(
                                entry: entry,
                                nowMs: nowMs,
                                isSuggestion: false,
                                onToggleComplete: { handleToggleComplete(entry) },
                                onTogglePin: { handleTogglePin(entry) },
                                onDelete: { handleDelete(entry) },
                                onOpen: { handleOpen(entry) },
                                onDelegateSuggestion: nil
                            )
                        }
                    }

                    if current.recentDoneItems.count > TaskInboxProjection.recentDoneCompactLimit {
                        Button {
                            withAnimation(.snappy(duration: 0.22)) {
                                isDoneExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(
                                    isDoneExpanded
                                        ? IOSAppLocalization.string("收起", defaultValue: "收起")
                                        : IOSAppLocalization.formatted(
                                            "展开其余 %ld 项",
                                            defaultValue: "展开其余 %ld 项",
                                            arguments: [hiddenCount]
                                        )
                                )
                                .font(.system(size: 12.5, weight: .medium))
                                Image(systemName: isDoneExpanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(AmberTheme.muted)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("tasks-toggle-more-done")
                    }
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(AmberTheme.accent.opacity(0.12))
                    .frame(width: 44, height: 44)
                Image(systemName: "checklist")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(AmberTheme.accent)
            }

            Text(IOSAppLocalization.string("暂时没有待处理事项", defaultValue: "暂时没有待处理事项"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(AmberTheme.foreground)
                .multilineTextAlignment(.center)

            Text(IOSAppLocalization.string(
                "对话里交代给 Amber 的待办、后台进行中的任务，以及为你发现的跟进建议都会归拢在这里。",
                defaultValue: "对话里交代给 Amber 的待办、后台进行中的任务，以及为你发现的跟进建议都会归拢在这里。"
            ))
            .font(.system(size: 13))
            .foregroundStyle(AmberTheme.muted)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)

            Text(IOSAppLocalization.string(
                "点左侧圆圈完成 · 右滑置顶 · 左滑清理",
                defaultValue: "点左侧圆圈完成 · 右滑置顶 · 左滑清理"
            ))
            .font(.system(size: 11.5))
            .foregroundStyle(AmberTheme.muted2)
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.vertical, 44)
        .accessibilityIdentifier("personal-tasks-empty")
    }

    private func sectionHeader(
        title: String,
        count: Int,
        leadingIcon: String?,
        trailingActionTitle: String?,
        onTrailingAction: (() -> Void)?
    ) -> some View {
        HStack(alignment: .center, spacing: 6) {
            HStack(spacing: 5) {
                if let leadingIcon {
                    Image(systemName: leadingIcon)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AmberTheme.accent)
                }
                Text("\(title) · \(count)")
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(AmberTheme.muted)
            }

            Spacer(minLength: 8)

            if let trailingActionTitle, let onTrailingAction {
                Button(action: onTrailingAction) {
                    Text(trailingActionTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AmberTheme.muted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tasks-clear-completed")
            }
        }
        .padding(.horizontal, 4)
    }

    // MARK: - Actions

    private func handleToggleComplete(_ entry: TaskInboxEntry) {
        guard entry.canToggleComplete else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.snappy(duration: 0.22)) {
            switch entry.kind {
            case .personalTodo, .personalSuggestion, .personalDone:
                _ = todoStore.toggleCompleted(id: entry.rawId)
            case .intentCandidate:
                intentInboxStore.dismiss(id: entry.rawId)
            case .externalTask:
                _ = todoStore.toggleExternalCompleted(entry.rawId)
            }
        }
    }

    private func handleTogglePin(_ entry: TaskInboxEntry) {
        withAnimation(.snappy(duration: 0.22)) {
            switch entry.kind {
            case .personalTodo, .personalSuggestion, .personalDone:
                _ = todoStore.togglePinned(id: entry.rawId)
            case .intentCandidate, .externalTask:
                _ = todoStore.toggleExternalPinned(entry.id)
            }
        }
    }

    private func handleDelete(_ entry: TaskInboxEntry) {
        withAnimation(.snappy(duration: 0.22)) {
            switch entry.kind {
            case .personalTodo, .personalSuggestion, .personalDone:
                _ = todoStore.delete(id: entry.rawId)
            case .intentCandidate:
                intentInboxStore.dismiss(id: entry.rawId)
                _ = todoStore.dismissExternal(entry.id)
            case .externalTask:
                _ = todoStore.dismissExternal(entry.rawId)
            }
        }
    }

    private func handleOpen(_ entry: TaskInboxEntry) {
        if let unified = entry.unifiedTask {
            AmberDuetTaskCenterCard.openDestinationDirectly(
                unified,
                onOpenTask: onOpenTask,
                onFollowupTask: onFollowupTask,
                onDismissPanel: onDismissPanel
            ) { requestId in
                selectedCloudTaskId = requestId
            }
            return
        }
        if entry.kind == .personalSuggestion || entry.kind == .intentCandidate {
            handleDelegateSuggestion(entry)
            return
        }
        if let convId = entry.conversationId, let onOpenConversation {
            onDismissPanel?()
            onOpenConversation(convId)
        }
    }

    private func handleDelegateSuggestion(_ entry: TaskInboxEntry) {
        let prompt: String
        let title = entry.title
        switch entry.kind {
        case .personalSuggestion:
            if let todo = entry.todoItem {
                let detail = todo.note.trimmingCharacters(in: .whitespacesAndNewlines)
                prompt = detail.isEmpty
                    ? "请帮我处理这项待办：「\(todo.title)」"
                    : "请帮我处理这项待办：「\(todo.title)」\n补充说明：\(detail)"
            } else {
                prompt = "请帮我处理这项待办：「\(title)」"
            }
        case .intentCandidate:
            if let candidate = entry.intentCandidate {
                prompt = candidate.suggestedPrompt
            } else {
                prompt = "请帮我处理：「\(title)」"
            }
        default:
            prompt = "请帮我跟进：「\(title)」"
        }

        if let onDelegateSuggestion {
            guard !isDelegatingSuggestion else { return }
            isDelegatingSuggestion = true
            Task { @MainActor in
                defer { isDelegatingSuggestion = false }
                guard let conversationId = await onDelegateSuggestion(prompt) else {
                    showsDelegationError = true
                    return
                }
                if let todo = entry.todoItem {
                    _ = todoStore.adoptAndAttachConversation(
                        id: todo.id, conversationId: conversationId, sourceLabel: "主对话"
                    )
                } else if let candidate = entry.intentCandidate {
                    _ = intentInboxStore.accept(id: candidate.id)
                }
                onDismissPanel?()
            }
        } else if let onFollowupTask {
            let followup = AmberUnifiedTaskItem(
                id: entry.id,
                title: title,
                subtitle: entry.subtitle ?? "",
                statusText: "建议",
                actionButtonTitle: prompt,
                phase: .needsAttention,
                ownership: .delegated,
                source: .localSubAgent(entry.rawId)
            )
            onDismissPanel?()
            onFollowupTask(followup)
        }
    }
}

// MARK: - Swipeable Task Card

private struct SwipeableTaskInboxCard: View {
    let entry: TaskInboxEntry
    let nowMs: Int64
    let isSuggestion: Bool
    let onToggleComplete: () -> Void
    let onTogglePin: () -> Void
    let onDelete: () -> Void
    let onOpen: () -> Void
    let onDelegateSuggestion: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var offsetX: CGFloat = 0
    @State private var isHorizontalDragging = false
    @State private var crossedThreshold = false

    private let triggerThreshold: CGFloat = 68
    private let maxDrag: CGFloat = 116
    private let cardRadius: CGFloat = 15

    private var amberSwipeBg: Color {
        colorScheme == .dark ? Color(red: 0.62, green: 0.42, blue: 0.11) : Color(red: 0.85, green: 0.54, blue: 0.17)
    }

    private var redSwipeBg: Color {
        colorScheme == .dark ? Color(red: 0.62, green: 0.21, blue: 0.18) : Color(red: 0.79, green: 0.29, blue: 0.25)
    }

    private var softRedInk: Color {
        colorScheme == .dark ? Color(red: 0.91, green: 0.47, blue: 0.43) : Color(red: 0.71, green: 0.25, blue: 0.22)
    }

    private var attentionInk: Color {
        colorScheme == .dark ? Color(red: 0.90, green: 0.66, blue: 0.30) : Color(red: 0.70, green: 0.42, blue: 0.08)
    }

    private var borderColor: Color {
        if isSuggestion { return AmberTheme.accent.opacity(colorScheme == .dark ? 0.34 : 0.24) }
        if entry.pinned { return AmberTheme.accent.opacity(colorScheme == .dark ? 0.32 : 0.22) }
        if entry.statusTone == .failed { return softRedInk.opacity(0.24) }
        return AmberTheme.border
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cardRadius, style: .continuous)
        ZStack {
            if abs(offsetX) > 1 {
                swipeBackdrop
                    .clipShape(shape)
            }

            cardSurface
                .background(AmberTheme.surface, in: shape)
                .overlay {
                    shape.stroke(borderColor, lineWidth: 0.6)
                }
                .offset(x: offsetX)
                .contentShape(shape)
                .onTapGesture {
                    guard abs(offsetX) < 4 else { return }
                    onOpen()
                }
                .simultaneousGesture(horizontalSwipeGesture)
        }
        .clipShape(shape)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("todo-row-\(entry.id)")
    }

    private var swipeBackdrop: some View {
        let swipingRight = offsetX > 0
        return HStack(spacing: 6) {
            if swipingRight {
                Image(systemName: entry.pinned ? "pin.slash" : "pin.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                Text(
                    entry.pinned
                        ? IOSAppLocalization.string("取消置顶", defaultValue: "取消置顶")
                        : IOSAppLocalization.string("置顶", defaultValue: "置顶")
                )
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white)
                Spacer()
            } else {
                Spacer()
                Text(IOSAppLocalization.string("清理", defaultValue: "清理"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                Image(systemName: "trash")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(swipingRight ? amberSwipeBg : redSwipeBg)
    }

    private var cardSurface: some View {
        let relTime = PersonalTasksInboxBuilder.formatRelativeTaskTime(
            timestampMs: entry.sortTimestampMs,
            nowMs: nowMs
        )

        return HStack(alignment: .top, spacing: 10) {
            TaskCheckboxCircleView(
                checked: entry.completed,
                enabled: entry.canToggleComplete,
                tone: entry.statusTone,
                failedTint: softRedInk,
                attentionTint: attentionInk,
                action: onToggleComplete
            )
            .padding(.top, 1)
            .accessibilityIdentifier("todo-check-\(entry.id)")

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if entry.pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(AmberTheme.accent)
                            .accessibilityIdentifier("todo-pin-badge-\(entry.id)")
                    }
                    Text(entry.title)
                        .font(.system(size: 14, weight: entry.completed ? .regular : .medium))
                        .foregroundStyle(entry.completed ? AmberTheme.foreground2 : AmberTheme.foreground)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let subtitle = entry.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(subtitleColor)
                        .lineLimit(entry.completed ? 1 : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                let metaPieces = [entry.sourceLabel?.nilIfBlank, relTime.nilIfBlank].compactMap { $0 }
                if entry.statusBadge != nil || !metaPieces.isEmpty {
                    HStack(spacing: 6) {
                        if let badge = entry.statusBadge {
                            Text(badge)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(badgeColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(badgeColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        if !metaPieces.isEmpty {
                            Text(metaPieces.joined(separator: " · "))
                                .font(.system(size: 11.5))
                                .foregroundStyle(AmberTheme.muted2)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isSuggestion, let onDelegateSuggestion {
                Button(action: onDelegateSuggestion) {
                    Text(IOSAppLocalization.string("交给 Amber", defaultValue: "交给 Amber"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AmberTheme.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            AmberTheme.accent.opacity(colorScheme == .dark ? 0.22 : 0.12),
                            in: Capsule(style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .frame(maxHeight: .infinity, alignment: .center)
                .accessibilityIdentifier("todo-delegate-\(entry.id)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
    }

    private var subtitleColor: Color {
        switch entry.statusTone {
        case .failed: return softRedInk
        case .attention: return attentionInk
        default: return AmberTheme.muted
        }
    }

    private var badgeColor: Color {
        switch entry.statusTone {
        case .running: return AmberTheme.accent
        case .attention: return attentionInk
        case .failed: return softRedInk
        default: return AmberTheme.muted
        }
    }

    private var horizontalSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 16, coordinateSpace: .local)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                if !isHorizontalDragging {
                    guard abs(dx) > abs(dy) * 1.25 else { return }
                    isHorizontalDragging = true
                }
                let clamped = min(max(dx, -maxDrag), maxDrag)
                offsetX = clamped
                let crossedNow = abs(clamped) >= triggerThreshold
                if crossedNow && !crossedThreshold {
                    crossedThreshold = true
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                } else if !crossedNow && crossedThreshold {
                    crossedThreshold = false
                }
            }
            .onEnded { value in
                guard isHorizontalDragging else { return }
                let snapped = offsetX
                let predicted = value.predictedEndTranslation.width
                isHorizontalDragging = false
                crossedThreshold = false
                if snapped >= triggerThreshold || (snapped > 24 && predicted > 140) {
                    onTogglePin()
                } else if snapped <= -triggerThreshold || (snapped < -24 && predicted < -140) {
                    onDelete()
                }
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                    offsetX = 0
                }
            }
    }
}

private struct TaskCheckboxCircleView: View {
    let checked: Bool
    let enabled: Bool
    let tone: TaskInboxStatusTone
    let failedTint: Color
    let attentionTint: Color
    let action: () -> Void

    private var borderColor: Color {
        if checked { return AmberTheme.accent.opacity(0.85) }
        switch tone {
        case .failed: return failedTint.opacity(0.75)
        case .attention: return attentionTint.opacity(0.82)
        case .running: return AmberTheme.accent.opacity(0.82)
        default: return AmberTheme.muted.opacity(0.55)
        }
    }

    var body: some View {
        Button {
            guard enabled else { return }
            action()
        } label: {
            ZStack {
                Circle()
                    .fill(checked ? AmberTheme.accent.opacity(enabled ? 0.92 : 0.55) : Color.clear)
                    .frame(width: 19, height: 19)
                    .overlay {
                        Circle().stroke(borderColor, lineWidth: 1.5)
                    }
                if checked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 26, height: 26)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(checked ? "已完成" : "标记完成")
    }
}

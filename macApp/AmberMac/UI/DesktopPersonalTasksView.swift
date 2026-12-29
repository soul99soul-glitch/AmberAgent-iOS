import SwiftUI

/// Desktop "任务" Action Inbox & Recap surface:
/// 1. 进行中与待办 (active to-dos + active/pending local & collaboration runs)
/// 2. 为你发现 (agent-discovered missed follow-ups & ideas with 1-click "交给 Amber")
/// 3. 最近做过 (compact recap with 1-line outcome summary, expand/collapse & "清空已完成")
///
/// Empty sections hide automatically. No manual top input bar. Zero engineering debug fields or sparkles icons.
struct DesktopPersonalTasksView: View {
    @Bindable var workspace: DesktopWorkspace
    var onOpenConversation: (UUID) -> Void
    var onJump: (DesktopTranscriptFocus) -> Void
    var onFocusComposer: () -> Void = {}
    var onOpenScheduleBoard: (() -> Void)? = nil

    @State private var doneExpanded = false
    @State private var showsSaveError = false

    private var projection: DesktopTaskInboxProjection {
        workspace.taskInboxProjection()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle().fill(DesktopTheme.hairline).frame(height: 1)

            if workspace.taskSection == .crossDevice {
                DesktopCollabCenterView(workspace: workspace, jump: onJump)
                    .id(workspace.cloudSelf?.connection.map { [$0.gatewayId, $0.deviceId] })
            } else {
                todoContent
            }
        }
        .background(DesktopTheme.paper)
        .alert("无法保存任务更改", isPresented: $showsSaveError) {
            Button("确定", role: .cancel) {}
        } message: {
            Text("请检查本机任务数据文件与磁盘空间后重试。")
        }
    }

    private var todoContent: some View {
        let current = projection
        return Group {
            if current.isEmpty {
                emptyState
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if !current.activeItems.isEmpty {
                            sectionBlock(
                                title: "进行中与待办",
                                count: current.activeItems.count,
                                leadingSystemImage: nil,
                                trailingActionTitle: nil,
                                onTrailingAction: nil
                            ) {
                                ForEach(current.activeItems) { entry in
                                    TaskInboxCardRow(
                                        entry: entry,
                                        isSuggestion: false,
                                        onToggleComplete: { toggleComplete(entry) },
                                        onTogglePin: { togglePin(entry) },
                                        onDelete: { deleteEntry(entry) },
                                        onOpenConversation: openAction(for: entry),
                                        onDelegateSuggestion: nil
                                    )
                                }
                            }
                        }

                        if !current.suggestedItems.isEmpty {
                            sectionBlock(
                                title: "为你发现",
                                count: current.suggestedItems.count,
                                leadingSystemImage: "lightbulb",
                                trailingActionTitle: nil,
                                onTrailingAction: nil
                            ) {
                                ForEach(current.suggestedItems) { entry in
                                    TaskInboxCardRow(
                                        entry: entry,
                                        isSuggestion: true,
                                        onToggleComplete: { toggleComplete(entry) },
                                        onTogglePin: { togglePin(entry) },
                                        onDelete: { deleteEntry(entry) },
                                        onOpenConversation: openAction(for: entry),
                                        onDelegateSuggestion: entry.todoItem.map { item in
                                            {
                                                applyTaskChange {
                                                    if try workspace.delegateSuggestedTodo(item) { onFocusComposer() }
                                                }
                                            }
                                        }
                                    )
                                }
                            }
                        }

                        if !current.recentDoneItems.isEmpty {
                            let visibleDone = (doneExpanded || current.recentDoneItems.count <= DesktopTaskInboxProjection.recentDoneCompactLimit)
                                ? current.recentDoneItems
                                : Array(current.recentDoneItems.prefix(DesktopTaskInboxProjection.recentDoneCompactLimit))
                            let hiddenCount = max(0, current.recentDoneItems.count - visibleDone.count)

                            sectionBlock(
                                title: "最近做过",
                                count: current.recentDoneItems.count,
                                leadingSystemImage: nil,
                                trailingActionTitle: "清空已完成",
                                onTrailingAction: {
                                    applyTaskChange {
                                        _ = try workspace.personalTodos.clearCompleted(
                                            completedExternalIdsToDismiss: current.completedExternalIdsInView
                                        )
                                    }
                                }
                            ) {
                                ForEach(visibleDone) { entry in
                                    TaskInboxCardRow(
                                        entry: entry,
                                        isSuggestion: false,
                                        onToggleComplete: { toggleComplete(entry) },
                                        onTogglePin: { togglePin(entry) },
                                        onDelete: { deleteEntry(entry) },
                                        onOpenConversation: openAction(for: entry),
                                        onDelegateSuggestion: nil
                                    )
                                }
                                if current.recentDoneItems.count > DesktopTaskInboxProjection.recentDoneCompactLimit {
                                    Button {
                                        withAnimation(.easeOut(duration: 0.18)) { doneExpanded.toggle() }
                                    } label: {
                                        HStack(spacing: 5) {
                                            Text(doneExpanded ? "收起较早记录" : "展开其余 \(hiddenCount) 条已完成")
                                                .font(.system(size: 12.5, weight: .medium))
                                            Image(systemName: doneExpanded ? "chevron.up" : "chevron.down")
                                                .font(.system(size: 10, weight: .semibold))
                                        }
                                        .foregroundStyle(DesktopTheme.inkTertiary)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: 740, alignment: .leading)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Text("任务")
                .font(DesktopTheme.serif(size: 22, weight: .semibold))
                .foregroundStyle(DesktopTheme.ink)
            Picker("任务类别", selection: $workspace.taskSection) {
                Text("待办").tag(DesktopWorkspace.TaskSection.todos)
                Text("跨端与来信").tag(DesktopWorkspace.TaskSection.crossDevice)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .overlay(alignment: .topTrailing) {
                if workspace.collabBadgeCount > 0 {
                    Circle().fill(DesktopTheme.accent).frame(width: 6, height: 6)
                        .accessibilityLabel("有待处理任务或未读来信").allowsHitTesting(false)
                }
            }
            Spacer()
            if let onOpenScheduleBoard {
                Button(action: onOpenScheduleBoard) {
                    HStack(spacing: 5) {
                        Image(systemName: "clock")
                            .font(.system(size: 11.5, weight: .medium))
                        Text("定时看板")
                            .font(.system(size: 12, weight: .medium))
                    }
                }
                .buttonStyle(.desktopActionPill)
                .help("查看任务进度、审批与定时任务")
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 20)
        .padding(.bottom, 16)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            ZStack {
                Circle()
                    .fill(DesktopTheme.honeySoft)
                    .frame(width: 48, height: 48)
                Image(systemName: "checklist")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(DesktopTheme.accent)
            }
            Text("还没有需要跟进的任务")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(DesktopTheme.ink)
            Text("对话里交办给 Amber 的事项、她为你发现的待办，以及最近完成的工作都会自动整理在这里。")
                .font(.system(size: 13))
                .foregroundStyle(DesktopTheme.inkTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    @ViewBuilder
    private func sectionBlock<Content: View>(
        title: String,
        count: Int,
        leadingSystemImage: String?,
        trailingActionTitle: String?,
        onTrailingAction: (() -> Void)?,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let leadingSystemImage {
                    Image(systemName: leadingSystemImage)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.accent)
                }
                Text("\(title) · \(count)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                Spacer()
                if let trailingActionTitle, let onTrailingAction {
                    Button(trailingActionTitle, action: onTrailingAction)
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
            }
            .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: 8) {
                content()
            }
        }
    }

    private func openAction(for entry: DesktopTaskInboxEntry) -> (() -> Void)? {
        guard let convID = entry.conversationId,
              workspace.summaries.contains(where: { $0.id == convID }) || workspace.conversations.contains(where: { $0.id == convID }) else {
            return nil
        }
        return { onOpenConversation(convID) }
    }

    private func toggleComplete(_ entry: DesktopTaskInboxEntry) {
        applyTaskChange {
            if entry.isExternal {
                _ = try workspace.personalTodos.toggleExternalCompleted(entry.rawId)
            } else {
                _ = try workspace.personalTodos.toggleCompleted(id: entry.rawId)
            }
        }
    }

    private func togglePin(_ entry: DesktopTaskInboxEntry) {
        applyTaskChange {
            if entry.isExternal {
                _ = try workspace.personalTodos.toggleExternalPinned(entry.rawId)
            } else {
                _ = try workspace.personalTodos.togglePinned(id: entry.rawId)
            }
        }
    }

    private func deleteEntry(_ entry: DesktopTaskInboxEntry) {
        applyTaskChange {
            if entry.isExternal {
                _ = try workspace.personalTodos.dismissExternal(entry.rawId)
            } else {
                _ = try workspace.personalTodos.delete(id: entry.rawId)
            }
        }
    }

    private func applyTaskChange(_ change: () throws -> Void) {
        do {
            try change()
        } catch {
            showsSaveError = true
        }
    }
}

private struct TaskInboxCardRow: View {
    let entry: DesktopTaskInboxEntry
    let isSuggestion: Bool
    let onToggleComplete: () -> Void
    let onTogglePin: () -> Void
    let onDelete: () -> Void
    let onOpenConversation: (() -> Void)?
    let onDelegateSuggestion: (() -> Void)?

    @State private var hovering = false

    private var borderColor: Color {
        if isSuggestion || entry.pinned { return DesktopTheme.honeyEdge }
        if entry.statusTone == .failed { return DesktopTheme.danger.opacity(0.30) }
        return hovering ? DesktopTheme.hairlineStrong : DesktopTheme.hairline
    }

    var body: some View {
        let relTime = DesktopTaskInboxBuilder.formatRelativeTime(timestampMs: entry.sortTimestampMs)
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)

        HStack(alignment: .top, spacing: 11) {
            Button(action: onToggleComplete) {
                ZStack {
                    Circle()
                        .fill(entry.completed ? DesktopTheme.accent.opacity(entry.canToggleComplete ? 0.92 : 0.55) : .clear)
                        .frame(width: 18, height: 18)
                    Circle()
                        .strokeBorder(checkboxBorderColor, lineWidth: 1.5)
                        .frame(width: 18, height: 18)
                    if entry.completed {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(DesktopTheme.paper)
                    }
                }
                .frame(width: 24, height: 24)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!entry.canToggleComplete)
            .accessibilityLabel(entry.completed ? "已完成" : "标记完成")
            .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    if entry.pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(DesktopTheme.accent)
                            .accessibilityLabel("已置顶")
                    }
                    Text(entry.title)
                        .font(.system(size: 13.5, weight: entry.completed ? .regular : .medium))
                        .foregroundStyle(entry.completed ? DesktopTheme.inkSecondary : DesktopTheme.ink)
                        .lineLimit(2)
                }

                if let subtitle = entry.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(subtitleColor)
                        .lineLimit(entry.completed ? 1 : 2)
                }

                let metaParts = [entry.sourceLabel, relTime.isEmpty ? nil : relTime].compactMap { $0 }
                if entry.statusBadge != nil || !metaParts.isEmpty {
                    HStack(spacing: 6) {
                        if let badge = entry.statusBadge {
                            Text(badge)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(badgeColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(badgeColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                        if !metaParts.isEmpty {
                            Text(metaParts.joined(separator: " · "))
                                .font(.system(size: 11.5))
                                .foregroundStyle(DesktopTheme.inkTertiary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.top, 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                onOpenConversation?()
            }

            HStack(spacing: 6) {
                if isSuggestion, let onDelegateSuggestion {
                    Button("交给 Amber", action: onDelegateSuggestion)
                        .buttonStyle(.desktopTintedPill)
                }
                if hovering {
                    Button(action: onTogglePin) {
                        Image(systemName: entry.pinned ? "pin.slash" : "pin")
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(DesktopQuietButtonStyle())
                    .help(entry.pinned ? "取消置顶" : "置顶")
                    .accessibilityLabel(entry.pinned ? "取消置顶" : "置顶")

                    Button(action: onDelete) {
                        Image(systemName: "trash")
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(DesktopQuietButtonStyle())
                    .help("删除或清理")
                    .accessibilityLabel("删除")
                }
            }
            .padding(.top, 1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(DesktopTheme.card, in: shape)
        .overlay(shape.strokeBorder(borderColor, lineWidth: 0.75))
        .onHover { hovering = $0 }
        .contextMenu {
            if let onOpenConversation {
                Button("打开关联对话", systemImage: "bubble.left") { onOpenConversation() }
            }
            if isSuggestion, let onDelegateSuggestion {
                Button("交给 Amber 处理", systemImage: "arrow.up.right.circle") { onDelegateSuggestion() }
            }
            if entry.canToggleComplete {
                Button(entry.completed ? "标为未完成" : "标为已完成", systemImage: entry.completed ? "circle" : "checkmark.circle") {
                    onToggleComplete()
                }
            }
            Button(entry.pinned ? "取消置顶" : "置顶", systemImage: entry.pinned ? "pin.slash" : "pin") {
                onTogglePin()
            }
            Divider()
            Button("删除", systemImage: "trash", role: .destructive) {
                onDelete()
            }
        }
    }

    private var checkboxBorderColor: Color {
        if entry.completed { return DesktopTheme.accent.opacity(0.88) }
        switch entry.statusTone {
        case .failed: return DesktopTheme.danger.opacity(0.75)
        case .attention, .running: return DesktopTheme.accent.opacity(0.8)
        default: return DesktopTheme.inkTertiary.opacity(0.55)
        }
    }

    private var subtitleColor: Color {
        switch entry.statusTone {
        case .failed: return DesktopTheme.danger
        case .attention: return DesktopTheme.accent
        default: return DesktopTheme.inkTertiary
        }
    }

    private var badgeColor: Color {
        switch entry.statusTone {
        case .running, .attention: return DesktopTheme.accent
        case .failed: return DesktopTheme.danger
        default: return DesktopTheme.inkTertiary
        }
    }
}

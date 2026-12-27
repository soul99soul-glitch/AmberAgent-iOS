import SwiftUI

enum IOSWakeTaskSemanticTone: Equatable {
    case active
    case danger
    case success
    case neutral
}

enum IOSWakeTaskPresentation {
    private static let templateFallbackMessages: Set<String> = [
        "请查看原对话中的执行结果。",
        "请查看原对话中的执行结果"
    ]

    static func partition(_ tasks: [IOSWakeTask]) -> (active: [IOSWakeTask], history: [IOSWakeTask]) {
        var active: [IOSWakeTask] = []
        var history: [IOSWakeTask] = []
        for task in tasks {
            if isHistory(task) {
                history.append(task)
            } else {
                active.append(task)
            }
        }
        active.sort { left, right in
            let leftRank = activeSortRank(left.status)
            let rightRank = activeSortRank(right.status)
            if leftRank != rightRank { return leftRank < rightRank }
            return left.createdAt > right.createdAt
        }
        history.sort { left, right in
            let leftDate = left.finishedAt ?? left.fireAt ?? left.createdAt
            let rightDate = right.finishedAt ?? right.fireAt ?? right.createdAt
            if leftDate != rightDate { return leftDate > rightDate }
            return left.createdAt > right.createdAt
        }
        return (active, history)
    }

    static func isHistory(_ task: IOSWakeTask) -> Bool {
        task.status == .completed || task.status == .cancelled
    }

    private static func activeSortRank(_ status: IOSWakeTask.Status) -> Int {
        switch status {
        case .running: 0
        case .scheduled, .paused: 1
        case .interrupted: 2
        case .failed: 3
        case .completed, .cancelled: 4
        }
    }

    static func badgeTitle(for status: IOSWakeTask.Status) -> String {
        switch status {
        case .scheduled: "等待触发"
        case .paused: "已暂停"
        case .running: "正在执行"
        case .completed: "已完成"
        case .failed: "执行失败"
        case .cancelled: "已取消"
        case .interrupted: "执行中断"
        }
    }

    static func semanticTone(for status: IOSWakeTask.Status) -> IOSWakeTaskSemanticTone {
        switch status {
        case .scheduled, .running: .active
        case .failed, .interrupted: .danger
        case .completed: .success
        case .cancelled, .paused: .neutral
        }
    }

    static func meaningfulSummary(for task: IOSWakeTask) -> String? {
        cleanedMeaningfulText(task.lastMessage) ?? cleanedMeaningfulText(task.lastCheckSummary)
    }

    private static func cleanedMeaningfulText(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !templateFallbackMessages.contains(trimmed) else {
            return nil
        }
        return trimmed
    }

    static func conciseInterval(_ minutes: Int) -> String {
        if minutes % 1440 == 0 {
            let days = minutes / 1440
            return days == 1 ? "每天" : "每 \(days) 天"
        }
        if minutes % 60 == 0 {
            let hours = minutes / 60
            return "每 \(hours) 小时"
        }
        return "每 \(minutes) 分钟"
    }

    static func formattedTimestamp(_ date: Date, referenceDate: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, equalTo: referenceDate, toGranularity: .year) {
            return date.formatted(.dateTime.month().day().hour().minute())
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    static func schedulingWarningText(from status: String) -> String? {
        let trimmed = status.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("失败") || trimmed.contains("未获准") {
            return trimmed
        }
        return nil
    }
}

@MainActor
struct IOSWakeTasksSection: View {
    var scheduler: IOSWakeScheduler = .shared
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(IOSConversationStore.self) private var conversationStore: IOSConversationStore?
    @Environment(ChatViewModel.self) private var chatViewModel: ChatViewModel?
    @Environment(IOSWorkspaceStore.self) private var workspaceStore: IOSWorkspaceStore?

    @State private var operationID: String?
    @State private var isCheckingDue = false
    @State private var result: String?
    @State private var pendingCancellation: IOSWakeTask?
    @State private var presentedExecutionLine: ExecutionLinePresentationTarget?
    @State private var showsAllHistory = false

    private let historyPreviewLimit = 3

    private var partitionedTasks: (active: [IOSWakeTask], history: [IOSWakeTask]) {
        IOSWakeTaskPresentation.partition(scheduler.store.tasks)
    }

    private var dangerColor: Color {
        MacDelegationSemanticInk.danger
    }

    var body: some View {
        let partition = partitionedTasks
        let activeTasks = partition.active
        let historyTasks = partition.history

        VStack(spacing: 0) {
            activeSectionHeader
            inlineFeedbackBanners
            activeTasksGroup(activeTasks)

            if let schedulingWarning = IOSWakeTaskPresentation.schedulingWarningText(from: scheduler.schedulingStatus) {
                MacGatewaySectionFooter(text: schedulingWarning, color: MacDelegationSemanticInk.warning)
            }

            if !historyTasks.isEmpty {
                historySection(historyTasks)
            }
        }
        .confirmationDialog(
            "取消续跑任务？",
            isPresented: Binding(
                get: { pendingCancellation != nil },
                set: { if !$0 { pendingCancellation = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingCancellation
        ) { task in
            Button("取消任务", role: .destructive) {
                operationID = task.id
                Task {
                    defer { operationID = nil }
                    do {
                        let current = try await scheduler.cancel(id: task.id)
                        result = "\(current.title)：\(current.status.title)"
                    } catch {
                        result = error.localizedDescription
                    }
                }
            }
            Button("继续保留", role: .cancel) {}
        } message: { task in
            Text("取消“\(task.title)”后将停止后续执行，已有结果仍保留在原对话中。")
        }
        .sheet(item: $presentedExecutionLine) { target in
            ExecutionLineTranscriptSheet(
                executionConversationID: target.executionConversationID,
                title: target.title,
                conversationStore: conversationStore,
                sharedSettings: chatViewModel?.sharedSettings ?? IOSSharedSettingsStore(),
                workspaceStore: workspaceStore ?? IOSWorkspaceStore.shared
            )
        }
    }

    // MARK: - Active Section Header

    private var activeSectionHeader: some View {
        let headerLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 8))

        return headerLayout {
            Text("本机定时续跑")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AmberTheme.muted)
                .textCase(.uppercase)
                .tracking(0.4)
                .accessibilityAddTraits(.isHeader)

            if !dynamicTypeSize.isAccessibilitySize {
                Spacer(minLength: 8)
            }

            checkDueButton
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .padding(.bottom, 7)
    }

    private var checkDueButton: some View {
        Button {
            guard !isCheckingDue else { return }
            isCheckingDue = true
            Task {
                defer { isCheckingDue = false }
                let report = await scheduler.runDueTasks()
                result = report.summary
            }
        } label: {
            HStack(spacing: 5) {
                if isCheckingDue {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(AmberTheme.accent)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption2.weight(.semibold))
                }
                Text(isCheckingDue ? "检查中…" : "检查到期")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(AmberTheme.foreground)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(AmberTheme.accentTint, in: Capsule(style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.96, haptic: .lightImpact))
        .disabled(isCheckingDue || operationID != nil)
        .accessibilityLabel("检查并执行到期任务")
    }

    // MARK: - Inline Feedback Banners

    @ViewBuilder
    private var inlineFeedbackBanners: some View {
        if let error = scheduler.store.loadError ?? scheduler.lastError {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(dangerColor)
                    .padding(.top, 1)
                Text(error)
                    .font(.caption)
                    .foregroundStyle(AmberTheme.foreground)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                dangerColor.opacity(colorScheme == .dark ? 0.16 : 0.09),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(dangerColor.opacity(0.28), lineWidth: 0.5)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }

        if let result {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.accent)
                Text(result)
                    .font(.caption)
                    .foregroundStyle(AmberTheme.foreground2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        self.result = nil
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AmberTheme.muted)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭提示")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                AmberTheme.surface2.opacity(colorScheme == .dark ? 0.9 : 0.75),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(AmberTheme.borderSoft, lineWidth: 0.5)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
    }

    // MARK: - Active Tasks Group

    private func activeTasksGroup(_ activeTasks: [IOSWakeTask]) -> some View {
        AmberFormGroup {
            if activeTasks.isEmpty {
                emptyActiveRow
            } else {
                ForEach(Array(activeTasks.enumerated()), id: \.element.id) { index, task in
                    if index > 0 {
                        Divider()
                            .overlay(AmberTheme.border.opacity(0.65))
                            .padding(.horizontal, 14)
                    }
                    activeTaskRow(task)
                }
            }
        }
    }

    private var emptyActiveRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "clock")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(AmberTheme.muted)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(AmberTheme.surface2)
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("暂无待执行任务")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AmberTheme.foreground)
                Text("在对话中告诉 Amber 何时继续即可")
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
    }

    private func activeTaskRow(_ task: IOSWakeTask) -> some View {
        let titleLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
        let summary = IOSWakeTaskPresentation.meaningfulSummary(for: task)
        let helperName = task.resolvedPixelHelperName

        return VStack(alignment: .leading, spacing: 8) {
            titleLayout {
                HStack(alignment: .top, spacing: 8) {
                    ChatSubAgentPixelAvatar(
                        identity: helperName,
                        size: 24,
                        isRunning: task.status == .running
                    )
                    .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: task.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AmberTheme.foreground)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                            .fixedSize(horizontal: false, vertical: true)

                        helperTag(name: helperName)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                statusBadge(for: task.status)
            }

            activeMetadataLine(for: task)

            if let watchCondition = task.watchCondition?.trimmingCharacters(in: .whitespacesAndNewlines),
               !watchCondition.isEmpty {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "eye")
                        .font(.caption2)
                        .foregroundStyle(AmberTheme.muted)
                        .padding(.top, 2)
                    Text(verbatim: watchCondition)
                        .font(.caption)
                        .foregroundStyle(AmberTheme.foreground2)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let event = task.event?.trimmingCharacters(in: .whitespacesAndNewlines),
               !event.isEmpty {
                HStack(alignment: .center, spacing: 5) {
                    Image(systemName: "bolt")
                        .font(.caption2)
                        .foregroundStyle(AmberTheme.muted)
                    Text(verbatim: "等待事件：\(event)")
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                        .truncationMode(.middle)
                }
            }

            if let summary {
                Text(verbatim: summary)
                    .font(.caption)
                    .foregroundStyle(AmberTheme.foreground2)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            activeActionBar(for: task)
                .padding(.top, 2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
    }

    @ViewBuilder
    private func activeMetadataLine(for task: IOSWakeTask) -> some View {
        let parts = metadataParts(for: task, isHistory: false)
        if !parts.isEmpty {
            HStack(spacing: 5) {
                Image(systemName: "clock")
                    .font(.caption2)
                Text(verbatim: parts.joined(separator: " · "))
                    .font(.caption.monospacedDigit())
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
            }
            .foregroundStyle(AmberTheme.muted)
        }
    }

    private func metadataParts(for task: IOSWakeTask, isHistory: Bool) -> [String] {
        var parts: [String] = []
        if isHistory {
            let timestampDate = task.finishedAt ?? task.fireAt ?? task.createdAt
            parts.append(IOSWakeTaskPresentation.formattedTimestamp(timestampDate))
        } else if let fireAt = task.fireAt {
            let formatted = IOSWakeTaskPresentation.formattedTimestamp(fireAt)
            parts.append(task.isRecurringWatch ? "下次 \(formatted)" : formatted)
        }
        if let intervalMinutes = task.intervalMinutes, intervalMinutes > 0 {
            let intervalText = IOSWakeTaskPresentation.conciseInterval(intervalMinutes)
            parts.append(task.stopWhenTriggered ? "\(intervalText)（命中即停）" : intervalText)
        }
        if task.isRecurringWatch || task.checkCount > 0 {
            parts.append("已查 \(task.checkCount) 次")
        }
        if task.requiresForeground {
            parts.append("需前台")
        }
        return parts
    }

    @ViewBuilder
    private func activeActionBar(for task: IOSWakeTask) -> some View {
        let canExecute = [.scheduled, .failed, .interrupted].contains(task.status)
        let canCancel = task.status != .completed && task.status != .cancelled
        let executionID = task.executionConversationID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasExecutionLine = executionID?.isEmpty == false

        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                if canExecute {
                    executeActionChip(for: task)
                }
                if let executionID, hasExecutionLine {
                    executionLineActionChip(for: task, executionConversationID: executionID)
                }
                conversationActionChip(for: task)
                if canCancel {
                    Spacer(minLength: 4)
                    cancelActionChip(for: task)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    if canExecute {
                        executeActionChip(for: task)
                    }
                    if let executionID, hasExecutionLine {
                        executionLineActionChip(for: task, executionConversationID: executionID)
                    }
                }
                HStack(spacing: 8) {
                    conversationActionChip(for: task)
                    if canCancel {
                        cancelActionChip(for: task)
                    }
                }
            }
        }
    }

    private func executeActionChip(for task: IOSWakeTask) -> some View {
        let isRunningAction = operationID == task.id
        let isScheduled = task.status == .scheduled
        return Button {
            operationID = task.id
            Task {
                defer { operationID = nil }
                result = await scheduler.runTask(id: task.id).summary
            }
        } label: {
            HStack(spacing: 5) {
                if isRunningAction {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(AmberTheme.accent)
                } else {
                    Image(systemName: isScheduled ? "play.fill" : "arrow.clockwise")
                        .font(.caption2.weight(.semibold))
                }
                Text(isScheduled ? "立即执行" : "重试")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(AmberTheme.foreground)
            .padding(.horizontal, 11)
            .frame(minHeight: 30)
            .background(AmberTheme.accentTint, in: Capsule(style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.96, haptic: .lightImpact))
        .disabled(operationID != nil || isCheckingDue)
    }

    private func executionLineActionChip(for task: IOSWakeTask, executionConversationID: String) -> some View {
        Button {
            presentedExecutionLine = ExecutionLinePresentationTarget(
                executionConversationID: executionConversationID,
                title: task.title
            )
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "list.bullet.rectangle")
                    .font(.caption2.weight(.medium))
                Text("执行过程")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
            .foregroundStyle(AmberTheme.foreground2)
            .padding(.horizontal, 11)
            .frame(minHeight: 30)
            .background(AmberTheme.surface2, in: Capsule(style: .continuous))
            .overlay {
                Capsule(style: .continuous)
                    .strokeBorder(AmberTheme.borderSoft, lineWidth: 0.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.96, haptic: .selection))
        .accessibilityLabel("查看执行过程")
    }

    private func conversationActionChip(for task: IOSWakeTask) -> some View {
        Button {
            openConversation(for: task)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "bubble.left")
                    .font(.caption2.weight(.medium))
                Text("原对话")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
            .foregroundStyle(AmberTheme.foreground2)
            .padding(.horizontal, 11)
            .frame(minHeight: 30)
            .background(AmberTheme.surface2, in: Capsule(style: .continuous))
            .overlay {
                Capsule(style: .continuous)
                    .strokeBorder(AmberTheme.borderSoft, lineWidth: 0.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.96, haptic: .selection))
        .accessibilityLabel("查看原对话")
    }

    private func cancelActionChip(for task: IOSWakeTask) -> some View {
        Button(role: .destructive) {
            pendingCancellation = task
        } label: {
            Text("取消")
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .foregroundStyle(dangerColor)
                .padding(.horizontal, 11)
                .frame(minHeight: 30)
                .overlay {
                    Capsule(style: .continuous)
                        .strokeBorder(dangerColor.opacity(colorScheme == .dark ? 0.42 : 0.30), lineWidth: 0.75)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.96, haptic: .lightImpact))
        .disabled(operationID != nil || isCheckingDue)
    }

    // MARK: - History Section

    private func historySection(_ historyTasks: [IOSWakeTask]) -> some View {
        let visibleTasks = showsAllHistory
            ? historyTasks
            : Array(historyTasks.prefix(historyPreviewLimit))
        let hiddenCount = max(0, historyTasks.count - visibleTasks.count)

        return VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("历史记录")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.muted)
                    .textCase(.uppercase)
                    .tracking(0.4)
                    .accessibilityAddTraits(.isHeader)

                Spacer(minLength: 8)

                Text("\(historyTasks.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(AmberTheme.muted2)
            }
            .padding(.horizontal, 16)
            .padding(.top, 20)
            .padding(.bottom, 7)

            AmberFormGroup {
                ForEach(Array(visibleTasks.enumerated()), id: \.element.id) { index, task in
                    if index > 0 {
                        Divider()
                            .overlay(AmberTheme.border.opacity(0.65))
                            .padding(.horizontal, 14)
                    }
                    historyTaskRow(task)
                }

                if historyTasks.count > historyPreviewLimit {
                    Divider()
                        .overlay(AmberTheme.border.opacity(0.65))
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showsAllHistory.toggle()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(showsAllHistory ? "收起历史记录" : "展开其余 \(hiddenCount) 条记录")
                                .font(.caption.weight(.medium))
                            Image(systemName: showsAllHistory ? "chevron.up" : "chevron.down")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(AmberTheme.muted)
                        .frame(maxWidth: .infinity, minHeight: 42)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func historyTaskRow(_ task: IOSWakeTask) -> some View {
        let summary = IOSWakeTaskPresentation.meaningfulSummary(for: task)
        let parts = metadataParts(for: task, isHistory: true)
        let titleLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
        let executionID = task.executionConversationID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let helperName = task.resolvedPixelHelperName

        return VStack(alignment: .leading, spacing: 8) {
            Button {
                openConversation(for: task)
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    ChatSubAgentPixelAvatar(
                        identity: helperName,
                        size: 22,
                        isRunning: false
                    )

                    VStack(alignment: .leading, spacing: 5) {
                        titleLayout {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: task.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(AmberTheme.foreground)
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                                    .fixedSize(horizontal: false, vertical: true)
                                helperTag(name: helperName)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            statusBadge(for: task.status)
                        }

                        if let summary {
                            Text(verbatim: summary)
                                .font(.caption)
                                .foregroundStyle(AmberTheme.muted)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if !parts.isEmpty {
                            HStack(spacing: 5) {
                                Image(systemName: "clock")
                                    .font(.caption2)
                                Text(verbatim: parts.joined(separator: " · "))
                                    .font(.caption.monospacedDigit())
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                            }
                            .foregroundStyle(AmberTheme.muted)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AmberTheme.muted2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.985, haptic: .selection))
            .accessibilityHint("打开原对话查看结果")

            if let executionID, !executionID.isEmpty {
                HStack(spacing: 8) {
                    executionLineActionChip(for: task, executionConversationID: executionID)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    // MARK: - Status Badge & Helpers

    private func helperTag(name: String) -> some View {
        Text(verbatim: "像素帮手 · \(name)")
            .font(.caption2.weight(.medium))
            .foregroundStyle(AmberTheme.muted)
            .lineLimit(1)
    }

    private func statusBadge(for status: IOSWakeTask.Status) -> some View {
        let tone = IOSWakeTaskPresentation.semanticTone(for: status)
        let foreground: Color
        let background: Color
        switch tone {
        case .active:
            foreground = AmberTheme.foreground
            background = AmberTheme.accent.opacity(colorScheme == .dark ? 0.22 : 0.12)
        case .danger:
            foreground = dangerColor
            background = dangerColor.opacity(colorScheme == .dark ? 0.20 : 0.11)
        case .success:
            foreground = MacDelegationSemanticInk.success
            background = MacDelegationSemanticInk.success.opacity(colorScheme == .dark ? 0.20 : 0.10)
        case .neutral:
            foreground = AmberTheme.foreground2
            background = AmberTheme.surface2
        }

        return HStack(spacing: 4) {
            if status == .running {
                ProgressView()
                    .controlSize(.mini)
                    .tint(foreground)
                    .scaleEffect(0.75)
            } else {
                Circle()
                    .fill(foreground)
                    .frame(width: 5, height: 5)
            }
            Text(verbatim: IOSWakeTaskPresentation.badgeTitle(for: status))
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(background, in: Capsule(style: .continuous))
        .fixedSize()
    }

    private func openConversation(for task: IOSWakeTask) {
        if let url = IOSAppDeepLink.url(for: .conversation(id: task.conversationID)) {
            openURL(url)
        }
    }
}

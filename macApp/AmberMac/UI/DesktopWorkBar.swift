import SwiftUI

/// Live monospaced elapsed duration (`MM:SS`, switching to `H:MM:SS` past 1 hour).
/// Freezes automatically when paused/interrupted or when the window is not visible.
struct DesktopWorkElapsedClock: View {
    let startedAt: Date
    let emphasized: Bool
    var isPaused: Bool = false
    var pausedAt: Date? = nil
    var fontSize: CGFloat = 11.5

    @Environment(\.desktopWindowVisible) private var windowVisible

    static func formattedDuration(from startedAt: Date, to now: Date) -> String {
        let total = max(0, Int(now.timeIntervalSince(startedAt)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    static func displayedDuration(startedAt: Date, isPaused: Bool, pausedAt: Date?, now: Date) -> String {
        let reference = isPaused ? (pausedAt ?? startedAt) : now
        return formattedDuration(from: startedAt, to: reference)
    }

    var body: some View {
        if isPaused || !windowVisible {
            Text(Self.displayedDuration(startedAt: startedAt, isPaused: isPaused, pausedAt: pausedAt, now: Date()))
                .font(.system(size: fontSize, weight: .regular).monospacedDigit())
                .foregroundStyle(emphasized ? DesktopTheme.accentInk : DesktopTheme.inkTertiary)
                .fixedSize()
        } else {
            TimelineView(.periodic(from: startedAt, by: 1)) { tick in
                Text(Self.formattedDuration(from: startedAt, to: tick.date))
                    .font(.system(size: fontSize, weight: .regular).monospacedDigit())
                    .foregroundStyle(emphasized ? DesktopTheme.accentInk : DesktopTheme.inkTertiary)
                    .fixedSize()
            }
        }
    }
}

/// True wrapping flow layout so option pills wrap cleanly without clipping in narrow widths.
private struct DesktopFlowWrapLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth.isFinite ? maxWidth : nil, height: nil))
            if x > 0 && x + size.width > maxWidth {
                y += rowHeight + lineSpacing
                x = 0
                rowHeight = 0
            }
            usedWidth = max(usedWidth, x + size.width)
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            if x > bounds.minX && x + size.width > bounds.maxX + 0.5 {
                y += rowHeight + lineSpacing
                x = bounds.minX
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: x, y: y),
                proposal: ProposedViewSize(width: min(size.width, bounds.width), height: size.height)
            )
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
    }
}

/// Minimal expanded decision prompt shared by the Work Bar and Right Inspector.
/// Shows question, optional 1-line rationale, wrapped options (recommended highlighted),
/// custom input, and 「稍后再答」. Never replaces formal `DesktopToolApprovalCard`.
struct DesktopWorkDecisionCard: View {
    let reminder: DesktopWorkDecisionReminder
    let workspace: DesktopWorkspace
    var compact: Bool = false
    var sourceItem: DesktopContinuousWorkItem? = nil
    var onStartSupplement: (() -> Void)? = nil
    var onOpenCollaborations: (UUID?) -> Void = { _ in }
    var onMenuError: (String?) -> Void = { _ in }
    var onCollapse: (() -> Void)? = nil

    @State private var customAnswer = ""
    @State private var submitting = false
    @State private var errorMessage: String?

    private var orderedOptions: [String] {
        guard let rec = reminder.recommendation?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rec.isEmpty else { return reminder.options }
        let matched = reminder.options.filter { $0.caseInsensitiveCompare(rec) == .orderedSame }
        let rest = reminder.options.filter { $0.caseInsensitiveCompare(rec) != .orderedSame }
        return matched + rest
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let sourceItem {
                // Single compact top line: originating task title + 「…」 action menu + collapse
                HStack(spacing: 6) {
                    Circle()
                        .fill(DesktopTheme.accent)
                        .frame(width: 6.5, height: 6.5)
                    Text(sourceItem.title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    DesktopContinuousWorkActionMenu(
                        item: sourceItem,
                        workspace: workspace,
                        onStartSupplement: { onStartSupplement?() },
                        onOpenCollaborations: onOpenCollaborations,
                        onError: onMenuError
                    )
                    if let onCollapse {
                        Button(action: onCollapse) {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(DesktopTheme.inkTertiary)
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("收起")
                    }
                }

                Text("需要你定：\(reminder.question)")
                    .font(.system(size: compact ? 12.5 : 13, weight: .semibold))
                    .foregroundStyle(DesktopTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Circle()
                        .fill(DesktopTheme.accent)
                        .frame(width: 6.5, height: 6.5)
                        .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + 3 }
                    Text("需要你定：\(reminder.question)")
                        .font(.system(size: compact ? 12.5 : 13, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let onCollapse {
                        Button(action: onCollapse) {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(DesktopTheme.inkTertiary)
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("收起")
                    }
                }
            }

            if let rationale = reminder.rationale, !rationale.isEmpty {
                Text(rationale)
                    .font(.system(size: 11.5))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            if !orderedOptions.isEmpty {
                let rec = reminder.recommendation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                DesktopFlowWrapLayout(spacing: 6, lineSpacing: 6) {
                    ForEach(orderedOptions, id: \.self) { option in
                        let isRecommended = !rec.isEmpty && option.caseInsensitiveCompare(rec) == .orderedSame
                        Button {
                            submit(option)
                        } label: {
                            Text(option)
                                .font(.system(size: 12, weight: isRecommended ? .semibold : .medium))
                                .lineLimit(1)
                                .foregroundStyle(isRecommended ? DesktopTheme.paper : DesktopTheme.ink)
                                .padding(.horizontal, 11)
                                .frame(height: 26)
                                .background(
                                    isRecommended ? DesktopTheme.accent : DesktopTheme.card,
                                    in: Capsule(style: .circular)
                                )
                                .overlay(
                                    Capsule(style: .circular).strokeBorder(
                                        isRecommended ? DesktopTheme.accent : DesktopTheme.hairlineStrong,
                                        lineWidth: 0.75
                                    )
                                )
                        }
                        .buttonStyle(DesktopPressButtonStyle())
                        .disabled(submitting)
                    }
                }
            }

            HStack(spacing: 6) {
                TextField("输入其他想法…", text: $customAnswer)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(DesktopTheme.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 0.75)
                    )
                    .onSubmit {
                        if !customAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            submit(customAnswer)
                        }
                    }

                Button("确认") {
                    submit(customAnswer)
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(DesktopTheme.paper)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(
                    customAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? DesktopTheme.inkTertiary : DesktopTheme.ink,
                    in: Capsule(style: .circular)
                )
                .buttonStyle(DesktopPressButtonStyle())
                .disabled(submitting || customAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button("稍后再答") {
                    workspace.deferWorkDecision(reminder)
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(DesktopTheme.inkSecondary)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .buttonStyle(.plain)
                .accessibilityIdentifier("work-decision-defer")
            }

            if let errorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.system(size: 11.5))
                    .foregroundStyle(DesktopTheme.danger)
            }
        }
        .onChange(of: reminder.id) { _, _ in
            customAnswer = ""
            errorMessage = nil
        }
        .accessibilityIdentifier("work-decision-card")
    }

    private func submit(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !submitting else { return }
        submitting = true
        errorMessage = nil
        Task {
            do {
                _ = try await workspace.answerWorkDecision(reminder, answer: trimmed)
                customAnswer = ""
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
            submitting = false
        }
    }
}

/// Shared overflow action menu (`…`) for both the Work Bar rows and Right Inspector cards.
struct DesktopContinuousWorkActionMenu: View {
    let item: DesktopContinuousWorkItem
    let workspace: DesktopWorkspace
    var onStartSupplement: () -> Void
    var onOpenCollaborations: (UUID?) -> Void = { _ in }
    var onError: (String?) -> Void = { _ in }

    var body: some View {
        Menu {
            if item.capabilities.canSupplement {
                Button("补充…", systemImage: "text.badge.plus") {
                    onStartSupplement()
                }
            }
            if item.capabilities.canPauseResume {
                Button(
                    (item.isPaused || item.isInterrupted) ? "恢复" : "暂停",
                    systemImage: (item.isPaused || item.isInterrupted) ? "play.fill" : "pause.fill"
                ) {
                    run { try await workspace.togglePauseWorkItem(item) }
                }
            }
            if item.capabilities.canTransferToBackground, let token = item.token,
               let active = workspace.activeTasks[token], let call = workspace.transferableCall(active) {
                Button("转后台", systemImage: "arrow.down.right.and.arrow.up.left") {
                    run { try await workspace.detachToBackground(token, selectedCall: call) }
                }
            }
            if item.capabilities.canOpenDetail {
                Button("查看详情", systemImage: "rectangle.stack") {
                    onOpenCollaborations(item.collaborationRunID)
                }
            }
            if item.capabilities.canStop {
                Divider()
                if item.capabilities.stopsWatchOnly {
                    Button("停止盯守（保留原任务）", systemImage: "eye.slash") {
                        run { try await workspace.stopWorkItem(item) }
                    }
                } else {
                    Button("取消原任务", systemImage: "stop.circle", role: .destructive) {
                        run { try await workspace.stopWorkItem(item) }
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DesktopTheme.inkTertiary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("任务操作")
        .accessibilityLabel("更多操作")
    }

    private func run(_ work: @escaping () async throws -> Void) {
        Task {
            do {
                try await work()
                onError(nil)
            } catch {
                onError(error.localizedDescription)
            }
        }
    }
}

/// Calm, minimalist collapsible Continuous Work Bar above the macOS composer.
/// - Default: 1-line slim strip with zero buttons (or 1-line decision quick-pick bar when waiting for a decision).
/// - Expanded: 1 line per task (`名称 · 进展 · 用时` + `…` menu), capped to ~3 rows height with internal scroll.
/// - Coexists with `DesktopVoiceCallTalkBar` and disappears completely when idle.
struct DesktopWorkBar: View {
    @Bindable var workspace: DesktopWorkspace
    var onOpenCollaborations: (UUID?) -> Void = { _ in }
    var initialCollapsed: Bool = true

    @State private var isCollapsed: Bool
    @State private var showTasksUnderDecision = false
    @State private var supplementTargetID: String?
    @State private var supplementDrafts: [String: String] = [:]
    @State private var actionError: String?
    @State private var submittingQuickDecision = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Caps expanded task list to roughly 3 compact rows so chat always stays spacious.
    private static let expandedListMaxHeight: CGFloat = 108

    init(
        workspace: DesktopWorkspace,
        onOpenCollaborations: @escaping (UUID?) -> Void = { _ in },
        initialCollapsed: Bool = true
    ) {
        self.workspace = workspace
        self.onOpenCollaborations = onOpenCollaborations
        self.initialCollapsed = initialCollapsed
        _isCollapsed = State(initialValue: initialCollapsed)
    }

    private var items: [DesktopContinuousWorkItem] {
        workspace.continuousWorkItems()
    }

    private var pendingDecisionItem: DesktopContinuousWorkItem? {
        items.first(where: \.isWaitingDecision)
    }

    private var hasHighlight: Bool {
        items.contains(where: \.needsImmediateAttention)
    }

    private var barAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.84)
    }

    /// Determines which collapsed slim bar mode takes precedence: formal approval ALWAYS wins over decision reminders.
    static func collapsedShowsDecisionSlimBar(items: [DesktopContinuousWorkItem]) -> Bool {
        guard let primary = items.first else { return false }
        if primary.isWaitingApproval { return false }
        return items.contains(where: \.isWaitingDecision)
    }

    var body: some View {
        let currentItems = items
        if !currentItems.isEmpty, let primary = currentItems.first {
            Group {
                if isCollapsed {
                    if Self.collapsedShowsDecisionSlimBar(items: currentItems),
                       let decisionItem = pendingDecisionItem, let decision = decisionItem.decision {
                        decisionSlimBar(decision: decision, total: currentItems.count)
                            .transition(.opacity)
                    } else {
                        defaultSlimBar(primary: primary, total: currentItems.count)
                            .transition(.opacity)
                    }
                } else {
                    expandedPanel(items: currentItems)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .animation(barAnimation, value: isCollapsed)
            .animation(barAnimation, value: showTasksUnderDecision)
            .animation(barAnimation, value: currentItems.map(\.id))
            .onChange(of: isCollapsed) { _, collapsed in
                if collapsed { showTasksUnderDecision = false }
            }
            .onChange(of: pendingDecisionItem?.decision?.id) { _, _ in
                showTasksUnderDecision = false
            }
            .onChange(of: currentItems.map(\.id)) { _, ids in
                let activeSet = Set(ids)
                supplementDrafts = supplementDrafts.filter { activeSet.contains($0.key) }
                if let target = supplementTargetID, !activeSet.contains(target) {
                    supplementTargetID = nil
                }
            }
            .accessibilityIdentifier("desktop-continuous-work-bar")
        }
    }

    // MARK: - 1. Default 1-Line Slim Strip (Zero Buttons)

    private func defaultSlimBar(primary: DesktopContinuousWorkItem, total: Int) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusDotColor(for: primary))
                .frame(width: 6.5, height: 6.5)

            Text(primary.title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(DesktopTheme.ink)
                .lineLimit(1)
                .layoutPriority(1)

            Text("·")
                .font(.system(size: 12))
                .foregroundStyle(DesktopTheme.inkTertiary)

            if primary.isWaitingApproval {
                Text("等待审批")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DesktopTheme.danger)
                    .fixedSize()
                if let reason = primary.blockedReason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
                    Text("·")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                    Text(reason)
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Spacer(minLength: 0)
                }
            } else if primary.decision?.isPendingApproval == true {
                Text("待批准发送")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DesktopTheme.accentInk)
                    .fixedSize()
                Text("·")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                Text(primary.latestProgress)
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(primary.latestProgress)
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !primary.isLocalDevice {
                Text(primary.executionDevice)
                    .font(.system(size: 11))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .lineLimit(1)
                    .fixedSize()
            }

            DesktopWorkElapsedClock(
                startedAt: primary.startedAt,
                emphasized: primary.needsImmediateAttention,
                isPaused: primary.isPaused || primary.isInterrupted,
                pausedAt: primary.updatedAt,
                fontSize: 11.5
            )

            if total > 1 {
                Text("+\(total - 1)")
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 36)
        .background(DesktopTheme.card, in: Capsule(style: .circular))
        .overlay(
            Capsule(style: .circular).strokeBorder(
                hasHighlight ? DesktopTheme.honeyEdge : DesktopTheme.hairlineStrong,
                lineWidth: 1.0
            )
        )
        .shadow(color: .black.opacity(0.04), radius: 8, x: 0, y: 2)
        .contentShape(Capsule(style: .circular))
        .onTapGesture {
            withAnimation(barAnimation) { isCollapsed = false }
        }
        .accessibilityIdentifier("work-bar-collapsed-capsule")
    }

    // MARK: - 2. Default 1-Line Decision Slim Strip

    /// Returns the explicit recommendation for the 1-line quick-accept button, or `nil` when absent.
    /// Never guesses a recommendation by falling back to `options.first`.
    static func quickAcceptRecommendation(for decision: DesktopWorkDecisionReminder) -> String? {
        decision.recommendation?.trimmingCharacters(in: .whitespacesAndNewlines).nonblank
    }

    private func decisionSlimBar(decision: DesktopWorkDecisionReminder, total: Int) -> some View {
        let recommended = Self.quickAcceptRecommendation(for: decision)
        return HStack(spacing: 8) {
            Circle()
                .fill(DesktopTheme.accent)
                .frame(width: 6.5, height: 6.5)

            Text("需要你定：\(decision.question)")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(DesktopTheme.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    showTasksUnderDecision = false
                    withAnimation(barAnimation) { isCollapsed = false }
                }

            if let recommended, !recommended.isEmpty {
                Button {
                    submitQuickDecision(decision, answer: recommended)
                } label: {
                    Text(recommended)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.paper)
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(DesktopTheme.accent, in: Capsule(style: .circular))
                }
                .buttonStyle(DesktopPressButtonStyle())
                .disabled(submittingQuickDecision)
                .help("采纳推荐方案：\(recommended)")
                .accessibilityIdentifier("work-decision-quick-accept")
            }

            Button("其他…") {
                showTasksUnderDecision = false
                withAnimation(barAnimation) { isCollapsed = false }
            }
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(DesktopTheme.inkSecondary)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(DesktopTheme.paperDeep, in: Capsule(style: .circular))
            .buttonStyle(DesktopPressButtonStyle())
            .accessibilityIdentifier("work-decision-more")

            if total > 1 {
                Text("+\(total - 1)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .fixedSize()
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 38)
        .background(DesktopTheme.card, in: Capsule(style: .circular))
        .overlay(
            Capsule(style: .circular).strokeBorder(DesktopTheme.honeyEdge, lineWidth: 1.0)
        )
        .shadow(color: DesktopTheme.accent.opacity(0.08), radius: 10, x: 0, y: 2)
        .accessibilityIdentifier("work-bar-decision-slim")
    }

    // MARK: - 3. Expanded Panel (Single-Line Rows, Capped Height + Internal Scroll)

    /// Returns the ordered section layout for the expanded panel so formal approvals always precede decision cards.
    static func expandedSectionOrder(items: [DesktopContinuousWorkItem]) -> [String] {
        var sections: [String] = []
        if items.contains(where: \.isWaitingApproval) { sections.append("formal_approval") }
        if items.contains(where: \.isWaitingDecision) { sections.append("decision") }
        let formalIDs = Set(items.filter(\.isWaitingApproval).map(\.id))
        let decisionID = items.first(where: \.isWaitingDecision)?.id
        let remaining = items.filter { !formalIDs.contains($0.id) && $0.id != decisionID }
        if !remaining.isEmpty { sections.append("tasks") }
        return sections
    }

    private func expandedPanel(items: [DesktopContinuousWorkItem]) -> some View {
        let formalApprovalItems = items.filter(\.isWaitingApproval)
        let formalIDs = Set(formalApprovalItems.map(\.id))
        let decisionItem = pendingDecisionItem
        let hasDecision = decisionItem?.decision != nil
        let listItems = items.filter { !formalIDs.contains($0.id) && $0.id != decisionItem?.id }

        return VStack(alignment: .leading, spacing: 8) {
            // Formal approvals ALWAYS render first with a clear originating task header (never shadowed by decision cards).
            if !formalApprovalItems.isEmpty {
                ForEach(formalApprovalItems) { item in
                    if let formalTask = item.formalApprovalTask, let approval = formalTask.approval {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(DesktopTheme.danger)
                                    .frame(width: 6.5, height: 6.5)
                                Text("\(item.title) · 等待审批")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(DesktopTheme.inkSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if !hasDecision && item.id == formalApprovalItems.first?.id {
                                    Button {
                                        withAnimation(barAnimation) { isCollapsed = true }
                                    } label: {
                                        Image(systemName: "chevron.down")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(DesktopTheme.inkTertiary)
                                            .frame(width: 22, height: 22)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .help("收起")
                                }
                            }
                            .padding(.horizontal, 4)

                            DesktopToolApprovalCard(task: formalTask, tasks: workspace.agentTasks, compact: true)
                                .id(DesktopCloudMacBridge.canonicalApprovalId(runID: formalTask.id, toolCallId: approval.id))
                        }
                    }
                }
                if hasDecision || !listItems.isEmpty {
                    Divider()
                }
            }

            if let decisionItem, let decision = decisionItem.decision {
                DesktopWorkDecisionCard(
                    reminder: decision,
                    workspace: workspace,
                    compact: true,
                    sourceItem: decisionItem,
                    onStartSupplement: {
                        supplementTargetID = decisionItem.id
                        actionError = nil
                    },
                    onOpenCollaborations: onOpenCollaborations,
                    onMenuError: { actionError = $0 },
                    onCollapse: { withAnimation(barAnimation) { isCollapsed = true } }
                )
                .id(decision.id)
                .padding(.horizontal, 4)
                .padding(.top, 2)

                if !listItems.isEmpty {
                    Divider()
                }
            }

            if !listItems.isEmpty {
                if hasDecision || !formalApprovalItems.isEmpty {
                    Button {
                        withAnimation(barAnimation) { showTasksUnderDecision.toggle() }
                    } label: {
                        HStack(spacing: 6) {
                            Text("+\(listItems.count) 个任务")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(DesktopTheme.inkSecondary)
                            Spacer(minLength: 0)
                            Image(systemName: showTasksUnderDecision ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(DesktopTheme.inkTertiary)
                        }
                        .padding(.horizontal, 4)
                        .frame(height: 24)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("work-bar-decision-tasks-toggle")
                }

                if (!hasDecision && formalApprovalItems.isEmpty) || showTasksUnderDecision {
                    let rowHeight: CGFloat = 34
                    let needsScroll = listItems.count > 3
                    let listContent = VStack(spacing: 2) {
                        ForEach(listItems) { item in
                            expandedTaskRow(item)
                        }
                    }

                    if needsScroll {
                        ScrollView(.vertical) {
                            listContent
                        }
                        .scrollIndicators(.automatic)
                        .frame(height: Self.expandedListMaxHeight)
                    } else {
                        listContent
                            .frame(maxHeight: max(rowHeight, CGFloat(listItems.count) * (rowHeight + 2)))
                    }
                }
            }

            // Inline targeted supplement input when opened from a row's 「…」 menu
            if let targetID = supplementTargetID,
               let target = items.first(where: { $0.id == targetID && $0.capabilities.canSupplement }) {
                let draftBinding = Binding<String>(
                    get: { supplementDrafts[targetID] ?? "" },
                    set: { supplementDrafts[targetID] = $0 }
                )
                let currentText = supplementDrafts[targetID] ?? ""
                HStack(spacing: 6) {
                    TextField("补充给「\(target.title)」…", text: draftBinding)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(DesktopTheme.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(DesktopTheme.honeyEdge, lineWidth: 0.85)
                        )
                        .onSubmit { sendSupplement(for: target) }

                    Button("发送") { sendSupplement(for: target) }
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.paper)
                        .padding(.horizontal, 10)
                        .frame(height: 25)
                        .background(
                            currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? DesktopTheme.inkTertiary : DesktopTheme.ink,
                            in: Capsule(style: .circular)
                        )
                        .buttonStyle(DesktopPressButtonStyle())
                        .disabled(currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button("取消") {
                        supplementDrafts.removeValue(forKey: targetID)
                        supplementTargetID = nil
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .buttonStyle(.plain)
                }
                .id(targetID)
                .padding(.top, 2)
            }

            if let actionError {
                Text(actionError)
                    .font(.system(size: 11.5))
                    .foregroundStyle(DesktopTheme.danger)
                    .padding(.horizontal, 4)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .desktopGlass(cornerRadius: 18, highlighted: hasHighlight)
        .accessibilityIdentifier("work-bar-expanded-card")
    }

    private func expandedTaskRow(_ item: DesktopContinuousWorkItem) -> some View {
        HStack(spacing: 7) {
            Circle()
                .fill(statusDotColor(for: item))
                .frame(width: 6, height: 6)

            Text(item.title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(DesktopTheme.ink)
                .lineLimit(1)
                .layoutPriority(1)

            Text("·")
                .font(.system(size: 12))
                .foregroundStyle(DesktopTheme.inkTertiary)

            Text(item.latestProgress)
                .font(.system(size: 12))
                .foregroundStyle(DesktopTheme.inkSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            if item.decision?.isPendingApproval == true {
                Text("待批准发送")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DesktopTheme.accentInk)
                    .fixedSize()
            } else if item.hasDeferredDecision, let decision = item.decision {
                Button("回答") {
                    workspace.reopenWorkDecision(decision)
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(DesktopTheme.accentInk)
                .buttonStyle(.plain)
            }

            DesktopWorkElapsedClock(
                startedAt: item.startedAt,
                emphasized: item.needsImmediateAttention,
                isPaused: item.isPaused || item.isInterrupted,
                pausedAt: item.updatedAt,
                fontSize: 11.5
            )

            DesktopContinuousWorkActionMenu(
                item: item,
                workspace: workspace,
                onStartSupplement: {
                    supplementTargetID = item.id
                    actionError = nil
                },
                onOpenCollaborations: onOpenCollaborations,
                onError: { actionError = $0 }
            )
        }
        .padding(.horizontal, 4)
        .frame(height: 34)
        .contentShape(Rectangle())
        .onTapGesture {
            if pendingDecisionItem == nil {
                withAnimation(barAnimation) { isCollapsed = true }
            }
        }
    }

    // MARK: - Helpers

    private func submitQuickDecision(_ decision: DesktopWorkDecisionReminder, answer: String) {
        guard !submittingQuickDecision else { return }
        submittingQuickDecision = true
        actionError = nil
        Task {
            do {
                _ = try await workspace.answerWorkDecision(decision, answer: answer)
            } catch {
                actionError = error.localizedDescription
                withAnimation(barAnimation) { isCollapsed = false }
            }
            submittingQuickDecision = false
        }
    }

    private func sendSupplement(for item: DesktopContinuousWorkItem) {
        guard let currentTarget = items.first(where: { $0.id == item.id && $0.capabilities.canSupplement }) else {
            actionError = "目标任务已变化，请重新选择后再补充。"
            supplementTargetID = nil
            return
        }
        let text = (supplementDrafts[currentTarget.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        Task {
            do {
                try await workspace.supplementWorkItem(currentTarget, text: text)
                supplementDrafts.removeValue(forKey: currentTarget.id)
                supplementTargetID = nil
                actionError = nil
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func statusDotColor(for item: DesktopContinuousWorkItem) -> Color {
        if item.isWaitingApproval { return DesktopTheme.danger }
        if item.isWaitingDecision { return DesktopTheme.accent }
        if item.isPaused || item.isInterrupted { return DesktopTheme.inkTertiary }
        return DesktopTheme.accent
    }
}

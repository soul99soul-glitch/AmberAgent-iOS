import SwiftUI

/// Live monospaced elapsed duration for a continuous work item (`MM:SS`, switching to `H:MM:SS` past 1 hour).
struct DesktopWorkElapsedClock: View {
    let startedAt: Date
    let emphasized: Bool
    var isPaused: Bool = false
    var fontSize: CGFloat = 11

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

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 1)) { tick in
            HStack(spacing: 3) {
                Image(systemName: isPaused ? "pause.fill" : (emphasized ? "clock.fill" : "clock"))
                    .font(.system(size: max(8.5, fontSize - 2), weight: .semibold))
                Text(Self.formattedDuration(from: startedAt, to: tick.date))
                    .font(.system(size: fontSize, weight: .medium).monospacedDigit())
            }
            .foregroundStyle(emphasized ? DesktopTheme.accentInk : DesktopTheme.inkTertiary)
            .fixedSize()
        }
    }
}

/// Structured decision reminder card (distinct from formal `DesktopToolApprovalCard`).
/// Shows the question, recommendation, rationale, partial-pause vs continuing-work scope,
/// immediate choice / custom reply, and a non-blocking 「稍后再答」 option.
struct DesktopWorkDecisionCard: View {
    let reminder: DesktopWorkDecisionReminder
    let workspace: DesktopWorkspace
    var compact: Bool = false

    @State private var customAnswer = ""
    @State private var submitting = false

    private var orderedOptions: [String] {
        guard let rec = reminder.recommendation?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rec.isEmpty else { return reminder.options }
        let matched = reminder.options.filter { $0.caseInsensitiveCompare(rec) == .orderedSame }
        let rest = reminder.options.filter { $0.caseInsensitiveCompare(rec) != .orderedSame }
        return matched + rest
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 10) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles.rectangle.stack")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text("需要你拍板")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(DesktopTheme.accentInk)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(DesktopTheme.honeySoft, in: Capsule())
                .overlay(Capsule().strokeBorder(DesktopTheme.honeyEdge, lineWidth: 0.7))

                Spacer(minLength: 4)

                Button("稍后再答") {
                    workspace.deferWorkDecision(reminder)
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(DesktopTheme.inkSecondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(DesktopTheme.card.opacity(0.85), in: Capsule())
                .overlay(Capsule().strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 0.7))
                .buttonStyle(DesktopPressButtonStyle())
                .help("暂缓回答此决定；仅依赖该决定的部分保持等待，其余部分继续推进")
                .accessibilityIdentifier("work-decision-defer")
            }

            Text(reminder.question)
                .font(.system(size: compact ? 12.5 : 13.5, weight: .semibold))
                .foregroundStyle(DesktopTheme.ink)
                .fixedSize(horizontal: false, vertical: true)

            if reminder.recommendation != nil || reminder.rationale != nil {
                VStack(alignment: .leading, spacing: 4) {
                    if let rec = reminder.recommendation, !rec.isEmpty {
                        HStack(alignment: .top, spacing: 5) {
                            Text("推荐")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(DesktopTheme.accentInk)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(DesktopTheme.honeySoft, in: Capsule())
                            Text(rec)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(DesktopTheme.ink)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if let rationale = reminder.rationale, !rationale.isEmpty {
                        Text("理由：\(rationale)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DesktopTheme.paper.opacity(0.8), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(DesktopTheme.honeyEdge.opacity(0.7), lineWidth: 0.75)
                )
            }

            if reminder.affectedPart != nil || reminder.continuingPart != nil {
                VStack(alignment: .leading, spacing: 3) {
                    if let affected = reminder.affectedPart, !affected.isEmpty {
                        Label("仅暂停依赖部分：\(affected)", systemImage: "pause.circle")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(DesktopTheme.accentInk)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let continuing = reminder.continuingPart, !continuing.isEmpty {
                        Label("其余继续推进：\(continuing)", systemImage: "arrow.triangle.2.circlepath")
                            .font(.system(size: 11))
                            .foregroundStyle(DesktopTheme.success)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if !orderedOptions.isEmpty {
                let rec = reminder.recommendation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                FlowLayoutRow(items: orderedOptions) { option in
                    let isRecommended = !rec.isEmpty && option.caseInsensitiveCompare(rec) == .orderedSame
                    Button {
                        submit(option)
                    } label: {
                        HStack(spacing: 4) {
                            if isRecommended {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 9.5, weight: .semibold))
                            }
                            Text(option)
                                .font(.system(size: 12, weight: isRecommended ? .semibold : .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(isRecommended ? DesktopTheme.paper : DesktopTheme.ink)
                        .padding(.horizontal, 11)
                        .frame(height: 27)
                        .background(
                            isRecommended ? DesktopTheme.accent : DesktopTheme.card,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule().strokeBorder(
                                isRecommended ? DesktopTheme.accent : DesktopTheme.hairlineStrong,
                                lineWidth: 0.75
                            )
                        )
                    }
                    .buttonStyle(DesktopPressButtonStyle())
                    .disabled(submitting)
                }
            }

            HStack(spacing: 6) {
                TextField("或输入你的决定…", text: $customAnswer)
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
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(DesktopTheme.paper)
                .padding(.horizontal, 11)
                .frame(height: 26)
                .background(
                    customAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? DesktopTheme.inkTertiary : DesktopTheme.ink,
                    in: Capsule()
                )
                .buttonStyle(DesktopPressButtonStyle())
                .disabled(submitting || customAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(compact ? 10 : 12)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [DesktopTheme.honeySoft, DesktopTheme.card.opacity(0.92)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        }
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(DesktopTheme.honeyEdge, lineWidth: 0.9)
        )
        .accessibilityIdentifier("work-decision-card")
    }

    private func submit(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !submitting else { return }
        submitting = true
        Task {
            await workspace.answerWorkDecision(reminder, answer: trimmed)
            customAnswer = ""
            submitting = false
        }
    }
}

/// True wrapping flow layout so option pills wrap cleanly in narrow panels (e.g. 344pt Inspector) without clipping.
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
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: min(size.width, bounds.width), height: size.height))
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
    }
}

/// Compact wrapping row for decision option pills.
private struct FlowLayoutRow<Content: View>: View {
    let items: [String]
    @ViewBuilder let content: (String) -> Content

    var body: some View {
        DesktopFlowWrapLayout(spacing: 6, lineSpacing: 6) {
            ForEach(items, id: \.self) { item in
                content(item)
            }
        }
    }
}

/// Collapsible warm-translucent Continuous Work Bar above the macOS composer.
/// Coexists seamlessly with `DesktopVoiceCallTalkBar`, aggregates multiple tasks without polluting main chat,
/// merges collaboration runs (no duplicate `DesktopCollaborationProgress`), and disappears completely when idle.
struct DesktopWorkBar: View {
    @Bindable var workspace: DesktopWorkspace
    var onOpenCollaborations: () -> Void = {}
    var initialCollapsed: Bool = false
    var initialSelectedID: String? = nil

    @State private var isCollapsed: Bool
    @State private var selectedItemID: String?
    @State private var showingSupplementInput = false
    @State private var supplementDraft = ""
    @State private var actionError: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        workspace: DesktopWorkspace,
        onOpenCollaborations: @escaping () -> Void = {},
        initialCollapsed: Bool = false,
        initialSelectedID: String? = nil
    ) {
        self.workspace = workspace
        self.onOpenCollaborations = onOpenCollaborations
        self.initialCollapsed = initialCollapsed
        self.initialSelectedID = initialSelectedID
        _isCollapsed = State(initialValue: initialCollapsed)
        _selectedItemID = State(initialValue: initialSelectedID)
    }

    private var items: [DesktopContinuousWorkItem] {
        workspace.continuousWorkItems()
    }

    private var activeItem: DesktopContinuousWorkItem? {
        if let selectedItemID, let matched = items.first(where: { $0.id == selectedItemID }) {
            return matched
        }
        return items.first
    }

    private var urgentCount: Int {
        items.filter(\.needsImmediateAttention).count
    }

    private var waitingDecisionCount: Int {
        items.filter(\.isWaitingDecision).count
    }

    private var waitingApprovalCount: Int {
        items.filter(\.isWaitingApproval).count
    }

    private var hasHighlight: Bool {
        urgentCount > 0
    }

    private var barAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)
    }

    var body: some View {
        let currentItems = items
        if !currentItems.isEmpty, let focused = activeItem {
            Group {
                if isCollapsed {
                    collapsedCapsule(primary: focused, total: currentItems.count)
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))
                } else {
                    expandedCard(items: currentItems, focused: focused)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .animation(barAnimation, value: isCollapsed)
            .animation(barAnimation, value: focused.id)
            .animation(barAnimation, value: urgentCount)
            .onChange(of: currentItems.map(\.id)) { _, ids in
                if let current = selectedItemID, !ids.contains(current) {
                    selectedItemID = ids.first
                    showingSupplementInput = false
                    supplementDraft = ""
                }
            }
            .accessibilityIdentifier("desktop-continuous-work-bar")
        }
    }

    // MARK: - Collapsed Capsule

    private func collapsedCapsule(primary: DesktopContinuousWorkItem, total: Int) -> some View {
        let tint = statusColor(for: primary)
        return HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [tint.opacity(0.92), tint.opacity(0.52)],
                            center: .topLeading,
                            startRadius: 2,
                            endRadius: 15
                        )
                    )
                    .frame(width: 26, height: 26)
                    .overlay(Circle().stroke(.white.opacity(0.28), lineWidth: 0.7))
                    .shadow(color: tint.opacity(0.24), radius: 4, y: 1.5)
                Image(systemName: statusSymbol(for: primary))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
            }

            HStack(spacing: 6) {
                if waitingApprovalCount > 0 {
                    statusPill("待审批 \(waitingApprovalCount)", color: DesktopTheme.danger, soft: DesktopTheme.danger.opacity(0.12))
                } else if waitingDecisionCount > 0 {
                    statusPill("待拍板 \(waitingDecisionCount)", color: DesktopTheme.accentInk, soft: DesktopTheme.honeySoft)
                } else if total > 1 {
                    statusPill("\(total) 项进行中", color: DesktopTheme.accentInk, soft: DesktopTheme.honeySoft)
                }

                Text(primary.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(DesktopTheme.ink)
                    .lineLimit(1)

                Text("·")
                    .foregroundStyle(DesktopTheme.inkTertiary)

                Text(primary.stage)
                    .font(.system(size: 12))
                    .foregroundStyle(primary.needsImmediateAttention ? DesktopTheme.accentInk : DesktopTheme.inkSecondary)
                    .lineLimit(1)

                if let label = primary.progressLabel {
                    Text(label)
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .fixedSize()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            DesktopWorkElapsedClock(
                startedAt: primary.startedAt,
                emphasized: primary.needsImmediateAttention,
                isPaused: primary.isPaused || primary.isInterrupted,
                fontSize: 11
            )

            Text(primary.executionDevice)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(DesktopTheme.inkSecondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(DesktopTheme.paperDeep, in: Capsule())
                .lineLimit(1)
                .fixedSize()

            Button {
                withAnimation(barAnimation) { isCollapsed = false }
            } label: {
                HStack(spacing: 3) {
                    Text("展开")
                        .font(.system(size: 11.5, weight: .medium))
                    Image(systemName: "chevron.up")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .foregroundStyle(DesktopTheme.inkSecondary)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(DesktopTheme.paperDeep, in: Capsule())
            }
            .buttonStyle(DesktopPressButtonStyle())
            .help("展开持续工作详情与操作")
            .accessibilityIdentifier("work-bar-expand")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(DesktopTheme.card, in: Capsule(style: .circular))
        .overlay(
            Capsule(style: .circular).strokeBorder(
                hasHighlight ? DesktopTheme.honeyEdge : DesktopTheme.hairlineStrong,
                lineWidth: 1.0
            )
        )
        .shadow(color: .black.opacity(0.05), radius: 10, x: 0, y: 3)
        .contentShape(Capsule(style: .circular))
        .onTapGesture {
            withAnimation(barAnimation) { isCollapsed = false }
        }
        .accessibilityIdentifier("work-bar-collapsed-capsule")
    }

    // MARK: - Expanded Work Bar

    private func expandedCard(items: [DesktopContinuousWorkItem], focused: DesktopContinuousWorkItem) -> some View {
        let tint = statusColor(for: focused)
        return VStack(alignment: .leading, spacing: 10) {
            // Header row
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [tint.opacity(0.95), tint.opacity(0.55)],
                                center: .topLeading,
                                startRadius: 2,
                                endRadius: 18
                            )
                        )
                        .frame(width: 32, height: 32)
                        .overlay(Circle().stroke(.white.opacity(0.28), lineWidth: 0.75))
                        .shadow(color: tint.opacity(0.25), radius: 5, y: 2)
                    Image(systemName: statusSymbol(for: focused))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(focused.title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(DesktopTheme.ink)
                            .lineLimit(1)

                        Text(focused.stage)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(focused.needsImmediateAttention ? DesktopTheme.accentInk : DesktopTheme.inkSecondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                focused.needsImmediateAttention ? DesktopTheme.honeySoft : DesktopTheme.paperDeep,
                                in: Capsule()
                            )
                            .lineLimit(1)

                        if let label = focused.progressLabel {
                            Text(label)
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .foregroundStyle(DesktopTheme.inkTertiary)
                                .fixedSize()
                        }
                    }

                    HStack(spacing: 7) {
                        DesktopWorkElapsedClock(
                            startedAt: focused.startedAt,
                            emphasized: focused.needsImmediateAttention,
                            isPaused: focused.isPaused || focused.isInterrupted,
                            fontSize: 11
                        )

                        Text("·")
                            .font(.system(size: 11))
                            .foregroundStyle(DesktopTheme.inkTertiary)

                        Label(focused.executionDevice, systemImage: deviceSymbol(for: focused))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                            .lineLimit(1)

                        if focused.capabilities.stopsWatchOnly {
                            Text("· 后台盯守")
                                .font(.system(size: 11))
                                .foregroundStyle(DesktopTheme.inkTertiary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if items.count > 1 {
                    Text("\(items.count) 项")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(DesktopTheme.accentInk)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(DesktopTheme.honeySoft, in: Capsule())
                }

                Button {
                    withAnimation(barAnimation) { isCollapsed = true }
                } label: {
                    HStack(spacing: 3) {
                        Text("收起")
                            .font(.system(size: 11.5, weight: .medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .background(DesktopTheme.paperDeep, in: Capsule())
                }
                .buttonStyle(DesktopPressButtonStyle())
                .help("折叠为胶囊")
                .accessibilityIdentifier("work-bar-collapse")
            }

            // Multi-task switcher row when >1 task is active
            if items.count > 1 {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(items) { item in
                            let selected = item.id == focused.id
                            Button {
                                withAnimation(barAnimation) {
                                    selectedItemID = item.id
                                    showingSupplementInput = false
                                    actionError = nil
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(statusColor(for: item))
                                        .frame(width: 6, height: 6)
                                    Text(item.title)
                                        .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                                        .lineLimit(1)
                                        .frame(maxWidth: 150, alignment: .leading)
                                    if item.isWaitingDecision {
                                        Text("拍板")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(DesktopTheme.accentInk)
                                            .padding(.horizontal, 4.5)
                                            .padding(.vertical, 1)
                                            .background(DesktopTheme.honeySoft, in: Capsule())
                                    } else if item.isWaitingApproval {
                                        Text("审批")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(DesktopTheme.danger)
                                            .padding(.horizontal, 4.5)
                                            .padding(.vertical, 1)
                                            .background(DesktopTheme.danger.opacity(0.12), in: Capsule())
                                    }
                                    DesktopWorkElapsedClock(
                                        startedAt: item.startedAt,
                                        emphasized: item.needsImmediateAttention,
                                        isPaused: item.isPaused || item.isInterrupted,
                                        fontSize: 10
                                    )
                                }
                                .foregroundStyle(selected ? DesktopTheme.ink : DesktopTheme.inkSecondary)
                                .padding(.horizontal, 9)
                                .frame(height: 27)
                                .background(
                                    selected ? DesktopTheme.card : DesktopTheme.paperDeep.opacity(0.78),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(
                                        selected ? DesktopTheme.honeyEdge : DesktopTheme.hairline,
                                        lineWidth: selected ? 1.0 : 0.7
                                    )
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 1)
                    .padding(.trailing, 18)
                }
                .scrollIndicators(.hidden)
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: 0.93),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
            }

            // Latest valid progress + blocked reason
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .top, spacing: 6) {
                    Text("最新进展")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .padding(.top, 1.5)
                    Text(focused.latestProgress)
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let blocked = focused.blockedReason, !blocked.isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: focused.isWaitingApproval ? "hand.raised.fill" : "exclamationmark.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(focused.isWaitingApproval ? DesktopTheme.danger : DesktopTheme.accentInk)
                            .padding(.top, 1)
                        Text("阻塞原因：\(blocked)")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(focused.isWaitingApproval ? DesktopTheme.danger : DesktopTheme.accentInk)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        (focused.isWaitingApproval ? DesktopTheme.danger.opacity(0.08) : DesktopTheme.honeySoft),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
                }
            }

            // Decision reminder (or deferred reopen chip)
            if let decision = focused.decision {
                if decision.isPending {
                    DesktopWorkDecisionCard(reminder: decision, workspace: workspace, compact: true)
                } else if decision.isDeferred {
                    HStack(spacing: 8) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(DesktopTheme.accentInk)
                        Text("已暂缓拍板：\(decision.question)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Button("现在回答") {
                            workspace.reopenWorkDecision(decision)
                        }
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.accentInk)
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }

            // Formal approval card (never replaced by decision reminder)
            if let formalTask = focused.formalApprovalTask, let approval = formalTask.approval {
                DesktopToolApprovalCard(task: formalTask, tasks: workspace.agentTasks, compact: true)
                    .id(DesktopCloudMacBridge.canonicalApprovalId(runID: formalTask.id, toolCallId: approval.id))
            }

            // Inline targeted supplement box
            if showingSupplementInput && focused.capabilities.canSupplement {
                HStack(spacing: 6) {
                    TextField(focused.capabilities.supplementPlaceholder, text: $supplementDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(DesktopTheme.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(DesktopTheme.honeyEdge, lineWidth: 0.85)
                        )
                        .onSubmit { sendSupplement(for: focused) }

                    Button("发送补充") { sendSupplement(for: focused) }
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.paper)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(
                            supplementDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? DesktopTheme.inkTertiary : DesktopTheme.ink,
                            in: Capsule()
                        )
                        .buttonStyle(DesktopPressButtonStyle())
                        .disabled(supplementDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button("取消") {
                        showingSupplementInput = false
                        supplementDraft = ""
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .buttonStyle(.plain)
                }
            }

            if let actionError {
                Text(actionError)
                    .font(.system(size: 11.5))
                    .foregroundStyle(DesktopTheme.danger)
            }

            // Footer action controls
            HStack(spacing: 8) {
                if focused.capabilities.canSupplement {
                    Button {
                        withAnimation(barAnimation) { showingSupplementInput.toggle() }
                    } label: {
                        Label("定向补充", systemImage: "text.badge.plus")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.desktopActionPill)
                    .help(focused.capabilities.supplementPlaceholder)
                }

                if focused.capabilities.canPauseResume {
                    Button {
                        runAction { try await workspace.togglePauseWorkItem(focused) }
                    } label: {
                        Label(
                            (focused.isPaused || focused.isInterrupted) ? "恢复" : "暂停",
                            systemImage: (focused.isPaused || focused.isInterrupted) ? "play.fill" : "pause.fill"
                        )
                        .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.desktopActionPill)
                }

                if focused.capabilities.canOpenDetail {
                    Button {
                        onOpenCollaborations()
                    } label: {
                        Label("查看详情", systemImage: "rectangle.stack")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.desktopActionPill)
                }

                Spacer(minLength: 4)

                if focused.capabilities.stopsWatchOnly {
                    Text("保留原任务")
                        .font(.system(size: 10.5))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }

                Button {
                    runAction { try await workspace.stopWorkItem(focused) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: focused.capabilities.stopsWatchOnly ? "eye.slash" : "stop.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text(focused.capabilities.stopActionTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(focused.capabilities.stopsWatchOnly ? DesktopTheme.accentInk : DesktopTheme.danger)
                    .padding(.horizontal, 10)
                    .frame(height: 25)
                    .background(
                        (focused.capabilities.stopsWatchOnly ? DesktopTheme.honeySoft : DesktopTheme.danger.opacity(0.11)),
                        in: Capsule()
                    )
                }
                .buttonStyle(DesktopPressButtonStyle())
                .help(focused.capabilities.stopActionHelp)
                .accessibilityIdentifier(focused.capabilities.stopsWatchOnly ? "work-bar-stop-watch" : "work-bar-cancel-task")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .desktopGlass(cornerRadius: 22, highlighted: hasHighlight)
        .accessibilityIdentifier("work-bar-expanded-card")
    }

    // MARK: - Actions & Visual Tokens

    private func sendSupplement(for item: DesktopContinuousWorkItem) {
        let text = supplementDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        runAction {
            try await workspace.supplementWorkItem(item, text: text)
            supplementDraft = ""
            showingSupplementInput = false
        }
    }

    private func runAction(_ work: @escaping () async throws -> Void) {
        Task {
            do {
                try await work()
                actionError = nil
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func statusPill(_ text: String, color: Color, soft: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(soft, in: Capsule())
            .fixedSize()
    }

    private func statusColor(for item: DesktopContinuousWorkItem) -> Color {
        if item.isWaitingApproval { return DesktopTheme.danger }
        if item.isWaitingDecision { return DesktopTheme.accent }
        if item.isPaused || item.isInterrupted { return DesktopTheme.inkTertiary }
        return DesktopTheme.accent
    }

    private func statusSymbol(for item: DesktopContinuousWorkItem) -> String {
        if item.isWaitingApproval { return "hand.raised.fill" }
        if item.isWaitingDecision { return "sparkles" }
        if item.isPaused { return "pause.fill" }
        if item.isInterrupted { return "exclamationmark.triangle.fill" }
        if item.kind == .watch { return "eye.fill" }
        if item.kind == .collaboration { return "person.3.fill" }
        return "bolt.fill"
    }

    private func deviceSymbol(for item: DesktopContinuousWorkItem) -> String {
        switch item.kind {
        case .watch: "arrow.triangle.branch"
        case .dialogue: "iphone.and.arrow.forward"
        default: "desktopcomputer"
        }
    }
}

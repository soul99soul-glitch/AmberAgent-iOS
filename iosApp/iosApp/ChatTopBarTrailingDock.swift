import SwiftUI

enum ChatTopBarDockState: Equatable {
    case hidden
    case deviceTask(IOSCrossDeviceTask)
    case approval(id: String, label: String, isCrossDevice: Bool, notice: ConversationActivityNotice?)
    case emergencyStop(id: String, label: String)
    case retry(id: String, reason: String)
    case crossDeviceContinuity(ChatTopBarContinuityCandidate)
    case dewdrop(ChatTopBarDewdropKind)
    case whisper(ChatTopBarWhisperCandidate)
    case afterglow(ChatTopBarAfterglowCandidate)
    case offscreenArtifact(ChatTopBarOffscreenArtifact)

    var dismissID: String? {
        switch self {
        case .hidden:
            return nil
        case .deviceTask(let task):
            return task.signalID
        case .approval(let id, _, _, _):
            return id
        case .emergencyStop(let id, _):
            return id
        case .retry(let id, _):
            return id
        case .crossDeviceContinuity(let candidate):
            return candidate.id
        case .dewdrop(let kind):
            return kind.dismissID
        case .whisper(let candidate):
            return candidate.id
        case .afterglow(let candidate):
            return candidate.id
        case .offscreenArtifact(let artifact):
            return artifact.id
        }
    }

    var isHidden: Bool {
        if case .hidden = self { return true }
        return false
    }

    /// A waiting task owns its approval. Passive progress yields to user decisions and emergency stop.
    /// Priority: L1 (`approval` > `emergencyStop` > `retry`) > L2 (`continuity` > `dewdrop` > `whisper` > `afterglow`) > L3 (`offscreenArtifact`).
    /// Idle returns `.hidden` (0px completely empty).
    static func resolve(
        signals: ChatTopBarDockSignals,
        dismissedIDs: Set<String> = [],
        suppressAfterglow: Bool = false
    ) -> Self {
        func emergencyStopState() -> Self? {
            guard signals.isTakeoverActiveOutsideLiveControl else { return nil }
            let label = signals.activeTakeoverLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedLabel = (label?.isEmpty == false) ? label! : "急停当前接管任务"
            let id = "stop:\(signals.activeTakeoverID ?? resolvedLabel)"
            return dismissedIDs.contains(id) ? nil : .emergencyStop(id: id, label: resolvedLabel)
        }
        if let task = signals.deviceTask, task.waiting { return emergencyStopState() ?? .deviceTask(task) }
        // L1-1: Approval (cross-device pending approval, offscreen local ask_user, or awaitingUser notice)
        if let approval = signals.pendingCrossDeviceApproval {
            let id = "approval:\(approval.id)"
            if !dismissedIDs.contains(id) {
                return .approval(
                    id: id,
                    label: "跨端待确认：\(approval.displayToolName)",
                    isCrossDevice: true,
                    notice: nil
                )
            }
        }
        if let askUserID = signals.offscreenAskUserID, !dismissedIDs.contains("approval:ask_user:\(askUserID)") {
            return .approval(
                id: "approval:ask_user:\(askUserID)",
                label: "当前对话待你回答",
                isCrossDevice: false,
                notice: nil
            )
        }
        if let notice = signals.awaitingUserNotice {
            let id = "approval:notice:\(notice.conversationId)"
            if !dismissedIDs.contains(id) {
                return .approval(
                    id: id,
                    label: "等待确认：\(notice.title)",
                    isCrossDevice: false,
                    notice: notice
                )
            }
        }

        // L1-2: Emergency Stop (local or remote device takeover running outside live control screen)
        if let stop = emergencyStopState() { return stop }
        if let task = signals.deviceTask { return .deviceTask(task) }

        // L1-3: Recoverable Retry (auth / 429 / network failure on current turn, not yet retried)
        if let failureID = signals.recoverableFailureID,
           !failureID.isEmpty,
           !signals.hasRetriedFailure {
            let id = "retry:\(failureID)"
            if !dismissedIDs.contains(id) {
                return .retry(
                    id: id,
                    reason: signals.recoverableFailureReason ?? "可切换备选模型重试"
                )
            }
        }

        // L2-4: Cross-Device Continuity (real-time handoff.created / relay.created / fresh <=3min checkpoint)
        if let candidate = signals.continuityCandidate, !dismissedIDs.contains(candidate.id) {
            return .crossDeviceContinuity(candidate)
        }

        // L2-5: 15-20s Foreground Dewdrop (recent screenshot or high-intent clipboard; auto-hides when typing)
        if !signals.isUserTyping,
           let dewdrop = signals.dewdrop,
           !dismissedIDs.contains(dewdrop.dismissID) {
            return .dewdrop(dewdrop)
        }

        // L2-6: Amber Whisper (proactive.whisper / background wakeup landed / >20s voice call recap)
        if let whisper = signals.whisperCandidate, !dismissedIDs.contains(whisper.id) {
            return .whisper(whisper)
        }

        // L2-7: Conversation Afterglow (appears 1.2s after high-info reply; auto-hides while typing)
        if !suppressAfterglow, !signals.isUserTyping,
           let afterglow = signals.afterglowCandidate,
           !dismissedIDs.contains(afterglow.id) {
            return .afterglow(afterglow)
        }

        // L3-8: Offscreen High-Value Artifact from the current turn
        if let artifact = signals.offscreenArtifact, !dismissedIDs.contains(artifact.id) {
            return .offscreenArtifact(artifact)
        }

        return .hidden
    }
}

struct ChatTopBarTrailingDock: View {
    struct SwipeDismissMetrics: Equatable, Sendable {
        let offsetY: CGFloat
        let scale: CGFloat
        let opacity: Double
        let crossedThreshold: Bool

        static let identity = SwipeDismissMetrics(offsetY: 0, scale: 1.0, opacity: 1.0, crossedThreshold: false)
    }

    static let swipeDismissThreshold: CGFloat = 24
    static let swipeDismissDampingFactor: CGFloat = 0.35

    static func swipeDismissMetrics(
        translation: CGSize,
        reduceMotion: Bool
    ) -> SwipeDismissMetrics {
        let isUpwardDominant = translation.height < 0
            && abs(translation.height) > abs(translation.width) * 1.2
        guard isUpwardDominant else {
            return .identity
        }
        let upwardDistance = -translation.height
        let progress = min(1.0, max(0.0, upwardDistance / swipeDismissThreshold))
        let crossed = upwardDistance >= swipeDismissThreshold
        let dampedOpacity = max(0.45, 1.0 - 0.55 * progress)
        if reduceMotion {
            return SwipeDismissMetrics(
                offsetY: 0,
                scale: 1.0,
                opacity: dampedOpacity,
                crossedThreshold: crossed
            )
        }
        let dampedOffset = -min(swipeDismissThreshold, upwardDistance * swipeDismissDampingFactor)
        let dampedScale = 1.0 - (0.16 * progress)
        return SwipeDismissMetrics(
            offsetY: dampedOffset,
            scale: dampedScale,
            opacity: dampedOpacity,
            crossedThreshold: crossed
        )
    }

    /// Computes clean wait duration (13s) and evaporating arc duration (5s) for the 18s dewdrop window.
    static func dewdropCountdownArcSchedule(
        remainingSeconds: TimeInterval,
        arcLeadSeconds: TimeInterval = ChatTopBarDynamicSignalController.dewdropCountdownArcLeadSeconds
    ) -> (cleanDelay: TimeInterval, arcDuration: TimeInterval) {
        let remaining = max(0, remainingSeconds)
        let lead = max(0, arcLeadSeconds)
        let cleanDelay = max(0, remaining - lead)
        let arcDuration = min(remaining, lead)
        return (cleanDelay, arcDuration)
    }

    let state: ChatTopBarDockState
    var dewdropExpiresAt: Date? = nil
    let onTap: () -> Void
    let onDismiss: (String) -> Void
    let onNewConversation: () -> Void
    var loadPreview: (String) async -> String? = { _ in nil }
    var previewRevision: (String) -> String? = { _ in nil }
    var onOpenShelf: () -> Void = {}
    var onExportConversation: (IOSConversationExportFormat) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var loadedPreview: String?
    @State private var whisperRotation: Double = 0
    @State private var microScale: CGFloat = 1.0
    @State private var microOffsetY: CGFloat = 0
    @GestureState(resetTransaction: Transaction(animation: .easeOut(duration: 0.18)))
    private var swipeTranslation: CGSize = .zero

    private struct PreviewRequest: Hashable {
        let conversationId: String
        let occurredAt: Date
        let revision: String?
    }

    private struct DewdropArcKey: Hashable {
        let dismissID: String
        let expiresAt: Date
    }

    private var approvalNotice: ConversationActivityNotice? {
        guard case let .approval(_, _, _, notice) = state else { return nil }
        return notice
    }

    private var previewRequest: PreviewRequest? {
        approvalNotice.map {
            PreviewRequest(
                conversationId: $0.conversationId,
                occurredAt: $0.occurredAt,
                revision: previewRevision($0.conversationId)
            )
        }
    }

    private var dewdropArcKey: DewdropArcKey? {
        guard case let .dewdrop(kind) = state, let dewdropExpiresAt else { return nil }
        return DewdropArcKey(dismissID: kind.dismissID, expiresAt: dewdropExpiresAt)
    }

    private var swipeMetrics: SwipeDismissMetrics {
        Self.swipeDismissMetrics(translation: swipeTranslation, reduceMotion: reduceMotion)
    }

    var body: some View {
        dockContainer
            .animation(.easeOut(duration: reduceMotion ? 0.16 : 0.27), value: state.dismissID)
            .task(id: previewRequest) {
                guard let previewRequest else {
                    loadedPreview = nil
                    return
                }
                loadedPreview = nil
                let preview = await loadPreview(previewRequest.conversationId)
                guard !Task.isCancelled else { return }
                loadedPreview = preview
            }
            .task(id: state.dismissID) {
                await runSignatureMicroMotion()
            }
            .onChange(of: reduceMotion) { _, reduced in
                if reduced { resetSignatureMotion() }
            }
    }

    private func resetSignatureMotion() {
        whisperRotation = 0
        microScale = 1.0
        microOffsetY = 0
    }

    @MainActor
    private func runSignatureMicroMotion() async {
        guard !Task.isCancelled else { return }
        resetSignatureMotion()
        guard !reduceMotion else { return }

        switch state {
        case .whisper:
            AmberHaptics.trigger(.selection)
            withAnimation(.easeOut(duration: 0.16)) {
                microScale = 1.11
                whisperRotation = 12
            }
        case .dewdrop:
            withAnimation(.easeIn(duration: 0.16)) {
                microOffsetY = 3
                microScale = 0.93
            }
        case .afterglow:
            AmberHaptics.trigger(.selection)
            withAnimation(.easeOut(duration: 0.16)) {
                microScale = 0.88
            }
        case .hidden, .deviceTask, .approval, .emergencyStop, .retry, .crossDeviceContinuity, .offscreenArtifact:
            return
        }
        try? await Task.sleep(for: .milliseconds(160))
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.24)) { resetSignatureMotion() }
    }

    @ViewBuilder
    private var dockContainer: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 12) {
                activeDockContent
            }
        } else {
            activeDockContent
        }
    }

    @ViewBuilder
    private var activeDockContent: some View {
        if !state.isHidden {
            dockButton
                .transition(dockTransition)
        }
    }

    private var dockTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .asymmetric(
            insertion: .offset(x: -26).combined(with: .scale(scale: 0.72)).combined(with: .opacity),
            removal: .offset(x: -18).combined(with: .scale(scale: 0.78)).combined(with: .opacity)
        )
    }

    @ViewBuilder
    private var dockButton: some View {
        if case let .deviceTask(task) = state {
            Button(action: onTap) {
                AmberLiveElapsedLabel(
                    textStyle: .footnote, weight: .semibold, monospacedDigits: true,
                    color: task.waiting ? MacDelegationSemanticInk.warning : AmberTheme.foreground,
                    isLive: task.snapshot.startedAtMs != nil && task.snapshot.phase != .queued && !task.snapshot.phase.isTerminal,
                    formatText: { task.elapsedLabel(at: $0) },
                    formatAccessibilityLabel: { task.statusLine + " " + task.elapsedLabel(at: $0) }
                )
                .fixedSize()
                .padding(.horizontal, 11)
                .frame(height: ChatTopBarLayout.toolbarButtonDiameter)
                .glassEffect(.regular.interactive(), in: Capsule())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Capsule())
            }
            .buttonStyle(AmberPressFeedbackStyle(pressedScale: reduceMotion ? 1 : 0.94, haptic: .lightImpact))
            .contextMenu { fallbackContextMenuItems }
            .accessibilityHint("轻点查看任务步骤与审批")
            .accessibilityIdentifier("topbar-device-task")
        } else if case let .approval(_, _, _, .some(notice)) = state {
            dockButtonContent
                .simultaneousGesture(dismissGesture)
                .accessibilityAction(named: Text("收起按钮")) {
                    if let dismissID = state.dismissID { onDismiss(dismissID) }
                }
                .contextMenu {
                    fallbackContextMenuItems
                } preview: {
                    noticePreview(notice)
                }
        } else {
            dockButtonContent
                .simultaneousGesture(dismissGesture)
                .accessibilityAction(named: Text("收起按钮")) {
                    if let dismissID = state.dismissID { onDismiss(dismissID) }
                }
                .contextMenu {
                    fallbackContextMenuItems
                }
        }
    }

    @ViewBuilder
    private var fallbackContextMenuItems: some View {
        Button("产物架", systemImage: "tray.full", action: onOpenShelf)
        exportMenu
        Button("新话题", systemImage: "plus.message", action: onNewConversation)
    }

    private var exportMenu: some View {
        Menu {
            ForEach(IOSConversationExportFormat.allCases) { format in
                Button(format.title, systemImage: format.systemImage) {
                    onExportConversation(format)
                }
            }
        } label: {
            Label("导出对话", systemImage: "square.and.arrow.up")
        }
    }

    @ViewBuilder
    private var dockButtonContent: some View {
        let diameter = ChatTopBarLayout.toolbarButtonDiameter
        Button(action: onTap) {
            Image(systemName: symbolName)
                .symbolRenderingMode(.monochrome)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(symbolTint)
                .contentTransition(.opacity)
                .rotationEffect(.degrees(reduceMotion ? 0 : whisperRotation))
                .scaleEffect(reduceMotion ? 1.0 : microScale)
                .offset(y: reduceMotion ? 0 : microOffsetY)
                .frame(width: diameter, height: diameter)
                .modifier(ChatToolbarCircleGlass())
                .overlay {
                    if case .approval = state {
                        Circle()
                            .strokeBorder(AmberTheme.accent.opacity(0.45), lineWidth: 1.5)
                            .frame(width: diameter, height: diameter)
                            .allowsHitTesting(false)
                    } else if isRemoteRunningArcActive {
                        Circle()
                            .trim(from: 0.0, to: 0.34)
                            .stroke(AmberTheme.accent, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .padding(1.5)
                            .frame(width: diameter, height: diameter)
                            .allowsHitTesting(false)
                    } else if !reduceMotion, let dewdropArcKey {
                        DewdropCountdownArc(expiresAt: dewdropArcKey.expiresAt)
                            .frame(width: diameter, height: diameter)
                            .id(dewdropArcKey)
                    }
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Circle())
        }
        .buttonStyle(AmberPressFeedbackStyle(pressedScale: reduceMotion ? 1 : 0.9, haptic: .lightImpact))
        .offset(y: swipeMetrics.offsetY)
        .scaleEffect(swipeMetrics.scale)
        .opacity(swipeMetrics.opacity)
        .onChange(of: swipeMetrics.crossedThreshold) { _, crossed in
            if crossed { AmberHaptics.trigger(.rigidImpact) }
        }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(accessibilityHint)
        .accessibilityIdentifier("topbar-dock")
    }

    private func noticePreview(_ notice: ConversationActivityNotice) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(notice.title, systemImage: "bubble.left.fill")
                .font(.headline)
                .lineLimit(1)
            Text(loadedPreview ?? notice.preview ?? "没有可预览的文字")
                .font(.body)
                .foregroundStyle(AmberTheme.foreground)
                .lineLimit(12)
                .frame(maxWidth: 320, alignment: .leading)
        }
        .padding(16)
        .frame(maxHeight: 300, alignment: .topLeading)
    }

    private var isRemoteRunningArcActive: Bool {
        if case let .crossDeviceContinuity(candidate) = state, candidate.isRemoteRunning {
            return true
        }
        return false
    }

    private var symbolName: String {
        switch state {
        case .hidden, .deviceTask:
            return ""
        case .approval:
            return "checkmark.shield"
        case .emergencyStop:
            return "stop.fill"
        case .retry:
            return "arrow.clockwise"
        case .crossDeviceContinuity(let candidate):
            return candidate.deviceSymbolName
        case .dewdrop(let kind):
            return kind.symbolName
        case .whisper:
            return "sparkle"
        case .afterglow:
            return "bookmark"
        case .offscreenArtifact:
            return "square.stack.3d.up"
        }
    }

    private var symbolTint: Color {
        switch state {
        case .approval, .whisper:
            return AmberTheme.accent
        case .emergencyStop:
            return AmberTheme.accentRed
        case .retry:
            return AmberTheme.accentAmber
        case .hidden, .deviceTask, .crossDeviceContinuity, .dewdrop, .afterglow, .offscreenArtifact:
            return AmberTheme.foreground
        }
    }

    private var accessibilityLabel: String {
        switch state {
        case .hidden, .deviceTask:
            return ""
        case .approval(_, let label, _, _):
            return label
        case .emergencyStop(_, let label):
            return label
        case .retry(_, let reason):
            return "切换备选模型重试：\(reason)"
        case .crossDeviceContinuity(let candidate):
            return "来自 \(candidate.sourceDeviceName) 的跨端接力：\(candidate.title)"
        case .dewdrop(.screenshot):
            return "刚刚截取的屏幕截图"
        case .dewdrop(.clipboard(_, let isURL)):
            return isURL ? "刚刚复制的链接" : "刚刚复制的剪贴板内容"
        case .whisper(let candidate):
            return "Amber 悄悄话：\(candidate.title)"
        case .afterglow:
            return "顺手收下刚才的对话要点"
        case .offscreenArtifact(let artifact):
            return "查看成品：\(artifact.title)"
        }
    }

    private var accessibilityHint: String {
        switch state {
        case .hidden, .deviceTask:
            return ""
        case .approval:
            return "轻点就地打开审批卡，上滑可收起，长按可打开产物架或开启新话题"
        case .emergencyStop:
            return "轻点立刻停止接管执行并保留已有结果"
        case .retry:
            return "轻点就地切换备选模型重试本轮回复，上滑可收起"
        case .crossDeviceContinuity:
            return "轻点展开跨端接力预览卡，上滑可收起，长按可打开产物架或开启新话题"
        case .dewdrop:
            return "轻点展开快捷意图选项，上滑可收起"
        case .whisper:
            return "轻点展开小纸条，上滑可收起"
        case .afterglow:
            return "轻点可提炼待办或记入记忆，上滑可收起"
        case .offscreenArtifact:
            return "轻点查看本轮刚生成的成品，上滑可收起"
        }
    }

    private var dismissGesture: some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .updating($swipeTranslation) { value, translation, _ in
                translation = value.translation
            }
            .onEnded { value in
                let metrics = Self.swipeDismissMetrics(
                    translation: value.translation,
                    reduceMotion: reduceMotion
                )
                if metrics.crossedThreshold, let dismissID = state.dismissID {
                    onDismiss(dismissID)
                }
            }
    }
}

private struct DewdropCountdownArc: View {
    let expiresAt: Date
    @State private var remainingFraction: CGFloat = 0

    var body: some View {
        Circle()
            .trim(from: 1 - remainingFraction, to: 1)
            .stroke(AmberTheme.foreground.opacity(0.18), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            .rotationEffect(.degrees(-90))
            .padding(2)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task {
                let lead = ChatTopBarDynamicSignalController.dewdropCountdownArcLeadSeconds
                let schedule = ChatTopBarTrailingDock.dewdropCountdownArcSchedule(
                    remainingSeconds: expiresAt.timeIntervalSinceNow, arcLeadSeconds: lead
                )
                try? await Task.sleep(for: .seconds(schedule.cleanDelay))
                guard !Task.isCancelled else { return }
                let remaining = min(lead, expiresAt.timeIntervalSinceNow)
                guard remaining > 0 else { return }
                remainingFraction = remaining / lead
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled else { return }
                withAnimation(.linear(duration: max(0, expiresAt.timeIntervalSinceNow))) {
                    remainingFraction = 0
                }
            }
    }
}

struct ChatDeviceTaskPanel: View {
    let store: MacGatewayStore
    let conversationID: String?
    let controller: ChatTopBarDynamicSignalController
    let close: () -> Void

    var body: some View {
        let tasks = store.tasksForDock(conversationId: conversationID)
        if let task = tasks.first(where: { $0.id == controller.selectedDeviceTaskID }) ?? tasks.first {
            let approval = store.taskApproval(task)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text(verbatim: task.statusLine)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if tasks.count > 1, let index = tasks.firstIndex(where: { $0.id == task.id }) {
                        Button {
                            controller.selectedDeviceTaskID = tasks[(index + 1) % tasks.count].id
                        } label: {
                            Text(verbatim: "\(index + 1)/\(tasks.count) ›")
                                .font(.caption.monospacedDigit().weight(.medium))
                                .foregroundStyle(tasks.contains(where: { $0.waiting && $0.id != task.id })
                                    ? MacDelegationSemanticInk.warning : AmberTheme.accent)
                                .fixedSize()
                                .frame(minWidth: 36, minHeight: 30)
                        }
                        .accessibilityLabel("切换到下一个任务")
                    }
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AmberTheme.muted)
                            .frame(width: 28, height: 30)
                    }
                    .accessibilityLabel("收起任务")
                }
                .buttonStyle(.plain)
                let steps = task.snapshot.steps ?? []
                if approval != nil || !steps.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            if let approval {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(verbatim: "本机 → \(store.approvalTarget(for: approval)) · \(approval.riskLevel)")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(approval.isHighRiskOrL3 ? MacDelegationSemanticInk.danger : AmberTheme.muted)
                                    Text(verbatim: approval.toolName.nilIfBlank ?? approval.displayToolName)
                                        .font(.footnote.weight(.semibold))
                                    Text(verbatim: approval.approvalActionSummary)
                                        .font(.footnote)
                                }
                                .foregroundStyle(AmberTheme.foreground)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                                HStack(alignment: .firstTextBaseline, spacing: 7) {
                                    Text(verbatim: "\(index + 1).")
                                        .monospacedDigit()
                                        .foregroundStyle(AmberTheme.muted)
                                    Text(verbatim: step.title)
                                        .foregroundStyle(AmberTheme.foreground)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    IOSCrossDeviceCardView.orchestrationStepIcon(for: step.status)
                                        .accessibilityLabel(step.statusDisplayText)
                                }
                                .font(.footnote)
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                    .id(approval?.sourceKey ?? task.id)
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: 240)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if let approval {
                    HStack(spacing: 10) {
                        Button("拒绝", role: .destructive) { decide("deny", approval, task) }
                            .buttonStyle(.bordered)
                        Button("验证并批准") { decide("approve", approval, task) }
                            .buttonStyle(.borderedProminent)
                            .tint(AmberTheme.accent)
                    }
                    .disabled(store.busyCrossDeviceApprovalIds.contains(approval.id))
                    if let error = store.crossDeviceApprovalError(for: approval) {
                        Text(verbatim: IOSCrossDeviceTask.displayText(error) ?? "审批未完成，请重试")
                            .font(.caption)
                            .foregroundStyle(MacDelegationSemanticInk.danger)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 16)
            .accessibilityIdentifier("topbar-device-task-panel")
        }
    }

    private func decide(_ decision: String, _ item: IOSPendingApprovalItem, _ task: IOSCrossDeviceTask) {
        Task {
            await store.resolveCrossDeviceApprovalDetailed(item: item, decision: decision,
                targetConversationId: task.conversationId, taskID: task.id)
        }
    }
}

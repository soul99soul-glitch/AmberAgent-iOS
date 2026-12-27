import Shared
import SwiftUI

// MARK: - Unified Main-Timeline Execution Target Pill (方向 1: 本机 / 云端 / Mac)

/// Execution target selected in the unified main chat composer.
/// Never switches away from the unified main timeline and never presents a `.contextMenu`.
enum AmberComposerExecutionTarget: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case local
    case cloud
    case mac

    var id: String { rawValue }

    var endpointRole: MacGatewayEndpointRole? {
        switch self {
        case .local: nil
        case .cloud: .cloud
        case .mac: .mac
        }
    }

    var shortTitle: String {
        switch self {
        case .local: IOSAppLocalization.string("本机", defaultValue: "本机")
        case .cloud: IOSAppLocalization.string("云端", defaultValue: "云端")
        case .mac: IOSAppLocalization.string("Mac", defaultValue: "Mac")
        }
    }

    var iconName: String {
        switch self {
        case .local: "iphone"
        case .cloud: "icloud"
        case .mac: "desktopcomputer"
        }
    }

    init(role: MacGatewayEndpointRole) {
        switch role {
        case .cloud: self = .cloud
        case .mac: self = .mac
        }
    }
}

enum AmberHostSwitcherPillAction: Equatable, Sendable {
    case openMultiDeviceSettings(tab: AmberMultiDeviceTab)
    case selectExecutionTarget(AmberComposerExecutionTarget)
    case exitCloudMainDialogue
}

enum AmberHostSwitcherPillPolicy {
    /// Deterministic single-hand cycle order:
    /// - 0 remotes: `[.local]`
    /// - Cloud only: `[.local, .cloud]` (`本机 ⇄ 云端`)
    /// - Mac only: `[.local, .mac]` (`本机 ⇄ Mac`)
    /// - Cloud + Mac both paired: `[.local, .cloud, .mac]` (`本机 → 云端 → Mac → 本机`)
    static func availableTargets(cloudPaired: Bool, macPaired: Bool) -> [AmberComposerExecutionTarget] {
        var targets: [AmberComposerExecutionTarget] = [.local]
        if cloudPaired { targets.append(.cloud) }
        if macPaired { targets.append(.mac) }
        return targets
    }

    static func normalizedTarget(
        _ current: AmberComposerExecutionTarget,
        cloudPaired: Bool,
        macPaired: Bool
    ) -> AmberComposerExecutionTarget {
        switch current {
        case .local:
            return .local
        case .cloud:
            return cloudPaired ? .cloud : .local
        case .mac:
            return macPaired ? .mac : .local
        }
    }

    static func resolveShortTap(
        current: AmberComposerExecutionTarget,
        cloudPaired: Bool,
        macPaired: Bool,
        isInCloudMainDialogue: Bool = false
    ) -> AmberHostSwitcherPillAction {
        if isInCloudMainDialogue {
            guard cloudPaired || macPaired else {
                return .openMultiDeviceSettings(tab: .cloud)
            }
            return .exitCloudMainDialogue
        }
        let targets = availableTargets(cloudPaired: cloudPaired, macPaired: macPaired)
        guard targets.count > 1 else {
            return .openMultiDeviceSettings(tab: .cloud)
        }
        let normalized = normalizedTarget(current, cloudPaired: cloudPaired, macPaired: macPaired)
        let currentIndex = targets.firstIndex(of: normalized) ?? 0
        let next = targets[(currentIndex + 1) % targets.count]
        return .selectExecutionTarget(next)
    }

    static func resolveLongPress(
        current: AmberComposerExecutionTarget,
        cloudPaired: Bool,
        macPaired: Bool
    ) -> AmberHostSwitcherPillAction {
        let normalized = normalizedTarget(current, cloudPaired: cloudPaired, macPaired: macPaired)
        if normalized == .mac || (!cloudPaired && macPaired) {
            return .openMultiDeviceSettings(tab: .mac)
        }
        return .openMultiDeviceSettings(tab: .cloud)
    }
}

struct AmberHostSwitcherPill: View {
    let gateway: MacGatewayStore
    var selectedTarget: AmberComposerExecutionTarget = .local
    var onSelectExecutionTarget: ((AmberComposerExecutionTarget) -> Void)? = nil
    var onExitCloudMainDialogue: (() -> Void)? = nil
    let onOpenPairingSettings: (AmberMultiDeviceTab) -> Void

    @State private var isPressed = false
    @State private var didTriggerLongPress = false

    private var cloudPaired: Bool { gateway.hasCloudConnection }
    private var macPaired: Bool { gateway.hasEffectiveMacTarget }
    private var hasAnyPaired: Bool { cloudPaired || macPaired }

    private var isInCloudMainDialogue: Bool {
        cloudPaired && gateway.isCloudMainDialogueSelected
    }

    private var effectiveTarget: AmberComposerExecutionTarget {
        AmberHostSwitcherPillPolicy.normalizedTarget(
            selectedTarget,
            cloudPaired: cloudPaired,
            macPaired: macPaired
        )
    }

    private var isHighlighted: Bool {
        isInCloudMainDialogue || effectiveTarget != .local
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: iconName)
                .font(.system(size: 11.5, weight: isHighlighted ? .semibold : .medium))
                .foregroundStyle(iconColor)

            Text(verbatim: titleText)
                .font(.system(size: 12.5, weight: isHighlighted ? .semibold : .medium))
                .foregroundStyle(titleColor)
                .lineLimit(1)

            if let dotColor = statusDotColor {
                Circle()
                    .fill(dotColor)
                    .frame(width: 5.5, height: 5.5)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 14)
        .padding(.vertical, 9.5)
        .background {
            if isHighlighted {
                Capsule(style: .continuous)
                    .fill(AmberTheme.accent.opacity(0.14))
            }
        }
        .modifier(DuetBottomCapsuleGlass(isHighlighted: isHighlighted))
        .scaleEffect(isPressed ? 0.96 : 1.0)
        .animation(.easeOut(duration: 0.14), value: isPressed)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Capsule(style: .continuous))
        .onTapGesture {
            guard !didTriggerLongPress else {
                didTriggerLongPress = false
                return
            }
            performAction(
                AmberHostSwitcherPillPolicy.resolveShortTap(
                    current: effectiveTarget,
                    cloudPaired: cloudPaired,
                    macPaired: macPaired,
                    isInCloudMainDialogue: isInCloudMainDialogue
                )
            )
        }
        .onLongPressGesture(
            minimumDuration: 0.45,
            maximumDistance: 24,
            perform: {
                didTriggerLongPress = true
                performAction(
                    AmberHostSwitcherPillPolicy.resolveLongPress(
                        current: effectiveTarget,
                        cloudPaired: cloudPaired,
                        macPaired: macPaired
                    ),
                    isLongPress: true
                )
            },
            onPressingChanged: { pressing in
                isPressed = pressing
                if pressing {
                    didTriggerLongPress = false
                }
            }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityAction(named: Text(accessibilitySecondaryActionTitle)) {
            performAction(
                AmberHostSwitcherPillPolicy.resolveLongPress(
                    current: effectiveTarget,
                    cloudPaired: cloudPaired,
                    macPaired: macPaired
                ),
                isLongPress: true
            )
        }
        .accessibilityIdentifier("chat.duet.hostSwitcherPill")
    }

    private func performAction(_ action: AmberHostSwitcherPillAction, isLongPress: Bool = false) {
        switch action {
        case .openMultiDeviceSettings(let tab):
            AmberHaptics.trigger(isLongPress ? .mediumImpact : .selection)
            onOpenPairingSettings(tab)
        case .selectExecutionTarget(let target):
            AmberHaptics.trigger(.selection)
            onSelectExecutionTarget?(target)
        case .exitCloudMainDialogue:
            AmberHaptics.trigger(.mediumImpact)
            onExitCloudMainDialogue?()
        }
    }

    private var iconName: String {
        if !hasAnyPaired {
            return "laptopcomputer.and.iphone"
        }
        if isInCloudMainDialogue {
            return "icloud"
        }
        return effectiveTarget.iconName
    }

    private var titleText: String {
        if !hasAnyPaired {
            return macGatewayL("多终端")
        }
        if isInCloudMainDialogue {
            return macGatewayL("云端")
        }
        return effectiveTarget.shortTitle
    }

    private var titleColor: Color {
        if !hasAnyPaired {
            return AmberTheme.muted
        }
        if isHighlighted {
            return AmberTheme.accent
        }
        return AmberTheme.foreground
    }

    private var iconColor: Color {
        if !hasAnyPaired {
            return AmberTheme.muted
        }
        if isHighlighted {
            return AmberTheme.accent
        }
        return AmberTheme.foreground2
    }

    private var statusDotColor: Color? {
        guard hasAnyPaired else { return nil }
        if isInCloudMainDialogue {
            return gateway.endpointHealth(for: .cloud).semanticDotColor
        }
        switch effectiveTarget {
        case .cloud:
            return gateway.endpointHealth(for: .cloud).semanticDotColor
        case .mac:
            if gateway.shouldRouteMacThroughCloud {
                return AmberTheme.accentGreen.opacity(0.85)
            }
            return gateway.endpointHealth(for: .mac).semanticDotColor
        case .local:
            let cloudHealth = cloudPaired ? gateway.endpointHealth(for: .cloud) : nil
            let macHealth = macPaired ? gateway.endpointHealth(for: .mac) : nil
            if cloudHealth?.isReady == true || macHealth?.isReady == true {
                return AmberTheme.accentGreen.opacity(0.75)
            }
            if case .checking = cloudHealth { return AmberTheme.accentAmber.opacity(0.75) }
            if case .checking = macHealth { return AmberTheme.accentAmber.opacity(0.75) }
            return AmberTheme.accentRed.opacity(0.75)
        }
    }

    private var accessibilityLabelText: String {
        if !hasAnyPaired {
            return macGatewayL("Amber 多终端，尚未配对，点按打开配对设置")
        }
        if isInCloudMainDialogue {
            return macGatewayL("当前位于云端常驻对话，点按返回统一主时间线，长按打开 Amber 多终端设置")
        }
        let nextAction = AmberHostSwitcherPillPolicy.resolveShortTap(
            current: effectiveTarget,
            cloudPaired: cloudPaired,
            macPaired: macPaired
        )
        let nextLabel: String = if case .selectExecutionTarget(let next) = nextAction {
            next.shortTitle
        } else {
            macGatewayL("下一终端")
        }
        return macGatewayL("当前执行去向：\(effectiveTarget.shortTitle)，点按切换到 \(nextLabel)，长按打开 Amber 多终端设置")
    }

    private var accessibilitySecondaryActionTitle: String {
        macGatewayL("打开 Amber 多终端设置")
    }
}

extension MacGatewayCloudDialogueSessionHealth {
    var semanticDotColor: Color {
        switch self {
        case .ready:
            return AmberTheme.accentGreen
        case .checking, .actionRequired:
            return AmberTheme.accentAmber
        case .unavailable:
            return AmberTheme.accentRed
        case .unpaired:
            return AmberTheme.muted.opacity(0.55)
        }
    }
}

// MARK: - Inline Paired Cloud Main Dialogue View (Embedded in ChatView)

@MainActor
final class AmberCloudTimelineScrollCoordinator {
    private weak var scrollView: UIScrollView?
    private var lastAdjustedBottomInset: CGFloat = 0
    private var lastViewportHeight: CGFloat = 0
    private var lastContentHeight: CGFloat = 0
    private(set) var isPinnedToBottom: Bool = true
    private var isShowingHistoricalSignal = false

    func setHistoricalSignalFocused(_ focused: Bool) {
        isShowingHistoricalSignal = focused
        if focused { isPinnedToBottom = false }
    }

    func resolve(_ scrollView: UIScrollView) {
        let isNew = self.scrollView !== scrollView
        self.scrollView = scrollView
        if isNew {
            lastAdjustedBottomInset = scrollView.adjustedContentInset.bottom
            lastViewportHeight = scrollView.bounds.height
            lastContentHeight = scrollView.contentSize.height
            if isPinnedToBottom {
                scrollToBottom()
            }
        }
    }

    func scrollToBottom() {
        isPinnedToBottom = true
        applyBottomOffsetIfNeeded()
        DispatchQueue.main.async { [weak self] in
            self?.applyBottomOffsetIfNeeded()
        }
    }

    private func applyBottomOffsetIfNeeded() {
        guard isPinnedToBottom, let scrollView else { return }
        scrollView.layoutIfNeeded()
        let targetY = bottomTarget(in: scrollView)
        if abs(scrollView.contentOffset.y - targetY) > 0.5 {
            scrollView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
        }
        lastAdjustedBottomInset = scrollView.adjustedContentInset.bottom
        lastViewportHeight = scrollView.bounds.height
        lastContentHeight = scrollView.contentSize.height
    }

    func handleMetricsChanged() {
        guard let scrollView else { return }
        let currentVisibleHeight = max(
            1,
            scrollView.bounds.height - scrollView.adjustedContentInset.top - scrollView.adjustedContentInset.bottom
        )
        let previousVisibleHeight = max(
            1,
            lastViewportHeight - scrollView.adjustedContentInset.top - lastAdjustedBottomInset
        )
        let shrinkDelta = max(0, previousVisibleHeight - currentVisibleHeight)
        let contentGrowthDelta = max(0, scrollView.contentSize.height - lastContentHeight)
        let currentDistance = distanceToBottom(in: scrollView)
        let distanceBeforeChange = max(0, currentDistance - shrinkDelta - contentGrowthDelta)
        let userInteracting = scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating

        lastAdjustedBottomInset = scrollView.adjustedContentInset.bottom
        lastViewportHeight = scrollView.bounds.height
        lastContentHeight = scrollView.contentSize.height

        guard !isShowingHistoricalSignal else { return }
        if !userInteracting && (isPinnedToBottom || distanceBeforeChange <= NativeTimelineScrollCore.resumeEpsilon) {
            isPinnedToBottom = true
            let targetY = bottomTarget(in: scrollView)
            if abs(scrollView.contentOffset.y - targetY) > 0.5 {
                scrollView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
            }
        } else {
            isPinnedToBottom = currentDistance <= NativeTimelineScrollCore.resumeEpsilon
        }
    }

    private func bottomTarget(in scrollView: UIScrollView) -> CGFloat {
        max(
            -scrollView.adjustedContentInset.top,
            scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
        )
    }

    private func distanceToBottom(in scrollView: UIScrollView) -> CGFloat {
        let visibleHeight = max(
            1,
            scrollView.bounds.height - scrollView.adjustedContentInset.top - scrollView.adjustedContentInset.bottom
        )
        let visibleMaxY = scrollView.contentOffset.y + scrollView.adjustedContentInset.top + visibleHeight
        return max(0, scrollView.contentSize.height - visibleMaxY)
    }
}

struct AmberCloudTaskProgressRowView: View {
    let headline: String
    let isLive: Bool
    var outcome: MacGatewayCloudDialogueOutcome? = nil
    var showsActions: Bool = false
    var onSupplement: (() -> Void)? = nil
    var onStop: (() -> Void)? = nil
    var animationTimeOverride: TimeInterval? = nil
    var waitingAfterAck = false
    @State private var continuationTitle: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var dotColor: Color {
        if isLive {
            return AmberTheme.accent
        }
        switch outcome {
        case .completed, .none:
            return AmberTheme.muted2
        case .blocked, .cancelled, .unknown:
            return AmberTheme.accentAmber
        case .failed:
            return AmberTheme.accentRed
        }
    }

    private var lineColor: Color {
        if isLive {
            return AmberTheme.foreground
        }
        switch outcome {
        case .completed, .none:
            return AmberTheme.muted
        case .blocked, .cancelled, .unknown:
            return AmberTheme.accentAmber
        case .failed:
            return AmberTheme.accentRed
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            ChatTaskProgressDot(
                tint: dotColor,
                isLive: isLive,
                reduceMotion: reduceMotion,
                timeOverride: animationTimeOverride
            )

            ChatStatusHeadlineSlot(
                headline: waitingAfterAck ? (continuationTitle ?? headline) : headline,
                isLive: isLive,
                foregroundColor: lineColor,
                shimmerAccentColor: dotColor,
                reduceMotion: reduceMotion,
                animationTimeOverride: animationTimeOverride
            )

            Spacer(minLength: 4)

            if showsActions {
                if let onSupplement {
                    Button(macGatewayL("补充")) {
                        onSupplement()
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AmberTheme.accent)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(AmberTheme.accent.opacity(0.12), in: Capsule(style: .continuous))
                    .buttonStyle(.plain)
                }

                if let onStop {
                    Button(macGatewayL("停止")) {
                        onStop()
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AmberTheme.accentRed)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(AmberTheme.accentRed.opacity(0.12), in: Capsule(style: .continuous))
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(
            maxWidth: .infinity,
            minHeight: ChatStatusHeadlineSlot.rowHeight,
            maxHeight: ChatStatusHeadlineSlot.rowHeight,
            alignment: .leading
        )
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat.cloudMainDialogue.statusLine")
        .task(id: waitingAfterAck) {
            guard waitingAfterAck else { return }
            let start = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                continuationTitle = InlineReplyStatus.writing(elapsed: elapsed, thinking: true)
                try? await Task.sleep(for: .seconds(IOS_INLINE_STATUS_MIN_UPDATE_INTERVAL_SECONDS))
            }
        }
    }
}

struct AmberInlineCloudMainDialogueView: View {
    let store: MacGatewayStore
    let topInset: CGFloat
    var isInputFocused: Bool = false
    let onOpenPairingSettings: () -> Void
    var onDismissKeyboard: (() -> Void)? = nil

    @State private var scopedHistory = ScopedCloudDialogueHistory()
    private var readScope: MacGatewayDialogueReadScope? {
        MacGatewayDialogueReadScope(store: store, conversationId: store.cloudMainConversationScope)
    }

    @Environment(\.scenePhase) private var scenePhase

    @ObservedObject private var proactiveStore = CloudProactiveStore.shared
    @State private var scrollCoordinator = AmberCloudTimelineScrollCoordinator()
    @State private var hasCompletedInitialAppear = false
    @State private var reactionError: String?
    @State private var highlightedProactiveEventId: String?
    @State private var highlightClearTask: Task<Void, Never>?

    private struct PendingProactiveSheetItem: Identifiable, Equatable {
        let id: String
    }

    private struct CloudDialogueRowLookup {
        private let followupsByEventId: [String: MacGatewayCloudDialogueFollowupRecord]
        private let followupsByRequestId: [String: MacGatewayCloudDialogueFollowupRecord]
        private let mainSubmissionRequestIdByEventId: [String: String]

        init(
            followups: [MacGatewayCloudDialogueFollowupRecord],
            submissions: [MacGatewayCloudDialoguePersistedSubmission]
        ) {
            var byEventId: [String: MacGatewayCloudDialogueFollowupRecord] = [:]
            byEventId.reserveCapacity(followups.count)
            var byRequestId: [String: MacGatewayCloudDialogueFollowupRecord] = [:]
            byRequestId.reserveCapacity(followups.count)
            for followup in followups {
                if let eventId = followup.eventId, byEventId[eventId] == nil {
                    byEventId[eventId] = followup
                }
                if byRequestId[followup.requestId] == nil {
                    byRequestId[followup.requestId] = followup
                }
            }
            var mainByEventId: [String: String] = [:]
            mainByEventId.reserveCapacity(submissions.count)
            for submission in submissions where submission.kind == .mainMessage {
                if let eventId = submission.receipt?.eventId, mainByEventId[eventId] == nil {
                    mainByEventId[eventId] = submission.requestId
                }
            }
            self.followupsByEventId = byEventId
            self.followupsByRequestId = byRequestId
            self.mainSubmissionRequestIdByEventId = mainByEventId
        }

        func followup(for event: MacGatewayCloudDialogueEvent) -> MacGatewayCloudDialogueFollowupRecord? {
            if let byEvent = followupsByEventId[event.id] {
                return byEvent
            }
            if let rawRequestId = event.causedByRequestId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawRequestId.isEmpty,
               let byRequest = followupsByRequestId[rawRequestId] {
                return byRequest
            }
            return nil
        }

        func userSendEntranceKey(for event: MacGatewayCloudDialogueEvent) -> String? {
            switch event.kind {
            case .userMessage:
                return mainSubmissionRequestIdByEventId[event.id].map { "cloud-user:\($0)" }
            case .followup:
                return followup(for: event).map { "cloud-user:\($0.requestId)" }
            default:
                return nil
            }
        }
    }

    private static func continuationEventIds(in publicEvents: [MacGatewayCloudDialogueEvent]) -> Set<String> {
        var result = Set<String>()
        var previousAssistantTopic: String?
        for event in publicEvents {
            if event.kind == .proactiveMessage {
                continue
            }
            if event.role == "user" || event.kind == .userMessage || event.kind == .followup {
                previousAssistantTopic = nil
            } else if event.role == "assistant" {
                if previousAssistantTopic == event.topicId { result.insert(event.id) }
                previousAssistantTopic = event.topicId
            }
        }
        return result
    }

    private func pendingTimelineEventId(in events: [MacGatewayCloudDialogueEvent]) -> String? {
        guard let signalId = proactiveStore.pendingSignalId else { return nil }
        return events.last(where: { $0.proactiveSignalId == signalId })?.timelineOrigin.canonicalKey
    }

    private var pendingProactiveSheetBinding: Binding<PendingProactiveSheetItem?> {
        let presentedId = proactiveStore.pendingSignalId
        return Binding(
            get: { presentedId.map { PendingProactiveSheetItem(id: $0) } },
            set: { item in
                if item == nil, let presentedId { proactiveStore.dismissSignal(presentedId) }
            }
        )
    }

    private struct CloudTailStatusRowItem: Identifiable {
        let id: String
        let headline: String
        let isLive: Bool
        let outcome: MacGatewayCloudDialogueOutcome?
        let workItemId: String?
        let showsActions: Bool
        let needsOutcomeUnknownAction: Bool
    }

    private var liveProgressItems: [MacGatewayCloudDialogueWorkItemProgress] {
        store.liveCloudDialogueProgressItems
    }

    private func tailStatusItems(for liveItems: [MacGatewayCloudDialogueWorkItemProgress]) -> [CloudTailStatusRowItem] {
        if !liveItems.isEmpty {
            return liveItems.enumerated().map { index, progress in
                CloudTailStatusRowItem(
                    id: index == 0 ? "cloud-status-primary" : "cloud-status-\(progress.workItemId)",
                    headline: store.cloudPersonaHeadline(for: progress),
                    isLive: progress.isLive,
                    outcome: progress.outcome,
                    workItemId: progress.workItemId,
                    showsActions: progress.isLive && !progress.isStopRequested && !progress.needsOutcomeUnknownAction,
                    needsOutcomeUnknownAction: progress.needsOutcomeUnknownAction
                )
            }
        }
        if store.isAwaitingCloudMainReply {
            return [
                CloudTailStatusRowItem(
                    id: "cloud-status-primary",
                    headline: store.cloudPersonaStatus.phrase ?? macGatewayL("正在思考"),
                    isLive: true,
                    outcome: nil,
                    workItemId: nil,
                    showsActions: false,
                    needsOutcomeUnknownAction: false
                )
            ]
        }
        return []
    }

    private var unmergedMainSubmissions: [MacGatewayCloudDialoguePersistedSubmission] {
        let scopedUserIDs = Set(scopedHistory.rows(in: readScope).filter { $0.kind == .userMessage }.map(\.id))
        return store.unmergedCloudMainSubmissions.filter { submission in
            if submission.isUnifiedDelegation { return false }
            if let id = submission.receipt?.eventId, scopedUserIDs.contains(id) { return false }
            return true
        }
    }

    private var unmergedFollowups: [MacGatewayCloudDialogueFollowupRecord] {
        store.unmergedCloudDialogueFollowups
    }

    private func scrollTailToken(
        lastEvent: MacGatewayCloudDialogueEvent?,
        liveProgress: MacGatewayCloudDialogueWorkItemProgress?,
        pendingMainCount: Int,
        pendingFollowupCount: Int
    ) -> String {
        let liveSeq = liveProgress?.lastEventSeq ?? 0
        let liveStatus = liveProgress?.displaySingleLine ?? ""
        return "\(lastEvent?.id ?? "none"):\(lastEvent?.seq ?? 0):\(pendingMainCount):\(pendingFollowupCount):\(liveSeq):\(liveStatus):\(store.isAwaitingCloudMainReply):\(isInputFocused)"
    }

    var body: some View {
        let publicEvents = store.cloudDialogueVisibleEvents
        let events = scopedHistory.mainTimeline(publicEvents: publicEvents, scope: readScope)
        let continuationIDs = Self.continuationEventIds(in: publicEvents)
        let pendingMain = unmergedMainSubmissions
        let pendingFollowups = unmergedFollowups
        let liveItems = liveProgressItems
        let tailItems = tailStatusItems(for: liveItems)
        let pendingEventId = pendingTimelineEventId(in: events)
        let tailToken = scrollTailToken(
            lastEvent: events.last,
            liveProgress: liveItems.first,
            pendingMainCount: pendingMain.count,
            pendingFollowupCount: pendingFollowups.count
        )
        let rowLookup = CloudDialogueRowLookup(
            followups: store.cloudDialogueFollowups,
            submissions: store.cloudDialogueSubmissions
        )
        let visibleOriginSet = Set(events.map(\.timelineOrigin))
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    cloudHostHeaderBanner

                    if events.isEmpty
                        && pendingMain.isEmpty
                        && pendingFollowups.isEmpty
                        && liveItems.isEmpty
                        && !store.isAwaitingCloudMainReply {
                        emptyCloudConversationCard
                    } else {
                        ForEach(events, id: \.timelineOrigin) { event in
                            cloudEventBubble(
                                event,
                                isAssistantContinuation: continuationIDs.contains(event.id),
                                rowLookup: rowLookup,
                                visibleOrigins: visibleOriginSet,
                                proxy: proxy
                            )
                                .chatLiveEntrance(key: "cloud-entry:\(event.id)", isLive: store.cloudDialogueEntranceEventIds.contains(event.id)) {
                                    store.cloudDialogueEntranceEventIds.remove(event.id)
                                }
                                .id(event.timelineOrigin.canonicalKey)
                        }

                        ForEach(pendingMain) { submission in
                            pendingMainSubmissionBubble(submission)
                                .id("cloud-main-sub-\(submission.requestId)")
                        }

                        ForEach(pendingFollowups) { followup in
                            followupBubble(followup)
                                .id("cloud-followup-\(followup.requestId)")
                        }

                        if !tailItems.isEmpty {
                            liveProgressSection(items: tailItems)
                                .id("cloud-tail-status")
                        }
                    }

                    Color.clear
                        .frame(height: 12)
                        .id("cloud-dialogue-bottom-anchor")
                }
                .padding(.horizontal, ChatLayout.timelineHorizontalInset)
                .padding(.top, 14 + max(8, topInset))
                .background {
                    NativeTimelineScrollViewResolver(
                        onResolve: { scrollView in
                            scrollCoordinator.resolve(scrollView)
                        },
                        onMetricsChanged: {
                            scrollCoordinator.handleMetricsChanged()
                        },
                        onDismissKeyboard: onDismissKeyboard
                    )
                }
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
            .modifier(
                ChatSizeChangesPinModifier(
                    preservesScrollIdentity: true,
                    enabled: scrollCoordinator.isPinnedToBottom
                )
            )
            .scrollEdgeEffectStyle(.soft, for: .top)
            .scrollDismissesKeyboard(.interactively)
            .contentShape(Rectangle())
            .simultaneousGesture(
                TapGesture().onEnded {
                    onDismissKeyboard?()
                }
            )
            .onAppear {
                store.startCloudDialoguePollingIfNeeded()
                Task {
                    if store.cloudConfig == nil {
                        await store.refreshCloudConfig()
                    }
                    _ = await store.pollCloudDialogueEvents()
                }
                if let eventId = pendingEventId {
                    focusProactiveEvent(eventId, proxy: proxy)
                } else if !hasCompletedInitialAppear, proactiveStore.pendingSignalId == nil {
                    // 首次出现依赖 .defaultScrollAnchor(.bottom, for: .initialOffset) 与
                    // scrollCoordinator.resolve 落底；从设置等页返回时保留原滚动位置，
                    // 不在 onAppear 中同步触发 LazyVStack 全量 scrollTo + layoutIfNeeded。
                    scrollCoordinator.setHistoricalSignalFocused(false)
                }
                hasCompletedInitialAppear = true
            }
            .onChange(of: tailToken) { _, _ in
                guard proactiveStore.pendingSignalId == nil, scrollCoordinator.isPinnedToBottom else { return }
                withAnimation(.easeOut(duration: 0.18)) {
                    proxy.scrollTo("cloud-dialogue-bottom-anchor", anchor: .bottom)
                }
                scrollCoordinator.scrollToBottom()
            }
            .onChange(of: pendingEventId) { _, eventId in
                if let eventId {
                    focusProactiveEvent(eventId, proxy: proxy)
                } else {
                    scrollCoordinator.setHistoricalSignalFocused(false)
                }
            }
        }
        .alert(macGatewayL("表情回应未能应用"), isPresented: Binding(get: { reactionError != nil }, set: { if !$0 { reactionError = nil } })) {
            Button(macGatewayL("好")) { reactionError = nil }
        } message: {
            Text(verbatim: reactionError ?? "")
        }
        .sheet(item: pendingProactiveSheetBinding) { item in
            CloudProactiveSignalDetailSheet(signalId: item.id, store: proactiveStore)
        }
        .onDisappear {
            store.cloudDialogueEntranceEventIds.removeAll()
            highlightClearTask?.cancel()
            highlightClearTask = nil
            highlightedProactiveEventId = nil
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { store.cloudDialogueEntranceEventIds.removeAll() }
        }
        .modifier(ScopedCloudDialoguePolling(store: store, scope: readScope, history: scopedHistory))
        .modifier(ChatCompletionFeedbackVisibility(owner: store.cloudCompletionFeedback,
            isVisible: scenePhase == .active && store.isCloudMainDialogueSelected))
        .accessibilityIdentifier("chat.cloudMainDialogue.inlineView")
    }

    private func focusProactiveEvent(_ eventId: String, proxy: ScrollViewProxy) {
        scrollCoordinator.setHistoricalSignalFocused(true)
        withAnimation(.easeInOut(duration: 0.25)) {
            proxy.scrollTo(eventId, anchor: .center)
        }
        highlightedProactiveEventId = eventId
        highlightClearTask?.cancel()
        highlightClearTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            if highlightedProactiveEventId == eventId {
                highlightedProactiveEventId = nil
            }
        }
    }

    private var cloudHostHeaderBanner: some View {
        let sessionHealth = store.cloudDialogueSessionHealth
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Circle()
                    .fill(sessionHealth.semanticDotColor)
                    .frame(width: 6.5, height: 6.5)

                Text(
                    store.connection.map { "Amber · 云端 · \($0.name)" }
                        ?? IOSAppLocalization.string("Amber · 云端", defaultValue: "Amber · 云端")
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(AmberTheme.foreground2)
                .lineLimit(1)

                Spacer(minLength: 6)

                Button {
                    Task {
                        await store.refresh()
                        _ = await store.pollCloudDialogueEvents()
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AmberTheme.muted)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(IOSAppLocalization.string("刷新云端对话", defaultValue: "刷新云端对话"))

                Button {
                    onOpenPairingSettings()
                } label: {
                    Text(IOSAppLocalization.string("云端设置", defaultValue: "云端设置"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AmberTheme.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(AmberTheme.accent.opacity(0.12), in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
            }

            if !sessionHealth.isReady {
                Text(verbatim: sessionHealth.statusText)
                    .font(.caption2)
                    .foregroundStyle(sessionHealth == .checking ? AmberTheme.muted : AmberTheme.accentAmber)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(AmberTheme.borderSoft, lineWidth: 0.75)
        }
    }

    private func liveProgressSection(items: [CloudTailStatusRowItem]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 6) {
                    AmberCloudTaskProgressRowView(
                        headline: item.headline,
                        isLive: item.isLive,
                        outcome: item.outcome,
                        showsActions: item.showsActions,
                        onSupplement: item.workItemId.map { workItemId in
                            { store.selectedCloudDialogueWorkItemId = workItemId }
                        },
                        onStop: item.workItemId.map { workItemId in
                            { Task { _ = await store.stopCloudWorkItem(workItemId: workItemId) } }
                        },
                        waitingAfterAck: item.workItemId == nil && store.cloudDialogueVisibleEvents.last?.isUpfrontAcknowledgement == true
                    )
                    if item.needsOutcomeUnknownAction, let workItemId = item.workItemId {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) {
                                outcomeUnknownActionPill(macGatewayL("重查状态"), tint: AmberTheme.accent, isProminent: true) {
                                    Task { _ = await store.recheckOutcomeUnknownCloudWorkItem(workItemId: workItemId) }
                                }
                                Spacer(minLength: 6)
                                outcomeUnknownActionPill(macGatewayL("确认未执行后重试"), tint: MacDelegationSemanticInk.warning, fillTint: AmberTheme.accentAmber) {
                                    Task { _ = await store.retryOutcomeUnknownCloudWorkItem(workItemId: workItemId) }
                                }
                                outcomeUnknownActionPill(macGatewayL("放弃"), tint: AmberTheme.muted) {
                                    _ = store.abandonOutcomeUnknownCloudWorkItem(workItemId: workItemId)
                                }
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                outcomeUnknownActionPill(macGatewayL("重查状态"), tint: AmberTheme.accent, isProminent: true) {
                                    Task { _ = await store.recheckOutcomeUnknownCloudWorkItem(workItemId: workItemId) }
                                }
                                HStack(spacing: 8) {
                                    outcomeUnknownActionPill(macGatewayL("确认未执行后重试"), tint: MacDelegationSemanticInk.warning, fillTint: AmberTheme.accentAmber) {
                                        Task { _ = await store.retryOutcomeUnknownCloudWorkItem(workItemId: workItemId) }
                                    }
                                    outcomeUnknownActionPill(macGatewayL("放弃"), tint: AmberTheme.muted) {
                                        _ = store.abandonOutcomeUnknownCloudWorkItem(workItemId: workItemId)
                                    }
                                }
                            }
                        }
                        .padding(.leading, 4)
                    }
                }
            }
        }
    }

    private func outcomeUnknownActionPill(
        _ title: String,
        tint: Color,
        fillTint: Color? = nil,
        isProminent: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isProminent ? AmberTheme.accentInk : tint)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 12)
                .frame(minHeight: 32)
                .background(
                    isProminent ? tint : (fillTint ?? tint).opacity(0.12),
                    in: Capsule(style: .continuous)
                )
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var emptyCloudConversationCard: some View {
        let soul = AgentSoulStore.shared
        let health = store.cloudDialogueSessionHealth
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: health.isReady ? "icloud.fill" : "exclamationmark.icloud.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(health.semanticDotColor)
                Text("\(soul.displayName) · \(health.isReady ? macGatewayL("云端真身在线") : health.statusText)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
            }

            if !health.isReady {
                Text(verbatim: health.statusText)
                    .font(.footnote)
                    .foregroundStyle(AmberTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    onOpenPairingSettings()
                } label: {
                    Text(macGatewayL("前往云端配置"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AmberTheme.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(AmberTheme.accent.opacity(0.12), in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
            } else {
                Text(
                    IOSAppLocalization.string(
                        "当前主界面已直连 24h 云端真身，共享同一份形象人设。直接在下方输入框发消息即可交代长任务或连续对话；长按右下角「云端」胶囊可随时切回本机。",
                        defaultValue: "当前主界面已直连 24h 云端真身，共享同一份形象人设。直接在下方输入框发消息即可交代长任务或连续对话；长按右下角「云端」胶囊可随时切回本机。"
                    )
                )
                .font(.footnote)
                .foregroundStyle(AmberTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(AmberTheme.borderSoft, lineWidth: 0.8)
        }
        .padding(.top, 8)
    }

    private func pendingMainSubmissionBubble(_ submission: MacGatewayCloudDialoguePersistedSubmission) -> some View {
        ChatUserMessageRow {
            ChatUserBubble(text: submission.text ?? "")
            if let statusText = pendingSubmissionStatusText(submission) {
                Text(verbatim: statusText)
                    .font(.caption2)
                    .foregroundStyle((submission.lastError != nil && !submission.isAwaitingReceiptConfirmation) ? AmberTheme.accentRed : AmberTheme.muted)
            }
        }
        .chatUserSendEntrance(key: "cloud-user:\(submission.requestId)")
    }

    private func pendingSubmissionStatusText(_ submission: MacGatewayCloudDialoguePersistedSubmission) -> String? {
        if let receipt = submission.receipt {
            return receipt.state == .received ? nil : receipt.state.displayBadgeText
        }
        if store.busyCloudDialogueRequestIds.contains(submission.requestId) {
            return nil
        }
        if submission.isAwaitingReceiptConfirmation {
            return macGatewayL("已提交 · 待确认")
        }
        return submission.lastError ?? macGatewayL("未执行")
    }

    private var awaitingCloudReplyRow: some View {
        AmberCloudTaskProgressRowView(
            headline: store.cloudPersonaStatus.phrase ?? macGatewayL("正在思考"),
            isLive: true
        )
    }

    @ViewBuilder
    private func cloudEventBubble(
        _ event: MacGatewayCloudDialogueEvent,
        isAssistantContinuation: Bool,
        rowLookup: CloudDialogueRowLookup,
        visibleOrigins: Set<MacGatewayMessageOriginRef>,
        proxy: ScrollViewProxy
    ) -> some View {
        let originKey = event.timelineOrigin.canonicalKey
        let reactions = store.cloudReactions(for: event)
        let canReply = event.supportsMessageInteraction && event.timelineOrigin.conversationId == store.cloudMainConversationScope
            && store.cloudDialogueFeatureSupport.replyRef
        let canReact = [.assistantReply, .taskResult, .proactiveMessage].contains(event.kind) && store.cloudDialogueFeatureSupport.reaction
        let onTapQuote: (MacGatewayCloudDialogueReplyTo) -> Bool = { replyTo in
            if visibleOrigins.contains(replyTo.originRef) {
                focusProactiveEvent(replyTo.originRef.canonicalKey, proxy: proxy)
                return true
            }
            return false
        }
        let onToggleReaction: (String) -> Void = { emoji in
            let current = reactions[MacGatewayMessageReactionConstants.actorUser]?.emoji
            let next: String? = (current == emoji) ? nil : emoji
            Task { @MainActor in
                switch await store.setCloudMessageReaction(for: event, emoji: next) {
                case .failure(let error) where !(error is CancellationError):
                    reactionError = error.localizedDescription
                case .success(let result) where result.conflict:
                    reactionError = macGatewayL("另一台设备已更改回应，已显示最新状态。")
                default:
                    break
                }
            }
        }
        if event.requiresConversationScope {
            ScopedCloudDialogueRow(event: event, store: store, history: scopedHistory,
                                   onReply: { store.startCloudReply(to: event) }, onTapQuote: onTapQuote)
        } else if event.kind == .proactiveMessage {
            CloudProactiveCardView(
                event: event,
                isHighlighted: highlightedProactiveEventId == originKey,
                store: proactiveStore,
                reactions: reactions,
                targetCanonicalKey: originKey,
                animatedReactionKeys: store.cloudDialogueAnimatedReactionKeys,
                reactionNotice: store.cloudDialogueReactionNotice,
                canReply: canReply,
                canReact: canReact,
                onReply: { store.startCloudReply(to: event) },
                onToggleReaction: onToggleReaction,
                onTapQuote: onTapQuote
            )
        } else {
            let followup = rowLookup.followup(for: event)
            CloudDialogueMessageRow(
                event: event,
                text: store.cloudDialogueDisplayText(for: event),
                feedback: store.cloudCompletionFeedback,
                followupStatus: event.kind == .followup ? followup.map {
                    $0.deliveryStatus(isSending: store.busyCloudDialogueRequestIds.contains($0.requestId))
                } : nil,
                isFollowupCancelled: followup?.state == .cancelled,
                isAssistantContinuation: isAssistantContinuation,
                userSendEntranceKey: rowLookup.userSendEntranceKey(for: event),
                isHighlighted: highlightedProactiveEventId == originKey,
                reactions: reactions,
                targetCanonicalKey: originKey,
                animatedReactionKeys: store.cloudDialogueAnimatedReactionKeys,
                canReply: canReply,
                canReact: canReact,
                onReply: { store.startCloudReply(to: event) },
                onToggleReaction: onToggleReaction,
                onTapQuote: onTapQuote
            )
        }
    }

    private func followupBubble(_ followup: MacGatewayCloudDialogueFollowupRecord) -> some View {
        AmberCloudFollowupBubbleRow(
            text: followup.text,
            statusText: followup.deliveryStatus(isSending: store.busyCloudDialogueRequestIds.contains(followup.requestId)),
            isCancelled: followup.state == .cancelled
        )
        .chatUserSendEntrance(key: "cloud-user:\(followup.requestId)")
    }
}

/// Shared follow-up bubble row used both before and after server event synchronization
/// so font, padding, corner radius, and status pill tint remain identical with zero visual jump.
private struct AmberCloudFollowupBubbleRow: View {
    let text: String
    let statusText: String?
    let isCancelled: Bool

    var body: some View {
        ChatUserMessageRow {
            ChatUserBubble(text: text)
            if let statusText, !statusText.isEmpty {
                Text(verbatim: statusText)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(isCancelled ? MacDelegationSemanticInk.warning : AmberTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (isCancelled ? AmberTheme.accentAmber : AmberTheme.surface2).opacity(isCancelled ? 0.14 : 0.7),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
            }
        }
    }
}


struct CloudDialogueMessageRow: View {
    let event: MacGatewayCloudDialogueEvent
    let text: String
    let feedback: ChatCompletionFeedback?
    var followupStatus: String? = nil
    var isFollowupCancelled = false
    var isAssistantContinuation = false
    var userSendEntranceKey: String? = nil
    var isHighlighted = false
    var reactions: [String: MacGatewayMessageReactionState] = [:]
    var targetCanonicalKey: String = ""
    var animatedReactionKeys: Set<String> = []
    var canReply: Bool = false
    var canReact: Bool = false
    var onReply: (() -> Void)? = nil
    var onToggleReaction: ((String) -> Void)? = nil
    var onTapQuote: ((MacGatewayCloudDialogueReplyTo) -> Bool)? = nil

    @ViewBuilder
    private var cloudMessageContextMenu: some View {
        if canReply, let onReply {
            Button {
                onReply()
            } label: {
                Label(macGatewayL("引用回复"), systemImage: "arrowshape.turn.up.left")
            }
        }
        if canReact, let onToggleReaction {
            let currentEmoji = reactions[MacGatewayMessageReactionConstants.actorUser]?.emoji
            ForEach(MacGatewayMessageReactionConstants.regularWhitelist, id: \.self) { emoji in
                Button {
                    onToggleReaction(emoji)
                } label: {
                    Text(verbatim: currentEmoji == emoji ? "\(emoji) 撤回" : emoji)
                }
            }
        }
    }

    var body: some View {
        if event.kind == .proactiveMessage {
            CloudProactiveCardView(
                event: event,
                isHighlighted: isHighlighted,
                reactions: reactions,
                targetCanonicalKey: targetCanonicalKey,
                animatedReactionKeys: animatedReactionKeys,
                canReply: canReply,
                canReact: canReact,
                onReply: onReply,
                onToggleReaction: onToggleReaction,
                onTapQuote: onTapQuote
            )
        } else if event.role == "user" || event.kind == .userMessage || event.kind == .followup {
            VStack(alignment: .trailing, spacing: 6) {
                if let replyTo = event.replyTo {
                    CloudReplyToReferenceCard(replyTo: replyTo) {
                        onTapQuote?(replyTo) ?? false
                    }
                }
                AmberCloudFollowupBubbleRow(
                    text: text,
                    statusText: followupStatus,
                    isCancelled: isFollowupCancelled
                )
                .contextMenu { cloudMessageContextMenu }
                if !reactions.isEmpty {
                    CloudMessageReactionPillsView(
                        targetCanonicalKey: targetCanonicalKey.isEmpty ? event.id : targetCanonicalKey,
                        reactions: reactions,
                        animatedKeys: animatedReactionKeys,
                        canToggleUserReaction: canReact,
                        onToggleUserReaction: onToggleReaction,
                        overlappingBubble: true,
                        isUserBubble: true
                    )
                }
            }
            .padding(isHighlighted ? 4 : 0)
            .background(isHighlighted ? AmberTheme.accent.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .chatUserSendEntrance(key: userSendEntranceKey)
        } else {
            ChatAssistantStack {
                if event.role == "assistant", !isAssistantContinuation {
                    HStack(alignment: .firstTextBaseline, spacing: 6) { ChatAgentName(sourceSuffix: event.assistantSourceSuffix) }
                }
                if let replyTo = event.replyTo {
                    CloudReplyToReferenceCard(replyTo: replyTo) {
                        onTapQuote?(replyTo) ?? false
                    }
                }
                Group {
                    if let voice = event.voiceMessage {
                        CloudVoiceRow(eventID: event.id, voice: voice, text: text) { body in
                            CloudReplyCompletionText(event: event, text: body, feedback: feedback)
                        }
                    } else {
                        CloudReplyCompletionText(event: event, text: text, feedback: feedback)
                    }
                }
                .contextMenu { cloudMessageContextMenu }
                if !reactions.isEmpty {
                    CloudMessageReactionPillsView(
                        targetCanonicalKey: targetCanonicalKey.isEmpty ? event.id : targetCanonicalKey,
                        reactions: reactions,
                        animatedKeys: animatedReactionKeys,
                        canToggleUserReaction: canReact,
                        onToggleUserReaction: onToggleReaction,
                        overlappingBubble: true,
                        isUserBubble: false
                    )
                }
                if !event.displaySourceAnnotations.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(event.displaySourceAnnotations, id: \.self) { source in
                                HStack(spacing: 4) {
                                    Image(systemName: "doc.text")
                                        .font(.caption2)
                                    Text(verbatim: source)
                                        .font(.caption2.monospaced())
                                        .lineLimit(1)
                                }
                                .foregroundStyle(AmberTheme.muted)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(AmberTheme.surface2, in: Capsule(style: .continuous))
                            }
                        }
                    }
                }
                if let outcome = event.outcome, outcome != .completed {
                    Text(verbatim: outcome.displayTitle)
                        .font(.caption2)
                        .foregroundStyle(AmberTheme.muted)
                }
            }
        }
    }
}

private struct CloudReplyCompletionText: View {
    let event: MacGatewayCloudDialogueEvent
    let text: String
    let feedback: ChatCompletionFeedback?

    var body: some View {
        let bubbles = splitExplicitAssistantBubbles(text: text)
        Group {
            if bubbles.count > 1 {
                VStack(alignment: .leading, spacing: ChatLayout.assistantPartSpacing) {
                    ForEach(Array(bubbles.enumerated()), id: \.offset) { index, bubbleText in
                        ChatAssistantText {
                            ChatAssistantMarkdownView(
                                markdown: bubbleText,
                                renderCacheNamespace: index == 0
                                    ? "cloud:\(event.timelineOrigin.canonicalKey)"
                                    : "cloud:\(event.timelineOrigin.canonicalKey):bubble:\(index)"
                            )
                        }
                    }
                }
            } else {
                ChatAssistantText {
                    ChatAssistantMarkdownView(
                        markdown: bubbles.first ?? stripAssistantBubbleSplitMarkers(text: text),
                        renderCacheNamespace: "cloud:\(event.timelineOrigin.canonicalKey)"
                    )
                }
            }
        }
        .onAppear {
            feedback?.didDrain(
                runID: event.completionFeedbackID,
                messageID: event.id,
                partIndex: 0,
                text: stripAssistantBubbleSplitMarkers(text: event.text)
            )
        }
    }
}

// MARK: - Explicit Paired Cloud Main Dialogue Sheet View

struct MacGatewayCloudDialogueSheet: View {
    let store: MacGatewayStore
    @Environment(\.dismiss) private var dismiss
    @State private var scopedHistory = ScopedCloudDialogueHistory()
    private var readScope: MacGatewayDialogueReadScope? {
        MacGatewayDialogueReadScope(store: store, conversationId: store.cloudMainConversationScope)
    }
    @State private var inputText = ""
    @State private var activeRequestId = UUID().uuidString.lowercased()
    @State private var lastAttemptedFingerprint: String?
    @State private var submitGeneration = 0
    @State private var errorMessage: String?
    @State private var isSending = false

    private var currentFingerprint: String {
        ChatComposerLocalState.cloudDialogueFingerprint(
            text: inputText,
            targetWorkItemId: store.selectedCloudDialogueWorkItemId
        )
    }

    var body: some View {
        let continuationIDs = store.cloudDialogueContinuationEventIds
        NavigationStack {
            VStack(spacing: 0) {
                let progressItems = store.visibleCloudDialogueProgress
                if !progressItems.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(Array(progressItems.values.sorted(by: { $0.lastEventSeq > $1.lastEventSeq }))) { progress in
                            AmberCloudTaskProgressRowView(
                                headline: store.cloudPersonaHeadline(for: progress),
                                isLive: progress.isLive,
                                outcome: progress.outcome,
                                showsActions: progress.isLive && !progress.isStopRequested,
                                onSupplement: {
                                    store.selectedCloudDialogueWorkItemId = progress.workItemId
                                },
                                onStop: {
                                    Task { _ = await store.stopCloudWorkItem(workItemId: progress.workItemId) }
                                }
                            )
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }

                if store.isAwaitingCloudMainReply && store.liveCloudDialogueProgressItems.isEmpty {
                    AmberCloudTaskProgressRowView(headline: store.cloudPersonaStatus.phrase ?? macGatewayL("正在思考"), isLive: true,
                                                  waitingAfterAck: store.cloudDialogueVisibleEvents.last?.isUpfrontAcknowledgement == true)
                        .padding(.horizontal, 16)
                }
                List {
                    ForEach(scopedHistory.mainTimeline(publicEvents: store.cloudDialogueVisibleEvents, scope: readScope), id: \.timelineOrigin) { event in
                        let followup = store.cloudDialogueFollowup(for: event)
                        CloudDialogueMessageRow(event: event, text: store.cloudDialogueDisplayText(for: event), feedback: nil,
                            followupStatus: event.kind == .followup ? followup.map {
                                $0.deliveryStatus(isSending: store.busyCloudDialogueRequestIds.contains($0.requestId))
                            } : nil,
                            isFollowupCancelled: followup?.state == .cancelled,
                            isAssistantContinuation: continuationIDs.contains(event.id),
                            reactions: store.cloudReactions(for: event),
                            targetCanonicalKey: event.timelineOrigin.canonicalKey)
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }

                    ForEach(store.unmergedCloudDialogueFollowups) { followup in
                        AmberCloudFollowupBubbleRow(
                            text: followup.text,
                            statusText: followup.deliveryStatus(isSending: store.busyCloudDialogueRequestIds.contains(followup.requestId)),
                            isCancelled: followup.state == .cancelled
                        )
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    }
                }
                .listStyle(.plain)

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    if let targetWorkItemId = store.selectedCloudDialogueWorkItemId {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.turn.down.right")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(AmberTheme.accent)
                            Text(verbatim: "\(macGatewayL("补充运行中任务"))：\(targetWorkItemId)")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            Spacer()
                            Button {
                                store.selectedCloudDialogueWorkItemId = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(AmberTheme.muted)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if let errorMessage {
                        Text(verbatim: errorMessage)
                            .font(.caption)
                            .foregroundStyle(MacDelegationSemanticInk.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        TextField(
                            store.selectedCloudDialogueWorkItemId == nil
                                ? macGatewayL("发送消息给已配对云主对话…")
                                : macGatewayL("向选中任务追加补充说明…"),
                            text: $inputText,
                            axis: .vertical
                        )
                        .lineLimit(1...4)
                        .textFieldStyle(.roundedBorder)

                        Button(macGatewayL("发送")) {
                            sendInput()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isSending || inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(12)
                .background(AmberTheme.surface)
            }
            .navigationTitle(Text(verbatim: macGatewayL("已配对云主对话")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(macGatewayL("关闭")) {
                        store.setCloudMainDialogueSelected(false)
                        dismiss()
                    }
                }
            }
            .onAppear {
                store.setCloudMainDialogueSelected(true)
            }
        }
        .modifier(ScopedCloudDialoguePolling(store: store, scope: readScope, history: scopedHistory))
        .tint(AmberTheme.accent)
    }

    private func sendInput() {
        let submittedFingerprint = currentFingerprint
        if let lastAttemptedFingerprint, lastAttemptedFingerprint != submittedFingerprint {
            activeRequestId = UUID().uuidString.lowercased()
        }
        lastAttemptedFingerprint = submittedFingerprint
        submitGeneration += 1
        let generation = submitGeneration
        let reqId = activeRequestId
        let text = inputText
        let targetWorkItemId = store.selectedCloudDialogueWorkItemId
        ChatUserSendEntranceGate.arm("cloud-user:\(reqId)")
        isSending = true
        errorMessage = nil

        Task { @MainActor in
            let result: Result<MacGatewayCloudDialogueReceipt, Error>
            if let targetWorkItemId {
                result = await store.sendCloudWorkItemInput(workItemId: targetWorkItemId, text: text, requestId: reqId)
            } else {
                result = await store.sendCloudDialogueMessage(text: text, requestId: reqId, conversationId: store.cloudMainConversationScope)
            }
            if generation == submitGeneration {
                isSending = false
            }
            switch result {
            case .success:
                if inputText == text {
                    inputText = ""
                }
                if store.selectedCloudDialogueWorkItemId == targetWorkItemId {
                    store.selectedCloudDialogueWorkItemId = nil
                }
                if lastAttemptedFingerprint == submittedFingerprint {
                    activeRequestId = UUID().uuidString.lowercased()
                    lastAttemptedFingerprint = nil
                    errorMessage = nil
                }
                _ = await store.pollCloudDialogueEvents()
            case .failure(let error):
                if generation == submitGeneration && currentFingerprint == submittedFingerprint {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

struct ScopedCloudDialogueRow: View {
    let event: MacGatewayCloudDialogueEvent
    let store: MacGatewayStore
    let history: ScopedCloudDialogueHistory
    var onReply: (() -> Void)? = nil
    var onTapQuote: ((MacGatewayCloudDialogueReplyTo) -> Bool)? = nil
    @State private var errorMessage: String?

    var body: some View {
        CloudDialogueMessageRow(event: event, text: event.text, feedback: nil,
                                reactions: history.reactions(for: event), targetCanonicalKey: event.timelineOrigin.canonicalKey,
                                canReply: onReply != nil && history.features.replyRef,
                                canReact: [.assistantReply, .taskResult, .proactiveMessage].contains(event.kind) && history.features.reaction,
                                onReply: onReply, onToggleReaction: { emoji in
                                    Task {
                                        do { try await history.toggleReaction(emoji, for: event, store: store) }
                                        catch is CancellationError { }
                                        catch { errorMessage = error.localizedDescription }
                                    }
                                }, onTapQuote: onTapQuote)
            .alert(macGatewayL("表情回应未能应用"), isPresented: Binding(get: { errorMessage != nil },
                                                           set: { if !$0 { errorMessage = nil } })) {
                Button(macGatewayL("好")) { errorMessage = nil }
            } message: { Text(verbatim: errorMessage ?? "") }
    }
}

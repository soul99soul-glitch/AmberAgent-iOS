import SwiftUI
import UIKit

// MARK: - Stage 2-B: Adaptive Semantic Ink (WCAG AA >= 4.5:1 across light & dark paper surfaces)

enum MacDelegationSemanticInk {
    /// Vermilion red tuned for >= 5.2:1 contrast on both light paper tint and dark surface tint.
    static let danger = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 1.0, green: 0.478, blue: 0.420, alpha: 1.0)     // #FF7A6B
            : UIColor(red: 0.651, green: 0.141, blue: 0.090, alpha: 1.0)   // #A62417
    })

    /// Warm amber ink tuned for >= 4.7:1 contrast on light paper surfaces and >= 5.7:1 on dark.
    static let warning = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.961, green: 0.690, blue: 0.255, alpha: 1.0)   // #F5B041
            : UIColor(red: 0.604, green: 0.322, blue: 0.0, alpha: 1.0)     // #9A5200
    })

    /// Pine green ink tuned for >= 5.0:1 contrast on both light and dark diff/status surfaces.
    static let success = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.369, green: 0.816, blue: 0.604, alpha: 1.0)   // #5ED09A
            : UIColor(red: 0.114, green: 0.400, blue: 0.275, alpha: 1.0)   // #1D6646
    })
}

// MARK: - Stage 2-B: Half-Sheet Read-Only Diff Approval Card (Arquiel Design 2.0 Paper Surface)

/// Half-sheet read-only Diff approval card for L1/L2/L3 Mac approvals.
/// Strictly enforces the Mac-local redline: when `requiresLocalApproval` is true or remote approval
/// previously returned HTTP 403, the remote "接受" button is hidden/disabled and iOS clearly instructs
/// the user to approve on the Mac. Never offers inline text editing.
struct MacReadOnlyDiffApprovalSheet: View {
    let item: MacGatewayApprovalCardItem
    let store: MacGatewayStore
    var onRequestModification: ((MacGatewayApprovalCardItem) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var isSubmitting = false
    @State private var localNotice: String? = nil

    /// Phase 2 D6: Remote L3 approval is permitted in foreground with biometric verification.
    /// Only fall back to local-only notice if a legacy gateway explicitly rejected this callId with HTTP 403.
    private var isLocalApprovalRequired: Bool {
        store.wasRejectedAsLocalOnly(sessionKey: item.sessionKey, toolCallId: item.toolCallId)
            || (item.endpointRole == .mac && item.requiresLocalApproval)
    }

    private var requiresBiometricConfirmation: Bool {
        item.requiresLocalApproval || item.riskTier == .l3 || item.highRisk
    }

    private var isBusy: Bool {
        isSubmitting || store.decidingCalls.contains(item.toolCallId)
    }

    private var diffLines: [ReadOnlyDiffLine] {
        guard let preview = item.effectivePreviewText else { return [] }
        return preview
            .components(separatedBy: .newlines)
            .prefix(240)
            .enumerated()
            .map { index, raw in
                ReadOnlyDiffLine(id: index, text: raw)
            }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 12)

            Divider().overlay(AmberTheme.borderSoft)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 14) {
                    summaryCard

                    if isLocalApprovalRequired {
                        macLocalRedlineBanner
                    } else if requiresBiometricConfirmation {
                        biometricL3NoticeBanner
                    }

                    if !diffLines.isEmpty {
                        readOnlyDiffCard
                    }

                    if let localNotice, !localNotice.isEmpty {
                        Text(verbatim: localNotice)
                            .font(.footnote)
                            .foregroundStyle(MacDelegationSemanticInk.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }

            Divider().overlay(AmberTheme.borderSoft)

            actionFooter
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 18)
        }
        .background(AmberTheme.background.ignoresSafeArea())
        .accessibilityIdentifier("mac.approval.halfSheetDiff")
    }

    private var headerSection: some View {
        HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: 8) {
            let metadataLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                : AnyLayout(HStackLayout(alignment: .center, spacing: 8))

            metadataLayout {
                HStack(spacing: 6) {
                    Image(systemName: item.endpointRole.iconName)
                        .font(.caption.weight(.semibold))
                    Text(verbatim: item.targetDeviceName)
                        .font(.caption.weight(.semibold))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .truncationMode(.tail)
                }
                .foregroundStyle(AmberTheme.foreground2)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(AmberTheme.surface, in: Capsule(style: .continuous))
                .overlay {
                    Capsule(style: .continuous)
                        .stroke(AmberTheme.borderSoft, lineWidth: 0.75)
                }

                Text(verbatim: item.riskTier.badgeText)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(item.riskTier == .l3 ? MacDelegationSemanticInk.danger : AmberTheme.accent)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        (item.riskTier == .l3 ? AmberTheme.accentRed : AmberTheme.accent).opacity(0.13),
                        in: Capsule(style: .continuous)
                    )
                    .layoutPriority(1)
            }

            Spacer(minLength: 4)

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.muted)
                    .frame(width: 30, height: 30)
                    .background(AmberTheme.surface, in: Circle())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, -7)
            .padding(.vertical, -7)
            .accessibilityLabel(macGatewayL("关闭审批预览"))
        }
    }

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: macGatewayL("变更摘要"))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(AmberTheme.muted)

            Text(verbatim: item.summary)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AmberTheme.foreground)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                Image(systemName: "wrench.and.screwdriver")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AmberTheme.muted)
                Text(verbatim: item.tool)
                    .font(.caption.monospaced())
                    .foregroundStyle(AmberTheme.foreground2)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(AmberTheme.borderSoft, lineWidth: 0.75)
        }
    }

    private var readOnlyDiffCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: macGatewayL("只读差异与正文预览"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AmberTheme.muted)
                Spacer()
                Text(verbatim: macGatewayL("只读"))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(AmberTheme.muted)
            }

            ScrollView(.horizontal, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(diffLines) { line in
                        Text(verbatim: line.text.isEmpty ? " " : line.text)
                            .font(.caption.monospaced())
                            .foregroundStyle(line.foregroundColor)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(line.backgroundColor)
                    }
                }
                .textSelection(.enabled)
                .frame(minWidth: 280, alignment: .leading)
                .padding(.vertical, 6)
            }
            .background(AmberTheme.surface2.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(AmberTheme.borderSoft, lineWidth: 0.6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(AmberTheme.borderSoft, lineWidth: 0.75)
        }
    }

    private var biometricL3NoticeBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "faceid")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(MacDelegationSemanticInk.warning)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: macGatewayL("高风险操作 · 需生物识别验证"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
                    .fixedSize(horizontal: false, vertical: true)

                Text(verbatim: macGatewayL("点按「验证并接受」后将通过面容 ID 或触控 ID 确认，无需回到 Mac 前操作。"))
                    .font(.caption)
                    .foregroundStyle(AmberTheme.foreground2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(MacDelegationSemanticInk.warning.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(MacDelegationSemanticInk.warning.opacity(0.35), lineWidth: 0.85)
        }
    }

    private var macLocalRedlineBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.desktopcomputer")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(MacDelegationSemanticInk.danger)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: macGatewayL("此高危操作请在 Mac 上批准"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(MacDelegationSemanticInk.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("mac.approval.localOnlyWarning")

                Text(verbatim: macGatewayL("解锁手机不会扩大授权范围。你可以在手机端先查看差异、直接驳回，或点名补充修改要求。"))
                    .font(.caption)
                    .foregroundStyle(AmberTheme.foreground2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(AmberTheme.accentRed.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(MacDelegationSemanticInk.danger.opacity(0.40), lineWidth: 0.9)
        }
    }

    private var actionFooter: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 10))
            : AnyLayout(HStackLayout(spacing: 10))

        return layout {
            Button {
                submitDecision(allow: false)
            } label: {
                Text(verbatim: macGatewayL("驳回"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(MacDelegationSemanticInk.danger)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(AmberTheme.accentRed.opacity(0.11), in: Capsule(style: .continuous))
                    .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(isBusy)
            .accessibilityIdentifier("mac.approval.rejectButton")

            if let onRequestModification, item.workItemId != nil {
                Button {
                    dismiss()
                    onRequestModification(item)
                } label: {
                    Text(verbatim: macGatewayL("点名修改"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(AmberTheme.surface, in: Capsule(style: .continuous))
                        .overlay {
                            Capsule(style: .continuous)
                                .stroke(AmberTheme.border, lineWidth: 0.8)
                        }
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
                .accessibilityIdentifier("mac.approval.modifyButton")
            }

            if !isLocalApprovalRequired {
                Button {
                    submitDecision(allow: true)
                } label: {
                    Group {
                        if isBusy {
                            ProgressView().tint(AmberTheme.accentInk)
                        } else {
                            Text(verbatim: macGatewayL(requiresBiometricConfirmation ? "验证并接受" : "接受"))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AmberTheme.accentInk)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(AmberTheme.accent, in: Capsule(style: .continuous))
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
                .accessibilityIdentifier("mac.approval.acceptButton")
            }
        }
    }

    private func submitDecision(allow: Bool) {
        isSubmitting = true
        localNotice = nil
        Task { @MainActor in
            let delivered = await store.decide(
                sessionKey: item.sessionKey,
                toolCallId: item.toolCallId,
                allow: allow,
                source: .foregroundApp,
                role: item.endpointRole
            )
            isSubmitting = false
            if delivered {
                dismiss()
            } else if !allow || !isLocalApprovalRequired {
                localNotice = store.notice?.text ?? macGatewayL("操作未完成，请稍后重试")
            }
        }
    }
}

private struct ReadOnlyDiffLine: Identifiable {
    let id: Int
    let text: String

    var foregroundColor: Color {
        if text.hasPrefix("+++") || text.hasPrefix("---") {
            return AmberTheme.muted
        }
        if text.hasPrefix("+") {
            return MacDelegationSemanticInk.success
        }
        if text.hasPrefix("-") {
            return MacDelegationSemanticInk.danger
        }
        if text.hasPrefix("@@") {
            return MacDelegationSemanticInk.warning
        }
        return AmberTheme.foreground2
    }

    var backgroundColor: Color {
        if text.hasPrefix("+++") || text.hasPrefix("---") {
            return .clear
        }
        if text.hasPrefix("+") {
            return AmberTheme.accentGreen.opacity(0.10)
        }
        if text.hasPrefix("-") {
            return AmberTheme.accentRed.opacity(0.10)
        }
        if text.hasPrefix("@@") {
            return AmberTheme.accentAmber.opacity(0.08)
        }
        return .clear
    }
}

// MARK: - Unified Timeline Remote Delegation Views

struct UnifiedDelegatedTimelineProjection: Equatable, Sendable {
    var runs: [MacDelegatedTimelineRun]
    var standalone: [MacGatewayApprovalCardItem]

    static func make(
        runs: [MacDelegatedTimelineRun],
        approvals: [MacGatewayApprovalCardItem]
    ) -> Self {
        let attached = Set(runs.compactMap { $0.pendingApproval?.id })
        return Self(runs: runs, standalone: standaloneApprovals(approvals, excluding: attached))
    }

    static func standaloneApprovals(_ approvals: [MacGatewayApprovalCardItem], excluding placed: Set<String>) -> [MacGatewayApprovalCardItem] {
        approvals.filter { !placed.contains($0.id) }
    }
}

/// Keep approvals reachable when their turns fall outside the loaded page.
struct UnifiedMacStandaloneApprovalDock: View {
    let timelineUpdates: ChatTimelineUpdates
    let conversationId: String?
    let onOpenApproval: (MacGatewayApprovalCardItem) -> Void

    @Environment(\.locale) private var locale
    @State private var approvals: [MacGatewayApprovalCardItem] = []
    @State private var placedIDs: Set<String> = []
    private let store = MacGatewayStore.shared

    var body: some View {
        let standalone = UnifiedDelegatedTimelineProjection.standaloneApprovals(approvals, excluding: placedIDs)
        if !standalone.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(standalone) { approval in
                    MacPendingApprovalTimelineBanner(approval: approval) {
                        onOpenApproval(approval)
                    }
                }
            }
            .padding(.horizontal, ChatLayout.contentHorizontalInset)
            .padding(.top, 6)
            .padding(.bottom, 4)
            .accessibilityIdentifier("chat.unifiedTimeline.standaloneApprovals")
        }
        Color.clear
            .frame(height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onReceive(timelineUpdates.placedDelegatedApprovalIDs) { placedIDs = $0 }
            .task(id: "\(conversationId ?? "")|\(locale.identifier)") {
                let updates = Observations { @MainActor in
                    store.allActiveApprovalCardItems(for: conversationId)
                }
                for await update in updates {
                    guard !Task.isCancelled else { break }
                    if approvals != update { approvals = update }
                }
            }
    }
}

enum UnifiedDelegatedTimelineRow: Identifiable, Equatable {
    case turn(MacDelegatedTimelineRun, attached: [MacGatewayCloudDialogueEvent], animate: Bool)
    case event(MacGatewayCloudDialogueEvent, Date?)

    var id: String {
        switch self {
        case let .turn(run, _, _): run.id
        case let .event(event, _): "scoped:" + event.timelineOrigin.canonicalKey
        }
    }

    var date: Date? {
        switch self {
        case let .turn(run, _, _): run.timelineDate
        case let .event(_, date): date
        }
    }

    var requiresLivePlacement: Bool {
        switch self {
        case let .turn(run, _, _):
            return run.isBusy || run.pendingApproval != nil
        case .event:
            return false
        }
    }

    var continuationResultKey: String? {
        guard case let .turn(run, _, _) = self, run.isBackgroundContinuation,
              run.badge == .completed || run.badge == .failed,
              let conversation = run.conversationId, let request = run.requestId else { return nil }
        return UnifiedDelegationResultKey.make(role: .cloud, conversationId: conversation,
                                              requestId: request, workItemId: run.workItemId)
    }

    private var sequence: Int64 {
        switch self {
        case let .turn(run, _, _): run.sortSeq
        case let .event(event, _): event.seq
        }
    }

    @MainActor
    static func make(runs: [MacDelegatedTimelineRun], store: MacGatewayStore, history: ScopedCloudDialogueHistory,
                     scope: MacGatewayDialogueReadScope?, conversationId: String?, animated: Set<String>) -> [Self] {
        let directRequests = Set(runs.compactMap { run in
            run.endpointRole == .cloud && run.workItemId == nil ? run.requestId : nil
        })
        let cloud = store.slot(for: .cloud)
        let rows = Dictionary(grouping: history.rows(in: scope)) { event -> String? in
            if let id = event.causedByRequestId, directRequests.contains(id) { return id }
            // A scoped input or its reply can carry only the input ID from the receipt.
            guard let inputID = event.kind == .userMessage ? event.id : event.causedByInputId else { return nil }
            return directRequests.first { id in
                guard let receipt = cloud.cloudDialogueReceipts[id], receipt.conversationId == conversationId,
                      receipt.eventId == inputID else { return false }
                return (receipt.originLedgerId ?? receipt.ledgerId ?? MacGatewayMessageReactionConstants.defaultCloudOriginLedgerId)
                    == event.timelineOrigin.originLedgerId
            }
        }
        var result = runs.map { run -> Self in
            let attached = run.endpointRole == .cloud && run.workItemId == nil
                ? run.requestId.flatMap { rows[$0] } ?? [] : []
            return .turn(settling(run, with: attached), attached: attached.filter { $0.kind != .userMessage && !$0.isEmptyAssistantReply },
                         animate: animated.contains(run.id))
        }
        for event in rows[nil] ?? [] where !event.isEmptyAssistantReply {
            let owningTurn = runs.first { run in
                run.endpointRole == .cloud && (
                    (event.causedByRequestId != nil && event.causedByRequestId == run.requestId) ||
                    (event.workItemId != nil && event.workItemId == run.workItemId)
                )
            }
            if owningTurn?.isBackgroundContinuation == true {
                if event.kind == .userMessage { continue }
                if event.kind == .taskResult, owningTurn?.resultText != nil { continue }
            }
            result.append(.event(event, history.timelineDate(for: event) ?? owningTurn?.timelineDate))
        }
        return result.sorted {
            let lhs = $0.date ?? .distantPast, rhs = $1.date ?? .distantPast
            if lhs != rhs { return lhs < rhs }
            if $0.sequence != $1.sequence { return $0.sequence < $1.sequence }
            return $0.id < $1.id
        }
    }

    private static func settling(_ run: MacDelegatedTimelineRun, with events: [MacGatewayCloudDialogueEvent]) -> MacDelegatedTimelineRun {
        guard let reply = events.last(where: { $0.kind == .assistantReply && !$0.isUpfrontAcknowledgement }) else { return run }
        var finished = run
        let outcome = reply.outcome ?? .completed
        finished.badge = switch outcome {
        case .failed: .failed
        case .blocked: .awaitingMacApproval
        case .cancelled: .cancelled
        case .completed: .completed
        case .unknown: run.badge
        }
        finished.statusLine = outcome.displayTitle
        finished.canStop = false
        finished.isReceiptUnconfirmed = false
        return finished
    }
}

struct UnifiedDelegatedTimelineScope: Equatable {
    let conversationId: String?
    let readScope: MacGatewayDialogueReadScope?
    let locale: String
}

@MainActor @Observable
final class UnifiedDelegatedTimeline {
    let history = ScopedCloudDialogueHistory()
    private var scope: UnifiedDelegatedTimelineScope?
    private var rows: [UnifiedDelegatedTimelineRow] = []

    func rows(in expected: UnifiedDelegatedTimelineScope) -> [UnifiedDelegatedTimelineRow] {
        scope == expected ? rows : []
    }

    func observe(_ expected: UnifiedDelegatedTimelineScope, store: MacGatewayStore) async {
        guard let id = expected.conversationId else { return }
        var seenResults: Set<String>?
        var animated: Set<String> = []
        let updates = Observations { @MainActor in
            let runs = store.allUnifiedDelegatedRuns(for: id)
            let results = Set(runs.compactMap { run in
                run.resultText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? run.id : nil
            })
            if let seenResults { animated.formUnion(results.subtracting(seenResults)) }
            seenResults = (seenResults ?? []).union(results)
            return UnifiedDelegatedTimelineRow.make(runs: runs, store: store, history: self.history,
                scope: expected.readScope, conversationId: id, animated: animated)
        }
        for await update in updates {
            guard !Task.isCancelled else { return }
            if scope != expected { scope = expected }
            if rows != update { rows = update }
        }
    }
}

/// One delegated turn or standalone scoped event, rendered at its chronological position.
struct UnifiedDelegatedTimelineRowView: View, @MainActor Equatable {
    let row: UnifiedDelegatedTimelineRow
    let conversationId: String?
    let scopedHistory: ScopedCloudDialogueHistory
    let onQuote: (ScopedCloudReplyDraft) -> Void
    let onFollowup: (String, MacGatewayEndpointRole) -> Void
    let onOpenApproval: (MacGatewayApprovalCardItem) -> Void
    @State private var actionError: String?
    private let store = MacGatewayStore.shared

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row &&
            lhs.conversationId == rhs.conversationId &&
            lhs.scopedHistory === rhs.scopedHistory
    }

    private var rowLayoutSignature: Int {
        var hasher = Hasher()
        hasher.combine(row.id)
        hasher.combine(actionError)
        switch row {
        case let .turn(run, attached, _):
            hasher.combine(run.badge)
            hasher.combine(run.statusLine)
            hasher.combine(run.resultText?.utf16.count ?? -1)
            hasher.combine(run.canStop)
            hasher.combine(run.canFollowup)
            hasher.combine(run.isReceiptUnconfirmed)
            hasher.combine(run.isOutcomeUnknown)
            hasher.combine(run.pendingApproval?.id)
            hasher.combine(run.sourceAnnotations.count)
            hasher.combine(attached.count)
            for event in attached {
                hasher.combine(event.id)
                hasher.combine(event.text.utf16.count)
            }
        case let .event(event, _):
            hasher.combine(event.id)
            hasher.combine(event.text.utf16.count)
            hasher.combine(event.outcome)
        }
        return hasher.finalize()
    }

    private func scopedRow(_ event: MacGatewayCloudDialogueEvent, store: MacGatewayStore) -> some View {
        ScopedCloudDialogueRow(event: event, store: store, history: scopedHistory, onReply: {
            guard let draft = scopedHistory.replyDraft(for: event, in: MacGatewayDialogueReadScope(store: store, conversationId: conversationId)) else {
                actionError = macGatewayL("原消息不可用")
                ChatTimelineRowLayoutInvalidation.markRowDirty(row.id)
                return
            }
            onQuote(draft)
        })
        .chatLiveEntrance(
            key: "scoped-cloud-entry:\(event.timelineOrigin.canonicalKey)",
            isLive: event.kind != .userMessage && store.cloudDialogueEntranceEventIds.contains(event.id)
        ) {
            store.cloudDialogueEntranceEventIds.remove(event.id)
        }
    }

    var body: some View {
        ChatTimelineRowLayout(
            messageID: row.id,
            tracksRowInvalidation: true,
            layoutSignature: rowLayoutSignature
        ) {
            VStack(alignment: .leading, spacing: 0) {
                switch row {
                case let .turn(run, attached, animate):
                    let targetSlot = store.slot(for: run.endpointRole)
                    if !run.isBackgroundContinuation || !attached.contains(where: { $0.isUnifiedDelegationTerminal }) {
                        UnifiedDelegatedTimelineTurnView(
                            run: run,
                            shouldAnimateResultEntrance: animate,
                            onRecheckPending: {
                                performAction { try await targetSlot.recheckPendingMacSubmission(requestId: run.requestId, workItemId: run.workItemId).get() }
                            },
                            onCancelPending: {
                                performAction {
                                    guard await targetSlot.cancelPendingMacSubmission(requestId: run.requestId, workItemId: run.workItemId) else {
                                        throw MacGatewayError.server(macGatewayL("未能确认取消，请重新核对 \(run.endpointRole.displayName) 状态"))
                                    }
                                }
                            },
                            onRecheckUnknown: {
                                if let id = run.workItemId { performAction { _ = try await targetSlot.recheckOutcomeUnknownCloudWorkItem(workItemId: id).get() } }
                            },
                            onRetryUnknown: {
                                if let id = run.workItemId { performAction { _ = try await targetSlot.retryOutcomeUnknownCloudWorkItem(workItemId: id).get() } }
                            },
                            onAbandonUnknown: {
                                if let id = run.workItemId { _ = targetSlot.abandonOutcomeUnknownCloudWorkItem(workItemId: id) }
                            },
                            onFollowup: {
                                if let id = run.workItemId { onFollowup(id, run.endpointRole) }
                            },
                            onStop: {
                                if let id = run.workItemId { performAction { _ = try await targetSlot.stopCloudWorkItem(workItemId: id).get() } }
                            },
                            onOpenApproval: {
                                if let approval = run.pendingApproval { onOpenApproval(approval) }
                            }
                        )
                    }
                    // The delegated turn already presents this request's own prompt.
                    ForEach(attached, id: \.timelineOrigin) { event in
                        scopedRow(event, store: targetSlot)
                            .padding(.vertical, 6)
                    }
                case let .event(event, _):
                    scopedRow(event, store: store.slot(for: .cloud))
                        .padding(.vertical, 6)
                }
                if let actionError {
                    Text(verbatim: actionError)
                        .font(.caption)
                        .foregroundStyle(MacDelegationSemanticInk.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 8)
                }
            }
            .environment(\.markdownLayoutInvalidationID, row.id)
            .accessibilityIdentifier("chat.unifiedTimeline.macDelegations")
        }
    }

    private func performAction(_ action: @escaping @MainActor () async throws -> Void) {
        if actionError != nil {
            actionError = nil
            ChatTimelineRowLayoutInvalidation.markRowDirty(row.id)
        }
        Task { @MainActor in
            do { try await action() }
            catch {
                actionError = error.localizedDescription
                ChatTimelineRowLayoutInvalidation.markRowDirty(row.id)
            }
        }
    }
}

private struct UnifiedDelegatedTimelineTurnView: View {
    private enum PendingConfirmation: Equatable {
        case retryUnknown
        case abandonUnknown
        case cancelPending

        var title: String {
            switch self {
            case .retryUnknown: return macGatewayL("确认未执行后再重试？")
            case .abandonUnknown: return macGatewayL("确认放弃跟踪该任务？")
            case .cancelPending: return macGatewayL("确认显式取消该次派发？")
            }
        }

        func message(for role: MacGatewayEndpointRole) -> String {
            let host = role.displayName
            switch self {
            case .retryUnknown:
                return macGatewayL("若 \(host) 端此前已实际执行，重试可能触发重复操作。建议先「重查状态」确认。")
            case .abandonUnknown:
                return macGatewayL("放弃后将不再自动跟踪本次回执，但不回滚 \(host) 端已发生的变更。")
            case .cancelPending:
                return macGatewayL("将向 \(host) 发起显式取消，不会回退到本机执行。")
            }
        }

        var confirmTitle: String {
            switch self {
            case .retryUnknown: return macGatewayL("确认未执行后重试")
            case .abandonUnknown: return macGatewayL("放弃跟踪")
            case .cancelPending: return macGatewayL("显式取消")
            }
        }
    }

    let run: MacDelegatedTimelineRun
    let shouldAnimateResultEntrance: Bool
    let onRecheckPending: () -> Void
    let onCancelPending: () -> Void
    let onRecheckUnknown: () -> Void
    let onRetryUnknown: () -> Void
    let onAbandonUnknown: () -> Void
    let onFollowup: () -> Void
    let onStop: () -> Void
    let onOpenApproval: () -> Void

    @Environment(\.chatCompletionFeedback) private var completionFeedback
    @State private var pendingConfirmation: PendingConfirmation? = nil

    private var trimmedResultText: String? {
        guard let raw = run.resultText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return raw
    }

    private var isLiveProgress: Bool {
        (run.badge == .running || run.badge == .followup) && !run.isReceiptUnconfirmed
    }

    private var progressOutcome: MacGatewayCloudDialogueOutcome? {
        switch run.badge {
        case .running, .followup:
            return run.isReceiptUnconfirmed ? .unknown : nil
        case .awaitingMacApproval:
            return .blocked
        case .outcomeUnknown:
            return .unknown
        case .completed:
            return .completed
        case .failed:
            return .failed
        case .cancelled, .retried, .trackingEnded:
            return .cancelled
        }
    }

    var body: some View {
        let userEntranceKey = run.requestId.map { "unified-user:\($0)" }
        VStack(alignment: .leading, spacing: 0) {
            if !run.isBackgroundContinuation {
                ChatUserMessageRow {
                    ChatUserBubble(text: run.promptText)
                }
                .chatUserSendEntrance(key: userEntranceKey)
                .padding(.top, 14)
            }

            ChatAssistantStack {
                ChatAgentName(sourceSuffix: run.endpointRole.assistantSourceSuffix)

                if let resultText = trimmedResultText {
                    let bubbles = splitExplicitAssistantBubbles(text: resultText)
                    Group {
                        if bubbles.count > 1 {
                            VStack(alignment: .leading, spacing: ChatLayout.assistantPartSpacing) {
                                ForEach(Array(bubbles.enumerated()), id: \.offset) { index, bubbleText in
                                    ChatAssistantText {
                                        ChatAssistantMarkdownView(
                                            markdown: bubbleText,
                                            renderCacheNamespace: index == 0
                                                ? "unified-remote:\(run.id)"
                                                : "unified-remote:\(run.id):bubble:\(index)"
                                        )
                                    }
                                }
                            }
                        } else {
                            ChatAssistantText {
                                ChatAssistantMarkdownView(
                                    markdown: bubbles.first ?? stripAssistantBubbleSplitMarkers(text: resultText),
                                    renderCacheNamespace: "unified-remote:\(run.id)"
                                )
                            }
                        }
                    }
                    .chatLiveEntrance(
                        key: "unified-remote-result:\(run.id)",
                        isLive: shouldAnimateResultEntrance
                    )
                    .onAppear {
                        guard shouldAnimateResultEntrance else { return }
                        completionFeedback?.didDrain(
                            runID: run.workItemId ?? run.requestId ?? run.id,
                            messageID: run.id,
                            partIndex: 0,
                            text: stripAssistantBubbleSplitMarkers(text: resultText)
                        )
                    }
                    if run.badge != .completed,
                       !run.statusLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       run.statusLine.trimmingCharacters(in: .whitespacesAndNewlines) != resultText {
                        Text(verbatim: run.statusLine)
                            .font(.caption)
                            .foregroundStyle(run.badge == .failed ? MacDelegationSemanticInk.danger : AmberTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    HStack(alignment: .center, spacing: 8) {
                        AmberCloudTaskProgressRowView(
                            headline: run.isBackgroundContinuation && isLiveProgress
                                ? (run.isBusy ? "正把这件事交到云端…" : "切到云端继续替你盯着，锁屏也不怕断")
                                : run.statusLine,
                            isLive: isLiveProgress,
                            outcome: progressOutcome
                        )
                        if run.isBusy {
                            ProgressView().controlSize(.mini)
                        }
                    }
                }

                if !run.sourceAnnotations.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(run.sourceAnnotations, id: \.self) { source in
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

                actionBar
            }
            .padding(.top, 14)
        }
        .accessibilityIdentifier("chat.macRun.turn.\(run.endpointRole.rawValue).\(run.id)")
        .confirmationDialog(
            pendingConfirmation?.title ?? "",
            isPresented: Binding(
                get: { pendingConfirmation != nil },
                set: { if !$0 { pendingConfirmation = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let confirmation = pendingConfirmation {
                Button(confirmation.confirmTitle, role: .destructive) {
                    pendingConfirmation = nil
                    switch confirmation {
                    case .retryUnknown: onRetryUnknown()
                    case .abandonUnknown: onAbandonUnknown()
                    case .cancelPending: onCancelPending()
                    }
                }
                Button(macGatewayL("取消"), role: .cancel) {
                    pendingConfirmation = nil
                }
            }
        } message: {
            if let confirmation = pendingConfirmation {
                Text(verbatim: confirmation.message(for: run.endpointRole))
            }
        }
    }

    @ViewBuilder
    private var actionBar: some View {
        let showsStop = run.canStop && run.workItemId != nil && !run.isReceiptUnconfirmed
        let showsFollowup = run.canFollowup && run.workItemId != nil
        let showsApproval = run.pendingApproval != nil

        if run.isOutcomeUnknown, run.workItemId != nil {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    compactPill("重查状态", tint: AmberTheme.accent, isProminent: true, action: onRecheckUnknown)
                    compactPill("确认未执行后重试", tint: MacDelegationSemanticInk.warning, fillTint: AmberTheme.accentAmber) {
                        pendingConfirmation = .retryUnknown
                    }
                    compactPill("放弃", tint: AmberTheme.muted) {
                        pendingConfirmation = .abandonUnknown
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    compactPill("重查状态", tint: AmberTheme.accent, isProminent: true, action: onRecheckUnknown)
                    HStack(spacing: 8) {
                        compactPill("确认未执行后重试", tint: MacDelegationSemanticInk.warning, fillTint: AmberTheme.accentAmber) {
                            pendingConfirmation = .retryUnknown
                        }
                        compactPill("放弃", tint: AmberTheme.muted) {
                            pendingConfirmation = .abandonUnknown
                        }
                    }
                }
            }
            .padding(.vertical, -4)
            .accessibilityIdentifier("chat.macRun.outcomeUnknownActions")
        } else if run.isReceiptUnconfirmed {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    compactPill("重查状态", tint: AmberTheme.accent, isProminent: true, action: onRecheckPending)
                    compactPill("显式取消", tint: MacDelegationSemanticInk.danger, fillTint: AmberTheme.accentRed) {
                        pendingConfirmation = .cancelPending
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    compactPill("重查状态", tint: AmberTheme.accent, isProminent: true, action: onRecheckPending)
                    compactPill("显式取消", tint: MacDelegationSemanticInk.danger, fillTint: AmberTheme.accentRed) {
                        pendingConfirmation = .cancelPending
                    }
                }
            }
            .padding(.vertical, -4)
            .accessibilityIdentifier("chat.macRun.weakNetworkActions")
        } else if showsApproval || showsFollowup || showsStop {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    if showsApproval {
                        compactPill("查看 Diff 并审批", tint: MacDelegationSemanticInk.warning, fillTint: AmberTheme.accentAmber, action: onOpenApproval)
                    }
                    if showsFollowup {
                        compactPill("点名补充修改", tint: AmberTheme.accent, action: onFollowup)
                    }
                    if showsStop {
                        compactPill("停止", tint: MacDelegationSemanticInk.danger, fillTint: AmberTheme.accentRed, action: onStop)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    if showsApproval {
                        compactPill("查看 Diff 并审批", tint: MacDelegationSemanticInk.warning, fillTint: AmberTheme.accentAmber, action: onOpenApproval)
                    }
                    HStack(spacing: 8) {
                        if showsFollowup {
                            compactPill("点名补充修改", tint: AmberTheme.accent, action: onFollowup)
                        }
                        if showsStop {
                            compactPill("停止", tint: MacDelegationSemanticInk.danger, fillTint: AmberTheme.accentRed, action: onStop)
                        }
                    }
                }
            }
            .padding(.vertical, -4)
        }
    }

    private func compactPill(
        _ title: LocalizedStringKey,
        tint: Color,
        fillTint: Color? = nil,
        isProminent: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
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
}

private struct MacPendingApprovalTimelineBanner: View {
    let approval: MacGatewayApprovalCardItem
    let onOpen: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let iconTint = approval.requiresLocalApproval
            ? MacDelegationSemanticInk.danger
            : MacDelegationSemanticInk.warning
        let borderTint = approval.requiresLocalApproval
            ? AmberTheme.accentRed
            : AmberTheme.accentAmber

        Button(action: onOpen) {
            HStack(spacing: 10) {
                Image(systemName: approval.requiresLocalApproval ? "lock.desktopcomputer" : "checkmark.shield")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(iconTint)

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "[\(MacDelegationAttributionBadge.awaitingMacApproval.label(for: approval.endpointRole))] \(approval.summary)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(approval.requiresLocalApproval
                         ? LocalizedStringKey("高风险操作 · 点按查看差异并验证批准")
                         : "点按打开半屏只读 Diff 审批卡")
                        .font(.caption2)
                        .foregroundStyle(approval.requiresLocalApproval ? iconTint : AmberTheme.muted)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AmberTheme.muted)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 13)
            .padding(.vertical, 10)
            .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(borderTint.opacity(0.38), lineWidth: 0.85)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("chat.unifiedTimeline.pendingMacApprovalBanner")
    }
}

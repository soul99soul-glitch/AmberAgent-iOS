import EventKit
import SwiftUI

// MARK: - Cloud Proactive Center Presentation Helpers

enum CloudProactiveCenterPresentation {
    enum OutcomeTone: Equatable, Sendable {
        case success
        case warning
        case neutral
    }

    struct SectionSnapshot: Equatable, Sendable {
        let isWakeupsEmpty: Bool
        let isMonitorsEmpty: Bool
        let isWebhooksEmpty: Bool
        let isMutedTopicsEmpty: Bool
        let isRecentRunsEmpty: Bool
        let showsDeviceContextHint: Bool
        let clampedDailyMaxPushes: Int
        let quotaSummaryText: String
    }

    static func makeSnapshot(
        summary: CloudProactiveSummary,
        anyDeviceContextSharingEnabled: Bool
    ) -> SectionSnapshot {
        let clampedMax = clampDailyMaxPushes(summary.restraint.dailyMaxPushes)
        let quota = macGatewayL("今日已推送")
            + " \(summary.restraint.pushesToday) / \(clampedMax) · "
            + macGatewayL("剩余")
            + " \(max(0, summary.restraint.remainingToday))"
        return SectionSnapshot(
            isWakeupsEmpty: pendingWakeups(from: summary).isEmpty,
            isMonitorsEmpty: summary.monitors.isEmpty,
            isWebhooksEmpty: summary.webhooks.isEmpty,
            isMutedTopicsEmpty: summary.restraint.mutedTopics.isEmpty,
            isRecentRunsEmpty: summary.recentRuns.isEmpty,
            showsDeviceContextHint: !anyDeviceContextSharingEnabled,
            clampedDailyMaxPushes: clampedMax,
            quotaSummaryText: quota
        )
    }

    static func pendingWakeups(from summary: CloudProactiveSummary) -> [CloudProactiveWakeupRecord] {
        summary.wakeups
            .filter { record in
                let status = record.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return status.isEmpty || status == "pending"
            }
            .sorted { lhs, rhs in
                if lhs.triggerAtEpochMs != rhs.triggerAtEpochMs {
                    return lhs.triggerAtEpochMs < rhs.triggerAtEpochMs
                }
                return lhs.id < rhs.id
            }
    }

    static func wakeupSourceLabel(for kind: String) -> String {
        switch kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "commitment":
            return macGatewayL("从对话记下")
        case "snooze":
            return macGatewayL("稍后提醒")
        case "agent":
            return macGatewayL("Amber 安排")
        default:
            return macGatewayL("定时提醒")
        }
    }

    static func normalizedDeliveryMode(for raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines) == "digest" ? "digest" : "immediate"
    }

    static func deliveryModeDisplayText(for raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed {
        case "digest":
            return macGatewayL("并入晨报")
        case "immediate", "":
            return macGatewayL("即时推送")
        default:
            return trimmed
        }
    }

    static func clampDailyMaxPushes(_ value: Int) -> Int {
        min(100, max(1, value))
    }

    static func clampDailyMaxNotifications(_ value: Int) -> Int {
        min(5, max(0, value))
    }

    static let defaultRecommendedHeartbeatIntervalMinutes = 60

    static let heartbeatTipIntervalChoices: [(label: String, minutes: Int)] = [
        ("15分钟", 15),
        ("30分钟", 30),
        ("60分钟 · 推荐", 60),
        ("2小时", 120),
        ("4小时", 240),
    ]

    static func heartbeatTipBodyText(intervalMinutes: Int) -> String {
        let cadenceText: String
        if intervalMinutes >= 60 && intervalMinutes % 60 == 0 {
            let hours = intervalMinutes / 60
            cadenceText = hours == 1 ? "每 60 分钟" : "每 \(hours) 小时"
        } else {
            cadenceText = "每 \(intervalMinutes) 分钟"
        }
        return "你问过但当时没定论的事、聊过的新闻后续，我\(cadenceText)悄悄查一次，有实质进展才贴到这里。每天最多查 8 次。"
    }

    static func shouldShowHeartbeatTip(
        connected: Bool,
        intervalMinutes: Int?,
        dismissedAt: Double?
    ) -> Bool {
        guard connected, let intervalMinutes, intervalMinutes == 0 else { return false }
        if let dismissedAt, dismissedAt > 0 { return false }
        return true
    }

    static func parseHourMinute(_ hhmm: String, calendar: Calendar = .current) -> Date {
        let parts = hhmm.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        let hour = parts.count == 2 ? (Int(parts[0]) ?? 0) : 0
        let minute = parts.count == 2 ? (Int(parts[1]) ?? 0) : 0
        let safeHour = min(23, max(0, hour))
        let safeMinute = min(59, max(0, minute))
        var components = calendar.dateComponents([.year, .month, .day], from: Date())
        components.hour = safeHour
        components.minute = safeMinute
        components.second = 0
        return calendar.date(from: components) ?? Date()
    }

    static func formatHourMinute(_ date: Date, calendar: Calendar = .current) -> String {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        let hour = min(23, max(0, components.hour ?? 0))
        let minute = min(59, max(0, components.minute ?? 0))
        return String(format: "%02d:%02d", hour, minute)
    }

    static func formatTopicKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return macGatewayL("未命名话题") }
        if trimmed.hasPrefix("watchtower:") {
            let suffix = String(trimmed.dropFirst("watchtower:".count))
            return macGatewayL("网页监控") + (suffix.isEmpty ? "" : " · \(suffix)")
        }
        if trimmed.hasPrefix("webhook:") {
            let suffix = String(trimmed.dropFirst("webhook:".count))
            return "Webhook" + (suffix.isEmpty ? "" : " · \(suffix)")
        }
        if trimmed.hasPrefix("prep:event:s:") {
            return macGatewayL("会前准备 · 例会系列")
        }
        if trimmed.hasPrefix("prep:event:") {
            let suffix = String(trimmed.dropFirst("prep:event:".count))
            return macGatewayL("会前准备") + (suffix.isEmpty ? "" : " · \(suffix)")
        }
        if trimmed.hasPrefix("calendar:") {
            let suffix = String(trimmed.dropFirst("calendar:".count))
            return macGatewayL("日程提醒") + (suffix.isEmpty ? "" : " · \(suffix)")
        }
        if trimmed.hasPrefix("wakeup:") {
            let suffix = String(trimmed.dropFirst("wakeup:".count))
            return macGatewayL("定时提醒") + (suffix.isEmpty ? "" : " · \(suffix)")
        }
        if trimmed.hasPrefix("cron:") {
            let suffix = String(trimmed.dropFirst("cron:".count))
            return macGatewayL("周期提醒") + (suffix.isEmpty ? "" : " · \(suffix)")
        }
        return trimmed
    }

    static func formatMutedUntil(
        _ untilEpochMs: Int64,
        nowEpochMs: Int64 = Int64(Date().timeIntervalSince1970 * 1_000),
        timeZone: TimeZone = .current
    ) -> String {
        guard untilEpochMs > 0 else {
            return macGatewayL("到期时间未知")
        }
        if untilEpochMs <= nowEpochMs {
            return macGatewayL("静音已到期")
        }
        let formatted = formatTimestamp(untilEpochMs, timeZone: timeZone)
        return macGatewayL("静音至") + " \(formatted)"
    }

    /// Maps known server outcome strings to readable Chinese labels, and preserves unknown
    /// future outcome strings verbatim for forward compatibility.
    static func outcomeDisplayText(for rawOutcome: String) -> String {
        let trimmed = rawOutcome.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return macGatewayL("未知") }
        switch trimmed {
        case "pushed", "delivered", "sent":
            return macGatewayL("已推送")
        case "digest":
            return macGatewayL("已转入晨报")
        case "suppressed_quiet_hours", "quiet_hours":
            return macGatewayL("静默时段延后")
        case "deferred_budget", "budget_exceeded":
            return macGatewayL("达上限暂缓")
        case "muted", "suppressed_muted":
            return macGatewayL("话题已静音")
        case "blocked_ssrf":
            return macGatewayL("监控地址已被安全策略拦截")
        case "suppressed":
            return macGatewayL("已暂缓推送")
        case "filtered_l1", "filtered_l2", "dropped_l1", "dropped_low_score", "unchanged", "skipped":
            return macGatewayL("无需打扰")
        case "feedback_opened":
            return macGatewayL("已查看")
        case "feedback_replied":
            return macGatewayL("已交由处理")
        case "feedback_dismiss":
            return macGatewayL("已忽略")
        case "feedback_snooze":
            return macGatewayL("已推迟提醒")
        case "feedback_mute_topic":
            return macGatewayL("已静音话题")
        case "wakeup_expired":
            return macGatewayL("提醒已过期")
        case "error", "failed":
            return macGatewayL("执行失败")
        default:
            return trimmed
        }
    }

    static func outcomeTone(for rawOutcome: String) -> OutcomeTone {
        let trimmed = rawOutcome.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed {
        case "pushed", "delivered", "sent", "feedback_opened", "feedback_replied":
            return .success
        case "error", "failed", "blocked_ssrf", "wakeup_expired", "feedback_mute_topic", "suppressed_quiet_hours", "deferred_budget":
            return .warning
        default:
            return .neutral
        }
    }

    static func monitorStatusText(for monitor: CloudProactiveMonitorRecord) -> String {
        var parts: [String] = [
            monitor.enabled ? macGatewayL("已开启") : macGatewayL("已暂停"),
            deliveryModeDisplayText(for: monitor.deliveryMode),
            macGatewayL("每 \(max(1, monitor.intervalMinutes)) 分钟")
        ]
        if let outcome = monitor.lastOutcome?.trimmingCharacters(in: .whitespacesAndNewlines),
           !outcome.isEmpty {
            parts.append(outcomeDisplayText(for: outcome))
        }
        return parts.joined(separator: " · ")
    }

    static func webhookStatusText(for webhook: CloudProactiveWebhookRecord) -> String {
        var parts: [String] = [
            webhook.enabled ? macGatewayL("已开启") : macGatewayL("已暂停"),
            macGatewayL("已触发 \(max(0, webhook.triggerCount)) 次")
        ]
        let instruction = webhook.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if !instruction.isEmpty {
            parts.append(String(instruction.prefix(48)))
        }
        return parts.joined(separator: " · ")
    }

    static func runDisplayTitle(for run: CloudProactiveRunHistoryEntry) -> String {
        let title = run.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        let topic = run.topicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !topic.isEmpty { return formatTopicKey(topic) }
        return macGatewayL("未命名运行")
    }

    static func formatTimestamp(_ epochMs: Int64, timeZone: TimeZone = .current) -> String {
        guard epochMs > 0 else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(epochMs) / 1_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let comps = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        return String(format: "%02d-%02d %02d:%02d", month, day, hour, minute)
    }
}

// MARK: - Lightweight Cloud Proactive Center View

struct CloudProactiveCenterView: View {
    @StateObject private var store: CloudProactiveStore
    private let gatewayStore: MacGatewayStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var pixelHelpers: IOSProactivePixelHelperStore?
    @State private var busyWakeupIds: Set<String> = []
    @State private var busyMonitorIds: Set<String> = []
    @State private var busyWebhookIds: Set<String> = []
    @State private var busyMutedTopics: Set<String> = []
    @State private var isUpdatingRestraint = false
    @State private var pendingDeleteMonitor: CloudProactiveMonitorRecord?
    @State private var pendingDeleteWebhook: CloudProactiveWebhookRecord?
    @State private var isPresentingGitHubTemplate = false
    @State private var githubRepoSlug = ""
    @State private var githubDeliveryMode = "digest"
    @State private var isSubmittingGitHubMonitor = false
    @State private var customHeartbeatMinutesText = ""
    @State private var pendingWatchRevocation: CloudProactiveMailWatchSummary?
    @State private var isPresentingAdvancedSettings = false
    @State private var isRecentRunsExpanded = false
    @State private var hasCalendarFullAccess = false
    @State private var routineMeetingCandidates: [MacGatewayStore.RoutineCalendarSeriesCandidate] = []

    init(
        store: CloudProactiveStore? = nil,
        gatewayStore: MacGatewayStore = .shared
    ) {
        self._store = StateObject(wrappedValue: store ?? (gatewayStore === MacGatewayStore.shared ? .shared : CloudProactiveStore(gatewayStore: gatewayStore)))
        self.gatewayStore = gatewayStore
    }

    var body: some View {
        ZStack {
            AmberTheme.background.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                if let error = store.lastError, !error.isEmpty, !isPresentingGitHubTemplate {
                    errorBanner(error)
                }
                scrollBody
            }
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .tint(AmberTheme.accent)
        .task(id: gatewayStore.slot(for: .cloud).connection) {
            pendingWatchRevocation = nil
            await reload()
        }
        .task(id: gatewayStore.slot(for: .cloud).shareCalendarUpcomingEnabled) {
            await refreshRoutineMeetingCandidates()
        }
        .confirmationDialog("停止这项邮件跟进？", isPresented: Binding(
            get: { pendingWatchRevocation != nil }, set: { if !$0 { pendingWatchRevocation = nil } }
        ), presenting: pendingWatchRevocation) { watch in
            Button("停止跟进", role: .destructive) { Task { await store.revokeMailWatch(watch) } }
            Button("取消", role: .cancel) {}
        } message: { watch in
            Text(verbatim: watch.filterSummary)
        }
        .confirmationDialog(
            macGatewayL("删除该网页监控？"),
            isPresented: Binding(
                get: { pendingDeleteMonitor != nil },
                set: { if !$0 { pendingDeleteMonitor = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let monitor = pendingDeleteMonitor {
                Button(macGatewayL("删除"), role: .destructive) {
                    performDeleteMonitor(monitor.id)
                }
            }
            Button(macGatewayL("取消"), role: .cancel) {
                pendingDeleteMonitor = nil
            }
        } message: {
            if let monitor = pendingDeleteMonitor {
                Text(verbatim: monitor.title)
            }
        }
        .confirmationDialog(
            macGatewayL("删除该入站 Webhook？"),
            isPresented: Binding(
                get: { pendingDeleteWebhook != nil },
                set: { if !$0 { pendingDeleteWebhook = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let webhook = pendingDeleteWebhook {
                Button(macGatewayL("删除"), role: .destructive) {
                    performDeleteWebhook(webhook.id)
                }
            }
            Button(macGatewayL("取消"), role: .cancel) {
                pendingDeleteWebhook = nil
            }
        } message: {
            if let webhook = pendingDeleteWebhook {
                Text(verbatim: webhook.name)
            }
        }
        .sheet(isPresented: $isPresentingGitHubTemplate) {
            githubReleaseTemplateSheet
        }
        .sheet(isPresented: $isPresentingAdvancedSettings) {
            proactiveAdvancedSettingsSheet
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            AmberGlassCircleButton(systemImage: "chevron.left", accessibilityLabel: "返回", size: 44, symbolSize: 20) {
                dismiss()
            }
            Spacer(minLength: 0)
            Text(verbatim: macGatewayL("主动提醒中心"))
                .font(.title2.weight(.bold))
                .foregroundStyle(AmberTheme.foreground)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
                Task { await reload() }
            } label: {
                if store.isLoading {
                    ProgressView()
                        .frame(width: 44, height: 44)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(AmberTheme.accent)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .disabled(store.isLoading)
            .accessibilityLabel(Text(verbatim: macGatewayL("刷新主动提醒")))
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 14)
    }

    private var scrollBody: some View {
        ScrollView {
            VStack(spacing: 0) {
                if !gatewayStore.anyDeviceContextSharingEnabled {
                    deviceContextGentleNotice
                }

                if !store.storylines.isEmpty { storylineSection }
                if let summary = store.summary {
                    let snapshot = CloudProactiveCenterPresentation.makeSnapshot(
                        summary: summary,
                        anyDeviceContextSharingEnabled: gatewayStore.anyDeviceContextSharingEnabled
                    )
                    let pendingWakeups = CloudProactiveCenterPresentation.pendingWakeups(from: summary)

                    if !pendingWakeups.isEmpty {
                        pendingWakeupsSection(pendingWakeups)
                    }

                    if !summary.monitors.isEmpty {
                        monitorsSection(summary.monitors)
                    }

                    if !summary.mailWatches.isEmpty {
                        activeMailWatchesSection(summary.mailWatches)
                    }

                    if store.storylines.isEmpty && pendingWakeups.isEmpty && summary.monitors.isEmpty && summary.mailWatches.isEmpty {
                        proactiveHomeQuietEmptyCard
                    }

                    if gatewayStore.slot(for: .cloud).shareCalendarUpcomingEnabled && hasCalendarFullAccess {
                        importantMeetingsSection
                    }

                    proactiveAdvancedEntryCard(summary: summary, snapshot: snapshot)
                } else if store.isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(verbatim: macGatewayL("正在加载主动提醒配置…"))
                            .font(.subheadline)
                            .foregroundStyle(AmberTheme.muted)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                } else if store.storylines.isEmpty {
                    emptyUnloadedCard
                }
            }
            .padding(.bottom, 36)
        }
        .scrollIndicators(.hidden)
        .refreshable {
            await reload()
            await refreshRoutineMeetingCandidates()
        }
    }

    private func reload() async {
        await store.refreshSummary()
        await store.refreshStorylines(showError: true)
    }

    private var storylineSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "替你挂着的事")
            AmberFormGroup {
                ForEach(Array(store.storylines.enumerated()), id: \.element.id) { index, line in
                    if index > 0 { MacGatewayRowDivider() }
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: line.displayTitle)
                                .font(.body.weight(.medium)).lineLimit(2)
                            Text(verbatim: line.currentState).font(.caption).foregroundStyle(AmberTheme.muted).lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if line.canManage == true {
                            Menu {
                                Button("停止跟进") { Task { await store.stopStoryline(line, delete: false) } }
                                Button("删除", role: .destructive) { Task { await store.stopStoryline(line, delete: true) } }
                            } label: {
                                Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                            }
                            .accessibilityLabel("管理跟进")
                            .disabled(store.busyStorylines.contains(line.id))
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                }
            }
        }
    }

    private func refreshRoutineMeetingCandidates() async {
        let shareCalendar = gatewayStore.slot(for: .cloud).shareCalendarUpcomingEnabled
        let result: (Bool, [MacGatewayStore.RoutineCalendarSeriesCandidate]) = await Task.detached(priority: .userInitiated) {
            let fullAccess = EKEventStore.authorizationStatus(for: .event) == .fullAccess
            guard shareCalendar && fullAccess else {
                return (fullAccess, [])
            }
            return (true, MacGatewayStore.fetchRoutineCalendarSeriesCandidates())
        }.value
        guard !Task.isCancelled else { return }
        hasCalendarFullAccess = result.0
        routineMeetingCandidates = result.1
    }

    private var importantMeetingsSection: some View {
        let cloudSlot = gatewayStore.slot(for: .cloud)
        let selectedKeys = cloudSlot.importantCalendarSeriesKeys
        let atLimit = selectedKeys.count >= MacGatewayStore.maxImportantCalendarSeriesKeys
        let footerText = ProactiveP1Policy.importantMeetingRequiresRelatedMemory
            ? macGatewayL("例会默认不做会前准备。标为重点后，只在有相关记忆时准备，不会套话。")
            : macGatewayL("例会默认不做会前准备。标为重点后，将在会前提供准备或时间提醒。")

        return VStack(spacing: 0) {
            AmberSectionLabel(text: "重点会议")
            AmberFormGroup {
                if routineMeetingCandidates.isEmpty {
                    emptyRow(macGatewayL("未来 14 天内暂无重复例会"))
                } else {
                    ForEach(Array(routineMeetingCandidates.enumerated()), id: \.element.id) { index, candidate in
                        if index > 0 {
                            MacGatewayRowDivider()
                        }
                        let isImportant = selectedKeys.contains(candidate.seriesKey)
                        let toggleBinding = Binding<Bool>(
                            get: { isImportant },
                            set: { newValue in
                                cloudSlot.setCalendarSeriesImportant(candidate.seriesKey, important: newValue)
                            }
                        )
                        Toggle(isOn: toggleBinding) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: candidate.title)
                                    .font(.body)
                                    .foregroundStyle(AmberTheme.foreground)
                                    .lineLimit(2)
                                Text(verbatim: candidate.cadenceLabel)
                                    .font(.caption)
                                    .foregroundStyle(AmberTheme.muted)
                            }
                        }
                        .disabled(!isImportant && atLimit)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .accessibilityIdentifier("proactive.importantMeeting.\(candidate.seriesKey)")
                    }
                }
            }
            MacGatewaySectionFooter(text: footerText)
        }
    }

    private var proactiveHomeQuietEmptyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                MacGatewayIconPlate(icon: "sparkles")
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: macGatewayL("目前没有进行中的主动提醒"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AmberTheme.foreground)
                    Text(verbatim: macGatewayL("在对话里直接让 Amber 帮你记下待办、盯梢网页或定时提醒，待触发的事项会显示在这里。"))
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Button {
                githubRepoSlug = ""
                githubDeliveryMode = "digest"
                isPresentingGitHubTemplate = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus.circle.fill")
                        .font(.caption.weight(.semibold))
                    Text(verbatim: macGatewayL("订阅 GitHub Release"))
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(AmberTheme.accent)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(AmberTheme.accent.opacity(0.12), in: Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: AmberTheme.radiusXLarge, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: AmberTheme.radiusXLarge, style: .continuous)
                .strokeBorder(AmberTheme.borderSoft, lineWidth: 0.75)
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 10)
    }

    private func activeMailWatchesSection(_ watches: [CloudProactiveMailWatchSummary]) -> some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "邮件跟进")
            AmberFormGroup {
                ForEach(Array(watches.enumerated()), id: \.element.id) { index, watch in
                    if index > 0 {
                        MacGatewayRowDivider()
                    }
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: watch.filterSummary.isEmpty ? watch.accountBinding : watch.filterSummary)
                                .font(.body.weight(.medium))
                                .foregroundStyle(AmberTheme.foreground)
                                .lineLimit(2)
                            Text(verbatim: watchStatus(watch))
                                .font(.caption)
                                .foregroundStyle(watch.gapDetected ? MacDelegationSemanticInk.danger : AmberTheme.muted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        MacGatewayCapsuleButton(title: macGatewayL("停止跟进")) {
                            pendingWatchRevocation = watch
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
        }
    }

    private func proactiveAdvancedSummaryText(
        summary: CloudProactiveSummary,
        snapshot: CloudProactiveCenterPresentation.SectionSnapshot
    ) -> String {
        var parts: [String] = []
        if summary.restraint.quietHoursEnabled {
            parts.append("静默 \(summary.restraint.quietHoursStart)–\(summary.restraint.quietHoursEnd)")
        }
        parts.append("每日上限 \(snapshot.clampedDailyMaxPushes)")
        if !summary.webhooks.isEmpty {
            parts.append("\(summary.webhooks.count) 个 Webhook")
        }
        if !summary.restraint.mutedTopics.isEmpty {
            parts.append("\(summary.restraint.mutedTopics.count) 个已静音")
        }
        return parts.joined(separator: " · ")
    }

    private func proactiveAdvancedEntryCard(
        summary: CloudProactiveSummary,
        snapshot: CloudProactiveCenterPresentation.SectionSnapshot
    ) -> some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "偏好")
            AmberFormGroup {
                Button {
                    isPresentingAdvancedSettings = true
                } label: {
                    HStack(spacing: 12) {
                        MacGatewayIconPlate(icon: "slider.horizontal.3")
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: macGatewayL("提醒设置与运行记录"))
                                .font(.body.weight(.medium))
                                .foregroundStyle(AmberTheme.foreground)
                            Text(verbatim: proactiveAdvancedSummaryText(summary: summary, snapshot: snapshot))
                                .font(.caption)
                                .foregroundStyle(AmberTheme.muted)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AmberTheme.muted2)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("proactive.center.openAdvancedSettings")
            }
        }
    }

    private var proactiveAdvancedSettingsSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    if let summary = store.summary {
                        let snapshot = CloudProactiveCenterPresentation.makeSnapshot(
                            summary: summary,
                            anyDeviceContextSharingEnabled: gatewayStore.anyDeviceContextSharingEnabled
                        )
                        restraintSection(summary.restraint, snapshot: snapshot)
                        monitorsSection(summary.monitors)
                        webhooksSection(summary.webhooks)
                        if !summary.restraint.mutedTopics.isEmpty {
                            mutedTopicsSection(summary.restraint.mutedTopics)
                        }
                        if !summary.recentRuns.isEmpty {
                            recentRunsDisclosureSection(summary.recentRuns)
                        }
                    }
                }
                .padding(.bottom, 32)
            }
            .background(AmberTheme.background.ignoresSafeArea())
            .navigationTitle(Text(verbatim: macGatewayL("高级设置与记录")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(macGatewayL("完成")) {
                        isPresentingAdvancedSettings = false
                    }
                    .foregroundStyle(AmberTheme.accent)
                }
            }
        }
        .presentationDetents([.large])
    }

    private func recentRunsDisclosureSection(_ runs: [CloudProactiveRunHistoryEntry]) -> some View {
        let previewRuns = Array(runs.prefix(8))
        return VStack(spacing: 0) {
            AmberSectionLabel(text: "运行记录")
            AmberFormGroup {
                DisclosureGroup(isExpanded: $isRecentRunsExpanded) {
                    ForEach(Array(previewRuns.enumerated()), id: \.element.id) { index, run in
                        if index > 0 {
                            MacGatewayRowDivider()
                        }
                        recentRunRow(run)
                    }
                } label: {
                    Text(verbatim: macGatewayL("最近 \(previewRuns.count) 条运行记录"))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AmberTheme.foreground)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    private var deviceContextGentleNotice: some View {
        Text(verbatim: macGatewayL("本机只读摘要共享当前处于关闭状态，如需基于日程或待办的主动提醒，可在上一页按需开启。"))
            .font(.caption)
            .foregroundStyle(AmberTheme.muted)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.bottom, 6)
    }

    private func errorBanner(_ error: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(MacDelegationSemanticInk.warning)
                .padding(.top, 2)
            Text(verbatim: error)
                .font(.footnote)
                .foregroundStyle(AmberTheme.foreground)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(
            MacDelegationSemanticInk.warning.opacity(colorScheme == .dark ? 0.16 : 0.1),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(MacDelegationSemanticInk.warning.opacity(0.4), lineWidth: 0.75)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var emptyUnloadedCard: some View {
        AmberFormGroup {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: macGatewayL("暂未获取到云端主动提醒信息"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
                Text(verbatim: macGatewayL("请确认已配对 Amber · 云端且网络畅通，下拉或点击右上角重试。"))
                    .font(.footnote)
                    .foregroundStyle(AmberTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, 12)
    }

    // MARK: - Pending Wakeups

    private func pendingWakeupsSection(_ wakeups: [CloudProactiveWakeupRecord]) -> some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "待提醒")
            AmberFormGroup {
                if wakeups.isEmpty {
                    emptyRow(macGatewayL("暂无待触发的提醒，对话中约定的事项或稍后提醒会显示在这里。"))
                } else {
                    ForEach(Array(wakeups.enumerated()), id: \.element.id) { index, wakeup in
                        if index > 0 {
                            MacGatewayRowDivider()
                        }
                        pendingWakeupRow(wakeup)
                    }
                }
            }
        }
    }

    private func pendingWakeupRow(_ wakeup: CloudProactiveWakeupRecord) -> some View {
        let isBusy = busyWakeupIds.contains(wakeup.id)
        let sourceLabel = CloudProactiveCenterPresentation.wakeupSourceLabel(for: wakeup.kind)
        let badgeColor: Color = {
            switch wakeup.kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "commitment":
                return AmberTheme.accent
            case "snooze":
                return MacDelegationSemanticInk.warning
            default:
                return AmberTheme.muted
            }
        }()
        let triggerText = CloudProactiveCenterPresentation.formatTimestamp(wakeup.triggerAtEpochMs)
        let trimmedDetail = wakeup.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let helperKey = "wakeup:\(wakeup.id)"
        let helperName = pixelHelpers?.existingHelperName(forKey: helperKey)
            ?? ChatSubAgentPixelSpriteLibrary.spriteName(for: helperKey)

        return HStack(alignment: .center, spacing: 10) {
            ChatSubAgentPixelAvatar(
                identity: helperName,
                size: 24,
                isRunning: false
            )

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: wakeup.title.isEmpty ? macGatewayL("未命名提醒") : wakeup.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(2)

                    Text(verbatim: helperName)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(AmberTheme.muted)
                        .lineLimit(1)

                    Text(verbatim: sourceLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(badgeColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            badgeColor.opacity(colorScheme == .dark ? 0.22 : 0.12),
                            in: Capsule(style: .continuous)
                        )
                        .fixedSize()
                }

                if !trimmedDetail.isEmpty {
                    Text(verbatim: trimmedDetail)
                        .font(.caption)
                        .foregroundStyle(AmberTheme.foreground2)
                        .lineLimit(2)
                }

                if !triggerText.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "clock")
                            .font(.caption2)
                        Text(verbatim: macGatewayL("计划触发") + " \(triggerText)")
                            .font(.caption2.monospacedDigit())
                    }
                    .foregroundStyle(AmberTheme.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isBusy {
                ProgressView()
                    .frame(width: 44, height: 36)
            } else {
                MacGatewayCapsuleButton(title: macGatewayL("取消")) {
                    performCancelWakeup(wakeup.id)
                }
                .accessibilityLabel(Text(verbatim: macGatewayL("取消待提醒") + " \(wakeup.title)"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .task(id: helperKey) { bindPixelHelper(for: helperKey) }
    }

    // MARK: - Restraint, Quiet Hours, Pulse & Commitment Extraction

    private func restraintSection(
        _ restraint: CloudProactiveRestraintSnapshot,
        snapshot: CloudProactiveCenterPresentation.SectionSnapshot
    ) -> some View {
        let quietToggleBinding = Binding<Bool>(
            get: { restraint.quietHoursEnabled },
            set: { newValue in
                guard newValue != restraint.quietHoursEnabled else { return }
                applyRestraintPatch(CloudProactiveRestraintPatch(quietHoursEnabled: newValue))
            }
        )

        let startDateBinding = Binding<Date>(
            get: { CloudProactiveCenterPresentation.parseHourMinute(restraint.quietHoursStart) },
            set: { newDate in
                let formatted = CloudProactiveCenterPresentation.formatHourMinute(newDate)
                guard formatted != restraint.quietHoursStart else { return }
                applyRestraintPatch(CloudProactiveRestraintPatch(quietHoursStart: formatted))
            }
        )

        let endDateBinding = Binding<Date>(
            get: { CloudProactiveCenterPresentation.parseHourMinute(restraint.quietHoursEnd) },
            set: { newDate in
                let formatted = CloudProactiveCenterPresentation.formatHourMinute(newDate)
                guard formatted != restraint.quietHoursEnd else { return }
                applyRestraintPatch(CloudProactiveRestraintPatch(quietHoursEnd: formatted))
            }
        )

        let maxPushesBinding = Binding<Int>(
            get: { snapshot.clampedDailyMaxPushes },
            set: { newValue in
                let clamped = CloudProactiveCenterPresentation.clampDailyMaxPushes(newValue)
                guard clamped != restraint.dailyMaxPushes else { return }
                applyRestraintPatch(CloudProactiveRestraintPatch(dailyMaxPushes: clamped))
            }
        )

        let clampedMaxNotifications = CloudProactiveCenterPresentation.clampDailyMaxNotifications(restraint.dailyMaxNotifications)
        let maxNotificationsBinding = Binding<Int>(
            get: { clampedMaxNotifications },
            set: { newValue in
                let clamped = CloudProactiveCenterPresentation.clampDailyMaxNotifications(newValue)
                guard clamped != restraint.dailyMaxNotifications else { return }
                applyRestraintPatch(CloudProactiveRestraintPatch(dailyMaxNotifications: clamped))
            }
        )

        let pulseToggleBinding = Binding<Bool>(
            get: { restraint.pulseEnabled },
            set: { newValue in
                guard newValue != restraint.pulseEnabled else { return }
                applyRestraintPatch(CloudProactiveRestraintPatch(pulseEnabled: newValue))
            }
        )

        let pulseDateBinding = Binding<Date>(
            get: { CloudProactiveCenterPresentation.parseHourMinute(restraint.pulseTime) },
            set: { newDate in
                let formatted = CloudProactiveCenterPresentation.formatHourMinute(newDate)
                guard formatted != restraint.pulseTime else { return }
                applyRestraintPatch(CloudProactiveRestraintPatch(pulseTime: formatted))
            }
        )

        let commitmentToggleBinding = Binding<Bool>(
            get: { restraint.commitmentExtractionEnabled },
            set: { newValue in
                guard newValue != restraint.commitmentExtractionEnabled else { return }
                applyRestraintPatch(CloudProactiveRestraintPatch(commitmentExtractionEnabled: newValue))
            }
        )

        return VStack(spacing: 0) {
            AmberSectionLabel(text: "节制与静默时段")
            AmberFormGroup {
                Toggle(isOn: quietToggleBinding) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: macGatewayL("启用静默时段"))
                            .font(.body)
                            .foregroundStyle(AmberTheme.foreground)
                        Text(verbatim: macGatewayL("静默时段内普通主动提醒将延后，避免夜间打扰"))
                            .font(.caption)
                            .foregroundStyle(AmberTheme.muted)
                    }
                }
                .disabled(isUpdatingRestraint)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if restraint.quietHoursEnabled {
                    MacGatewayRowDivider()
                    HStack {
                        Text(verbatim: macGatewayL("开始时间"))
                            .font(.body)
                            .foregroundStyle(AmberTheme.foreground)
                        Spacer(minLength: 8)
                        DatePicker(
                            macGatewayL("开始时间"),
                            selection: startDateBinding,
                            displayedComponents: .hourAndMinute
                        )
                        .labelsHidden()
                        .disabled(isUpdatingRestraint)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)

                    MacGatewayRowDivider()
                    HStack {
                        Text(verbatim: macGatewayL("结束时间"))
                            .font(.body)
                            .foregroundStyle(AmberTheme.foreground)
                        Spacer(minLength: 8)
                        DatePicker(
                            macGatewayL("结束时间"),
                            selection: endDateBinding,
                            displayedComponents: .hourAndMinute
                        )
                        .labelsHidden()
                        .disabled(isUpdatingRestraint)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }

                MacGatewayRowDivider()
                Stepper(value: maxPushesBinding, in: 1...100) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: macGatewayL("每日最多新增动态"))
                            .font(.body)
                            .foregroundStyle(AmberTheme.foreground)
                        Text(verbatim: "\(snapshot.clampedDailyMaxPushes) " + macGatewayL("条/天"))
                            .font(.caption)
                            .foregroundStyle(AmberTheme.muted)
                    }
                }
                .disabled(isUpdatingRestraint)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                MacGatewayRowDivider()
                Stepper(value: maxNotificationsBinding, in: 0...5) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: macGatewayL("每日最多通知"))
                            .font(.body)
                            .foregroundStyle(AmberTheme.foreground)
                        Text(verbatim: "\(clampedMaxNotifications) " + macGatewayL("条/天"))
                            .font(.caption)
                            .foregroundStyle(AmberTheme.muted)
                        Text(verbatim: macGatewayL("超出的仍会贴在动态墙，只是不响铃"))
                            .font(.caption2)
                            .foregroundStyle(AmberTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .disabled(isUpdatingRestraint)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .accessibilityIdentifier("proactive.restraint.dailyMaxNotificationsStepper")

                MacGatewayRowDivider()
                Toggle(isOn: pulseToggleBinding) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: macGatewayL("每日晨报"))
                            .font(.body)
                            .foregroundStyle(AmberTheme.foreground)
                        Text(verbatim: macGatewayL("有缓冲内容或今日日程时汇总推送一次，无内容不打扰"))
                            .font(.caption)
                            .foregroundStyle(AmberTheme.muted)
                    }
                }
                .disabled(isUpdatingRestraint)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if restraint.pulseEnabled {
                    MacGatewayRowDivider()
                    HStack {
                        Text(verbatim: macGatewayL("晨报时间"))
                            .font(.body)
                            .foregroundStyle(AmberTheme.foreground)
                        Spacer(minLength: 8)
                        DatePicker(
                            macGatewayL("晨报时间"),
                            selection: pulseDateBinding,
                            displayedComponents: .hourAndMinute
                        )
                        .labelsHidden()
                        .disabled(isUpdatingRestraint)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }

                MacGatewayRowDivider()
                Toggle(isOn: commitmentToggleBinding) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: macGatewayL("自动抽取对话承诺"))
                            .font(.body)
                            .foregroundStyle(AmberTheme.foreground)
                        Text(verbatim: macGatewayL("仅在开启记忆的对话中生效，自动记下的提醒会出现在上方待提醒列表"))
                            .font(.caption)
                            .foregroundStyle(AmberTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .disabled(isUpdatingRestraint)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                MacGatewayRowDivider()
                heartbeatControlsRow(restraint)
            }
            MacGatewaySectionFooter(
                text: snapshot.quotaSummaryText
                    + " · "
                    + heartbeatUsageSummary(restraint)
                    + (restraint.zoneId.isEmpty ? "" : " · \(restraint.zoneId)")
            )
        }
    }

    private static let heartbeatPresetIntervals: [(label: String, minutes: Int)] = [
        ("关闭", 0),
        ("15m", 15),
        ("30m", 30),
        ("60m", 60),
        ("120m", 120),
        ("240m", 240),
    ]

    private func heartbeatUsageSummary(_ r: CloudProactiveRestraintSnapshot) -> String {
        let state = r.heartbeatIntervalMinutes == 0 ? "心跳关闭" : "心跳每 \(r.heartbeatIntervalMinutes) 分钟"
        let effectiveDeliveries = min(r.heartbeatMaxDeliveriesPerDay, r.dailyMaxPushes)
        return "\(state)（检查 \(r.heartbeatDigsToday)/\(r.heartbeatMaxDigsPerDay) · Token \(r.heartbeatTokensUsedToday)/\(r.heartbeatMaxTokensPerDay) · 补充 \(r.heartbeatDeliveriesToday)/\(effectiveDeliveries)）"
    }

    @ViewBuilder
    private func heartbeatControlsRow(_ restraint: CloudProactiveRestraintSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: macGatewayL("后台心跳补挖"))
                        .font(.body)
                        .foregroundStyle(AmberTheme.foreground)
                    Text(verbatim: macGatewayL("按间隔检查未完公开事项与已授权邮件跟进，0 即关闭，推荐 60 分钟"))
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if restraint.heartbeatIntervalMinutes == 0 {
                        Text(verbatim: macGatewayL("关闭时，没定论的问题和新闻后续不会被追查"))
                            .font(.caption)
                            .foregroundStyle(AmberTheme.foreground2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Text(verbatim: restraint.heartbeatIntervalMinutes == 0 ? macGatewayL("已关闭") : "\(restraint.heartbeatIntervalMinutes)m")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(restraint.heartbeatIntervalMinutes > 0 ? AmberTheme.accent : AmberTheme.muted)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Self.heartbeatPresetIntervals, id: \.minutes) { preset in
                        let selected = restraint.heartbeatIntervalMinutes == preset.minutes
                        Button {
                            guard !selected else { return }
                            applyRestraintPatch(CloudProactiveRestraintPatch(heartbeatIntervalMinutes: preset.minutes))
                        } label: {
                            Text(verbatim: preset.label)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .foregroundStyle(selected ? .white : AmberTheme.foreground)
                                .background(
                                    selected ? AmberTheme.accent : AmberTheme.surface2,
                                    in: Capsule(style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(isUpdatingRestraint)
                    }
                }
            }

            HStack(spacing: 8) {
                TextField("自定义 15–1440 分钟", text: $customHeartbeatMinutesText)
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                Button(macGatewayL("应用")) {
                    let trimmed = customHeartbeatMinutesText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let mins = Int(trimmed), (15...1440).contains(mins) {
                        applyRestraintPatch(CloudProactiveRestraintPatch(heartbeatIntervalMinutes: mins))
                        customHeartbeatMinutesText = ""
                    }
                }
                .font(.caption.weight(.semibold))
                .disabled(isUpdatingRestraint || {
                    let trimmed = customHeartbeatMinutesText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let mins = Int(trimmed) else { return true }
                    return !(15...1440).contains(mins)
                }())
            }

            DisclosureGroup(macGatewayL("每日心跳预算")) {
                VStack(spacing: 8) {
                    HeartbeatBudgetRow(title: macGatewayL("检查次数"), value: restraint.heartbeatMaxDigsPerDay, range: 0...48) {
                        applyRestraintPatch(CloudProactiveRestraintPatch(heartbeatMaxDigsPerDay: $0))
                    }
                    HeartbeatBudgetRow(title: macGatewayL("模型 Token"), value: restraint.heartbeatMaxTokensPerDay, range: 0...500_000) {
                        applyRestraintPatch(CloudProactiveRestraintPatch(heartbeatMaxTokensPerDay: $0))
                    }
                    HeartbeatBudgetRow(title: macGatewayL("补充条数"), value: restraint.heartbeatMaxDeliveriesPerDay, range: 0...5) {
                        applyRestraintPatch(CloudProactiveRestraintPatch(heartbeatMaxDeliveriesPerDay: $0))
                    }
                }
                .padding(.top, 6)
                .disabled(isUpdatingRestraint)
            }

            Divider()

            Toggle(isOn: Binding(
                get: { restraint.autoReactionsEnabled },
                set: { newValue in
                    applyRestraintPatch(CloudProactiveRestraintPatch(autoReactionsEnabled: newValue))
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: macGatewayL("自动气泡表情"))
                        .font(.body)
                        .foregroundStyle(AmberTheme.foreground)
                    Text(verbatim: macGatewayL("Agent 克制档：最近 5 条主人消息最多贴 1 次，保留完整文字答复"))
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(isUpdatingRestraint)
            .accessibilityIdentifier("proactive.restraint.autoReactionsToggle")

            if let watches = store.summary?.mailWatches, !watches.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "已授权邮件跟进（\(watches.count)）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AmberTheme.foreground)
                    ForEach(watches) { watch in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: watch.filterSummary.isEmpty ? watch.accountBinding : watch.filterSummary)
                                Text(verbatim: watchStatus(watch))
                                    .foregroundStyle(watch.gapDetected ? MacDelegationSemanticInk.danger : AmberTheme.muted)
                                if let millis = watch.lastFullCheckAtMs {
                                    let date = Date(timeIntervalSince1970: Double(millis) / 1_000)
                                    Text("最近完整检查 \(date.formatted(date: .abbreviated, time: .shortened))")
                                        .foregroundStyle(AmberTheme.muted)
                                }
                            }
                            .font(.caption)
                            Spacer(minLength: 4)
                            Button("停止跟进") { pendingWatchRevocation = watch }
                                .font(.caption)
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func watchStatus(_ watch: CloudProactiveMailWatchSummary) -> String {
        if watch.gapDetected { return macGatewayL("这段时间未完整检查") }
        switch watch.lastCheckStatus {
        case "waiting_device_offline": return macGatewayL("正在等待 Mac 上线")
        case "pending", "baseline_pending": return macGatewayL("等待首次检查")
        case "armed": return macGatewayL("已开始跟进")
        case "paginating": return macGatewayL("还有邮件待检查")
        case "ok": return macGatewayL("检查完成")
        case "matched_delivered": return macGatewayL("已在原会话补充")
        case "account_binding_changed": return macGatewayL("账号已更换，需重新授权")
        default: return watch.lastCheckStatus
        }
    }

    // MARK: - Watchtower Monitors

    private func monitorsSection(_ monitors: [CloudProactiveMonitorRecord]) -> some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "网页监控")
            AmberFormGroup {
                if monitors.isEmpty {
                    emptyRow(macGatewayL("暂无网页监控，可直接订阅 GitHub Release 或在云端对话里告诉 Amber 创建。"))
                } else {
                    ForEach(Array(monitors.enumerated()), id: \.element.id) { index, monitor in
                        if index > 0 {
                            MacGatewayRowDivider()
                        }
                        monitorRow(monitor)
                    }
                }

                MacGatewayRowDivider()
                Button {
                    githubRepoSlug = ""
                    githubDeliveryMode = "digest"
                    isPresentingGitHubTemplate = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "plus.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AmberTheme.accent)
                        Text(verbatim: macGatewayL("订阅 GitHub Release"))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AmberTheme.accent)
                        Spacer(minLength: 0)
                        Text(verbatim: "owner/repo")
                            .font(.caption.monospaced())
                            .foregroundStyle(AmberTheme.muted)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func monitorRow(_ monitor: CloudProactiveMonitorRecord) -> some View {
        let isBusy = busyMonitorIds.contains(monitor.id)
        let toggleBinding = Binding<Bool>(
            get: { monitor.enabled },
            set: { newValue in
                guard newValue != monitor.enabled else { return }
                performSetMonitorEnabled(id: monitor.id, enabled: newValue)
            }
        )
        let currentDeliveryMode = CloudProactiveCenterPresentation.normalizedDeliveryMode(for: monitor.deliveryMode)
        let deliveryModeBinding = Binding<String>(
            get: { currentDeliveryMode },
            set: { newMode in
                guard newMode != currentDeliveryMode else { return }
                performSetMonitorDeliveryMode(id: monitor.id, mode: newMode)
            }
        )

        let helperKey = "watchtower:\(monitor.id)"
        let helperName = pixelHelpers?.existingHelperName(forKey: helperKey)
            ?? ChatSubAgentPixelSpriteLibrary.spriteName(for: helperKey)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                ChatSubAgentPixelAvatar(
                    identity: helperName,
                    size: 24,
                    isRunning: false
                )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: monitor.title.isEmpty ? monitor.url : monitor.title)
                            .font(.body.weight(.medium))
                            .foregroundStyle(AmberTheme.foreground)
                            .lineLimit(2)

                        Text(verbatim: helperName)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(AmberTheme.muted)
                            .lineLimit(1)
                    }
                    Text(verbatim: monitor.url)
                        .font(.caption.monospaced())
                        .foregroundStyle(AmberTheme.muted)
                        .lineLimit(1)
                    Text(verbatim: CloudProactiveCenterPresentation.monitorStatusText(for: monitor))
                        .font(.caption2)
                        .foregroundStyle(AmberTheme.foreground2)
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if isBusy {
                    ProgressView()
                        .frame(width: 36, height: 36)
                } else {
                    Toggle("", isOn: toggleBinding)
                        .labelsHidden()
                        .accessibilityLabel(Text(verbatim: macGatewayL("启停监控") + " \(monitor.title)"))

                    Button {
                        pendingDeleteMonitor = monitor
                    } label: {
                        Image(systemName: "trash")
                            .font(.subheadline)
                            .foregroundStyle(MacDelegationSemanticInk.danger)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: macGatewayL("删除监控") + " \(monitor.title)"))
                }
            }

            HStack(spacing: 10) {
                Text(verbatim: macGatewayL("投递方式"))
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
                Spacer(minLength: 6)
                Picker(macGatewayL("投递方式"), selection: deliveryModeBinding) {
                    Text(verbatim: macGatewayL("即时推送")).tag("immediate")
                    Text(verbatim: macGatewayL("并入晨报")).tag("digest")
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 196)
                .disabled(isBusy)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .task(id: helperKey) { bindPixelHelper(for: helperKey) }
    }

    private func bindPixelHelper(for key: String) {
        let store = IOSProactivePixelHelperStore.shared
        store.helperName(forKey: key)
        pixelHelpers = store
    }

    private var githubReleaseTemplateSheet: some View {
        let trimmedSlug = githubRepoSlug.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedURL = MacGatewayClient.buildGitHubReleaseFeedURL(from: trimmedSlug)
        let hasInvalidInput = !trimmedSlug.isEmpty && resolvedURL == nil

        return ZStack {
            AmberTheme.background.ignoresSafeArea()
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    AmberGlassCircleButton(systemImage: "xmark", accessibilityLabel: "关闭", size: 40, symbolSize: 16) {
                        isPresentingGitHubTemplate = false
                    }
                    Spacer(minLength: 0)
                    Text(verbatim: macGatewayL("订阅 GitHub Release"))
                        .font(.headline)
                        .foregroundStyle(AmberTheme.foreground)
                    Spacer(minLength: 0)
                    Color.clear.frame(width: 40, height: 40)
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 10)

                ScrollView {
                    VStack(spacing: 0) {
                        AmberSectionLabel(text: "仓库信息")
                        AmberFormGroup {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(verbatim: macGatewayL("GitHub 仓库（owner/repo）"))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(AmberTheme.muted)
                                TextField("apple/swift", text: $githubRepoSlug)
                                    .font(.body.monospaced())
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled(true)
                                    .keyboardType(.asciiCapable)
                                    .disabled(isSubmittingGitHubMonitor)

                                if let resolvedURL {
                                    HStack(alignment: .top, spacing: 6) {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(MacDelegationSemanticInk.success)
                                            .padding(.top, 1)
                                        Text(verbatim: resolvedURL.absoluteString)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(AmberTheme.foreground2)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                } else if hasInvalidInput {
                                    Text(verbatim: macGatewayL("格式无效：请输入合法的 owner/repo，不含协议前缀、空格、.. 或非法字符。"))
                                        .font(.caption)
                                        .foregroundStyle(MacDelegationSemanticInk.danger)
                                        .fixedSize(horizontal: false, vertical: true)
                                } else {
                                    Text(verbatim: macGatewayL("仅生成 https://github.com/{owner}/{repo}/releases.atom 订阅地址。"))
                                        .font(.caption)
                                        .foregroundStyle(AmberTheme.muted)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)

                            MacGatewayRowDivider()

                            HStack(spacing: 10) {
                                Text(verbatim: macGatewayL("投递方式"))
                                    .font(.body)
                                    .foregroundStyle(AmberTheme.foreground)
                                Spacer(minLength: 8)
                                Picker(macGatewayL("投递方式"), selection: $githubDeliveryMode) {
                                    Text(verbatim: macGatewayL("并入晨报")).tag("digest")
                                    Text(verbatim: macGatewayL("即时推送")).tag("immediate")
                                }
                                .pickerStyle(.segmented)
                                .frame(maxWidth: 196)
                                .disabled(isSubmittingGitHubMonitor)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                        }

                        if let error = store.lastError, !error.isEmpty {
                            errorBanner(error)
                                .padding(.top, 8)
                        }

                        Button {
                            performAddGitHubReleaseMonitor()
                        } label: {
                            HStack(spacing: 8) {
                                if isSubmittingGitHubMonitor {
                                    ProgressView()
                                        .tint(.white)
                                }
                                Text(verbatim: macGatewayL("添加订阅"))
                                    .font(.headline)
                            }
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(
                                (resolvedURL == nil || isSubmittingGitHubMonitor)
                                    ? AmberTheme.accent.opacity(0.4)
                                    : AmberTheme.accent,
                                in: RoundedRectangle(cornerRadius: AmberTheme.radiusLarge, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(resolvedURL == nil || isSubmittingGitHubMonitor)
                        .padding(.horizontal, 16)
                        .padding(.top, 18)
                    }
                    .padding(.bottom, 24)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - Inbound Webhooks

    private func webhooksSection(_ webhooks: [CloudProactiveWebhookRecord]) -> some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "入站 Webhook")
            AmberFormGroup {
                if webhooks.isEmpty {
                    emptyRow(macGatewayL("暂无入站 Webhook，直接在云端对话里告诉 Amber 即可创建。"))
                } else {
                    ForEach(Array(webhooks.enumerated()), id: \.element.id) { index, webhook in
                        if index > 0 {
                            MacGatewayRowDivider()
                        }
                        webhookRow(webhook)
                    }
                }
            }
        }
    }

    private func webhookRow(_ webhook: CloudProactiveWebhookRecord) -> some View {
        let isBusy = busyWebhookIds.contains(webhook.id)
        let toggleBinding = Binding<Bool>(
            get: { webhook.enabled },
            set: { newValue in
                guard newValue != webhook.enabled else { return }
                performSetWebhookEnabled(id: webhook.id, enabled: newValue)
            }
        )

        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: webhook.name.isEmpty ? webhook.id : webhook.name)
                    .font(.body.weight(.medium))
                    .foregroundStyle(AmberTheme.foreground)
                    .lineLimit(2)
                Text(verbatim: CloudProactiveCenterPresentation.webhookStatusText(for: webhook))
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isBusy {
                ProgressView()
                    .frame(width: 36, height: 36)
            } else {
                Toggle("", isOn: toggleBinding)
                    .labelsHidden()
                    .accessibilityLabel(Text(verbatim: macGatewayL("启停 Webhook") + " \(webhook.name)"))

                Button {
                    pendingDeleteWebhook = webhook
                } label: {
                    Image(systemName: "trash")
                        .font(.subheadline)
                        .foregroundStyle(MacDelegationSemanticInk.danger)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: macGatewayL("删除 Webhook") + " \(webhook.name)"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: - Muted Topics

    private func mutedTopicsSection(_ topics: [CloudProactiveMutedTopic]) -> some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "已静音话题")
            AmberFormGroup {
                if topics.isEmpty {
                    emptyRow(macGatewayL("当前没有已静音的话题。"))
                } else {
                    ForEach(Array(topics.enumerated()), id: \.element.id) { index, topic in
                        if index > 0 {
                            MacGatewayRowDivider()
                        }
                        mutedTopicRow(topic)
                    }
                }
            }
        }
    }

    private func mutedTopicRow(_ topic: CloudProactiveMutedTopic) -> some View {
        let isBusy = busyMutedTopics.contains(topic.topicKey)
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: CloudProactiveCenterPresentation.formatTopicKey(topic.topicKey))
                    .font(.body.weight(.medium))
                    .foregroundStyle(AmberTheme.foreground)
                    .lineLimit(2)
                Text(verbatim: CloudProactiveCenterPresentation.formatMutedUntil(topic.untilEpochMs))
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isBusy {
                ProgressView()
                    .frame(width: 44, height: 36)
            } else {
                MacGatewayCapsuleButton(title: macGatewayL("取消静音")) {
                    performUnmute(topicKey: topic.topicKey)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: - Recent Runs

    private func recentRunRow(_ run: CloudProactiveRunHistoryEntry) -> some View {
        let outcomeText = CloudProactiveCenterPresentation.outcomeDisplayText(for: run.outcome)
        let tone = CloudProactiveCenterPresentation.outcomeTone(for: run.outcome)
        let badgeColor: Color = {
            switch tone {
            case .success: return MacDelegationSemanticInk.success
            case .warning: return MacDelegationSemanticInk.warning
            case .neutral: return AmberTheme.muted
            }
        }()
        let timestamp = CloudProactiveCenterPresentation.formatTimestamp(run.timestampEpochMs)

        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: CloudProactiveCenterPresentation.runDisplayTitle(for: run))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(verbatim: outcomeText)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        badgeColor.opacity(colorScheme == .dark ? 0.2 : 0.12),
                        in: Capsule(style: .continuous)
                    )
            }

            if !run.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(verbatim: run.summary)
                    .font(.caption)
                    .foregroundStyle(AmberTheme.foreground2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !timestamp.isEmpty {
                Text(verbatim: timestamp)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(AmberTheme.muted)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func emptyRow(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.footnote)
            .foregroundStyle(AmberTheme.muted)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
    }

    // MARK: - Actions

    private func applyRestraintPatch(_ patch: CloudProactiveRestraintPatch) {
        isUpdatingRestraint = true
        Task { @MainActor in
            await store.updateRestraint(patch)
            isUpdatingRestraint = false
        }
    }

    private func performCancelWakeup(_ id: String) {
        busyWakeupIds.insert(id)
        Task { @MainActor in
            await store.cancelWakeup(id: id)
            busyWakeupIds.remove(id)
        }
    }

    private func performSetMonitorEnabled(id: String, enabled: Bool) {
        busyMonitorIds.insert(id)
        Task { @MainActor in
            await store.setMonitorEnabled(id: id, enabled: enabled)
            busyMonitorIds.remove(id)
        }
    }

    private func performSetMonitorDeliveryMode(id: String, mode: String) {
        busyMonitorIds.insert(id)
        Task { @MainActor in
            await store.setMonitorDeliveryMode(id: id, mode: mode)
            busyMonitorIds.remove(id)
        }
    }

    private func performAddGitHubReleaseMonitor() {
        isSubmittingGitHubMonitor = true
        let slug = githubRepoSlug
        let mode = githubDeliveryMode
        Task { @MainActor in
            let created = await store.addGitHubReleaseMonitor(repoSlug: slug, deliveryMode: mode)
            isSubmittingGitHubMonitor = false
            if created {
                githubRepoSlug = ""
                githubDeliveryMode = "digest"
                isPresentingGitHubTemplate = false
            }
        }
    }

    private func performDeleteMonitor(_ id: String) {
        pendingDeleteMonitor = nil
        busyMonitorIds.insert(id)
        Task { @MainActor in
            await store.deleteMonitor(id: id)
            busyMonitorIds.remove(id)
        }
    }

    private func performSetWebhookEnabled(id: String, enabled: Bool) {
        busyWebhookIds.insert(id)
        Task { @MainActor in
            await store.setWebhookEnabled(id: id, enabled: enabled)
            busyWebhookIds.remove(id)
        }
    }

    private func performDeleteWebhook(_ id: String) {
        pendingDeleteWebhook = nil
        busyWebhookIds.insert(id)
        Task { @MainActor in
            await store.deleteWebhook(id: id)
            busyWebhookIds.remove(id)
        }
    }

    private func performUnmute(topicKey: String) {
        busyMutedTopics.insert(topicKey)
        Task { @MainActor in
            await store.unmute(topicKey: topicKey)
            busyMutedTopics.remove(topicKey)
        }
    }
}

struct HeartbeatBudgetRow: View {
    let title: String
    let value: Int
    let range: ClosedRange<Int>
    let apply: (Int) -> Void
    @State private var draft = ""

    nonisolated static func editedValue(_ draft: String, current: Int, range: ClosedRange<Int>) -> Int? {
        guard let amount = Int(draft.trimmingCharacters(in: .whitespacesAndNewlines)),
              range.contains(amount), amount != current else { return nil }
        return amount
    }

    var body: some View {
        let input = Self.editedValue(draft, current: value, range: range)
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                Text(verbatim: "\(range.lowerBound)–\(range.upperBound)")
                    .font(.caption2)
                    .foregroundStyle(AmberTheme.muted)
            }
            Spacer(minLength: 4)
            TextField(String(value), text: $draft)
                .keyboardType(.numberPad)
                .textFieldStyle(.roundedBorder)
                .frame(width: 86)
                .accessibilityLabel(title)
            Button(macGatewayL("应用")) {
                if let input { apply(input) }
            }
            .disabled(input == nil)
            .accessibilityLabel(macGatewayL("应用") + title)
        }
        .font(.subheadline)
        .onChange(of: value) { _, updated in
            if Int(draft.trimmingCharacters(in: .whitespacesAndNewlines)) == updated { draft = "" }
        }
    }
}

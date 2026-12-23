import CryptoKit
import EventKit
import Foundation
import UIKit
import os

/// P1 待拍板项集中开关（按推荐值预设，后续可单点调整）：
/// - Q3: 标为「重点会议」的例会没有相关记忆时不出卡（推荐 true）。
/// - Q4: E1 语音版卡片标「未联网核对」（推荐 true）。
enum ProactiveP1Policy {
    static let importantMeetingRequiresRelatedMemory = true
    static let voiceRecallGapMarkUnverified = true
}

extension MacGatewayStore {
    private static let deviceContextLogger = Logger(subsystem: "app.amber.agent", category: "DeviceContext")
    nonisolated static let deviceContextForegroundThrottleSeconds: TimeInterval = 600
    nonisolated static let deviceContextCalendarChangedThrottleSeconds: TimeInterval = 60
    nonisolated static let deviceContextCalendarChangedDebounceSeconds: TimeInterval = 3
    nonisolated static let deviceContextLivePresenceThrottleSeconds: TimeInterval = 60
    nonisolated static let deviceContextFullSnapshotTTLSeconds: Int64 = 86_400
    nonisolated static let deviceContextPresenceOnlyTTLSeconds: Int64 = 3_600

    nonisolated static func livePresenceTTLSeconds(
        shareCalendarUpcoming: Bool,
        shareRemindersDue: Bool,
        shareWorkspaceArtifacts: Bool,
        existingMetadataTTLSeconds: Int64? = nil
    ) -> Int64 {
        let hasLongLivedDomains = shareCalendarUpcoming || shareRemindersDue || shareWorkspaceArtifacts
        let base = hasLongLivedDomains ? deviceContextFullSnapshotTTLSeconds : deviceContextPresenceOnlyTTLSeconds
        let resolved = max(base, existingMetadataTTLSeconds ?? 0)
        return min(max(resolved, 900), deviceContextFullSnapshotTTLSeconds)
    }

    enum DeviceContextSyncTrigger: Sendable {
        case foreground
        case calendarChanged
        case toggleChanged
        case manual
    }

    struct RoutineCalendarSeriesCandidate: Identifiable, Equatable, Sendable {
        let seriesKey: String
        let title: String
        let cadenceLabel: String

        var id: String { seriesKey }
    }

    struct RoutineCalendarEventInput: Equatable, Sendable {
        let title: String
        let status: EKEventStatus
        let currentUserDeclined: Bool
        let hasRecurrence: Bool
        let isDetached: Bool
        let frequency: EKRecurrenceFrequency?
        let interval: Int
        let externalIdentifier: String?
        let itemIdentifier: String?
        let startDate: Date
    }

    var anyDeviceContextSharingEnabled: Bool {
        shareCalendarUpcomingEnabled || shareRemindersDueEnabled || shareWorkspaceArtifactsEnabled || shareLiveDevicePresenceEnabled
    }

    func setShareLiveDevicePresence(_ enabled: Bool) {
        shareLiveDevicePresenceEnabled = enabled
        defaults.set(enabled, forKey: Self.shareLiveDevicePresenceKey)
        Task { await handleDeviceContextToggleChanged(turnedOff: !enabled) }
    }

    func setShareCalendarUpcoming(_ enabled: Bool) {
        shareCalendarUpcomingEnabled = enabled
        defaults.set(enabled, forKey: Self.shareCalendarUpcomingKey)
        updateCalendarChangedObserverIfNeeded()
        Task { await handleDeviceContextToggleChanged(turnedOff: !enabled) }
    }

    func setCalendarSeriesImportant(_ seriesKey: String, important: Bool) {
        let clean = seriesKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.isValidCalendarSeriesKey(clean) else { return }
        var updated = importantCalendarSeriesKeys
        if important {
            guard !updated.contains(clean), updated.count < Self.maxImportantCalendarSeriesKeys else { return }
            updated.insert(clean)
        } else {
            guard updated.remove(clean) != nil else { return }
        }
        importantCalendarSeriesKeys = updated
        defaults.set(Array(updated).sorted(), forKey: Self.importantCalendarSeriesKeysKey)
        Task { @MainActor [weak self] in
            _ = await self?.syncDeviceContextIfNeeded(trigger: .toggleChanged)
        }
    }

    func updateCalendarChangedObserverIfNeeded() {
        guard endpointRole == .cloud else { return }
        if shareCalendarUpcomingEnabled {
            guard calendarStoreChangedObserver == nil else { return }
            calendarStoreChangedObserver = NotificationCenter.default.addObserver(
                forName: .EKEventStoreChanged,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleCalendarChangedDeviceContextSync()
                }
            }
        } else {
            unregisterCalendarChangedObserver()
        }
    }

    func unregisterCalendarChangedObserver() {
        calendarChangedDebounceTask?.cancel()
        calendarChangedDebounceTask = nil
        pendingCalendarChange = false
        if let observer = calendarStoreChangedObserver {
            NotificationCenter.default.removeObserver(observer)
            calendarStoreChangedObserver = nil
        }
    }

    func scheduleCalendarChangedDeviceContextSync() {
        guard shareCalendarUpcomingEnabled, let expectedClient = client else { return }
        pendingCalendarChange = true
        guard isApplicationForeground() else { return }
        calendarChangedDebounceTask?.cancel()
        calendarChangedDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.deviceContextCalendarChangedDebounceSeconds))
            guard let self else { return }
            while !Task.isCancelled {
                await self.deviceContextMutationTask?.value
                guard !Task.isCancelled, self.shareCalendarUpcomingEnabled,
                      self.isApplicationForeground(), self.client === expectedClient else { return }
                let now = Date()
                let delay = Self.deviceContextCalendarChangedDelay(lastPushAt: self.lastDeviceContextPushAt, now: now)
                if delay > 0 {
                    try? await Task.sleep(for: .seconds(delay))
                } else {
                    self.pendingCalendarChange = false
                    let didSync = await self.syncDeviceContextIfNeeded(trigger: .calendarChanged, now: now)
                    if !didSync, !self.isApplicationForeground(),
                       self.shareCalendarUpcomingEnabled, self.client === expectedClient {
                        self.pendingCalendarChange = true
                    }
                    return
                }
            }
        }
    }

    nonisolated static func deviceContextCalendarChangedDelay(lastPushAt: Date?, now: Date) -> TimeInterval {
        guard let lastPushAt else { return 0 }
        return max(0, lastPushAt.addingTimeInterval(deviceContextCalendarChangedThrottleSeconds).timeIntervalSince(now))
    }

    nonisolated static func shouldAllowDeviceContextSync(
        trigger: DeviceContextSyncTrigger,
        lastPushAt: Date?,
        now: Date
    ) -> Bool {
        guard let lastPushAt else { return true }
        let elapsed = now.timeIntervalSince(lastPushAt)
        switch trigger {
        case .foreground:
            return elapsed >= deviceContextForegroundThrottleSeconds
        case .calendarChanged:
            return deviceContextCalendarChangedDelay(lastPushAt: lastPushAt, now: now) == 0
        case .toggleChanged, .manual:
            return true
        }
    }

    nonisolated static func isValidCalendarSeriesKey(_ raw: String) -> Bool {
        raw.count == 16 && raw.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
        }
    }

    nonisolated static func calendarSeriesKey(
        hasRecurrence: Bool,
        externalIdentifier: String?,
        itemIdentifier: String?
    ) -> String? {
        guard hasRecurrence else { return nil }
        let raw = externalIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
            ?? itemIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
        guard let raw else { return nil }
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func routineSeriesCandidates(
        _ inputs: [RoutineCalendarEventInput]
    ) -> [RoutineCalendarSeriesCandidate] {
        var seenKeys = Set<String>()
        var result: [RoutineCalendarSeriesCandidate] = []
        for input in inputs.sorted(by: { $0.startDate < $1.startDate }) {
            let disposition = calendarItemDisposition(
                status: input.status,
                currentUserDeclined: input.currentUserDeclined,
                hasRecurrence: input.hasRecurrence,
                isDetached: input.isDetached,
                frequency: input.frequency,
                interval: input.interval
            )
            guard disposition.include, disposition.routine else { continue }
            guard let key = calendarSeriesKey(
                hasRecurrence: input.hasRecurrence,
                externalIdentifier: input.externalIdentifier,
                itemIdentifier: input.itemIdentifier
            ), seenKeys.insert(key).inserted else { continue }
            let cleanTitle = truncatedRedacted(input.title, maxLength: 120)
            guard !cleanTitle.isEmpty else { continue }
            let cadenceLabel: String = {
                switch input.frequency {
                case .daily:
                    return input.interval <= 1 ? "每天" : "每 \(input.interval) 天"
                case .weekly:
                    return input.interval <= 1 ? "每周" : "每两周"
                default:
                    return "定期"
                }
            }()
            result.append(RoutineCalendarSeriesCandidate(
                seriesKey: key,
                title: cleanTitle,
                cadenceLabel: cadenceLabel
            ))
        }
        return result
    }

    nonisolated static func fetchRoutineCalendarSeriesCandidates(
        now: Date = Date()
    ) -> [RoutineCalendarSeriesCandidate] {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return [] }
        let store = EKEventStore()
        let end = now.addingTimeInterval(14 * 86_400)
        let predicate = store.predicateForEvents(withStart: now, end: end, calendars: nil)
        let inputs: [RoutineCalendarEventInput] = store.events(matching: predicate).map { ev in
            let currentUserDeclined = ev.attendees?.contains(where: {
                $0.isCurrentUser && $0.participantStatus == .declined
            }) ?? false
            let primaryRule = ev.recurrenceRules?.first
            return RoutineCalendarEventInput(
                title: ev.title ?? "",
                status: ev.status,
                currentUserDeclined: currentUserDeclined,
                hasRecurrence: ev.hasRecurrenceRules || primaryRule != nil,
                isDetached: ev.isDetached,
                frequency: primaryRule?.frequency,
                interval: primaryRule?.interval ?? 1,
                externalIdentifier: ev.calendarItemExternalIdentifier,
                itemIdentifier: ev.calendarItemIdentifier,
                startDate: ev.startDate
            )
        }
        return routineSeriesCandidates(inputs)
    }

    func setShareRemindersDue(_ enabled: Bool) {
        shareRemindersDueEnabled = enabled
        defaults.set(enabled, forKey: Self.shareRemindersDueKey)
        Task { await handleDeviceContextToggleChanged(turnedOff: !enabled) }
    }

    func setShareWorkspaceArtifacts(_ enabled: Bool) {
        shareWorkspaceArtifactsEnabled = enabled
        defaults.set(enabled, forKey: Self.shareWorkspaceArtifactsKey)
        Task { await handleDeviceContextToggleChanged(turnedOff: !enabled) }
    }

    func handleForegroundBecameActive() async {
        ProactiveInsightSignalBridge.shared.startObserving()
        async let macRefresh: Void = refreshMacCrossDeviceInbox()
        await refreshCloudOnForeground()
        await macRefresh
    }

    private func refreshCloudOnForeground() async {
        guard let client else { return }
        if let initialCloudSoulSync {
            await initialCloudSoulSync.value
        } else if endpointRole == .cloud {
            await reconcileCloudSoul(trigger: .foreground, soulStore: boundSoulStore ?? .shared)
        }
        await flushPendingDeviceContextDeleteIfNeeded()
        if pendingCalendarChange {
            scheduleCalendarChangedDeviceContextSync()
        } else {
            await syncDeviceContextIfNeeded(trigger: .foreground)
        }
        if self.client === client, endpointRole == .cloud {
            await syncCloudMemoryIfNeeded(trigger: .foreground, observedRev: nil)
            let syncedTodos = await syncCloudTodos()
            _ = await IOSHealthSyncService.shared.syncIfNeeded(trigger: .foreground)
            if self.client === client {
                let bridge = ProactiveInsightSignalBridge.shared
                if syncedTodos {
                    let nowMs = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
                    let candidates = PersonalTodoStore.shared.state.items
                        .compactMap { ProactiveInsightSignalBridge.candidate(from: $0, nowMs: nowMs) }
                        .filter { $0.windowStartMs <= nowMs + ProactiveInsightSignalBridge.defaultPreDueLeadMs }
                        .sorted { $0.windowEndMs < $1.windowEndMs }
                    _ = await bridge.report(candidates: candidates)
                }
                await bridge.retryPendingEpisodeCandidates()
            }
            await refreshPendingCrossDeviceApprovals()
            await refreshIncomingHandoffs(allowAutoReply: true)
            await refreshRemoteSessionCheckpoints()
            await refreshRelayInbox()
            await resumePendingRoundtripsIfNeeded()
            await pollCloudDialogueCatchUp()
            if self === MacGatewayStore.shared.slot(for: .cloud), self.client === client {
                await CloudProactiveStore.shared.refreshStorylines()
            }
        }
    }

    private func refreshMacCrossDeviceInbox() async {
        guard let macSlot, macSlot.connection != nil else { return }
        await macSlot.refreshPendingCrossDeviceApprovals()
        await macSlot.refreshIncomingHandoffs()
    }

    @discardableResult
    func reportLiveDevicePresence(
        foregroundState: String,
        trigger: DeviceContextSyncTrigger,
        activeSummary: String? = nil,
        now: Date = Date()
    ) async -> Bool {
        guard endpointRole == .cloud, shareLiveDevicePresenceEnabled, let client else { return false }
        let previous = deviceContextMutationTask
        let operation = Task { @MainActor in
            await previous?.value
            return await performLivePresenceReport(foregroundState: foregroundState, trigger: trigger,
                                                   activeSummary: activeSummary, now: now, client: client)
        }
        deviceContextMutationTask = Task { _ = await operation.value }
        return await operation.value
    }

    private func performLivePresenceReport(
        foregroundState: String, trigger: DeviceContextSyncTrigger, activeSummary: String?, now: Date, client: MacGatewayClient
    ) async -> Bool {
        guard shareLiveDevicePresenceEnabled, self.client === client, let connection, !pendingDeviceContextRemoteDelete else {
            return false
        }
        if trigger == .foreground,
           lastLivePresenceState == foregroundState,
           let lastPush = lastLivePresencePushAt,
           now.timeIntervalSince(lastPush) < Self.deviceContextLivePresenceThrottleSeconds {
            return false
        }
        UIDevice.current.isBatteryMonitoringEnabled = true
        let rawLevel = UIDevice.current.batteryLevel
        let batteryPercent: Int? = rawLevel >= 0 ? Int((rawLevel * 100).rounded()) : nil
        let charging: Bool? = {
            switch UIDevice.current.batteryState {
            case .charging, .full: return true
            case .unplugged: return false
            default: return nil
            }
        }()
        let networkType = IOSNetworkTypeProbe.shared.snapshot()
        let nowMs = Int64(now.timeIntervalSince1970 * 1_000)
        let cleanSummary = activeSummary.map { Self.truncatedRedacted($0, maxLength: 200) }
        let ttlSeconds = Self.livePresenceTTLSeconds(
            shareCalendarUpcoming: shareCalendarUpcomingEnabled,
            shareRemindersDue: shareRemindersDueEnabled,
            shareWorkspaceArtifacts: shareWorkspaceArtifactsEnabled,
            existingMetadataTTLSeconds: deviceContextMetadata?.ttlSeconds
        )
        let payload = IOSDeviceContextSnapshotPayload(
            deviceId: connection.deviceId,
            capturedAtEpochMs: nowMs,
            ttlSeconds: ttlSeconds,
            domains: nil,
            platform: "ios",
            foregroundState: foregroundState,
            batteryPercent: batteryPercent,
            charging: charging,
            networkType: networkType,
            lastActiveAtMs: foregroundState == "active" ? nowMs : nil,
            activeSummary: cleanSummary?.isEmpty == false ? cleanSummary : nil
        )
        do {
            let meta = try await client.putDeviceContextSnapshot(payload)
            guard self.client === client, shareLiveDevicePresenceEnabled else { return false }
            deviceContextMetadata = meta
            lastLivePresencePushAt = now
            lastLivePresenceState = foregroundState
            return true
        } catch {
            _ = forgetIfRevoked(error, for: client)
            return false
        }
    }

    func syncDeviceContextOnRefresh() async {
        guard connection != nil else { return }
        await flushPendingDeviceContextDeleteIfNeeded()
        guard anyDeviceContextSharingEnabled else { return }
        await refreshDeviceContextMetadata()
    }

    func refreshDeviceContextMetadata() async {
        guard let client else { return }
        do {
            let updated = try await client.getDeviceContextSnapshotMetadata()
            guard self.client === client, anyDeviceContextSharingEnabled else { return }
            deviceContextMetadata = updated
        } catch {
            if forgetIfRevoked(error, for: client) { return }
        }
    }

    func flushPendingDeviceContextDeleteIfNeeded() async {
        guard pendingDeviceContextRemoteDelete else { return }
        await deleteRemoteDeviceContextWithQueue()
    }

    func handleDeviceContextToggleChanged(turnedOff: Bool, now: Date = Date()) async {
        if turnedOff {
            await deleteRemoteDeviceContextWithQueue()
        } else {
            await flushPendingDeviceContextDeleteIfNeeded()
        }
        guard anyDeviceContextSharingEnabled else { return }
        await syncDeviceContextIfNeeded(trigger: .toggleChanged, now: now)
    }

    func deleteRemoteDeviceContextWithQueue() async {
        // Remote PUT and DELETE must keep user intent order across suspension points.
        let expectedClient = client
        let previous = deviceContextMutationTask
        let operation = Task { @MainActor in
            await previous?.value
            guard self.client === expectedClient else { return }
            await performDeviceContextDelete()
        }
        deviceContextMutationTask = operation
        await operation.value
    }

    private func performDeviceContextDelete() async {
        lastDeviceContextPushAt = nil
        lastLivePresencePushAt = nil
        lastLivePresenceState = nil
        guard let client else {
            markPendingDeviceContextDelete()
            return
        }
        do {
            try await client.deleteDeviceContextSnapshot()
            guard self.client === client else { return }
            pendingDeviceContextRemoteDelete = false
            defaults.set(false, forKey: Self.pendingDeviceContextDeleteKey)
            deviceContextMetadata = IOSDeviceContextSnapshotMetadata(
                status: "not_shared",
                deviceId: connection?.deviceId,
                capturedAtEpochMs: nil,
                ttlSeconds: nil,
                expiresAtEpochMs: nil,
                domains: []
            )
        } catch {
            guard self.client === client else { return }
            if forgetIfRevoked(error, for: client) { return }
            markPendingDeviceContextDelete()
        }
    }

    private func markPendingDeviceContextDelete() {
        pendingDeviceContextRemoteDelete = true
        defaults.set(true, forKey: Self.pendingDeviceContextDeleteKey)
    }

    @discardableResult
    func syncDeviceContextIfNeeded(
        trigger: DeviceContextSyncTrigger,
        now: Date = Date(),
        calendarOverride: [IOSDeviceContextSnapshotPayload.CalendarItem]? = nil,
        remindersOverride: [IOSDeviceContextSnapshotPayload.ReminderItem]? = nil,
        artifactsOverride: [IOSWorkspaceArtifactRecord]? = nil
    ) async -> Bool {
        guard let expectedClient = client else { return false }
        let previous = deviceContextMutationTask
        let operation = Task { @MainActor in
            await previous?.value
            guard self.client === expectedClient else { return false }
            return await performDeviceContextSync(trigger: trigger, now: now,
                calendarOverride: calendarOverride, remindersOverride: remindersOverride,
                artifactsOverride: artifactsOverride)
        }
        deviceContextMutationTask = Task { _ = await operation.value }
        return await operation.value
    }

    private func performDeviceContextSync(
        trigger: DeviceContextSyncTrigger,
        now: Date,
        calendarOverride: [IOSDeviceContextSnapshotPayload.CalendarItem]?,
        remindersOverride: [IOSDeviceContextSnapshotPayload.ReminderItem]?,
        artifactsOverride: [IOSWorkspaceArtifactRecord]?
    ) async -> Bool {
        guard anyDeviceContextSharingEnabled, !pendingDeviceContextRemoteDelete,
              isApplicationForeground() else {
            return false
        }
        if trigger != .manual, IOSThermalPowerPolicy.shared.shouldDeferBackgroundWork {
            return false
        }
        guard trigger != .calendarChanged || shareCalendarUpcomingEnabled else { return false }
        guard Self.shouldAllowDeviceContextSync(trigger: trigger, lastPushAt: lastDeviceContextPushAt, now: now) else {
            return false
        }
        guard let client, let connection else { return false }

        isSyncingDeviceContext = true
        defer { isSyncingDeviceContext = false }

        let importantKeys = importantCalendarSeriesKeys
        let includeCalendar = shareCalendarUpcomingEnabled && calendarOverride == nil
        let includeReminders = shareRemindersDueEnabled && remindersOverride == nil
        let fetched = await Task.detached(priority: .utility) {
            await Self.fetchAuthorizedEventKitItems(
                includeCalendar: includeCalendar,
                includeReminders: includeReminders,
                importantSeriesKeys: importantKeys,
                now: now
            )
        }.value
        guard isApplicationForeground(), self.client === client else { return false }
        let calendarItems = shareCalendarUpcomingEnabled ? (calendarOverride ?? fetched.calendar) : nil
        let reminderItems = shareRemindersDueEnabled ? (remindersOverride ?? fetched.reminders) : nil
        let artifactRecords = shareWorkspaceArtifactsEnabled
            ? (artifactsOverride ?? IOSWorkspaceStore.shared.artifacts)
            : nil

        let payload = Self.assembleDeviceContextSnapshot(
            deviceId: connection.deviceId,
            calendarItems: calendarItems,
            reminderItems: reminderItems,
            artifactRecords: artifactRecords,
            includeLivePresence: shareLiveDevicePresenceEnabled,
            now: max(now, Date())
        )
        do {
            let meta = try await client.putDeviceContextSnapshot(payload)
            guard self.client === client else { return false }
            deviceContextMetadata = meta
            lastDeviceContextPushAt = now
            pendingDeviceContextRemoteDelete = false
            defaults.set(false, forKey: Self.pendingDeviceContextDeleteKey)
            if trigger == .manual {
                notice = Notice(text: localized("已刷新云端本机只读快照"), isError: false)
            }
            return true
        } catch {
            guard self.client === client else { return false }
            if !forgetIfRevoked(error, for: client), trigger == .manual {
                notice = Notice(text: error.localizedDescription, isError: true)
            }
            Self.deviceContextLogger.warning("Device context push failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    nonisolated static func assembleDeviceContextSnapshot(
        deviceId: String?,
        calendarItems: [IOSDeviceContextSnapshotPayload.CalendarItem]?,
        reminderItems: [IOSDeviceContextSnapshotPayload.ReminderItem]?,
        artifactRecords: [IOSWorkspaceArtifactRecord]?,
        ttlSeconds: Int64 = 86_400,
        includeLivePresence: Bool = false,
        foregroundState: String? = nil,
        batteryPercent: Int? = nil,
        charging: Bool? = nil,
        networkType: String? = nil,
        activeSummary: String? = nil,
        now: Date = Date()
    ) -> IOSDeviceContextSnapshotPayload {
        let truncatedCal = calendarItems.map { items in
            let deduped = deduplicatedCalendarItems(items)
            return IOSDeviceContextSnapshotPayload.CalendarDomain(
                items: deduped.prefix(20).map { item in
                    IOSDeviceContextSnapshotPayload.CalendarItem(
                        title: truncatedRedacted(item.title, maxLength: 120),
                        startMs: item.startMs,
                        endMs: item.endMs,
                        allDay: item.allDay,
                        routine: item.routine == true ? true : nil,
                        seriesKey: item.seriesKey,
                        important: item.important == true ? true : nil
                    )
                }
            )
        }
        let truncatedRem = reminderItems.map { items in
            IOSDeviceContextSnapshotPayload.RemindersDomain(
                items: items.prefix(20).map { item in
                    IOSDeviceContextSnapshotPayload.ReminderItem(
                        title: truncatedRedacted(item.title, maxLength: 120),
                        dueMs: item.dueMs,
                        priority: item.priority
                    )
                }
            )
        }
        let truncatedArt = artifactRecords.map { records in
            IOSDeviceContextSnapshotPayload.WorkspaceArtifactsDomain(
                items: records
                    .sorted { $0.updatedAtMillis > $1.updatedAtMillis }
                    .prefix(10)
                    .map { rec in
                        IOSDeviceContextSnapshotPayload.WorkspaceArtifactItem(
                            id: truncatedRedacted(rec.id, maxLength: 128),
                            title: truncatedRedacted(rec.title, maxLength: 120),
                            type: truncatedRedacted(rec.type.rawValue, maxLength: 40),
                            updatedAtMs: rec.updatedAtMillis,
                            summary: truncatedRedacted(rec.summary, maxLength: 60)
                        )
                    }
            )
        }
        let nowMs = Int64(now.timeIntervalSince1970 * 1_000)
        return IOSDeviceContextSnapshotPayload(
            deviceId: deviceId,
            capturedAtEpochMs: nowMs,
            ttlSeconds: min(max(ttlSeconds, 900), 86_400),
            domains: IOSDeviceContextSnapshotPayload.Domains(
                calendarUpcoming: truncatedCal,
                remindersDue: truncatedRem,
                workspaceArtifacts: truncatedArt
            ),
            platform: includeLivePresence ? "ios" : nil,
            foregroundState: includeLivePresence ? (foregroundState ?? "active") : nil,
            batteryPercent: includeLivePresence ? batteryPercent : nil,
            charging: includeLivePresence ? charging : nil,
            networkType: includeLivePresence ? (networkType ?? IOSNetworkTypeProbe.shared.snapshot()) : nil,
            lastActiveAtMs: includeLivePresence ? nowMs : nil,
            activeSummary: includeLivePresence ? activeSummary.map { truncatedRedacted($0, maxLength: 200) } : nil
        )
    }

    nonisolated static func deduplicatedCalendarItems(
        _ items: [IOSDeviceContextSnapshotPayload.CalendarItem]
    ) -> [IOSDeviceContextSnapshotPayload.CalendarItem] {
        var seen = Set<String>()
        var result: [IOSDeviceContextSnapshotPayload.CalendarItem] = []
        for item in items {
            let normalizedTitle = item.title
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .lowercased()
            let key = "\(normalizedTitle)|\(item.startMs)|\(item.allDay)"
            if seen.insert(key).inserted {
                result.append(item)
            }
        }
        return result
    }

    nonisolated private static func truncatedRedacted(_ raw: String, maxLength: Int) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let redacted = IOSContextCompactionFidelity.redactCredentials(singleLine)
        return String(redacted.prefix(maxLength))
    }

    nonisolated static func calendarItemDisposition(
        status: EKEventStatus,
        currentUserDeclined: Bool,
        hasRecurrence: Bool,
        isDetached: Bool,
        frequency: EKRecurrenceFrequency?,
        interval: Int
    ) -> (include: Bool, routine: Bool) {
        if status == .canceled || currentUserDeclined {
            return (include: false, routine: false)
        }
        let routine = hasRecurrence
            && !isDetached
            && (frequency == .daily || (frequency == .weekly && interval <= 2))
        return (include: true, routine: routine)
    }

    nonisolated private static func fetchAuthorizedEventKitItems(
        includeCalendar: Bool,
        includeReminders: Bool,
        importantSeriesKeys: Set<String> = [],
        now: Date
    ) async -> (
        calendar: [IOSDeviceContextSnapshotPayload.CalendarItem]?,
        reminders: [IOSDeviceContextSnapshotPayload.ReminderItem]?
    ) {
        var calendarResult: [IOSDeviceContextSnapshotPayload.CalendarItem]? = nil
        var remindersResult: [IOSDeviceContextSnapshotPayload.ReminderItem]? = nil
        let store = EKEventStore()

        if includeCalendar, EKEventStore.authorizationStatus(for: .event) == .fullAccess {
            let end = now.addingTimeInterval(48 * 3600)
            let predicate = store.predicateForEvents(withStart: now, end: end, calendars: nil)
            let rawEvents = store.events(matching: predicate)
                .sorted { $0.startDate < $1.startDate }
                .compactMap { ev -> IOSDeviceContextSnapshotPayload.CalendarItem? in
                    let currentUserDeclined = ev.attendees?.contains(where: {
                        $0.isCurrentUser && $0.participantStatus == .declined
                    }) ?? false
                    let primaryRule = ev.recurrenceRules?.first
                    let hasRecurrence = ev.hasRecurrenceRules || primaryRule != nil
                    let disposition = calendarItemDisposition(
                        status: ev.status,
                        currentUserDeclined: currentUserDeclined,
                        hasRecurrence: hasRecurrence,
                        isDetached: ev.isDetached,
                        frequency: primaryRule?.frequency,
                        interval: primaryRule?.interval ?? 1
                    )
                    guard disposition.include else { return nil }
                    let seriesKey = calendarSeriesKey(
                        hasRecurrence: hasRecurrence,
                        externalIdentifier: ev.calendarItemExternalIdentifier,
                        itemIdentifier: ev.calendarItemIdentifier
                    )
                    let isImportant = seriesKey.map { importantSeriesKeys.contains($0) } == true
                    return IOSDeviceContextSnapshotPayload.CalendarItem(
                        title: truncatedRedacted(ev.title ?? "", maxLength: 120),
                        startMs: Int64(ev.startDate.timeIntervalSince1970 * 1_000),
                        endMs: Int64(ev.endDate.timeIntervalSince1970 * 1_000),
                        allDay: ev.isAllDay,
                        routine: disposition.routine ? true : nil,
                        seriesKey: seriesKey,
                        important: isImportant ? true : nil
                    )
                }
            calendarResult = Array(deduplicatedCalendarItems(rawEvents).prefix(20))
        }

        if includeReminders, EKEventStore.authorizationStatus(for: .reminder) == .fullAccess {
            let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: now.addingTimeInterval(7 * 86_400), calendars: nil)
            remindersResult = await withCheckedContinuation { continuation in
                store.fetchReminders(matching: predicate) { result in
                    let mapped = (result ?? []).prefix(20).map { rem in
                        let dueMs = rem.dueDateComponents?.date.map { Int64($0.timeIntervalSince1970 * 1_000) }
                        return IOSDeviceContextSnapshotPayload.ReminderItem(
                            title: truncatedRedacted(rem.title ?? "", maxLength: 120),
                            dueMs: dueMs,
                            priority: rem.priority > 0 ? rem.priority : nil
                        )
                    }
                    continuation.resume(returning: mapped)
                }
            }
        }

        return (calendarResult, remindersResult)
    }
}

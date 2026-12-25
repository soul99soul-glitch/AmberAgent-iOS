import Foundation
import Observation
import SwiftUI
import UIKit
@preconcurrency import UserNotifications

enum IOSAppleIntegrationPreferenceKeys {
    static let completionNotificationsEnabled = "app.amber.ios.notifications.taskCompletionEnabled"
}

enum IOSLocalNotificationAuthorization: Equatable {
    case notDetermined
    case denied
    case allowed
}

struct IOSLocalNotificationRequest: Equatable {
    let identifier: String
    let title: String
    let body: String
    let fireDate: Date
    let deepLink: URL
    var categoryIdentifier: String? = nil
    var userInfo: [String: String] = [:]
    var playsSound = true
    var timeSensitive = false
}

enum IOSTaskCompletionNotificationFeedback {
    static let markerKey = "amber.taskCompletion"
    static let fireDateKey = "amber.taskCompletionFireDate"

    static func isTaskCompletion(identifier: String, userInfo: [AnyHashable: Any]) -> Bool {
        identifier.hasPrefix("amber.task-complete.") || userInfo[markerKey] as? String == "true"
    }

    static func presentationOptions(identifier: String, userInfo: [AnyHashable: Any]) -> UNNotificationPresentationOptions {
        // Foreground reply feedback belongs to the reveal owner, not a second system alert.
        isTaskCompletion(identifier: identifier, userInfo: userInfo) ? [.banner] : [.banner, .sound]
    }
}

@MainActor
protocol IOSLocalNotificationCenter: AnyObject {
    func authorization() async -> IOSLocalNotificationAuthorization
    func requestAuthorization() async throws -> Bool
    func add(_ request: IOSLocalNotificationRequest) async throws
    func pendingRequestIdentifiers() async -> [String]
    func removePendingRequests(identifiers: [String])
    /// 已投递（停留在通知中心/收件箱）的标识。发新的同类横幅前要先收掉旧的，
    /// 否则每轮新 runId 都会叠一条。
    func deliveredRequestIdentifiers() async -> [String]
    func removeDeliveredRequests(identifiers: [String])
    func updateTaskCompletionSound(enabled: Bool) async throws
}

@MainActor
final class IOSUserNotificationCenterAdapter: IOSLocalNotificationCenter {
    private let center: UNUserNotificationCenter
    private let now: () -> Date

    init(center: UNUserNotificationCenter = .current(), now: @escaping () -> Date = Date.init) {
        self.center = center
        self.now = now
    }

    func authorization() async -> IOSLocalNotificationAuthorization {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .authorized, .provisional, .ephemeral: return .allowed
        @unknown default: return .denied
        }
    }

    func requestAuthorization() async throws -> Bool {
        try await center.requestAuthorization(options: [.alert, .sound, .badge])
    }

    func add(_ request: IOSLocalNotificationRequest) async throws {
        let content = UNMutableNotificationContent()
        content.title = stripAssistantBubbleSplitMarkers(text: request.title)
        content.body = stripAssistantBubbleSplitMarkers(text: request.body)
        let isCompletion = IOSTaskCompletionNotificationFeedback.isTaskCompletion(
            identifier: request.identifier, userInfo: request.userInfo
        )
        content.sound = request.playsSound && (!isCompletion || AmberHaptics.isCompletionHapticEnabled()) ? .default : nil
        if request.timeSensitive { content.interruptionLevel = .timeSensitive }
        content.threadIdentifier = "amber.local"
        content.userInfo = request.userInfo.merging(["deepLink": request.deepLink.absoluteString]) { _, link in link }
        if let category = request.categoryIdentifier { content.categoryIdentifier = category }

        let interval = max(1, request.fireDate.timeIntervalSince(now()))
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
        try await center.add(UNNotificationRequest(
            identifier: request.identifier,
            content: content,
            trigger: trigger
        ))
    }

    func pendingRequestIdentifiers() async -> [String] {
        await center.pendingNotificationRequests().map(\.identifier)
    }

    func deliveredRequestIdentifiers() async -> [String] {
        await center.deliveredNotifications().map(\.request.identifier)
    }

    func removeDeliveredRequests(identifiers: [String]) {
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func removePendingRequests(identifiers: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    func updateTaskCompletionSound(enabled: Bool) async throws {
        let requests = await center.pendingNotificationRequests()
        for request in requests where IOSTaskCompletionNotificationFeedback.isTaskCompletion(
            identifier: request.identifier, userInfo: request.content.userInfo
        ) {
            guard (request.content.sound != nil) != enabled,
                  let content = request.content.mutableCopy() as? UNMutableNotificationContent else { continue }
            content.sound = enabled ? .default : nil
            let trigger: UNNotificationTrigger?
            if let timestamp = content.userInfo[IOSTaskCompletionNotificationFeedback.fireDateKey] as? String,
               let seconds = TimeInterval(timestamp) {
                trigger = UNTimeIntervalNotificationTrigger(
                    timeInterval: max(0.1, Date(timeIntervalSince1970: seconds).timeIntervalSince(now())),
                    repeats: false
                )
            } else {
                trigger = request.trigger
            }
            try await center.add(UNNotificationRequest(identifier: request.identifier, content: content, trigger: trigger))
        }
    }
}

enum IOSLocalNotificationScheduleResult: Equatable {
    case scheduled(identifier: String)
    case notAuthorized
    case invalidDate
}

@MainActor
final class IOSLocalNotificationService {
    static let shared = IOSLocalNotificationService()
    static let manualReminderIdentifier = "amber.reminder.manual"
    static let agentReminderIdentifier = "amber.reminder.agent"

    private let center: any IOSLocalNotificationCenter
    private let permissionCoordinator: IOSSystemPermissionCoordinator
    private let now: () -> Date
    private let completionNotificationsEnabled: () -> Bool
    private let completionHapticEnabled: () -> Bool
    private let watchNotificationDefaults: UserDefaults?
    private static let pendingWatchAttentionKey = "amber.watch.pendingAttention.v1"
    private var pendingWatchAttentionIdentifier: String?
    private var schedulingWatchAttention = Set<String>()
    private var notifiedChatRuns = Set<String>()
    private var completionCancellationRevision = 0
    private var manualReminderCancellationRevision = 0
    private var agentReminderCancellationRevision = 0

    init(
        center: any IOSLocalNotificationCenter = IOSUserNotificationCenterAdapter(),
        permissionCoordinator: IOSSystemPermissionCoordinator = IOSSystemPermissionCoordinator(),
        now: @escaping () -> Date = Date.init,
        completionNotificationsEnabled: @escaping () -> Bool = {
            UserDefaults.standard.bool(forKey: IOSAppleIntegrationPreferenceKeys.completionNotificationsEnabled)
        },
        completionHapticEnabled: @escaping () -> Bool = { AmberHaptics.isCompletionHapticEnabled() },
        watchNotificationDefaults: UserDefaults? = .standard
    ) {
        self.center = center
        self.permissionCoordinator = permissionCoordinator
        self.now = now
        self.completionNotificationsEnabled = completionNotificationsEnabled
        self.completionHapticEnabled = completionHapticEnabled
        self.watchNotificationDefaults = watchNotificationDefaults
        pendingWatchAttentionIdentifier = watchNotificationDefaults?.string(forKey: Self.pendingWatchAttentionKey)
    }

    func authorization() async -> IOSLocalNotificationAuthorization {
        await center.authorization()
    }

    func sendVoiceCallInvitation(conversationID: String) async -> String {
        guard let deepLink = IOSAppDeepLink.url(for: .conversation(id: conversationID)) else {
            return VoiceCallTool.result("conversation_unavailable", ok: false)
        }
        guard await center.authorization() == .allowed else {
            return VoiceCallTool.result("permission_required", ok: false, fields: ["permission": "notifications"])
        }
        guard !Task.isCancelled else { return VoiceCallTool.result("cancelled", ok: false) }
        if let result = VoiceCallSession.appSession.existingCallResult(conversationID: conversationID) { return result }
        let identifier = VoiceCallTool.invitationIdentifierPrefix + conversationID
        center.removeDeliveredRequests(identifiers: [identifier])
        do {
            try await center.add(IOSLocalNotificationRequest(
                identifier: identifier, title: VoiceCallTool.invitationTitle, body: VoiceCallTool.invitationBody,
                fireDate: now(), deepLink: deepLink,
                userInfo: VoiceCallTool.invitationInfo(conversationID: conversationID), timeSensitive: true
            ))
            return VoiceCallTool.result("notification_sent")
        } catch {
            return VoiceCallTool.result("notification_failed", ok: false, fields: ["message": error.localizedDescription])
        }
    }

    func requestAuthorization() async -> Bool {
        guard let capability = IOSCapabilityRegistry.capabilities.first(where: {
            $0.id == "ios.notifications.alerts"
        }) else { return false }
        _ = await permissionCoordinator.request(capability)
        return await center.authorization() == .allowed
    }

    func didReturnToForeground() {
        notifiedChatRuns.removeAll()
    }

    /// The wake scheduler owns its parent link and silent renewal policy.
    @discardableResult
    func notifyChatCompletion(
        runID: String, conversationID: String, inBackground: Bool, isScheduledWake: Bool
    ) -> Task<Void, Never>? {
        guard inBackground, !isScheduledWake, completionNotificationsEnabled(),
              notifiedChatRuns.insert(runID).inserted else { return nil }
        return Task { @MainActor in
            _ = try? await scheduleTaskCompletion(conversationID: conversationID, runID: runID)
        }
    }

    func scheduleTaskCompletion(conversationID: String, runID: String? = nil) async throws -> IOSLocalNotificationScheduleResult {
        let cancellationRevision = completionCancellationRevision
        guard completionNotificationsEnabled() else { return .notAuthorized }
        guard await center.authorization() == .allowed else { return .notAuthorized }
        guard let deepLink = IOSAppDeepLink.url(for: .conversation(id: conversationID)) else {
            return .notAuthorized
        }
        let identifier = "amber.task-complete.\(runID ?? conversationID)"
        guard cancellationRevision == completionCancellationRevision,
              completionNotificationsEnabled() else { return .notAuthorized }
        let fireDate = now().addingTimeInterval(1)
        try await center.add(IOSLocalNotificationRequest(
            identifier: identifier,
            title: "Amber 任务已结束",
            body: "点按查看这段对话的最新结果。",
            fireDate: fireDate,
            deepLink: deepLink,
            userInfo: [
                IOSTaskCompletionNotificationFeedback.markerKey: "true",
                IOSTaskCompletionNotificationFeedback.fireDateKey: String(fireDate.timeIntervalSince1970)
            ],
            playsSound: completionHapticEnabled()
        ))
        guard cancellationRevision == completionCancellationRevision,
              completionNotificationsEnabled() else {
            center.removePendingRequests(identifiers: [identifier])
            return .notAuthorized
        }
        // A settings change can race the asynchronous add; reconcile after it commits too.
        try await refreshTaskCompletionSound()
        return .scheduled(identifier: identifier)
    }

    func refreshTaskCompletionSound() async throws {
        let cancellationRevision = completionCancellationRevision
        var enabled = completionHapticEnabled()
        while true {
            try await center.updateTaskCompletionSound(enabled: enabled)
            guard cancellationRevision == completionCancellationRevision else {
                // Updating pending content uses add; a concurrent cancel must still win.
                let identifiers = await center.pendingRequestIdentifiers().filter {
                    $0.hasPrefix("amber.task-complete.")
                }
                if !identifiers.isEmpty { center.removePendingRequests(identifiers: identifiers) }
                return
            }
            let latest = completionHapticEnabled()
            guard latest != enabled else { return }
            enabled = latest
        }
    }

    /// A fresh question gets one notification; progress and old snapshots stay silent.
    func scheduleWatchAttention(
        snapshot: WatchTaskSnapshot,
        notifyIfNeeded: Bool = true,
        isStillCurrent: () -> Bool
    ) async throws {
        let cancellationRevision = completionCancellationRevision
        guard isStillCurrent() else { return }
        let nextIdentifier = snapshot.phase == "waitingForUser" ? snapshot.decision.flatMap { decision in
            snapshot.conversationId.map { "amber.watch-attention.\($0).\(decision.id)" }
        } : nil
        if let pending = pendingWatchAttentionIdentifier, pending != nextIdentifier {
            center.removePendingRequests(identifiers: [pending])
        }
        pendingWatchAttentionIdentifier = nextIdentifier
        watchNotificationDefaults?.set(nextIdentifier, forKey: Self.pendingWatchAttentionKey)
        guard notifyIfNeeded, snapshot.phase == "waitingForUser", !snapshot.isStale,
              let decision = snapshot.decision,
              let conversationID = snapshot.conversationId,
              completionNotificationsEnabled(), isStillCurrent() else { return }
        let identifier = "amber.watch-attention.\(conversationID).\(decision.id)"
        guard schedulingWatchAttention.insert(identifier).inserted else { return }
        defer { schedulingWatchAttention.remove(identifier) }
        let key = "amber.watch.notifiedDecisions.v1"
        var notified = watchNotificationDefaults?.stringArray(forKey: key) ?? []
        guard !notified.contains(identifier), await center.authorization() == .allowed,
              cancellationRevision == completionCancellationRevision,
              completionNotificationsEnabled(), isStillCurrent(),
              let deepLink = IOSAppDeepLink.url(for: .agentActivity(AgentActivityDeepLink.Target(
                runId: snapshot.runId, conversationId: conversationID, focus: .confirmation
              ))) else { return }
        let category = IOSWatchDecisionNotification.category(for: decision)
        // 同一对话反复确认时 identifier 会变（decision 不同），旧横幅不清理就会一条条
        // 叠上去；按会话前缀收掉，不会动到其它对话正在等待的横幅。
        let staleDelivered = await center.deliveredRequestIdentifiers().filter {
            $0.hasPrefix("amber.watch-attention.\(conversationID).")
        }
        if !staleDelivered.isEmpty {
            center.removeDeliveredRequests(identifiers: staleDelivered)
        }
        try await center.add(IOSLocalNotificationRequest(
            identifier: identifier,
            title: category == nil
                ? IOSAppLocalization.string("Amber 需要你回答", defaultValue: "Amber 需要你回答")
                : IOSAppLocalization.string("Amber 需要你确认", defaultValue: "Amber 需要你确认"),
            // Approval titles name the operation type only; question text and
            // tool parameters never enter the notification.
            body: category == nil
                ? IOSAppLocalization.string("点按查看任务并继续。", defaultValue: "点按查看任务并继续。")
                : decision.title,
            fireDate: now().addingTimeInterval(1),
            deepLink: deepLink,
            categoryIdentifier: category,
            userInfo: category == nil ? [:] : [
                IOSWatchDecisionNotification.runIdKey: snapshot.runId,
                IOSWatchDecisionNotification.decisionIdKey: decision.id,
                IOSWatchDecisionNotification.conversationIdKey: conversationID
            ]
        ))
        guard cancellationRevision == completionCancellationRevision,
              completionNotificationsEnabled(), isStillCurrent() else {
            center.removePendingRequests(identifiers: [identifier])
            return
        }
        // Persist only opaque event identities, never the question or tool payload.
        notified = watchNotificationDefaults?.stringArray(forKey: key) ?? notified
        notified.removeAll { $0 == identifier }
        notified.append(identifier)
        watchNotificationDefaults?.set(Array(notified.suffix(64)), forKey: key)
    }

    func scheduleManualReminder(
        title: String,
        fireDate: Date
    ) async throws -> IOSLocalNotificationScheduleResult {
        let cancellationRevision = manualReminderCancellationRevision
        guard fireDate.timeIntervalSince(now()) >= 5 else { return .invalidDate }
        guard await center.authorization() == .allowed else { return .notAuthorized }
        guard let deepLink = IOSAppDeepLink.url(for: .latestConversation) else {
            return .notAuthorized
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cancellationRevision == manualReminderCancellationRevision else {
            return .notAuthorized
        }
        center.removePendingRequests(identifiers: [Self.manualReminderIdentifier])
        try await center.add(IOSLocalNotificationRequest(
            identifier: Self.manualReminderIdentifier,
            title: cleanTitle.isEmpty ? "回到 Amber" : String(cleanTitle.prefix(80)),
            body: "继续最近的对话。",
            fireDate: fireDate,
            deepLink: deepLink
        ))
        guard cancellationRevision == manualReminderCancellationRevision else {
            center.removePendingRequests(identifiers: [Self.manualReminderIdentifier])
            return .notAuthorized
        }
        return .scheduled(identifier: Self.manualReminderIdentifier)
    }

    func cancelManualReminder() {
        manualReminderCancellationRevision &+= 1
        center.removePendingRequests(identifiers: [Self.manualReminderIdentifier])
    }

    func notifyIdeaRing(sent: Bool) async {
        guard await center.authorization() == .allowed,
              let link = IOSAppDeepLink.url(for: .latestConversation) else { return }
        try? await center.add(IOSLocalNotificationRequest(
            identifier: "amber.idearing." + UUID().uuidString, title: "IdeaRing",
            body: sent ? "已发送给 Amber" : "已存入草稿", fireDate: now(), deepLink: link, playsSound: false
        ))
    }

    func scheduleAgentNotification(
        title: String,
        body: String,
        fireDate: Date
    ) async throws -> IOSLocalNotificationScheduleResult {
        let cancellationRevision = agentReminderCancellationRevision
        guard fireDate.timeIntervalSince(now()) >= 5 else { return .invalidDate }
        let authorization = await center.authorization()
        try Task.checkCancellation()
        if authorization != .allowed {
            guard await requestAuthorization() else { return .notAuthorized }
            try Task.checkCancellation()
        }
        guard let deepLink = IOSAppDeepLink.url(for: .latestConversation) else { return .notAuthorized }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cancellationRevision == agentReminderCancellationRevision else { return .notAuthorized }
        center.removePendingRequests(identifiers: [Self.agentReminderIdentifier])
        do {
            try await center.add(IOSLocalNotificationRequest(
                identifier: Self.agentReminderIdentifier,
                title: cleanTitle.isEmpty ? "Amber 提醒" : String(cleanTitle.prefix(80)),
                body: cleanBody.isEmpty ? "点按返回最近对话。" : String(cleanBody.prefix(240)),
                fireDate: fireDate,
                deepLink: deepLink
            ))
            try Task.checkCancellation()
        } catch is CancellationError {
            center.removePendingRequests(identifiers: [Self.agentReminderIdentifier])
            throw CancellationError()
        }
        guard cancellationRevision == agentReminderCancellationRevision else {
            center.removePendingRequests(identifiers: [Self.agentReminderIdentifier])
            return .notAuthorized
        }
        return .scheduled(identifier: Self.agentReminderIdentifier)
    }

    func cancelAgentNotification() {
        agentReminderCancellationRevision &+= 1
        center.removePendingRequests(identifiers: [Self.agentReminderIdentifier])
    }

    func cancelTaskCompletionNotifications() async {
        completionCancellationRevision &+= 1
        pendingWatchAttentionIdentifier = nil
        watchNotificationDefaults?.removeObject(forKey: Self.pendingWatchAttentionKey)
        let identifiers = await center.pendingRequestIdentifiers().filter {
            $0.hasPrefix("amber.task-complete.") || $0.hasPrefix("amber.watch-attention.")
        }
        if !identifiers.isEmpty {
            center.removePendingRequests(identifiers: identifiers)
        }
        // 取消时连已经弹过的也一起收：否则关掉通知后旧横幅还留在通知中心。
        let delivered = await center.deliveredRequestIdentifiers().filter {
            $0.hasPrefix("amber.task-complete.") || $0.hasPrefix("amber.watch-attention.")
        }
        if !delivered.isEmpty {
            center.removeDeliveredRequests(identifiers: delivered)
        }
    }
}

@MainActor
enum IOSNotificationAgentToolExecutor {
    static func execute(
        toolName: String,
        input: String,
        service: IOSLocalNotificationService = .shared
    ) async -> String {
        guard let data = input.data(using: .utf8),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return json(["ok": false, "tool": toolName, "reason": "参数不是有效的 JSON 对象。"])
        }
        object.removeValue(forKey: "display_title")
        switch toolName {
        case IOSAppleAgentToolCatalog.notificationSchedule:
            guard Set(object.keys).isSubset(of: ["title", "body", "fire_at"]),
                  let title = object["title"] as? String,
                  let value = object["fire_at"] as? String,
                  let fireDate = parseDate(value) else {
                return json(["ok": false, "tool": toolName, "reason": "需要 title 与 ISO-8601 fire_at。"])
            }
            do {
                let result = try await service.scheduleAgentNotification(
                    title: title,
                    body: object["body"] as? String ?? "",
                    fireDate: fireDate
                )
                switch result {
                case .scheduled(let identifier):
                    return json([
                        "ok": true, "tool": toolName, "identifier": identifier,
                        "fire_at": ISO8601DateFormatter().string(from: fireDate)
                    ])
                case .notAuthorized:
                    return json(["ok": false, "tool": toolName, "reason": "未获得通知权限。"])
                case .invalidDate:
                    return json(["ok": false, "tool": toolName, "reason": "提醒时间至少需要在 5 秒以后。"])
                }
            } catch {
                return json(["ok": false, "tool": toolName, "reason": error.localizedDescription])
            }
        case IOSAppleAgentToolCatalog.notificationCancel:
            guard object.isEmpty else {
                return json(["ok": false, "tool": toolName, "reason": "notification_cancel 不接受参数。"])
            }
            service.cancelAgentNotification()
            return json(["ok": true, "tool": toolName, "cancelled": true])
        default:
            return json(["ok": false, "tool": toolName, "reason": "未知通知工具。"])
        }
    }

    private static func parseDate(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }

    private static func json(_ payload: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

enum IOSAmberShortcutTarget: String, Codable, Equatable, Sendable {
    case current
    case local
    case cloud
}

struct IOSShortcutPromptHandoff: Codable, Equatable, Sendable {
    let prompt: String
    let target: IOSAmberShortcutTarget
    let imageFilePath: String?
    let phoneAutomationID: String?

    var imageFileURL: URL? {
        guard let imageFilePath, !imageFilePath.isEmpty else { return nil }
        return URL(fileURLWithPath: imageFilePath)
    }
}

@MainActor
final class IOSDeepLinkInbox {
    static let shared = IOSDeepLinkInbox(defaults: .standard)

    nonisolated static let maximumShortcutImageBytes = 25 * 1024 * 1024
    nonisolated private static let shortcutHandoffRetentionSeconds: TimeInterval = 3_600

    private var pending: [URL] = []
    private var durablePendingURLs: Set<String> = []
    private var handler: ((URL) -> Void)?
    private var voiceCallHandler: ((String) -> Void)?
    private var pendingVoiceCallID: String?
    private var promptHandoffs: [String: IOSShortcutPromptHandoff] = [:]
    private let defaults: UserDefaults
    private let persistenceEnabled: Bool
    private let handoffDirectoryURL: URL
    private let pendingURLsKey = "app.amber.ios.deepLinkInbox.pendingURLs.v1"

    /// The no-argument initializer is intentionally isolated for tests and
    /// transient callers. Production uses `shared`; tests may inject a suite.
    init(defaults: UserDefaults? = nil, handoffDirectoryURL: URL? = nil) {
        self.defaults = defaults ?? UserDefaults()
        persistenceEnabled = defaults != nil
        self.handoffDirectoryURL = handoffDirectoryURL
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("AmberShortcutHandoffs", isDirectory: true)
        let stored = persistenceEnabled ? (self.defaults.stringArray(forKey: pendingURLsKey) ?? []) : []
        let storedURLs = stored.compactMap { value -> URL? in
            guard let url = URL(string: value),
                  let destination = IOSAppDeepLink.parse(url) else { return nil }
            if case .agentPrompt = destination { return nil }
            if case .shortcutCallback = destination { return nil }
            return url
        }
        var deduplicated: [URL] = []
        for url in storedURLs where !deduplicated.contains(where: { $0.absoluteString == url.absoluteString }) {
            deduplicated.append(url)
        }
        pending = deduplicated
        durablePendingURLs = Set(pending.map(\.absoluteString))
    }

    func stageShortcutImageData(_ data: Data, fileExtension: String = "jpg") throws -> URL {
        guard !data.isEmpty, data.count <= Self.maximumShortcutImageBytes else {
            throw IOSAppIntentError.invalidImage
        }
        let cleanExtension = Self.sanitizedImageExtension(fileExtension)
        let directory = handoffDirectoryURL
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Self.pruneStaleHandoffFiles(in: directory)
        let url = directory.appendingPathComponent("img-\(UUID().uuidString.lowercased()).\(cleanExtension)")
        try data.write(to: url, options: .atomic)
        return url
    }

    func preparePromptHandoff(
        _ prompt: String,
        target: IOSAmberShortcutTarget = .current,
        imageFileURL: URL? = nil,
        phoneAutomationID: String? = nil
    ) -> IOSAppDeepLink.Destination? {
        guard let prompt = IOSAppDeepLink.normalizedPrompt(prompt) else { return nil }
        let id = UUID().uuidString.lowercased()
        let payload = IOSShortcutPromptHandoff(
            prompt: prompt,
            target: target,
            imageFilePath: imageFileURL?.path,
            phoneAutomationID: phoneAutomationID
        )
        promptHandoffs[id] = payload
        persistHandoffPayload(payload, id: id)
        return .agentPrompt(handoffID: id)
    }

    func phoneAutomationID(forPromptHandoff id: String) -> String? {
        let key = id.lowercased()
        if let existing = promptHandoffs[key] {
            return existing.phoneAutomationID
        }
        return loadPersistedHandoffPayload(id: key)?.phoneAutomationID
    }

    func consumePromptHandoffPayload(id: String) -> IOSShortcutPromptHandoff? {
        let key = id.lowercased()
        let memoryPayload = promptHandoffs.removeValue(forKey: key)
        let diskPayload = loadPersistedHandoffPayload(id: key)
        removePersistedHandoffPayload(id: key)
        return memoryPayload ?? diskPayload
    }

    func consumePromptHandoff(id: String) -> String? {
        consumePromptHandoffPayload(id: id)?.prompt
    }

    private func handoffPayloadURL(for id: String) -> URL {
        handoffDirectoryURL.appendingPathComponent("handoff-\(id).json")
    }

    private func persistHandoffPayload(_ payload: IOSShortcutPromptHandoff, id: String) {
        let directory = handoffDirectoryURL
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Self.pruneStaleHandoffFiles(in: directory)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: handoffPayloadURL(for: id), options: .atomic)
    }

    private func loadPersistedHandoffPayload(id: String) -> IOSShortcutPromptHandoff? {
        let url = handoffPayloadURL(for: id)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(IOSShortcutPromptHandoff.self, from: data)
    }

    private func removePersistedHandoffPayload(id: String) {
        try? FileManager.default.removeItem(at: handoffPayloadURL(for: id))
    }

    private static func sanitizedImageExtension(_ raw: String) -> String {
        let filtered = raw.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        guard !filtered.isEmpty, filtered.count <= 8 else { return "jpg" }
        return filtered
    }

    private static func pruneStaleHandoffFiles(in directory: URL, now: Date = Date()) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for file in files {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if now.timeIntervalSince(modified) > shortcutHandoffRetentionSeconds {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    func submit(_ url: URL, persistUntilHandled: Bool = false) {
        guard IOSAppDeepLink.parse(url) != nil else { return }
        if persistUntilHandled {
            if !pending.contains(where: { $0.absoluteString == url.absoluteString }) {
                pending.append(url)
            }
            durablePendingURLs.insert(url.absoluteString)
            persistPendingURLs()
            handler?(url)
            return
        }
        if let handler {
            handler(url)
        } else {
            if !pending.contains(where: { $0.absoluteString == url.absoluteString }) {
                pending.append(url)
            }
        }
    }

    func installHandler(_ handler: @escaping (URL) -> Void) {
        self.handler = handler
        let buffered = pending
        pending.removeAll { !durablePendingURLs.contains($0.absoluteString) }
        persistPendingURLs()
        buffered.forEach(handler)
    }

    /// A Watch handoff is removed only after AppShell has successfully applied
    /// the corresponding destination. Calling this for an ordinary deep link
    /// is harmless and keeps the consumer path simple.
    func acknowledge(_ url: URL) {
        let key = url.absoluteString
        pending.removeAll { $0.absoluteString == key }
        durablePendingURLs.remove(key)
        persistPendingURLs()
    }

    func removeHandler() {
        handler = nil
        voiceCallHandler = nil
    }

    func installVoiceCallHandler(_ handler: @escaping (String) -> Void) {
        voiceCallHandler = handler
        if let pendingVoiceCallID {
            self.pendingVoiceCallID = nil
            handler(pendingVoiceCallID)
        }
    }

    func submitVoiceCallInvitation(conversationID: String) {
        if let voiceCallHandler { voiceCallHandler(conversationID) }
        else { pendingVoiceCallID = conversationID }
    }

    private func persistPendingURLs() {
        guard persistenceEnabled else { return }
        defaults.set(pending.map(\.absoluteString), forKey: pendingURLsKey)
    }
}

/// Notification buttons for approvals. Each button replays the exact Watch
/// approval request, so the coordinator's run/decision checks still apply.
enum IOSWatchDecisionNotification {
    static let approvalCategory = "amber.watch-approval"
    static let denyOnlyCategory = "amber.watch-deny"
    static let approveAction = "amber.watch.approve"
    static let denyAction = "amber.watch.deny"
    static let runIdKey = "watchRunId"
    static let decisionIdKey = "watchDecisionId"
    static let conversationIdKey = "watchConversationId"

    static func category(for decision: WatchDecision) -> String? {
        guard decision.type == .approval else { return nil }
        return decision.options.contains { $0.style == .approve } ? approvalCategory : denyOnlyCategory
    }

    static var categories: Set<UNNotificationCategory> {
        let approve = UNNotificationAction(
            identifier: approveAction,
            title: IOSAppLocalization.string("允许", defaultValue: "允许"),
            options: [.authenticationRequired]
        )
        let deny = UNNotificationAction(
            identifier: denyAction,
            title: IOSAppLocalization.string("拒绝", defaultValue: "拒绝"),
            options: [.destructive]
        )
        return [
            UNNotificationCategory(identifier: approvalCategory, actions: [deny, approve], intentIdentifiers: []),
            UNNotificationCategory(identifier: denyOnlyCategory, actions: [deny], intentIdentifiers: [])
        ]
    }

    static func request(actionIdentifier: String, userInfo: [AnyHashable: Any]) -> WatchTaskActionRequest? {
        let action: WatchInboundAction
        switch actionIdentifier {
        case approveAction: action = .approve
        case denyAction: action = .deny
        default: return nil
        }
        guard let runId = userInfo[runIdKey] as? String,
              let decisionId = userInfo[decisionIdKey] as? String else { return nil }
        return WatchTaskActionRequest(
            requestId: UUID().uuidString, runId: runId,
            conversationId: userInfo[conversationIdKey] as? String, decisionId: decisionId,
            action: action, optionId: action == .approve ? "approve" : "deny", text: nil, createdAt: Date()
        )
    }
}

/// Every actionable notification category the app registers. Registration replaces the whole set, so all callers
/// (launch, language change) must pass this.
enum AmberNotificationCategories {
    static var all: Set<UNNotificationCategory> {
        IOSWatchDecisionNotification.categories
            .union(MacGatewayApprovalNotification.categories)
            .union(CloudProactiveNotification.categories)
    }
}

/// Lock-screen & notification actions for Cloud Proactive cards (`amber.proactive.card`).
enum CloudProactiveNotification {
    static let category = "amber.proactive.card"
    static let actAction = "amber.proactive.act"         // foreground
    static let snoozeAction = "amber.proactive.snooze"   // background
    static let muteAction = "amber.proactive.mute"       // background, destructive
    static let signalIdKey = "signalId"
    static let deepLinkKey = "deepLink"
    static let failureNotificationIdentifierPrefix = "amber.proactive-action-result."

    enum ResolvedAction: Equatable {
        case open(signalId: String, deepLink: URL)
        case feedback(signalId: String, action: CloudProactiveFeedbackAction)
    }

    static var categories: Set<UNNotificationCategory> {
        let act = UNNotificationAction(
            identifier: actAction,
            title: IOSAppLocalization.string("让 Amber 处理", defaultValue: "让 Amber 处理"),
            options: [.foreground]
        )
        let snooze = UNNotificationAction(
            identifier: snoozeAction,
            title: IOSAppLocalization.string("1 小时后", defaultValue: "1 小时后"),
            options: []
        )
        let mute = UNNotificationAction(
            identifier: muteAction,
            title: IOSAppLocalization.string("减少此类", defaultValue: "减少此类"),
            options: [.destructive]
        )
        return [
            UNNotificationCategory(
                identifier: category,
                actions: [act, snooze, mute],
                intentIdentifiers: []
            )
        ]
    }

    static func signalId(from userInfo: [AnyHashable: Any]) -> String? {
        if let value = userInfo[signalIdKey] {
            guard let id = value as? String, IOSAppDeepLink.isSafeProactiveSignalID(id) else { return nil }
            return id
        }
        if let rawDeepLink = userInfo[deepLinkKey] as? String,
           let url = URL(string: rawDeepLink),
           case .proactiveSignal(let id) = IOSAppDeepLink.parse(url) {
            return id
        }
        return nil
    }

    static func resolveAction(
        categoryIdentifier: String,
        actionIdentifier: String,
        userInfo: [AnyHashable: Any]
    ) -> ResolvedAction? {
        guard categoryIdentifier == category,
              let signalId = signalId(from: userInfo),
              let deepLink = IOSAppDeepLink.url(for: .proactiveSignal(id: signalId)) else {
            return nil
        }
        switch actionIdentifier {
        case actAction, UNNotificationDefaultActionIdentifier:
            return .open(signalId: signalId, deepLink: deepLink)
        case snoozeAction:
            return .feedback(signalId: signalId, action: .snooze)
        case muteAction:
            return .feedback(signalId: signalId, action: .muteTopic)
        default:
            return nil
        }
    }

    static func foregroundPresentationOptions(
        userInfo: [AnyHashable: Any],
        interruptionLevel: UNNotificationInterruptionLevel? = nil
    ) -> UNNotificationPresentationOptions {
        let aps = userInfo["aps"] as? [AnyHashable: Any]
        let rawLevel = (
            (aps?["interruption-level"] as? String)
                ?? (userInfo["interruption-level"] as? String)
                ?? (userInfo["interruptionLevel"] as? String)
        )?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if let rawLevel, !rawLevel.isEmpty {
            switch rawLevel {
            case "active", "time-sensitive", "critical":
                return [.banner, .list, .sound]
            case "passive":
                return [.list]
            default:
                break
            }
        }
        if userInfo["silent"] as? Bool == true {
            return [.list]
        }
        if let interruptionLevel {
            switch interruptionLevel {
            case .active, .timeSensitive, .critical:
                return [.banner, .list, .sound]
            case .passive:
                return [.list]
            @unknown default:
                return [.list]
            }
        }
        return [.list]
    }

    static func failureTitle() -> String {
        IOSAppLocalization.string("操作未完成", defaultValue: "操作未完成")
    }

    static func failureBody(for action: CloudProactiveFeedbackAction) -> String {
        switch action {
        case .snooze:
            return IOSAppLocalization.string("稍后提醒未完成，请打开 Amber 重试", defaultValue: "稍后提醒未完成，请打开 Amber 重试")
        case .muteTopic:
            return IOSAppLocalization.string("减少此类提醒未完成，请打开 Amber 重试", defaultValue: "减少此类提醒未完成，请打开 Amber 重试")
        default:
            return IOSAppLocalization.string("主动提醒操作未完成，请打开 Amber 重试", defaultValue: "主动提醒操作未完成，请打开 Amber 重试")
        }
    }

    static func failureNotificationIdentifier(signalId: String, action: CloudProactiveFeedbackAction) -> String {
        "\(failureNotificationIdentifierPrefix)\(action.rawValue).\(signalId)"
    }
}

/// Lock-screen buttons on a Mac Gateway push for an Amber scheduled run waiting on an ordinary tool call.
/// The gateway only attaches this category (and `toolCallId`) to non-high-risk calls; the Mac checks again.
enum MacGatewayApprovalNotification {
    static let category = "amber.gateway.approval"
    static let cloudCategory = "amber.cloud.approval"
    static let approveAction = "amber.gateway.approve"
    static let denyAction = "amber.gateway.deny"
    static let openCloudApprovalAction = "amber.cloud.review"
    static let denyCloudAction = "amber.cloud.deny"

    struct Decision: Equatable {
        var sessionKey: String
        var toolCallId: String
        var allow: Bool
        var role: MacGatewayEndpointRole?
    }

    static var categories: Set<UNNotificationCategory> {
        let approve = UNNotificationAction(identifier: approveAction, title: IOSAppLocalization.string("批准", defaultValue: "批准"),
                                           options: [.authenticationRequired])
        let deny = UNNotificationAction(identifier: denyAction, title: IOSAppLocalization.string("拒绝", defaultValue: "拒绝"),
                                        options: [.destructive])
        let review = UNNotificationAction(identifier: openCloudApprovalAction,
                                          title: IOSAppLocalization.string("前往批准", defaultValue: "前往批准"),
                                          options: [.foreground])
        let cloudDeny = UNNotificationAction(identifier: denyCloudAction, title: deny.title, options: [.destructive])
        return [
            UNNotificationCategory(identifier: category, actions: [deny, approve], intentIdentifiers: []),
            UNNotificationCategory(identifier: cloudCategory, actions: [cloudDeny, review], intentIdentifiers: [])
        ]
    }

    static func decision(actionIdentifier: String, userInfo: [AnyHashable: Any]) -> Decision? {
        let allow: Bool
        switch actionIdentifier {
        case approveAction: allow = true
        case denyAction, denyCloudAction: allow = false
        default: return nil
        }
        guard let key = userInfo["sessionKey"] as? String, key.hasPrefix("amber:"),
              let call = userInfo["toolCallId"] as? String, !call.isEmpty else { return nil }
        let role: MacGatewayEndpointRole? = actionIdentifier == denyCloudAction ? .cloud : endpointRole(userInfo)
        if allow, role == .cloud || userInfo["highRisk"] as? Bool == true { return nil }
        return Decision(sessionKey: key, toolCallId: call, allow: allow, role: role)
    }

    private static func endpointRole(_ userInfo: [AnyHashable: Any]) -> MacGatewayEndpointRole? {
        if let value = userInfo["deepLink"] as? String, let url = URL(string: value) {
            switch IOSAppDeepLink.parse(url) {
            case .gatewayTasks(let role): return role
            case .macTasks: return .mac
            default: break
            }
        }
        return (userInfo["sessionKey"] as? String)?.hasPrefix("amber:wi:") == true ? .cloud : nil
    }

    static func openAppURL(actionIdentifier: String, userInfo: [AnyHashable: Any]) -> URL? {
        guard let key = userInfo["sessionKey"] as? String, key.hasPrefix("amber:") else { return nil }
        if actionIdentifier == openCloudApprovalAction { return IOSAppDeepLink.url(for: .gatewayTasks(.cloud)) }
        let role = endpointRole(userInfo)
        guard actionIdentifier == UNNotificationDefaultActionIdentifier ||
                (actionIdentifier == approveAction && (role == .cloud || userInfo["highRisk"] as? Bool == true)) else { return nil }
        if let role {
            return IOSAppDeepLink.url(for: .gatewayTasks(role))
        }
        return IOSAppDeepLink.url(for: .macTasks)
    }
}

@MainActor
final class AmberAppDelegate: NSObject, UIApplicationDelegate, @preconcurrency UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        IOSJevMetricsStore.setApplicationBackgroundState(application.applicationState == .background)
        IOSBackgroundLifecycleLog.bootstrap()
        IdeaRingSession.launch(restoring: launchOptions?[.bluetoothCentrals] as? [String])
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().setNotificationCategories(AmberNotificationCategories.all)
        WatchConnectivityBridge.shared.startReceiving(
            actionHandler: WatchTaskCoordinator.shared
        )
        IOSChatBackgroundGenerationCoordinator.shared.prepareForApplicationLaunch()
        IOSWakeScheduler.shared.prepareForApplicationLaunch()
        MacGatewayStore.shared.applicationDidFinishLaunching()
        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        IOSJevMetricsStore.setApplicationBackgroundState(true)
        IOSWakeScheduler.shared.applicationEnteredBackground()
    }

    func applicationWillEnterForeground(_ application: UIApplication) {
        IOSJevMetricsStore.setApplicationBackgroundState(false)
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        await handleRemoteNotification(
            userInfo: userInfo,
            isForeground: application.applicationState == .active
        )
    }

    func handleRemoteNotification(
        userInfo: [AnyHashable: Any],
        isForeground: Bool,
        restorePairing: @escaping @MainActor () -> Void = {
            MacGatewayStore.shared.restorePairingIfNeeded()
        },
        refreshIncomingHandoffs: @escaping @MainActor (_ allowAutoReply: Bool) async -> Bool = { allowAutoReply in
            await MacGatewayStore.shared.refreshIncomingHandoffs(allowAutoReply: allowAutoReply)
        },
        performDeviceCallWakeup: @escaping @MainActor (_ waitSeconds: Int, _ maxPolls: Int, _ budgetSeconds: TimeInterval) async -> Bool = { waitSeconds, maxPolls, budgetSeconds in
            await MacGatewayStore.shared.deviceToolLoop.performWakeupPollAndExecute(
                waitSeconds: waitSeconds,
                maxPolls: maxPolls,
                budgetSeconds: budgetSeconds
            )
        },
        hasPendingRoundtripReplies: @escaping @MainActor () -> Bool = {
            !IOSPendingRoundtripReplyStore.shared.pendingReplies().isEmpty
        },
        attemptBackgroundFastRoundtripReplies: @escaping @MainActor () async -> Bool = {
            await MacGatewayStore.shared.activeBackgroundRoundtripFastReplier?() ?? false
        },
        beginBackgroundTask: @MainActor (_ name: String, _ expirationHandler: @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier = { name, expirationHandler in
            UIApplication.shared.beginBackgroundTask(withName: name) {
                Task { @MainActor in expirationHandler() }
            }
        },
        endBackgroundTask: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void = { identifier in
            if identifier != .invalid {
                UIApplication.shared.endBackgroundTask(identifier)
            }
        },
        deviceCallBudget: Duration = .seconds(20),
        handoffReplyBudget: Duration = .seconds(22)
    ) async -> UIBackgroundFetchResult {
        guard let pushType = userInfo["type"] as? String else { return .noData }
        switch pushType {
        case "device_call_wakeup":
            restorePairing()
            if isForeground {
                let handled = await performDeviceCallWakeup(0, 1, 8.0)
                return handled ? .newData : .noData
            }
            let budgetSeconds = Self.timeInterval(from: deviceCallBudget)
            let handled = await runBoundedBackgroundTask(
                name: "amber.device_call.wakeup",
                budget: deviceCallBudget,
                beginBackgroundTask: beginBackgroundTask,
                endBackgroundTask: endBackgroundTask
            ) {
                await performDeviceCallWakeup(6, 2, budgetSeconds)
            }
            return handled ? .newData : .noData

        case "handoff":
            restorePairing()
            if isForeground {
                let updated = await refreshIncomingHandoffs(true)
                return updated ? .newData : .noData
            }
            // §3.1: Persist-Before-Ack first so incoming send_to_device is safely stored as `pending_reply` and ACKed.
            let startedAt = ContinuousClock.now
            let updated = await refreshIncomingHandoffs(false)
            guard hasPendingRoundtripReplies() else {
                return updated ? .newData : .noData
            }
            let elapsed = ContinuousClock.now - startedAt
            let remainingBudget = handoffReplyBudget - elapsed
            guard remainingBudget > .milliseconds(250) else {
                return updated ? .newData : .noData
            }
            let fastReplied = await runBoundedBackgroundTask(
                name: "amber.handoff.bg_reply",
                budget: remainingBudget,
                beginBackgroundTask: beginBackgroundTask,
                endBackgroundTask: endBackgroundTask
            ) {
                await attemptBackgroundFastRoundtripReplies()
            }
            return (updated || fastReplied) ? .newData : .noData

        default:
            return .noData
        }
    }

    private func runBoundedBackgroundTask(
        name: String,
        budget: Duration,
        beginBackgroundTask: @MainActor (_ name: String, _ expirationHandler: @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier,
        endBackgroundTask: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void,
        operation: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        var taskIdentifier: UIBackgroundTaskIdentifier = .invalid
        var didEndBackgroundTask = false
        let endOnce: @MainActor () -> Void = {
            guard !didEndBackgroundTask else { return }
            didEndBackgroundTask = true
            if taskIdentifier != .invalid {
                let id = taskIdentifier
                taskIdentifier = .invalid
                endBackgroundTask(id)
            }
        }
        let work = Task { @MainActor in
            guard !Task.isCancelled else { return false }
            return await operation()
        }
        taskIdentifier = beginBackgroundTask(name) {
            work.cancel()
            endOnce()
        }
        let deadline = Task { @MainActor in
            try? await Task.sleep(for: budget)
            guard !Task.isCancelled else { return }
            work.cancel()
        }
        defer {
            deadline.cancel()
            endOnce()
        }
        return await work.value
    }

    private static func timeInterval(from duration: Duration) -> TimeInterval {
        let (seconds, attoseconds) = duration.components
        return max(0.05, TimeInterval(seconds) + TimeInterval(attoseconds) / 1_000_000_000_000_000_000.0)
    }

    func handleWillPresent(
        identifier: String,
        categoryIdentifier: String,
        userInfo: [AnyHashable: Any],
        interruptionLevel: UNNotificationInterruptionLevel? = nil,
        pollCloudDialogue: @escaping @MainActor () async -> Void = {
            _ = await MacGatewayStore.shared.slot(for: .cloud).pollCloudDialogueEvents()
        }
    ) -> UNNotificationPresentationOptions {
        if categoryIdentifier == CloudProactiveNotification.category {
            Task { @MainActor in
                await pollCloudDialogue()
            }
            return CloudProactiveNotification.foregroundPresentationOptions(
                userInfo: userInfo,
                interruptionLevel: interruptionLevel
            )
        }
        if let pushType = userInfo["type"] as? String,
           ["approval", "handoff", "relay", "cloud_reply"].contains(pushType) {
            Task { @MainActor in
                await MacGatewayStore.shared.triggerCrossDeviceFallbackSync(includeCloudDialogue: pushType == "cloud_reply")
            }
        }
        return IOSTaskCompletionNotificationFeedback.presentationOptions(
            identifier: identifier,
            userInfo: userInfo
        )
    }

    @discardableResult
    func handleCloudProactiveNotificationResponse(
        categoryIdentifier: String,
        actionIdentifier: String,
        userInfo: [AnyHashable: Any],
        submitDeepLink: @MainActor (URL) -> Void = { IOSDeepLinkInbox.shared.submit($0) },
        ensureCloudGatewayReady: @escaping @MainActor () -> Void = {
            MacGatewayStore.shared.restorePairingIfNeeded()
        },
        sendProactiveFeedback: @escaping @MainActor (String, CloudProactiveFeedbackAction) async -> Bool = { signalId, action in
            await CloudProactiveStore.shared.sendFeedback(signalId: signalId, action: action)
        },
        deliverFallbackNotification: @MainActor (String, String, String, [AnyHashable: Any]) async -> Void = { identifier, title, body, fallbackUserInfo in
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.userInfo = fallbackUserInfo
            try? await UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
            )
        },
        beginBackgroundTask: @MainActor (@escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier = { expirationHandler in
            UIApplication.shared.beginBackgroundTask(withName: "amber.proactive.feedback") {
                Task { @MainActor in expirationHandler() }
            }
        },
        endBackgroundTask: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void = { identifier in
            if identifier != .invalid {
                UIApplication.shared.endBackgroundTask(identifier)
            }
        },
        feedbackBudget: Duration = .seconds(10)
    ) async -> Bool {
        guard categoryIdentifier == CloudProactiveNotification.category else { return false }
        guard let resolved = CloudProactiveNotification.resolveAction(
            categoryIdentifier: categoryIdentifier,
            actionIdentifier: actionIdentifier,
            userInfo: userInfo
        ) else {
            return true
        }

        switch resolved {
        case .open(_, let deepLink):
            submitDeepLink(deepLink)
            return true

        case .feedback(let signalId, let action):
            let feedback = Task { @MainActor in
                guard !Task.isCancelled else { return false }
                ensureCloudGatewayReady()
                return await sendProactiveFeedback(signalId, action)
            }
            let identifier = beginBackgroundTask { feedback.cancel() }
            let deadline = Task {
                try await Task.sleep(for: feedbackBudget)
                feedback.cancel()
            }
            defer {
                deadline.cancel()
                if identifier != .invalid { endBackgroundTask(identifier) }
            }
            let succeeded = await feedback.value
            if !succeeded {
                var fallbackUserInfo: [AnyHashable: Any] = [
                    CloudProactiveNotification.signalIdKey: signalId
                ]
                if let deepLink = IOSAppDeepLink.url(for: .proactiveSignal(id: signalId)) {
                    fallbackUserInfo[CloudProactiveNotification.deepLinkKey] = deepLink.absoluteString
                }
                await deliverFallbackNotification(
                    CloudProactiveNotification.failureNotificationIdentifier(signalId: signalId, action: action),
                    CloudProactiveNotification.failureTitle(),
                    CloudProactiveNotification.failureBody(for: action),
                    fallbackUserInfo
                )
            }
            return true
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        handleWillPresent(
            identifier: notification.request.identifier,
            categoryIdentifier: notification.request.content.categoryIdentifier,
            userInfo: notification.request.content.userInfo,
            interruptionLevel: notification.request.content.interruptionLevel
        )
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let content = response.notification.request.content
        let request = response.notification.request
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           !(request.trigger is UNPushNotificationTrigger),
           let id = content.userInfo["conversationID"] as? String, UUID(uuidString: id) != nil,
           request.identifier == VoiceCallTool.invitationIdentifierPrefix + id,
           content.userInfo["autoDial"] as? String == "true" {
            IOSDeepLinkInbox.shared.submitVoiceCallInvitation(conversationID: id)
            return
        }
        if let request = IOSWatchDecisionNotification.request(
            actionIdentifier: response.actionIdentifier,
            userInfo: content.userInfo
        ) {
            let result = await WatchTaskCoordinator.shared.handleWatchAction(request)
            if !result.accepted, let message = result.message {
                // A stale or rejected button must not fail silently.
                let content = UNMutableNotificationContent()
                content.title = IOSAppLocalization.string("操作未完成", defaultValue: "操作未完成")
                content.body = message
                try? await center.add(UNNotificationRequest(identifier: "amber.watch-decision-result", content: content, trigger: nil))
            }
            return
        }
        if let decision = MacGatewayApprovalNotification.decision(actionIdentifier: response.actionIdentifier,
                                                                    userInfo: content.userInfo) {
            let delivered = await MacGatewayStore.shared.decide(
                sessionKey: decision.sessionKey,
                toolCallId: decision.toolCallId,
                allow: decision.allow,
                source: .notification,
                role: decision.role,
                refreshAfterDecision: false
            )
            if !delivered {
                let content = UNMutableNotificationContent()
                content.title = IOSAppLocalization.string("操作未完成", defaultValue: "操作未完成")
                content.body = MacGatewayStore.shared.notice.flatMap { $0.isError ? $0.text : nil }
                    ?? IOSAppLocalization.string("请打开任务看板核对审批状态", defaultValue: "请打开任务看板核对审批状态")
                if let url = MacGatewayApprovalNotification.openAppURL(
                    actionIdentifier: UNNotificationDefaultActionIdentifier, userInfo: response.notification.request.content.userInfo
                ) {
                    content.userInfo = ["deepLink": url.absoluteString]
                }
                try? await center.add(UNNotificationRequest(identifier: "amber.gateway-decision-result", content: content, trigger: nil))
            }
            return
        }
        if let openURL = MacGatewayApprovalNotification.openAppURL(
            actionIdentifier: response.actionIdentifier,
            userInfo: content.userInfo
        ) {
            if response.actionIdentifier == MacGatewayApprovalNotification.approveAction,
               UIApplication.shared.applicationState != .active {
                // A legacy approval category has a background button. Its Cloud request requires the foreground App.
                let reminder = UNMutableNotificationContent()
                reminder.title = IOSAppLocalization.string("请在 App 内核对审批", defaultValue: "请在 App 内核对审批")
                reminder.body = IOSAppLocalization.string("轻点打开任务看板，核对后批准。", defaultValue: "轻点打开任务看板，核对后批准。")
                reminder.userInfo = ["deepLink": openURL.absoluteString]
                try? await center.add(UNNotificationRequest(identifier: response.notification.request.identifier + ".review",
                                                           content: reminder, trigger: nil))
            } else {
                IOSDeepLinkInbox.shared.submit(openURL)
            }
            return
        }
        if await handleCloudProactiveNotificationResponse(
            categoryIdentifier: content.categoryIdentifier,
            actionIdentifier: response.actionIdentifier,
            userInfo: content.userInfo,
            deliverFallbackNotification: { identifier, title, body, fallbackUserInfo in
                let fallbackContent = UNMutableNotificationContent()
                fallbackContent.title = title
                fallbackContent.body = body
                fallbackContent.userInfo = fallbackUserInfo
                try? await center.add(
                    UNNotificationRequest(identifier: identifier, content: fallbackContent, trigger: nil)
                )
            }
        ) {
            return
        }
        guard let url = Self.resolveCrossDeviceDeepLink(from: content.userInfo),
              IOSAppDeepLink.parse(url) != nil else { return }
        await MainActor.run {
            IOSDeepLinkInbox.shared.submit(url)
        }
    }

    static func resolveCrossDeviceDeepLink(from userInfo: [AnyHashable: Any]) -> URL? {
        if let value = userInfo["deepLink"] as? String, let url = URL(string: value) {
            return url
        }
        if let approvalId = userInfo["approvalId"] as? String, !approvalId.isEmpty {
            return IOSAppDeepLink.url(for: .crossDeviceApproval(id: approvalId))
        }
        if let handoffId = userInfo["handoffId"] as? String, !handoffId.isEmpty {
            return IOSAppDeepLink.url(for: .crossDeviceHandoff(id: handoffId))
        }
        if let type = userInfo["type"] as? String, type == "handoff" {
            let fallbackId = (userInfo["roundtripId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return IOSAppDeepLink.url(for: .crossDeviceHandoff(id: fallbackId))
        }
        if let relayId = userInfo["relayId"] as? String, !relayId.isEmpty {
            return IOSAppDeepLink.url(for: .crossDeviceRelay(id: relayId))
        }
        if let type = userInfo["type"] as? String, type == "cloud_reply" {
            return IOSAppDeepLink.url(for: .cloudDialogue)
        }
        return nil
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        Task { await IOSBackendServicesCoordinator.shared.didRegisterForRemoteNotifications(deviceToken: deviceToken) }
        MacGatewayStore.shared.didRegisterForRemoteNotifications(deviceToken: deviceToken)
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        IOSBackendServicesCoordinator.shared.didFailRemoteNotificationRegistration(error)
        MacGatewayStore.shared.didFailToRegisterForRemoteNotifications(error)
    }
}

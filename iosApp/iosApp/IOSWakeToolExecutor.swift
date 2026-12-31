import CryptoKit
import Foundation
@preconcurrency import Shared

@MainActor
enum IOSWakeToolExecutor {
    struct DualReminderSyncOutcome: Equatable, Sendable {
        var cloudWakeupSynced: Bool = false
        var cloudWakeupId: String? = nil
        var localNotificationScheduled: Bool = false
        var localNotificationId: String? = nil
    }

    typealias CloudWakeupSyncHandler = @MainActor (CloudProactiveWakeupCreateRequest) async throws -> CloudProactiveWakeupRecord
    typealias CloudWakeupCancelHandler = @MainActor (String) async throws -> Void

    nonisolated static func localFallbackNotificationIdentifier(forRequestID requestID: String) -> String {
        "amber.wake.fallback.\(stableRequestHash(requestID))"
    }

    nonisolated static func cloudWakeupIdentifier(forRequestID requestID: String) -> String {
        "wk_ios_\(stableRequestHash(requestID))"
    }

    private nonisolated static func stableRequestHash(_ requestID: String) -> String {
        let digest = SHA256.hash(data: Data(requestID.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func execute(
        tool: UIMessagePart.Tool,
        runID: String,
        conversationID: String?,
        messages: [UIMessage],
        scheduler: IOSWakeScheduler,
        cloudWakeupSync: CloudWakeupSyncHandler? = nil,
        cloudWakeupCancel: CloudWakeupCancelHandler? = nil,
        localNotificationCenter: (any IOSLocalNotificationCenter)? = nil,
        now: @escaping () -> Date = Date.init
    ) async -> String {
        guard let conversationID, !conversationID.isEmpty, !runID.isEmpty else {
            return failure(tool.toolName, "续跑任务缺少所属会话或运行标识。")
        }
        guard let args = ChatToolCallParsing.jsonObject(tool.input) else {
            return failure(tool.toolName, "参数必须是 JSON 对象。")
        }
        do {
            switch tool.toolName {
            case IOSWakeToolCatalog.schedule:
                let allowedKeys: Set<String> = [
                    "title", "prompt", "fire_at", "event", "requires_foreground",
                    "interval_minutes", "watch_condition", "stop_when_triggered", "ui_template", "ui_template_disabled"
                ]
                guard Set(args.keys).isSubset(of: allowedKeys) else {
                    return failure(tool.toolName, "计划只接受任务内容与触发条件；所属会话和原始授权由 Amber 绑定。")
                }
                guard let title = nonemptyString(args["title"]), title.count <= 200,
                      let prompt = nonemptyString(args["prompt"]), prompt.count <= 8_000 else {
                    return failure(tool.toolName, "title 和 prompt 必须是非空文本，分别最多 200 和 8000 字符。")
                }
                let fireAt: Date?
                if let raw = args["fire_at"] {
                    guard let text = nonemptyString(raw), let parsed = date(text) else {
                        return failure(tool.toolName, "fire_at 必须是带时区的 ISO8601 时间。")
                    }
                    fireAt = parsed
                } else {
                    fireAt = nil
                }
                let event: String?
                if let raw = args["event"] {
                    guard let value = nonemptyString(raw), value.count <= 200 else {
                        return failure(tool.toolName, "event 必须是非空事件名，最多 200 字符。")
                    }
                    event = value
                } else {
                    event = nil
                }
                let intervalMinutes: Int?
                if let raw = args["interval_minutes"] {
                    guard let value = integer(raw), (15...43_200).contains(value) else {
                        return failure(tool.toolName, "interval_minutes 必须是 15 到 43200 之间的整数分钟。")
                    }
                    intervalMinutes = value
                } else {
                    intervalMinutes = nil
                }
                let watchCondition: String?
                if let raw = args["watch_condition"] {
                    guard let value = nonemptyString(raw), value.count <= 1_000 else {
                        return failure(tool.toolName, "watch_condition 必须是非空条件说明，最多 1000 字符。")
                    }
                    watchCondition = value
                } else {
                    watchCondition = nil
                }
                if let raw = args["stop_when_triggered"], !(raw is Bool) {
                    return failure(tool.toolName, "stop_when_triggered 必须是布尔值。")
                }
                let stopWhenTriggered = args["stop_when_triggered"] as? Bool ?? true
                guard fireAt != nil || event != nil || intervalMinutes != nil else {
                    return failure(tool.toolName, "至少提供 fire_at、event 或 interval_minutes 作为触发条件。")
                }
                if let raw = args["requires_foreground"], !(raw is Bool) {
                    return failure(tool.toolName, "requires_foreground 必须是布尔值。")
                }
                let sourceTask = scheduler.task(forRunID: runID)
                guard let origin = sourceTask?.origin ?? userOrigin(in: messages) else {
                    return failure(tool.toolName, "未找到本次任务的原始用户授权，无法保存自动续跑计划。")
                }
                let callID = tool.toolCallId.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !callID.isEmpty else {
                    return failure(tool.toolName, "计划缺少工具调用标识，无法保证重复投递不创建重复任务。")
                }
                let requestID = "\(runID):\(callID)"
                let task = try await scheduler.schedule(
                    conversationID: sourceTask?.conversationID ?? conversationID,
                    sourceRunID: runID,
                    origin: origin,
                    title: title,
                    prompt: prompt,
                    fireAt: fireAt,
                    event: event,
                    requiresForeground: args["requires_foreground"] as? Bool ?? false,
                    requestID: requestID,
                    intervalMinutes: intervalMinutes,
                    watchCondition: watchCondition,
                    stopWhenTriggered: stopWhenTriggered, style: try ScheduledCardEdit.parse(args)
                )
                let dualOutcome = await registerDualGuaranteedReminderIfNeeded(
                    task: task,
                    cloudWakeupSync: cloudWakeupSync,
                    localNotificationCenter: localNotificationCenter,
                    now: now
                )
                let noteText: String = {
                    if task.isRecurringWatch {
                        return "周期盯梢任务已保存；未命中触发条件时会自动静默续期到下一周期，命中条件时提醒用户。iOS 不保证准点执行或自动切到前台。"
                    }
                    if dualOutcome.cloudWakeupSynced && dualOutcome.localNotificationScheduled {
                        return "计划已保存，并已同步云端 24×7 APNs 提醒与本机断网兜底通知（共享 requestID 去重）。"
                    }
                    if dualOutcome.cloudWakeupSynced {
                        return "计划已保存，并已同步云端 24×7 APNs 提醒准点触达。"
                    }
                    if dualOutcome.localNotificationScheduled {
                        return "计划已保存，并已注册本机准点通知提醒；后台自动续跑仍受 iOS 系统调度约束。"
                    }
                    return "计划已保存；iOS 不保证准点执行或自动切到前台。requires_foreground 的工作等待前台执行机会。event 只由快捷指令或外部入口显式报告同名事件触发，不代表正在监听其他 App。"
                }()
                var response: [String: Any] = [
                    "ok": true,
                    "tool": tool.toolName,
                    "status": "saved",
                    "is_recurring_watch": task.isRecurringWatch,
                    "stop_when_triggered": task.stopWhenTriggered,
                    "task": try listItem(task),
                    "execution_guaranteed": false,
                    "scheduling_status": scheduler.schedulingStatus,
                    "cloud_wakeup_synced": dualOutcome.cloudWakeupSynced,
                    "local_notification_fallback_scheduled": dualOutcome.localNotificationScheduled,
                    "note": noteText
                ]
                if let cloudWakeupId = dualOutcome.cloudWakeupId {
                    response["cloud_wakeup_id"] = cloudWakeupId
                }
                if let localNotificationId = dualOutcome.localNotificationId {
                    response["local_notification_id"] = localNotificationId
                }
                if let interval = task.intervalMinutes {
                    response["interval_minutes"] = interval
                }
                if let condition = task.watchCondition {
                    response["watch_condition"] = condition
                }
                if let nextFireAt = task.fireAt {
                    response["next_check_at"] = ISO8601DateFormatter().string(from: nextFireAt)
                }
                response.merge(try task.styleInfo()) { _, new in new }
                return IOSWorkspaceStore.json(response)
            case IOSWakeToolCatalog.list:
                guard args.isEmpty else { return failure(tool.toolName, "wake_list 不接受参数，只读取当前会话。") }
                return IOSWorkspaceStore.json([
                    "ok": true,
                    "tool": tool.toolName,
                    "tasks": try scheduler.tasks(conversationID: conversationID).map(listItem)
                ])
            case IOSWakeToolCatalog.cancel:
                guard Set(args.keys).isSubset(of: ["task_id"]),
                      let id = nonemptyString(args["task_id"]) else {
                    return failure(tool.toolName, "请提供当前会话中的 task_id。")
                }
                let existingTask = scheduler.tasks(conversationID: conversationID).first { $0.id == id }
                try await scheduler.cancel(id: id, conversationID: conversationID)
                let task = scheduler.tasks(conversationID: conversationID).first { $0.id == id } ?? existingTask
                if let requestID = task?.requestID, !requestID.isEmpty {
                    await cancelDualGuaranteedReminder(
                        requestID: requestID,
                        cloudWakeupCancel: cloudWakeupCancel,
                        localNotificationCenter: localNotificationCenter
                    )
                }
                return IOSWorkspaceStore.json([
                    "ok": true, "tool": tool.toolName, "status": task?.status.rawValue ?? "cancel_requested", "task_id": id,
                    "note": "取消不能撤销已经发生的操作；已完成的任务保留实际完成状态。"
                ])
            default:
                return failure(tool.toolName, "未知的续跑工具。")
            }
        } catch {
            return failure(tool.toolName, (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Registers a dual-guaranteed reminder for explicit timed one-shot `wake_schedule` tasks:
    /// 1) Syncs a Cloud `ProactiveWakeup` (24x7 APNs delivery) whenever Amber Cloud is paired;
    /// 2) Schedules an on-device `UNTimeIntervalNotificationTrigger` offline fallback sharing a
    ///    deterministic identifier derived from `task.requestID` so retries never duplicate alerts.
    private static func registerDualGuaranteedReminderIfNeeded(
        task: IOSWakeTask,
        cloudWakeupSync: CloudWakeupSyncHandler?,
        localNotificationCenter: (any IOSLocalNotificationCenter)?,
        now: @escaping () -> Date
    ) async -> DualReminderSyncOutcome {
        guard !task.isRecurringWatch, let fireAt = task.fireAt else {
            return DualReminderSyncOutcome()
        }
        var outcome = DualReminderSyncOutcome()
        let currentDate = now()
        guard fireAt.timeIntervalSince(currentDate) >= 5 else {
            return outcome
        }

        let conversationID = task.conversationID
        let stableCloudId = cloudWakeupIdentifier(forRequestID: task.requestID)
        let resolvedCloudSync: CloudWakeupSyncHandler? = cloudWakeupSync ?? {
            guard let client = MacGatewayStore.shared.slot(for: .cloud).client else { return nil }
            return { request in
                try await client.createProactiveWakeup(request)
            }
        }()

        if let resolvedCloudSync {
            let triggerMs = Int64((fireAt.timeIntervalSince1970 * 1_000).rounded())
            let detail = String(task.origin.userText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(400))
            let request = CloudProactiveWakeupCreateRequest(
                id: stableCloudId,
                requestId: task.requestID,
                kind: "agent",
                title: String(task.title.prefix(100)),
                detail: detail,
                checkPrompt: String(task.prompt.prefix(2_000)),
                triggerAtEpochMs: triggerMs,
                userRequested: true,
                sourceConversationId: conversationID
            )
            if let created = try? await resolvedCloudSync(request) {
                outcome.cloudWakeupSynced = true
                outcome.cloudWakeupId = created.id
            }
        }

        let center: any IOSLocalNotificationCenter = localNotificationCenter ?? IOSUserNotificationCenterAdapter(now: now)
        if await center.authorization() == .allowed,
           let deepLink = IOSAppDeepLink.url(for: .conversation(id: conversationID))
               ?? IOSAppDeepLink.url(for: .latestConversation) {
            let fallbackId = localFallbackNotificationIdentifier(forRequestID: task.requestID)
            center.removePendingRequests(identifiers: [fallbackId])
            let cleanPrompt = task.prompt
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let body = cleanPrompt.isEmpty ? "到点了，点按回到对话查看提醒。" : String(cleanPrompt.prefix(160))
            let notificationRequest = IOSLocalNotificationRequest(
                identifier: fallbackId,
                title: String(task.title.prefix(80)),
                body: body,
                fireDate: fireAt,
                deepLink: deepLink,
                userInfo: [
                    "wakeRequestID": task.requestID,
                    "wakeTaskID": task.id,
                    "conversationID": conversationID,
                    "fallback": "true"
                ],
                playsSound: true,
                timeSensitive: false
            )
            if (try? await center.add(notificationRequest)) != nil {
                outcome.localNotificationScheduled = true
                outcome.localNotificationId = fallbackId
            }
        }

        return outcome
    }

    @discardableResult
    fileprivate static func cancelDualGuaranteedReminder(
        requestID: String,
        cloudWakeupCancel: CloudWakeupCancelHandler?,
        localNotificationCenter: (any IOSLocalNotificationCenter)?
    ) async -> Bool {
        let fallbackId = localFallbackNotificationIdentifier(forRequestID: requestID)
        let center: any IOSLocalNotificationCenter = localNotificationCenter ?? IOSUserNotificationCenterAdapter()
        center.removePendingRequests(identifiers: [fallbackId])
        center.removeDeliveredRequests(identifiers: [fallbackId])

        let stableCloudId = cloudWakeupIdentifier(forRequestID: requestID)
        let resolvedCancel: CloudWakeupCancelHandler? = cloudWakeupCancel ?? {
            guard let client = MacGatewayStore.shared.slot(for: .cloud).client else { return nil }
            return { id in
                try await client.cancelProactiveWakeup(id: id)
            }
        }()
        guard let resolvedCancel else { return false }
        do {
            try await resolvedCancel(stableCloudId)
            return true
        } catch { return false }
    }

    private static func userOrigin(in messages: [UIMessage]) -> IOSWakeOrigin? {
        for message in messages.reversed() where message.role == .user {
            if message.toText().hasPrefix("[Amber scheduled continuation]") {
                // A restored continuation retains its original authorization
                // in host metadata, never in the model-facing event text.
                for part in message.parts {
                    guard let encoded = IosToolOutputJsonBridge.shared.metadataString(
                        part: part, key: ChatViewModel.scheduledWakeOriginMetadataKey
                    ), let data = encoded.data(using: .utf8),
                    let origin = try? JSONDecoder().decode(IOSWakeOrigin.self, from: data) else { continue }
                    return origin
                }
                continue
            }
            if let text = nonemptyString(message.toText()) {
                return IOSWakeOrigin(userMessageID: message.id.toHexDashString(), userText: text)
            }
        }
        return nil
    }

    private static func nonemptyString(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite, floor(doubleValue) == doubleValue else { return nil }
        return number.intValue
    }

    static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: text)
    }

    static func listItem(_ task: IOSWakeTask) throws -> [String: Any] {
        var fields = try task.styleInfo()
        fields["id"] = task.id
        fields["title"] = task.title
        fields["status"] = task.status.rawValue
        fields["fireAt"] = task.fireAt.map { ISO8601DateFormatter().string(from: $0) }
        fields["event"] = task.event
        fields["intervalMinutes"] = task.intervalMinutes
        fields["checkCount"] = task.checkCount
        fields["requiresForeground"] = task.requiresForeground
        fields["stopWhenTriggered"] = task.stopWhenTriggered
        return fields
    }

    private static func failure(_ tool: String, _ reason: String) -> String {
        IOSWorkspaceStore.json(["ok": false, "tool": tool, "status": "failed", "reason": reason])
    }
}

extension ChatToolRuntime {
    func manageSchedule(_ action: String, _ args: Fields, _ pending: ChatPendingToolApproval) async throws -> Fields {
        guard let owner = pending.conversationId?.toHexDashString(),
              let id = args["id"] as? String,
              let task = wakeScheduler.tasks(conversationID: owner).first(where: { $0.id == id }) else {
            throw IOSWakeError.missingTask
        }
        let values = args["values"] as? Fields ?? [:]
        let unsupported: Fields = ["ok": false, "status": "unsupported"]
        guard values.isEmpty || action == "update" else { return unsupported }
        let store = wakeScheduler.store
        var result: Fields = ["id": id, "ok": true, "scope": "local"]
        switch action {
        case "read", "get":
            result.merge(try task.styleInfo(detail: true)) { _, new in new }
            result["title"] = task.title
            result["prompt"] = task.prompt
            result["status"] = task.status.rawValue
            return result
        case "delete":
            try store.deletePlan(id: id, conversationID: owner)
            result["status"] = "deleted"
        case "run_now":
            let report = await wakeScheduler.runTask(id: id)
            result["ok"] = report.startedCount > 0 || report.deferredCount > 0
            result["status"] = report.startedCount > 0 ? "started" : report.deferredCount > 0 ? "pending" : "failed"
            result["summary"] = report.summary
            if report.failedCount > 0 { return result }
        case "update", "enable", "disable":
            struct Patch: Decodable {
                var title, prompt, fireAt, watchCondition: String?
                var intervalMinutes: Int?
                var requiresForeground, stopWhenTriggered: Bool?
            }
            let fields: Set<String> = ["title","prompt","fire_at","interval_minutes","watch_condition",
                                       "requires_foreground","stop_when_triggered"]
            guard action != "update" || (!values.isEmpty && Set(values.keys).isSubset(of: fields.union(ScheduledCardEdit.keys))
                  && !values.values.contains(where: { $0 is NSNull })) else { return unsupported }
            let style = try ScheduledCardEdit.parse(values)
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let patch = try decoder.decode(Patch.self, from: JSONSerialization.data(withJSONObject: values))
            let fireAt = patch.fireAt.flatMap(IOSWakeToolExecutor.date)
            guard patch.fireAt == nil || fireAt != nil else { throw InvalidEdit("fire_at 需要带时区的 ISO8601 时间") }
            let updated = try store.revise(id: id, conversationID: owner, enabled: action == "update" ? nil : action == "enable",
                title: patch.title, prompt: patch.prompt, fireAt: fireAt, intervalMinutes: patch.intervalMinutes,
                watchCondition: patch.watchCondition, stopWhenTriggered: patch.stopWhenTriggered, requiresForeground: patch.requiresForeground,
                style: style)
            result["status"] = updated.status.rawValue
            result.merge(try updated.styleInfo()) { _, new in new }
            if style != nil, Set(values.keys).isSubset(of: ScheduledCardEdit.keys) { return result }
            if task == updated { return result }
        default: return unsupported
        }
        if action != "run_now" { await wakeScheduler.refreshPlan(id: id) }
        // A timed one-shot may also have an independent notification and APNs mirror.
        // Cancel the stale mirror, never send new user text when editing a local task.
        if task.fireAt != nil, !task.isRecurringWatch, task.status == .scheduled {
            let cancelled = await IOSWakeToolExecutor.cancelDualGuaranteedReminder(
                requestID: task.requestID, cloudWakeupCancel: nil, localNotificationCenter: nil)
            result["previous_cloud_reminder"] = cancelled ? "cancelled" : "unconfirmed"
        }
        return result
    }
}

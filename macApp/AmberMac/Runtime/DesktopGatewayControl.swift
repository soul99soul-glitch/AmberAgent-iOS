import Foundation
@preconcurrency import GatewayCore
@preconcurrency import GatewayTransport

/// Answers the gateway daemon on `amber-app.sock` while Amber runs: approval decisions from the phone and
/// remote schedule management. The daemon has already authenticated the phone; policy lives here.
@MainActor final class DesktopGatewayControl {
    private let paths: GatewayPaths
    private let tasks: DesktopAgentTasks
    private let reporter: DesktopGatewayReporter
    private let scheduler: DesktopScheduler?
    private let queue = DispatchQueue(label: "amber.gateway.control")
    private var server: UnixSocketServer?
    private var wantsToListen = false
    private var resolvedApprovalIds: [String] = []

    weak var backgroundMode: DesktopBackgroundMode?
    weak var workspace: DesktopWorkspace?
    /// The task board as the phone sees it; set by the live app (it knows the scheduled runs in flight).
    var board: (@MainActor () -> [AmberControl.BoardItem])?
    var soulStore: DesktopAgentSoulStore?
    var dialogue: DesktopMacDialogueCoordinator?

    init(paths: GatewayPaths = .resolve(), tasks: DesktopAgentTasks, reporter: DesktopGatewayReporter, scheduler: DesktopScheduler?) {
        self.paths = paths; self.tasks = tasks; self.reporter = reporter; self.scheduler = scheduler
    }

    /// Socket file permissions (600 in a 700 directory) are the access control, same as the hook socket.
    func start() {
        wantsToListen = true
        guard server == nil else { return }
        do {
            if let dialogue, try !dialogue.acquireWriter() { return }
            try paths.ensureDirectories()
            let server = UnixSocketServer(path: paths.amberSocket.path, queue: queue,
                maxRequestSize: AmberControl.maxDialogueRequestBytes, respondWithPeer: Self.bridge { [weak self] in await self?.handle($0, peerPID: $1) })
            try server.start()
            self.server = server
        } catch {
            // Without the socket the phone just hears "Amber 未运行"; nothing else depends on it.
        }
    }

    func stop() { wantsToListen = false; server?.stop(); server = nil }

    /// Rebinds if another process took over or removed the socket path (e.g. a second Amber that has since quit).
    /// Cheap; called from the gateway settings poll and on activation.
    func ensureListening() {
        guard wantsToListen else { return }
        guard let server else { start(); return }
        guard !server.isBound else { return }
        server.stop()
        self.server = nil
        start()
    }

    /// The socket queue blocks for the reply while the work runs on the main actor (never the other way round,
    /// so this cannot deadlock: the main actor never waits on the socket queue).
    nonisolated private static func bridge(_ work: @escaping @MainActor @Sendable (Data, pid_t?) async -> Data?) -> @Sendable (Data, pid_t?) -> Data? {
        { data, pid in
            let semaphore = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var reply: Data?
            Task { @MainActor in
                reply = await work(data, pid)
                semaphore.signal()
            }
            // Answer before the daemon gives up: "busy" is true, whereas "Amber 未运行" would not be.
            guard semaphore.wait(timeout: .now() + AmberControl.timeout - 0.5) == .success else {
                return try? GatewayJSON.encoder().encode(AmberControl.Response.failure(504, "Mac 正忙，请稍后刷新查看结果"))
            }
            return reply
        }
    }

    // Only the bundled CLI is an intermediary. Direct socket clients own their own identity.
    nonisolated private static func peerID(_ pid: pid_t?) -> String? {
        func executable(_ pid: pid_t) -> String? {
            var bytes = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &bytes, UInt32(bytes.count)) > 0 else { return nil }
            return URL(fileURLWithPath: String(cString: bytes)).resolvingSymlinksInPath().path
        }
        guard let pid, let path = executable(pid) else { return nil }
        let bundled = Bundle.main.executableURL?.deletingLastPathComponent()
            .appendingPathComponent("amber-gateway").resolvingSymlinksInPath().path
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        if path == bundled, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
           let caller = executable(pid_t(info.pbi_ppid)) {
            return Secrets.sha256(caller)
        }
        return Secrets.sha256(path)
    }

    func handle(_ data: Data, peerPID: pid_t? = nil) async -> Data? {
        let response: AmberControl.Response
        if var request = try? GatewayJSON.decoder().decode(AmberControl.Request.self, from: data) {
            request.localPeerID = request.deviceId == "amber-cli" ? Self.peerID(peerPID) : nil
            let hasAttachments = request.action == .dialogueMessageWithAttachments || request.action == .dialogueFollowupWithAttachments
            if !hasAttachments && data.count > UnixSocketServer.maxMessageSize {
                response = .failure(413, "payload_too_large")
            } else {
                response = await handle(request)
            }
        } else {
            response = .failure(400, "无法识别的请求")
        }
        return try? GatewayJSON.encoder().encode(response)
    }

    func handle(_ request: AmberControl.Request) async -> AmberControl.Response {
        switch request.action {
        case .runtimeStatus:
            guard let workspace else { return .failure(503, "Runtime 尚未就绪") }
            await scheduler?.waitUntilLoaded()
            let provider = workspace.settings.selectedProvider
            let model = provider?.selectedModel?.modelID
            let magpie = provider.flatMap { $0.usesMagpie ? DesktopMagpieGatewayRouter.shared.cachedStatus(for: $0.id) : nil }
            var response = AmberControl.Response(status: 200)
            response.runtimeStatus = .init(
                provider: provider?.name, model: model?.isEmpty == false ? model : nil,
                magpie: magpie ?? "inactive", cloudSSE: String(describing: workspace.cloudSelf?.sseState ?? .stopped),
                activePlugins: workspace.plugins.plugins.filter {
                    $0.enabled && ($0.isBuiltIn || !$0.manifest.isV3 || workspace.plugins.runtimeHosts[$0.id]?.isLoaded == true)
                }.count,
                mcpServers: workspace.mcp.store.servers.count,
                enabledSchedules: scheduler?.enabledCount ?? 0, menuBarOnly: backgroundMode?.isMenuBarOnly ?? false)
            return response
        case .decide: return await decide(request)
        case .board:
            guard let board, let scheduler else { return .failure(503, "任务看板不可用") }
            await scheduler.waitUntilLoaded()
            return AmberControl.Response(status: 200, board: board())
        case .listSchedules, .createSchedule, .setScheduleEnabled, .runSchedule:
            guard let scheduler else { return .failure(503, "定时任务不可用") }
            await scheduler.waitUntilLoaded()
            return await schedules(request, scheduler)
        case .getSoul:
            guard let soulStore else { return .failure(503, "形象人设存储不可用") }
            return AmberControl.Response(status: 200, soul: soulStore.state)
        case .putSoul:
            guard let soulStore else { return .failure(503, "形象人设存储不可用") }
            guard let soulPut = request.soulPut else { return .failure(400, "缺少形象人设更新内容") }
            do {
                let updated = try soulStore.put(soulPut, emitLocalMutation: true)
                return AmberControl.Response(status: 200, soul: updated)
            } catch {
                return .failure(400, error.localizedDescription)
            }
        case .dialogueMessage, .dialogueFollowup, .dialogueStop, .dialogueReceipt, .dialogueEvents,
             .dialogueMessageWithAttachments, .dialogueFollowupWithAttachments:
            guard let dialogue else { return .failure(503, "本地对话执行器不可用") }
            return dialogue.handleControl(request)
        case .pendingApprovals:
            return pendingApprovalsResponse()
        case .resolveApproval:
            return await resolveApproval(request)
        }
    }

    private func schedules(_ request: AmberControl.Request, _ scheduler: DesktopScheduler) async -> AmberControl.Response {
        switch request.action {
        case .listSchedules:
            return AmberControl.Response(status: 200, schedules: scheduler.tasks.map { Self.summary($0, scheduler) })
        case .createSchedule:
            guard let draft = request.draft else { return .failure(400, "缺少任务内容") }
            guard let schedule = Self.schedule(draft) else { return .failure(400, "时间规则不完整") }
            // Remote creation never chooses an approval policy: nothing is auto-approved until edited on the Mac.
            let task = DesktopScheduledTask(name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
                prompt: draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines), schedule: schedule)
            if let error = await scheduler.save(task: task) { return .failure(400, error) }
            return AmberControl.Response(status: 200, schedule: scheduler.tasks.first { $0.id == task.id }.map { Self.summary($0, scheduler) })
        case .setScheduleEnabled:
            guard let id = request.scheduleId.flatMap(UUID.init(uuidString:)), let enabled = request.enabled,
                  var task = scheduler.tasks.first(where: { $0.id == id }) else { return .failure(404, "找不到这个定时任务") }
            if enabled && task.hasUnattendedAutoOrDelegatedApproval {
                return .failure(403, "已开启无人值守自动批准或代我审批的任务须在 Mac 定时任务页启用。")
            }
            task.enabled = enabled
            if let error = await scheduler.save(task: task) { return .failure(409, error) }
            return AmberControl.Response(status: 200, schedule: scheduler.tasks.first { $0.id == id }.map { Self.summary($0, scheduler) })
        case .runSchedule:
            guard let id = request.scheduleId.flatMap(UUID.init(uuidString:)), let task = scheduler.tasks.first(where: { $0.id == id }) else {
                return .failure(404, "找不到这个定时任务")
            }
            if task.hasUnattendedAutoOrDelegatedApproval {
                return .failure(403, "已开启无人值守自动批准或代我审批的任务须在 Mac 定时任务页手动运行。")
            }
            if let error = scheduler.runNow(id) { return .failure(409, error) }
            return AmberControl.Response(status: 200, schedule: scheduler.tasks.first { $0.id == id }.map { Self.summary($0, scheduler) })
        case .runtimeStatus, .decide, .board, .getSoul, .putSoul,
             .dialogueMessage, .dialogueFollowup, .dialogueStop, .dialogueReceipt, .dialogueEvents,
             .dialogueMessageWithAttachments, .dialogueFollowupWithAttachments,
             .pendingApprovals, .resolveApproval:
            return .failure(400, "无法识别的请求")
        }
    }

    static func summary(_ task: DesktopScheduledTask, _ scheduler: DesktopScheduler) -> AmberControl.ScheduleSummary {
        AmberControl.ScheduleSummary(id: task.id.uuidString, name: task.name, rule: DesktopScheduleText.rule(task),
            enabled: task.enabled, running: scheduler.running.contains(task.id), paused: scheduler.isPaused,
            nextRunAt: scheduler.isPaused ? nil : task.nextRunAt,
            lastStatus: task.lastRun?.status.rawValue, lastRunAt: task.lastRun?.finishedAt ?? task.lastRun?.startedAt,
            autoApprovesHighRisk: task.approval.autoApproveHighRisk)
    }

    static func schedule(_ draft: AmberControl.ScheduleDraft) -> DesktopSchedule? {
        let hour = draft.hour, minute = draft.minute ?? 0
        switch draft.rule {
        case .once: return draft.at.map { .once($0) }
        case .daily: return hour.map { .daily(hour: $0, minute: minute) }
        case .weekdays: return hour.map { .weekdays(hour: $0, minute: minute) }
        case .weekly:
            guard let hour, let days = draft.weekdays else { return nil }
            return .weekly(days: days, hour: hour, minute: minute)
        case .interval: return draft.intervalMinutes.map { .interval(minutes: $0, anchor: Date()) }
        }
    }

    private func proofFailure(_ request: AmberControl.Request, body: DesktopApprovalResolveRequest? = nil) -> (String, String)? {
        guard let id = request.deviceId, !id.isEmpty, let proof = request.approvalProof, proof.nativeApp else {
            return ("native_app_required", "请在已配对的原生 App 内批准。")
        }
        if let body, body.actorDeviceId != id || body.actorPlatform != proof.platform.rawValue {
            return ("approval_actor_mismatch", "审批设备与当前配对不一致。")
        }
        guard proof.foreground, body == nil || body?.trustedForeground == true else {
            return ("foreground_required", "请回到 App 前台批准。")
        }
        guard proof.biometric, body == nil || body?.biometricVerified == true else {
            return ("biometric_required", "请先通过生物识别验证。")
        }
        return nil
    }

    private func decide(_ request: AmberControl.Request) async -> AmberControl.Response {
        let audit = AuditLog(url: paths.audit)
        let decisionText = request.allow == true ? "allow" : "deny"
        guard let key = request.sessionKey, let call = request.toolCallId, let allow = request.allow,
              let conversation = reporter.conversation(forSessionKey: key),
              let run = tasks.records.first(where: { $0.conversationID == conversation && $0.status == .waiting })
        else {
            audit.record("amber-decision-result", [
                "task": request.sessionKey ?? "",
                "run": (request.sessionKey ?? "").replacingOccurrences(of: "amber:", with: ""),
                "toolCallId": request.toolCallId ?? "",
                "allow": String(request.allow == true),
                "decision": decisionText,
                "outcome": "stale",
                "device": request.deviceName ?? ""
            ])
            return .failure(409, "这次审批已经结束")
        }
        guard let approval = run.approval, approval.id == call else {
            audit.record("amber-decision-result", [
                "task": key,
                "run": run.id.uuidString.lowercased(),
                "tool": run.approval?.name ?? "",
                "toolCallId": call,
                "allow": String(allow),
                "decision": decisionText,
                "outcome": "stale",
                "device": request.deviceName ?? ""
            ])
            return .failure(409, "这次审批已经结束")
        }
        let meta = approval.metadata
        if allow && meta.requiresLocalApproval, let failure = proofFailure(request) {
            audit.record("amber-decision-result", [
                "task": key,
                "run": run.id.uuidString.lowercased(),
                "tool": approval.name,
                "toolCallId": call,
                "allow": "true",
                "decision": "allow",
                "riskLevel": meta.riskLevel.rawValue,
                "requiresLocalApproval": "true",
                "outcome": "rejected_high_risk",
                "device": request.deviceName ?? ""
            ])
            var response = AmberControl.Response.failure(
                403, failure.1,
                riskLevel: meta.riskLevel.rawValue,
                targetDevice: meta.targetDevice,
                targetSummary: meta.targetSummary,
                diffPreview: meta.diffPreview,
                requiresLocalApproval: true
            )
            response.code = failure.0
            return response
        }
        let applied = await tasks.resolveRemoteDecision(runID: run.id, toolID: call, allow: allow,
                                                        verifiedGatewayApp: proofFailure(request) == nil,
                                                        actorDeviceID: request.deviceId)
        guard applied == .applied else {
            if applied == .storageFailed { return .failure(500, "无法保存审批决定，请重试") }
            audit.record("amber-decision-result", [
                "task": key,
                "run": run.id.uuidString.lowercased(),
                "tool": approval.name,
                "toolCallId": call,
                "allow": String(allow),
                "decision": decisionText,
                "outcome": "stale",
                "device": request.deviceName ?? ""
            ])
            return .failure(409, "这次审批已经结束")
        }
        rememberResolvedApproval(unifiedApprovalId(runID: run.id, toolCallId: call))
        audit.record("amber-decision-result", [
            "task": key,
            "run": run.id.uuidString.lowercased(),
            "tool": approval.name,
            "toolCallId": call,
            "allow": String(allow),
            "decision": decisionText,
            "outcome": allow ? "approved" : "denied",
            "device": request.deviceName ?? ""
        ])
        return AmberControl.Response(status: 200)
    }

    private func unifiedApprovalId(runID: UUID, toolCallId: String) -> String {
        "mac_\(runID.uuidString.lowercased())_\(toolCallId)"
    }

    private func rememberResolvedApproval(_ id: String) {
        guard !resolvedApprovalIds.contains(id) else { return }
        resolvedApprovalIds.append(id)
        if resolvedApprovalIds.count > 256 { resolvedApprovalIds.removeFirst() }
    }

    private func pendingApprovalsResponse() -> AmberControl.Response {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        var items: [DesktopPendingApprovalItem] = []
        for run in tasks.records where run.status == .waiting {
            guard let approval = run.approval else { continue }
            let question = approval.question
            let meta = approval.metadata
            let sessionKey = "amber:\(run.id.uuidString.lowercased())"
            items.append(
                DesktopPendingApprovalItem(
                    id: unifiedApprovalId(runID: run.id, toolCallId: approval.id),
                    kind: question == nil ? "tool_approval" : "ask_user",
                    sessionId: sessionKey,
                    workItemId: workspace?.dialogueWorkItemByConversation[run.conversationID],
                    toolCallId: approval.id,
                    toolName: approval.name,
                    detail: question?.question ?? meta.targetSummary ?? approval.arguments,
                    highRisk: meta.riskLevel == .l3 || meta.requiresLocalApproval,
                    riskLevel: meta.riskLevel.rawValue,
                    requiresLocalApproval: meta.requiresLocalApproval,
                    sourceDeviceId: nil,
                    sourcePlatform: "macos",
                    question: question?.question,
                    options: question?.options,
                    createdAtMs: Int64(run.createdAt.timeIntervalSince1970 * 1_000),
                    expiresAtMs: nil
                )
            )
        }
        let payload = DesktopPendingApprovalsResponse(items: items, serverTimeMs: nowMs)
        guard let data = try? JSONEncoder().encode(payload),
              let raw = String(data: data, encoding: .utf8) else {
            return .failure(500, "encode_failed")
        }
        return AmberControl.Response(status: 200, rawJSON: raw)
    }

    private func resolveApproval(_ request: AmberControl.Request) async -> AmberControl.Response {
        guard let approvalId = request.approvalId?.trimmingCharacters(in: .whitespacesAndNewlines), !approvalId.isEmpty else {
            return .failure(400, "invalid_approval_id")
        }
        guard let rawBody = request.rawBody,
              let bodyData = rawBody.data(using: .utf8),
              let req = try? JSONDecoder().decode(DesktopApprovalResolveRequest.self, from: bodyData) else {
            return .failure(400, "invalid_resolve_request")
        }
        let decision = req.decision.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["approve", "deny", "answer"].contains(decision) else {
            return .failure(400, "invalid_decision")
        }

        let matches = tasks.records.filter { rec in
            guard rec.status == .waiting, let app = rec.approval else { return false }
            return unifiedApprovalId(runID: rec.id, toolCallId: app.id) == approvalId || app.id == approvalId
        }
        guard matches.count <= 1 else { return .failure(409, "ambiguous_approval_id") }
        guard let run = matches.first, let approval = run.approval else {
            if resolvedApprovalIds.contains(approvalId) {
                let res = DesktopApprovalResolveResponse(resolved: true, id: approvalId, status: "already_resolved")
                if let data = try? JSONEncoder().encode(res), let raw = String(data: data, encoding: .utf8) {
                    return AmberControl.Response(status: 200, rawJSON: raw)
                }
            }
            return .failure(404, "approval_not_found")
        }

        if approval.name == DesktopMacUITools.act,
           approvalId != unifiedApprovalId(runID: run.id, toolCallId: approval.id) {
            return .failure(409, "stale_approval_id")
        }
        let askUser = approval.question != nil
        if askUser && decision == "approve" { return .failure(400, "ask_user_requires_answer_or_deny") }
        if !askUser && decision == "answer" { return .failure(400, "tool_approval_requires_approve_or_deny") }
        let answer = req.answer.map { String(DesktopHistoryRedaction.redact($0).trimmingCharacters(in: .whitespacesAndNewlines).prefix(4_000)) }
        if decision == "answer" && answer?.isEmpty != false { return .failure(400, "empty_answer") }
        let allow = decision != "deny"
        let meta = approval.metadata
        if let claimedActor = req.actorDeviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !claimedActor.isEmpty,
           let authenticatedDevice = request.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !authenticatedDevice.isEmpty,
           claimedActor.caseInsensitiveCompare(authenticatedDevice) != .orderedSame {
            var response = AmberControl.Response.failure(
                403, "审批操作设备与当前已认证设备不一致。",
                riskLevel: meta.requiresLocalApproval ? meta.riskLevel.rawValue : nil,
                targetDevice: meta.requiresLocalApproval ? meta.targetDevice : nil,
                targetSummary: meta.requiresLocalApproval ? meta.targetSummary : nil,
                diffPreview: meta.requiresLocalApproval ? meta.diffPreview : nil,
                requiresLocalApproval: meta.requiresLocalApproval ? true : nil
            )
            response.code = "approval_actor_mismatch"
            return response
        }
        if allow && meta.requiresLocalApproval, let failure = proofFailure(request, body: req) {
            var response = AmberControl.Response.failure(
                403, failure.1,
                riskLevel: meta.riskLevel.rawValue,
                targetDevice: meta.targetDevice,
                targetSummary: meta.targetSummary,
                diffPreview: meta.diffPreview,
                requiresLocalApproval: true
            )
            response.code = failure.0
            return response
        }
        let canonicalId = unifiedApprovalId(runID: run.id, toolCallId: approval.id)
        let result = await tasks.resolveRemoteDecision(runID: run.id, toolID: approval.id, allow: allow,
                                                       answer: decision == "answer" ? answer : nil,
                                                       verifiedGatewayApp: proofFailure(request, body: req) == nil,
                                                       actorDeviceID: request.deviceId)
        let statusText: String
        switch result {
        case .applied:
            statusText = decision == "answer" ? "answered" : (allow ? "approved" : "denied")
            rememberResolvedApproval(approvalId)
            rememberResolvedApproval(canonicalId)
        case .stale where resolvedApprovalIds.contains(canonicalId): statusText = "already_resolved"
        case .stale: return .failure(404, "approval_not_found")
        case .busy: return .failure(409, "approval_in_progress")
        case .storageFailed: return .failure(500, "approval_persist_failed")
        }
        let res = DesktopApprovalResolveResponse(resolved: true, id: approvalId, status: statusText)
        guard let data = try? JSONEncoder().encode(res),
              let raw = String(data: data, encoding: .utf8) else {
            return .failure(500, "encode_failed")
        }
        return AmberControl.Response(status: 200, rawJSON: raw)
    }
}

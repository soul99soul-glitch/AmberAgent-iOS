import Foundation
import OSLog
@preconcurrency import GatewayCore
@preconcurrency import SessionWatch

/// Transport seam for Phase 2 §3.2 Mac -> Cloud reporting endpoints so unit tests can mock cloud replies.
protocol DesktopCloudMacReportingTransport: Sendable {
    func reportProgress(_ progress: DesktopTaskProgress, route: DesktopTaskRoute) async throws
    func fetchDecision(id: String) async throws -> DesktopSSEApprovalResolvedPayload
    func reportDeviceApproval(_ request: DesktopMacApprovalReportRequest) async throws -> DesktopMacApprovalReportResponse
    func resolveApproval(id: String, request: DesktopApprovalResolveRequest, trustedForeground: Bool, biometricVerified: Bool) async throws -> DesktopApprovalResolveResponse
    func putDeviceTasksSnapshot(_ request: DesktopMacTasksSnapshotRequest) async throws -> DesktopMacTasksSnapshotResponse
    func postExternalSessions(_ request: DesktopMacExternalSessionsRequest) async throws -> DesktopMacExternalSessionsResponse
}

extension DesktopCloudClient: DesktopCloudMacReportingTransport {}

/// Bridges Amber approvals and task board state into the cloud control plane.
///
/// - Approvals: reports unattended Mac approvals to `POST /v2/devices/self/approvals`, mirrors
///   local Mac decisions to `POST /v2/approvals/{id}/resolve`, and applies cloud SSE
///   `approval.resolved` back to `DesktopAgentTasks` (including D6 remote biometric L3 approvals).
/// - Tasks snapshot: pushes `PUT /v2/devices/self/tasks-snapshot` (<= 128 KiB, `executionHost: "mac"`).
/// - All endpoints degrade silently on HTTP 404.
@MainActor final class DesktopCloudMacBridge {
    private static let progressLog = Logger(subsystem: "app.amber.macos", category: "TaskProgress")
    static let maxTasksSnapshotBytes = 128 * 1024

    private weak var tasks: DesktopAgentTasks?
    private weak var scheduler: DesktopScheduler?
    private var boardProvider: (@MainActor () -> [AmberControl.BoardItem])?
    private var transportProvider: (@MainActor () -> (any DesktopCloudMacReportingTransport)?)?
    private var availabilityProvider: (@MainActor () -> DesktopCloudPhase2FeatureAvailability)?
    private var availabilityUpdater: (@MainActor ((inout DesktopCloudPhase2FeatureAvailability) -> Void) -> Void)?
    private let verifyPeer: (@MainActor (String) async -> Bool)?
    private var deviceIdProvider: (@MainActor () -> String?)?

    private struct Report {
        let request: DesktopMacApprovalReportRequest
        let deviceId: String?
        var uploaded = false
        var resolution: DesktopApprovalResolveRequest?
    }

    private struct ProgressState {
        var snapshot: DesktopTaskProgress
        let origin: String?
        let deviceId: String?
        var sending: Task<Void, Never>?
    }

    private var progress: [DesktopTaskRoute: ProgressState] = [:]
    private var approvalReports: [String: Report] = [:]
    private var sendingApprovals: Set<String> = []
    private var reconciling = false
    private let sleepAssertion = IdleSleepAssertion()
    private var snapshotDebounceTask: Task<Void, Never>?
    private var clearedLegacySessions = false

    init(
        tasks: DesktopAgentTasks? = nil,
        scheduler: DesktopScheduler? = nil,
        boardProvider: (@MainActor () -> [AmberControl.BoardItem])? = nil,
        transportProvider: (@MainActor () -> (any DesktopCloudMacReportingTransport)?)? = nil,
        availabilityProvider: (@MainActor () -> DesktopCloudPhase2FeatureAvailability)? = nil,
        availabilityUpdater: (@MainActor ((inout DesktopCloudPhase2FeatureAvailability) -> Void) -> Void)? = nil,
        deviceIdProvider: (@MainActor () -> String?)? = nil,
        verifyPeer: (@MainActor (String) async -> Bool)? = nil
    ) {
        self.tasks = tasks
        self.scheduler = scheduler
        self.boardProvider = boardProvider
        self.transportProvider = transportProvider
        self.availabilityProvider = availabilityProvider
        self.availabilityUpdater = availabilityUpdater
        self.deviceIdProvider = deviceIdProvider
        self.verifyPeer = verifyPeer
    }

    func stopBoardReporting() {
        snapshotDebounceTask?.cancel()
        snapshotDebounceTask = nil
        clearedLegacySessions = false
        sleepAssertion.set(false)
    }

    // MARK: - 1. Approvals Reporting & D6 Remote Resolution

    static func canonicalApprovalId(runID: UUID, toolCallId: String) -> String {
        "mac_\(runID.uuidString.lowercased())_\(toolCallId)"
    }

    func start(_ route: DesktopTaskRoute, origin: String?, workItemId: String? = nil) {
        guard progress[route] == nil else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let snapshot = DesktopTaskProgress(phase: "running", workItemId: workItemId, startedAtMs: now, updatedAtMs: now)
        progress[route] = ProgressState(snapshot: snapshot, origin: origin, deviceId: deviceIdProvider?())
        sendProgress(route, snapshot)
    }

    func bindWorkItem(_ id: String, callId: String) {
        let route = DesktopTaskRoute.call(callId)
        guard var snapshot = progress[route]?.snapshot, snapshot.workItemId == nil else { return }
        snapshot.workItemId = id
        sendProgress(route, snapshot)
    }

    func reportExecution(_ run: DesktopAgentTask) {
        guard let route = run.route, var snapshot = progress[route]?.snapshot, snapshot.finishedAtMs == nil else { return }
        snapshot.steps = Array(DesktopTaskStep.project(run).suffix(64))
        snapshot.approvalId = run.approval.map { Self.canonicalApprovalId(runID: run.id, toolCallId: $0.id) }
        snapshot.phase = snapshot.approvalId == nil ? "running" : "waiting_approval"
        if snapshot != progress[route]?.snapshot { sendProgress(route, snapshot) }
    }

    func finish(_ route: DesktopTaskRoute, phase: String) {
        guard var snapshot = progress[route]?.snapshot, snapshot.finishedAtMs == nil else { return }
        snapshot.phase = phase
        snapshot.approvalId = nil
        snapshot.finishedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        for i in snapshot.steps.indices where ["pending", "running", "waiting_approval"].contains(snapshot.steps[i].status) {
            if phase == "completed", snapshot.steps[i].status == "running" {
                snapshot.steps[i].status = "done"
            } else {
                snapshot.steps[i].status = phase == "failed" ? "failed" : "skipped"
            }
        }
        sendProgress(route, snapshot)
    }

    private func sendProgress(_ route: DesktopTaskRoute, _ value: DesktopTaskProgress) {
        guard let state = progress[route], state.deviceId == deviceIdProvider?() else { return }
        var next = value
        next.updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        next.revision += 1
        progress[route]?.snapshot = next
        // Order requests per task, never across independent runs. The executor does not wait on HTTP.
        progress[route]?.sending = Task { @MainActor [weak self, previous = state.sending, device = state.deviceId] in
            await previous?.value
            guard let self, device == self.deviceIdProvider?() else { return }
            do {
                guard let transport = self.transportProvider?() else { throw DesktopCloudError.unreachable }
                try await transport.reportProgress(next, route: route)
            } catch {
                // The next snapshot or heartbeat supersedes a miss. Keep payloads and server text private.
                let reason: String
                switch error {
                case DesktopCloudError.unreachable: reason = "unreachable"
                case DesktopCloudError.unauthorized: reason = "unauthorized"
                case DesktopCloudError.notFound, DesktopCloudError.taskNotFound: reason = "not found"
                case DesktopCloudError.server: reason = "server error"
                default: reason = String(describing: type(of: error))
                }
                Self.progressLog.error("Progress POST failed, revision \(next.revision), phase \(next.phase, privacy: .public), error \(reason, privacy: .public)")
            }
            if next.finishedAtMs != nil, self.progress[route]?.deviceId == device { self.progress[route] = nil }
        }
    }

    func handleUnattendedApprovalChange(conversationID: UUID, approval: DesktopToolApproval?) {
        if let approval, let run = tasks?.records.first(where: {
            $0.conversationID == conversationID && $0.status == .waiting && $0.approval == approval
        }) { reportApproval(run) }
        scheduleTasksSnapshotPush()
    }

    func reportApproval(_ run: DesktopAgentTask) {
        guard let approval = run.approval, run.status == .waiting else { return }
        let id = Self.canonicalApprovalId(runID: run.id, toolCallId: approval.id)
        guard approvalReports[id] == nil else { return }
        let context = run.route.flatMap { progress[$0] }
        if run.route != nil && (context == nil || context?.deviceId != deviceIdProvider?()) { return }
        let question = approval.question
        let meta = approval.metadata
        var request = DesktopMacApprovalReportRequest(
            id: id, runId: run.id.uuidString.lowercased(), originConversationId: context?.origin,
            kind: question == nil ? "tool_approval" : "ask_user",
            conversationId: context?.origin ?? (run.route == nil ? run.conversationID.uuidString.lowercased() : nil),
            workItemId: context?.snapshot.workItemId, toolCallId: approval.id, toolName: approval.name,
            detail: question?.question ?? approval.hostSummary ?? DesktopGatewayReporter.excerpt(approval.arguments) ?? meta.targetSummary ?? approval.name,
            riskLevel: meta.riskLevel.rawValue, highRisk: meta.riskLevel == .l3 || meta.requiresLocalApproval,
            requiresLocalApproval: meta.requiresLocalApproval, targetSummary: meta.targetSummary,
            diffPreview: meta.diffPreview, question: question?.question, options: question?.options)
        switch run.route {
        case .call(let call): request.callId = call
        case .roundtrip(let rt): request.roundtripId = rt
        case nil: break
        }
        approvalReports[id] = Report(request: request, deviceId: deviceIdProvider?())
        Task { [weak self] in await self?.flushApproval(id) }
        scheduleTasksSnapshotPush()
    }

    func handleUnattendedApprovalDecision(runID: UUID, toolCallId: String, allow: Bool, answer: String?) {
        let id = Self.canonicalApprovalId(runID: runID, toolCallId: toolCallId)
        guard approvalReports[id] != nil else { return }
        approvalReports[id]?.resolution = .init(decision: allow ? (answer == nil ? "approve" : "answer") : "deny",
            answer: allow ? answer : nil, actorDeviceId: deviceIdProvider?(), actorPlatform: "macos")
        Task { [weak self] in await self?.flushApproval(id) }
        scheduleTasksSnapshotPush()
    }

    @discardableResult
    func uploadApproval(_ request: DesktopMacApprovalReportRequest) async -> Bool {
        guard let transport = transportProvider?(), availabilityProvider?().macApprovalsSupported ?? true else { return false }
        do {
            let response = try await transport.reportDeviceApproval(request)
            return response.id == request.id
        } catch DesktopCloudError.taskNotFound {
            approvalReports[request.id] = nil
        } catch DesktopCloudError.notFound {
            availabilityUpdater? { $0.macApprovalsSupported = false }
        } catch {}
        return false
    }

    private func flushApproval(_ id: String) async {
        guard let report = approvalReports[id], report.deviceId == deviceIdProvider?(),
              sendingApprovals.insert(id).inserted else { return }
        defer { sendingApprovals.remove(id) }
        if !report.uploaded {
            guard await uploadApproval(report.request) else { return }
            approvalReports[id]?.uploaded = true
        }
        guard let decision = approvalReports[id]?.resolution, report.deviceId == deviceIdProvider?(),
              let transport = transportProvider?() else { return }
        do {
            let result = try await transport.resolveApproval(id: id, request: decision, trustedForeground: false, biometricVerified: false)
            if result.resolved && result.id == id {
                approvalReports[id] = nil
                // Cloud ignores running snapshots while its copy of the approval is still pending.
                let route = report.request.callId.map(DesktopTaskRoute.call) ?? report.request.roundtripId.map(DesktopTaskRoute.roundtrip)
                if let route, let current = progress[route]?.snapshot, current.phase == "running" { sendProgress(route, current) }
            }
        } catch DesktopCloudError.conflict { approvalReports[id] = nil }
        catch { /* keep the local decision for the next reconcile */ }
    }

    func waitingRun(for id: String) -> DesktopAgentTask? {
        tasks?.records.first { run in
            guard run.status == .waiting, let call = run.approval else { return false }
            return Self.canonicalApprovalId(runID: run.id, toolCallId: call.id) == id
        }
    }

    func decideLocally(id: String, toolID: String, allow: Bool, answer: String?) async -> Bool {
        guard let run = waitingRun(for: id) else { return false }
        return await tasks?.decide(runID: run.id, toolID: toolID, allow: allow, answer: answer)?.value == true
    }

    func reconcile(at date: Date = Date()) async {
        guard !reconciling, let transport = transportProvider?() else { return }
        reconciling = true
        defer { reconciling = false }
        let device = deviceIdProvider?()
        let now = Int64(date.timeIntervalSince1970 * 1000)
        for (route, state) in progress {
            if state.deviceId != device { progress[route] = nil }
            else if state.snapshot.finishedAtMs == nil && now - state.snapshot.updatedAtMs >= 60_000 {
                sendProgress(route, state.snapshot)
            }
        }
        for (id, report) in approvalReports {
            guard device == deviceIdProvider?() else { return }
            guard device == report.deviceId, report.resolution != nil || waitingRun(for: id) != nil else {
                approvalReports[id] = nil
                continue
            }
            await flushApproval(id)
            guard approvalReports[id]?.uploaded == true, waitingRun(for: id) != nil,
                  let decision = try? await transport.fetchDecision(id: id),
                  decision.id == id, device == deviceIdProvider?(), decision.status != "pending" else { continue }
            _ = await consumeResolution(decision, fromPoll: true)
        }
    }

    /// Applies cloud SSE `approval.resolved` to a waiting Mac run.
    /// H-03: Status-only sync echoes, Mac self-echoes (`actorDeviceId == selfDeviceId`), and legacy
    /// high-risk (L3) events missing source proof only refresh UI state and NEVER resume waiting L3 runs.
    @discardableResult
    func applyCloudApprovalResolution(_ payload: DesktopSSEApprovalResolvedPayload) async -> Bool {
        await consumeResolution(payload) == .applied
    }

    func consumeResolution(_ payload: DesktopSSEApprovalResolvedPayload, fromPoll: Bool = false) async -> DesktopApprovalDecisionResult {
        let normalizedStatus = payload.status.lowercased()
        // Cloud closes expired or cancelled requests without a remote actor. Only a polled
        // terminal denial can release the waiter. Status sync SSE never resumes execution.
        let closedByCloud = fromPoll && (normalizedStatus == "expired" || normalizedStatus == "cancelled")
        guard !payload.isStatusOnlySync || closedByCloud else {
            scheduleTasksSnapshotPush()
            return .stale
        }
        guard let tasks else { return .stale }
        guard let run = waitingRun(for: payload.id), let approval = run.approval,
              payload.toolCallId == nil || payload.toolCallId == approval.id else { return .stale }
        if let report = approvalReports[payload.id], report.deviceId != deviceIdProvider?() { return .stale }
        let allow: Bool
        switch normalizedStatus {
        case "approved", "answered": allow = true
        case "denied", "expired", "rejected", "cancelled": allow = false
        default: return .stale
        }
        let rawActor = payload.actorDeviceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let actorId = (rawActor?.isEmpty == false) ? rawActor : nil
        let rawSelf = deviceIdProvider?()?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selfId = (rawSelf?.isEmpty == false) ? rawSelf : nil
        if let owner = payload.ownerDeviceId, owner != selfId { return .stale }
        if let id = payload.runId, UUID(uuidString: id) != run.id { return .stale }
        let isSelfEcho: Bool = {
            guard let actorId, let selfId else { return false }
            return actorId.caseInsensitiveCompare(selfId) == .orderedSame
        }()
        let isHighRiskL3 = approval.metadata.riskLevel == .l3
        if approval.name == DesktopMacUITools.act {
            guard let selfId, approvalReports[payload.id]?.uploaded == true,
                  payload.toolCallId == approval.id, payload.runId.flatMap(UUID.init(uuidString:)) == run.id,
                  payload.ownerDeviceId == selfId else { return .stale }
            // An authenticated poll can close an expired waiter, never grant it.
            if closedByCloud {
                guard !allow, !Task.isCancelled else { return .stale }
            } else {
                guard !payload.isStatusOnlySync, !isSelfEcho, let actorId,
                      ["approved", "denied", "rejected"].contains(normalizedStatus),
                      !allow || !isHighRiskL3 || (payload.trustedForeground == true && payload.biometricVerified == true),
                      await verifyPeer?(actorId) == true, !Task.isCancelled, selfId == deviceIdProvider?(),
                      (payload.expiresAtMs ?? Int64.max) > Int64(Date().timeIntervalSince1970 * 1000),
                      waitingRun(for: payload.id)?.approval == approval else { return .stale }
            }
        }
        let verifiedIndependentRemote: Bool
        if allow {
            if isSelfEcho {
                // Mac's own decision echo must never resume a locally waiting approval.
                scheduleTasksSnapshotPush()
                return .stale
            }
            if let actorId, let selfId, actorId.caseInsensitiveCompare(selfId) != .orderedSame {
                verifiedIndependentRemote = true
            } else {
                verifiedIndependentRemote = false
            }
            if isHighRiskL3 && (!verifiedIndependentRemote || payload.trustedForeground == false || payload.biometricVerified == false) {
                // Legacy high-risk event without verifiable independent remote actor proof: status refresh only.
                scheduleTasksSnapshotPush()
                return .stale
            }
        } else {
            if isSelfEcho {
                scheduleTasksSnapshotPush()
                return .stale
            }
            verifiedIndependentRemote = false
        }
        let outcome = await tasks.resolveRemoteDecision(
            runID: run.id,
            toolID: approval.id,
            allow: allow,
            answer: normalizedStatus == "answered" ? payload.answer : nil,
            fromCloud: true,
            verifiedIndependentRemoteActor: verifiedIndependentRemote,
            actorDeviceID: actorId
        )
        if outcome == .applied { approvalReports.removeValue(forKey: payload.id) }
        scheduleTasksSnapshotPush()
        return outcome
    }

    // MARK: - 2. Tasks & Board Snapshot Reporting (`PUT /v2/devices/self/tasks-snapshot`)

    func scheduleTasksSnapshotPush(delaySeconds: TimeInterval = 0.6) {
        snapshotDebounceTask?.cancel()
        snapshotDebounceTask = Task { @MainActor [weak self] in
            if delaySeconds > 0 {
                try? await Task.sleep(for: .seconds(delaySeconds))
            }
            guard !Task.isCancelled else { return }
            await self?.pushTasksSnapshotNow()
        }
    }

    @discardableResult
    func pushTasksSnapshotNow() async -> Bool {
        guard let transport = transportProvider?(),
              availabilityProvider?().tasksSnapshotSupported ?? true else { return false }
        let request = buildTasksSnapshotRequest()
        updateSleepAssertion(runs: request.runs)
        do {
            let response = try await transport.putDeviceTasksSnapshot(request)
            if response.accepted, !Task.isCancelled {
                await clearLegacySessionsIfNeeded(using: transport)
            }
            return true
        } catch DesktopCloudError.notFound {
            availabilityUpdater? { $0.tasksSnapshotSupported = false }
            return false
        } catch {
            return false
        }
    }

    func buildTasksSnapshotRequest(nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) -> DesktopMacTasksSnapshotRequest {
        let schedules: [DesktopMacScheduleSnapshotItem]
        if let scheduler {
            schedules = scheduler.tasks.map { task in
                let summary = DesktopGatewayControl.summary(task, scheduler)
                return DesktopMacScheduleSnapshotItem(
                    id: summary.id,
                    name: summary.name,
                    rule: summary.rule,
                    enabled: summary.enabled,
                    running: summary.running,
                    paused: summary.paused,
                    nextRunAt: summary.nextRunAt?.timeIntervalSince1970,
                    lastStatus: summary.lastStatus,
                    lastRunAt: summary.lastRunAt?.timeIntervalSince1970,
                    autoApprovesHighRisk: summary.autoApprovesHighRisk,
                    hasUiTemplate: task.uiTemplate != nil,
                    uiTemplateRevision: task.uiTemplateRevision,
                    uiTemplateDisabled: task.uiTemplateDisabled,
                    executionHost: "mac"
                )
            }
        } else {
            schedules = []
        }

        let boardItems: [AmberControl.BoardItem] = boardProvider?() ?? []
        let rawRuns = boardItems.filter { $0.kind != .agentSession }.map { item in
            DesktopMacRunSnapshotItem(
                id: item.id,
                kind: item.kind.rawValue,
                column: item.column.rawValue,
                title: item.title,
                detail: item.detail,
                updatedAt: item.updatedAt.timeIntervalSince1970,
                scheduleId: item.scheduleId,
                conversationId: item.conversationId,
                nextRunAt: item.nextRunAt?.timeIntervalSince1970,
                waitingForReply: item.waitingForReply,
                failed: item.failed,
                executionHost: "mac"
            )
        }

        var boundedSchedules = schedules
        var boundedRuns = rawRuns
        let encoder = JSONEncoder()
        var candidate = DesktopMacTasksSnapshotRequest(schedules: boundedSchedules, runs: boundedRuns, sampledAtMs: nowMs)
        while let data = try? encoder.encode(candidate), data.count > Self.maxTasksSnapshotBytes {
            if boundedRuns.count > 1 {
                boundedRuns.removeLast()
            } else if boundedSchedules.count > 1 {
                boundedSchedules.removeLast()
            } else {
                break
            }
            candidate = DesktopMacTasksSnapshotRequest(schedules: boundedSchedules, runs: boundedRuns, sampledAtMs: nowMs)
        }
        return candidate
    }

    private func updateSleepAssertion(runs: [DesktopMacRunSnapshotItem]) {
        let hasActive = runs.contains { $0.column == AmberControl.BoardItem.Column.running.rawValue }
        sleepAssertion.set(hasActive)
    }

    // The server replaces only this device's list. Clear stale rows once per connection,
    // retrying a transient failure on the next snapshot, never on hook events.
    private func clearLegacySessionsIfNeeded(using transport: any DesktopCloudMacReportingTransport) async {
        guard !clearedLegacySessions, availabilityProvider?().externalSessionsSupported ?? true else { return }
        do {
            let result = try await transport.postExternalSessions(.init(sessions: []))
            if !Task.isCancelled { clearedLegacySessions = result.accepted }
        } catch DesktopCloudError.notFound {
            if !Task.isCancelled { availabilityUpdater? { $0.externalSessionsSupported = false } }
        } catch {
            // A failed cleanup does not invalidate the Amber tasks snapshot.
        }
    }

    // MARK: - 4. `mac_schedule_control` Device Tool Execution

    func executeScheduleControl(args: [String: AnySendableValue]) async -> (ok: Bool, result: [String: Any]) {
        guard let scheduler else {
            return (false, ["reason": "scheduler_unavailable", "message": "定时任务服务暂不可用"])
        }
        await scheduler.waitUntilLoaded()
        let action = args["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        switch action {
        case "create":
            guard let draftObj = args["draft"]?.objectValue,
                  let draftData = try? JSONSerialization.data(withJSONObject: draftObj.mapValues(\.jsonAny)),
                  let draft = try? JSONDecoder().decode(AmberControl.ScheduleDraft.self, from: draftData),
                  let schedule = DesktopGatewayControl.schedule(draft) else {
                return (false, ["reason": "invalid_args", "message": "定时任务参数不完整"])
            }
            let task = DesktopScheduledTask(
                name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
                prompt: draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines),
                schedule: schedule
            )
            if let error = await scheduler.save(task: task) {
                return (false, ["reason": "save_failed", "message": error])
            }
            scheduleTasksSnapshotPush(delaySeconds: 0.1)
            return (true, ["action": "create", "scheduleId": task.id.uuidString, "name": task.name, "enabled": task.enabled])

        case "set_enabled":
            guard let idStr = args["scheduleId"]?.stringValue,
                  let id = UUID(uuidString: idStr),
                  let enabled = args["enabled"]?.boolValue,
                  var task = scheduler.tasks.first(where: { $0.id == id }) else {
                return (false, ["reason": "not_found", "message": "找不到对应的定时任务"])
            }
            if enabled && task.hasUnattendedAutoOrDelegatedApproval {
                return (false, ["reason": "requires_user_action", "message": "已开启无人值守自动批准或代我审批的任务须在 Mac 定时任务页启用。"])
            }
            task.enabled = enabled
            if let error = await scheduler.save(task: task) {
                return (false, ["reason": "save_failed", "message": error])
            }
            scheduleTasksSnapshotPush(delaySeconds: 0.1)
            return (true, ["action": "set_enabled", "scheduleId": id.uuidString, "enabled": enabled])

        case "run":
            guard let idStr = args["scheduleId"]?.stringValue,
                  let id = UUID(uuidString: idStr),
                  let task = scheduler.tasks.first(where: { $0.id == id }) else {
                return (false, ["reason": "not_found", "message": "找不到对应的定时任务"])
            }
            if task.hasUnattendedAutoOrDelegatedApproval {
                return (false, ["reason": "requires_user_action", "message": "已开启无人值守自动批准或代我审批的任务须在 Mac 定时任务页手动运行。"])
            }
            if let error = scheduler.runNow(id) {
                return (false, ["reason": "run_failed", "message": error])
            }
            scheduleTasksSnapshotPush(delaySeconds: 0.1)
            return (true, ["action": "run", "scheduleId": id.uuidString, "started": true])

        default:
            return (false, ["reason": "invalid_action", "message": "不支持的定时任务操作"])
        }
    }
}

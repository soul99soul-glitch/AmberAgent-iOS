import Foundation
@preconcurrency import GatewayCore
@preconcurrency import GatewayTransport
@preconcurrency import SessionWatch

/// Transport seam for Phase 2 §3.2 Mac -> Cloud reporting endpoints so unit tests can mock cloud replies.
protocol DesktopCloudMacReportingTransport: Sendable {
    func reportDeviceApproval(_ request: DesktopMacApprovalReportRequest) async throws -> DesktopMacApprovalReportResponse
    func resolveApproval(id: String, request: DesktopApprovalResolveRequest, trustedForeground: Bool, biometricVerified: Bool) async throws -> DesktopApprovalResolveResponse
    func putDeviceTasksSnapshot(_ request: DesktopMacTasksSnapshotRequest) async throws -> DesktopMacTasksSnapshotResponse
    func postExternalSessions(_ request: DesktopMacExternalSessionsRequest) async throws -> DesktopMacExternalSessionsResponse
}

extension DesktopCloudClient: DesktopCloudMacReportingTransport {}

/// Bridges Mac-local approvals, scheduled tasks/board state, and Claude Code/Codex Hooks
/// into the unified cloud control plane (§3.2).
///
/// - Approvals: reports unattended Mac approvals to `POST /v2/devices/self/approvals`, mirrors
///   local Mac decisions to `POST /v2/approvals/{id}/resolve`, and applies cloud SSE
///   `approval.resolved` back to `DesktopAgentTasks` (including D6 remote biometric L3 approvals).
/// - Tasks snapshot: pushes `PUT /v2/devices/self/tasks-snapshot` (<= 128 KiB, `executionHost: "mac"`).
/// - Hooks: ingests local `amber-gateway hook claude|codex` events over Unix socket (when legacy
///   47821 daemon is off) or mirrors `registry.json` (when legacy daemon is on), uploading
///   `POST /v2/devices/self/external-sessions` (<= 64 KiB).
/// - All endpoints degrade silently on HTTP 404.
@MainActor final class DesktopCloudMacBridge {
    static let maxTasksSnapshotBytes = 128 * 1024
    static let maxExternalSessionsBytes = 64 * 1024

    private weak var tasks: DesktopAgentTasks?
    private weak var scheduler: DesktopScheduler?
    private let paths: GatewayPaths
    private var boardProvider: (@MainActor () -> [AmberControl.BoardItem])?
    private var transportProvider: (@MainActor () -> (any DesktopCloudMacReportingTransport)?)?
    private var availabilityProvider: (@MainActor () -> DesktopCloudPhase2FeatureAvailability)?
    private var availabilityUpdater: (@MainActor ((inout DesktopCloudPhase2FeatureAvailability) -> Void) -> Void)?
    private var deviceIdProvider: (@MainActor () -> String?)?

    private var approvalReports: [String: Task<Void, Never>] = [:]
    private var localHookServer: UnixSocketServer?
    private let hookQueue = DispatchQueue(label: "app.amber.macos.cloudHooks")
    private var localRegistry = Registry()
    private let sleepAssertion = IdleSleepAssertion()
    private var snapshotDebounceTask: Task<Void, Never>?
    private var externalSessionsTask: Task<Void, Never>?

    init(
        paths: GatewayPaths = .resolve(),
        tasks: DesktopAgentTasks? = nil,
        scheduler: DesktopScheduler? = nil,
        boardProvider: (@MainActor () -> [AmberControl.BoardItem])? = nil,
        transportProvider: (@MainActor () -> (any DesktopCloudMacReportingTransport)?)? = nil,
        availabilityProvider: (@MainActor () -> DesktopCloudPhase2FeatureAvailability)? = nil,
        availabilityUpdater: (@MainActor ((inout DesktopCloudPhase2FeatureAvailability) -> Void) -> Void)? = nil,
        deviceIdProvider: (@MainActor () -> String?)? = nil
    ) {
        self.paths = paths
        self.tasks = tasks
        self.scheduler = scheduler
        self.boardProvider = boardProvider
        self.transportProvider = transportProvider
        self.availabilityProvider = availabilityProvider
        self.availabilityUpdater = availabilityUpdater
        self.deviceIdProvider = deviceIdProvider
    }

    func startLocalHookCollectionIfLegacyDaemonStopped() {
        guard !paths.daemonRunning, localHookServer == nil else { return }
        do {
            try paths.ensureDirectories()
            let server = UnixSocketServer(path: paths.socket.path, queue: hookQueue) { [weak self] data in
                guard let event = try? GatewayJSON.decoder().decode(GatewayEvent.self, from: data) else { return false }
                Task { @MainActor [weak self] in
                    self?.ingestHookEvent(event)
                }
                return true
            }
            try server.start()
            localHookServer = server
            drainSpooledHooks()
        } catch {
            // If legacy daemon owns the socket, we mirror paths.registry instead.
        }
    }

    func stopLocalHookCollection() {
        localHookServer?.stop()
        localHookServer = nil
        snapshotDebounceTask?.cancel()
        snapshotDebounceTask = nil
        externalSessionsTask?.cancel()
        externalSessionsTask = nil
        sleepAssertion.set(false)
    }

    // MARK: - 1. Approvals Reporting & D6 Remote Resolution

    static func canonicalApprovalId(runID: UUID, toolCallId: String) -> String {
        "mac_\(runID.uuidString.lowercased())_\(toolCallId)"
    }

    func handleUnattendedApprovalChange(conversationID: UUID, approval: DesktopToolApproval?) {
        guard let tasks else { return }
        if let approval {
            guard let run = tasks.records.first(where: { $0.conversationID == conversationID && $0.status == .waiting && $0.approval?.id == approval.id }) else {
                return
            }
            let approvalId = Self.canonicalApprovalId(runID: run.id, toolCallId: approval.id)
            let question = approval.question
            let meta = DesktopToolRegistry.approvalMetadata(for: approval.name, arguments: approval.arguments)
            let req = DesktopMacApprovalReportRequest(
                id: approvalId,
                kind: question == nil ? "tool_approval" : "ask_user",
                conversationId: conversationID.uuidString.lowercased(),
                workItemId: run.id.uuidString.lowercased(),
                toolCallId: approval.id,
                toolName: approval.name,
                detail: question?.question ?? DesktopGatewayReporter.excerpt(approval.arguments) ?? meta.targetSummary ?? approval.name,
                riskLevel: meta.riskLevel.rawValue,
                highRisk: meta.riskLevel == .l3 || meta.requiresLocalApproval,
                requiresLocalApproval: meta.requiresLocalApproval,
                targetSummary: meta.targetSummary,
                diffPreview: meta.diffPreview,
                question: question?.question,
                options: question?.options
            )
            approvalReports[approvalId] = Task { @MainActor [weak self] in
                await self?.uploadApproval(req)
            }
        }
        scheduleTasksSnapshotPush()
    }

    func handleUnattendedApprovalDecision(runID: UUID, toolCallId: String, allow: Bool, answer: String?) {
        let id = Self.canonicalApprovalId(runID: runID, toolCallId: toolCallId)
        guard let report = approvalReports.removeValue(forKey: id) else { return }
        let decision = allow ? (answer == nil ? "approve" : "answer") : "deny"
        Task { @MainActor [weak self] in
            await report.value
            await self?.notifyCloudApprovalResolvedLocally(id: id, decision: decision, answer: allow ? answer : nil)
        }
    }

    func uploadApproval(_ request: DesktopMacApprovalReportRequest) async {
        guard let transport = transportProvider?(),
              availabilityProvider?().macApprovalsSupported ?? true else { return }
        do {
            _ = try await transport.reportDeviceApproval(request)
        } catch DesktopCloudError.notFound {
            availabilityUpdater? { $0.macApprovalsSupported = false }
        } catch {
            // Best-effort; inbox/reconnect will reconcile.
        }
    }

    private func notifyCloudApprovalResolvedLocally(id: String, decision: String, answer: String?) async {
        guard let transport = transportProvider?(),
              availabilityProvider?().macApprovalsSupported ?? true else { return }
        let req = DesktopApprovalResolveRequest(
            decision: decision,
            answer: answer,
            actorDeviceId: deviceIdProvider?(),
            actorPlatform: "macos"
        )
        do {
            _ = try await transport.resolveApproval(id: id, request: req, trustedForeground: false, biometricVerified: false)
        } catch {
            // Ignore already-resolved or transient errors.
        }
    }

    /// Applies cloud SSE `approval.resolved` to a waiting Mac run.
    /// H-03: Status-only sync echoes, Mac self-echoes (`actorDeviceId == selfDeviceId`), and legacy
    /// high-risk (L3) events missing source proof only refresh UI state and NEVER resume waiting L3 runs.
    @discardableResult
    func applyCloudApprovalResolution(_ payload: DesktopSSEApprovalResolvedPayload) async -> Bool {
        guard !payload.isStatusOnlySync else {
            scheduleTasksSnapshotPush()
            return false
        }
        guard let tasks else { return false }
        let run = tasks.records.first { rec in
            guard rec.status == .waiting, let approval = rec.approval else { return false }
            return Self.canonicalApprovalId(runID: rec.id, toolCallId: approval.id) == payload.id
        }
        guard let run, let approval = run.approval else { return false }
        let normalizedStatus = payload.status.lowercased()
        let allow: Bool
        switch normalizedStatus {
        case "approved", "answered": allow = true
        case "denied", "expired": allow = false
        default: return false
        }
        let rawActor = payload.actorDeviceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let actorId = (rawActor?.isEmpty == false) ? rawActor : nil
        let rawSelf = deviceIdProvider?()?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selfId = (rawSelf?.isEmpty == false) ? rawSelf : nil
        let isSelfEcho: Bool = {
            guard let actorId, let selfId else { return false }
            return actorId.caseInsensitiveCompare(selfId) == .orderedSame
        }()
        let isHighRiskL3 = DesktopToolRegistry.riskLevel(for: approval.name, arguments: approval.arguments) == .l3
        let verifiedIndependentRemote: Bool
        if allow {
            if isSelfEcho {
                // Mac's own decision echo must never resume a locally waiting approval.
                scheduleTasksSnapshotPush()
                return false
            }
            if let actorId, let selfId, actorId.caseInsensitiveCompare(selfId) != .orderedSame {
                verifiedIndependentRemote = true
            } else {
                verifiedIndependentRemote = false
            }
            if isHighRiskL3 && !verifiedIndependentRemote {
                // Legacy high-risk event without verifiable independent remote actor proof: status refresh only.
                scheduleTasksSnapshotPush()
                return false
            }
        } else {
            if isSelfEcho {
                scheduleTasksSnapshotPush()
                return false
            }
            verifiedIndependentRemote = false
        }
        let outcome = await tasks.resolveRemoteDecision(
            runID: run.id,
            toolID: approval.id,
            allow: allow,
            answer: normalizedStatus == "answered" ? payload.answer : nil,
            fromCloud: true,
            verifiedIndependentRemoteActor: verifiedIndependentRemote
        )
        if outcome == .applied { approvalReports.removeValue(forKey: payload.id) }
        scheduleTasksSnapshotPush()
        return outcome == .applied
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
            _ = try await transport.putDeviceTasksSnapshot(request)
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
                    executionHost: "mac"
                )
            }
        } else {
            schedules = []
        }

        let boardItems: [AmberControl.BoardItem] = boardProvider?() ?? []
        let rawRuns = boardItems.map { item in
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

    // MARK: - 3. Claude Code / Codex Hooks External Sessions (`POST /v2/devices/self/external-sessions`)

    func ingestHookEvent(_ event: GatewayEvent) {
        guard event.agent == .claude || event.agent == .codex else { return }
        _ = localRegistry.ingest(event, config: GatewayConfig(), now: Date(), presence: PresenceProbe.current)
        scheduleExternalSessionsPush()
    }

    func drainSpooledHooks() {
        let spool = Spool(dir: paths.spoolDir)
        guard !spool.isEmpty() else { return }
        var changed = false
        spool.drain { event in
            guard event.agent == .claude || event.agent == .codex else { return }
            _ = localRegistry.ingest(event, config: GatewayConfig(), now: Date(), presence: PresenceProbe.current)
            changed = true
        }
        if changed { scheduleExternalSessionsPush() }
    }

    func scheduleExternalSessionsPush(delaySeconds: TimeInterval = 0.5) {
        externalSessionsTask?.cancel()
        externalSessionsTask = Task { @MainActor [weak self] in
            if delaySeconds > 0 {
                try? await Task.sleep(for: .seconds(delaySeconds))
            }
            guard !Task.isCancelled else { return }
            await self?.pushExternalSessionsNow()
        }
    }

    @discardableResult
    func pushExternalSessionsNow() async -> Bool {
        guard let transport = transportProvider?(),
              availabilityProvider?().externalSessionsSupported ?? true else { return false }
        let items = collectExternalSessions()
        guard !items.isEmpty else { return true }
        var bounded = items
        let encoder = JSONEncoder()
        while let data = try? encoder.encode(DesktopMacExternalSessionsRequest(sessions: bounded)),
              data.count > Self.maxExternalSessionsBytes, bounded.count > 1 {
            bounded.removeLast()
        }
        do {
            _ = try await transport.postExternalSessions(DesktopMacExternalSessionsRequest(sessions: bounded))
            return true
        } catch DesktopCloudError.notFound {
            availabilityUpdater? { $0.externalSessionsSupported = false }
            return false
        } catch {
            return false
        }
    }

    func collectExternalSessions() -> [DesktopMacExternalSessionItem] {
        var combined: [String: SessionRecord] = [:]
        if paths.daemonRunning {
            let disk = RegistryStore(url: paths.registry).load()
            for (k, v) in disk.sessions where v.agent == .claude || v.agent == .codex {
                combined[k] = v
            }
        }
        for (k, v) in localRegistry.sessions where v.agent == .claude || v.agent == .codex {
            if let existing = combined[k] {
                if v.updatedAt.timeIntervalSince(existing.updatedAt) >= 0 { combined[k] = v }
            } else {
                combined[k] = v
            }
        }
        return combined.values
            .sorted { $0.updatedAt.timeIntervalSince($1.updatedAt) > 0 }
            .map { rec in
                let subject = rec.generatedTitle ?? rec.title ?? rec.cwd.map { URL(fileURLWithPath: $0).lastPathComponent } ?? rec.key
                return DesktopMacExternalSessionItem(
                    agent: rec.agent.rawValue,
                    key: rec.key,
                    subject: subject,
                    summary: rec.summary,
                    state: rec.state.rawValue,
                    waitReason: rec.waitReason?.rawValue,
                    abnormal: rec.abnormal,
                    monitored: rec.monitored,
                    updatedAt: rec.updatedAt.timeIntervalSince1970
                )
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
            task.enabled = enabled
            if let error = await scheduler.save(task: task) {
                return (false, ["reason": "save_failed", "message": error])
            }
            scheduleTasksSnapshotPush(delaySeconds: 0.1)
            return (true, ["action": "set_enabled", "scheduleId": id.uuidString, "enabled": enabled])

        case "run":
            guard let idStr = args["scheduleId"]?.stringValue,
                  let id = UUID(uuidString: idStr),
                  scheduler.tasks.contains(where: { $0.id == id }) else {
                return (false, ["reason": "not_found", "message": "找不到对应的定时任务"])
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

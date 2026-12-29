import Foundation
import Observation
import OSLog

private let deviceToolLoopLogger = Logger(subsystem: "app.amber.macos", category: "DeviceToolLoop")

/// Transport seam for P3 `/v2/devices/self/*` endpoints so the long-poll loop can be unit-tested cleanly.
protocol DesktopCloudDeviceToolTransport: Sendable {
    func putDeviceCapabilities(_ payload: DesktopDeviceCapabilitiesPayload) async throws
    func pollDeviceCalls(waitSeconds: Int) async throws -> [DesktopDeviceCallItem]
    func submitDeviceCallResult(callId: String, payload: DesktopDeviceCallResultPayload) async throws -> Int
}

extension DesktopCloudClient: DesktopCloudDeviceToolTransport {}

/// Resident P3 long-poll consumer loop running inside `Amber.app`'s logged-in user session.
///
/// - Announces `PUT /v2/devices/self/capabilities` on startup, reconnect, foreground activation, and consent change.
/// - Long-polls `GET /v2/devices/self/calls?wait=25`.
/// - Executes each call via [DesktopDeviceToolExecutor] (local static L1 + local consent re-check)
///   and posts results to `POST /v2/devices/self/calls/{callId}/result`.
@MainActor @Observable final class DesktopCloudDeviceToolLoop {
    enum ConnectionState: Equatable, Sendable {
        case stopped
        case connecting
        case live
        case offline(String)
        case revoked
    }

    private(set) var state: ConnectionState = .stopped
    private(set) var handledCallsCount = 0
    private(set) var lastPollAt: Date?
    private(set) var sseConnected = false

    @ObservationIgnored weak var reportingBridge: DesktopCloudMacBridge?
    let executor: DesktopDeviceToolExecutor
    @ObservationIgnored private var transport: (any DesktopCloudDeviceToolTransport)?
    @ObservationIgnored private var loopTask: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var videoTask: (callId: String, task: Task<DesktopDeviceCallResultPayload, Never>)?
    @ObservationIgnored private var backgroundTask: Task<Void, Never>?
    @ObservationIgnored private var lastAnnouncement: Task<Void, Error>?
    @ObservationIgnored private var announcementId = UUID()
    @ObservationIgnored private var needsAnnouncement = true
    private struct PendingMacRunTask: Sendable {
        let callId: String
        let workItemId: String
        let targetDeviceId: String?
        let requester: String?
        let startedAtMs: Int64
        let acceptance: Task<Void, Never>
    }

    @ObservationIgnored var onTaskAccepted: (() -> Void)?
    @ObservationIgnored private var seenCallIds: [String] = []
    @ObservationIgnored private var pendingMacRunTasks: [String: PendingMacRunTask] = [:]
    @ObservationIgnored private let appVersion: String
    @ObservationIgnored private let pollWaitSeconds: Int
    @ObservationIgnored private let backoffSeconds: TimeInterval
    @ObservationIgnored private let onRevoked: (@MainActor () -> Void)?

    init(
        executor: DesktopDeviceToolExecutor,
        appVersion: String = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0",
        pollWaitSeconds: Int = 25,
        backoffSeconds: TimeInterval = 3.0,
        onRevoked: (@MainActor () -> Void)? = nil
    ) {
        self.executor = executor
        self.appVersion = appVersion
        self.pollWaitSeconds = min(max(0, pollWaitSeconds), 25)
        self.backoffSeconds = max(0.05, backoffSeconds)
        self.onRevoked = onRevoked
        executor.consentStore.onChanged = { [weak self] in
            if let executor = self?.executor, !executor.consentStore.macRunTask {
                executor.cancelBlockRuns()
                self?.videoTask?.task.cancel()
            }
            Task { @MainActor [weak self] in
                await self?.announceCapabilities()
            }
        }
    }

    func macUIRequester(workItem: String, call: String) -> String? {
        guard transport != nil, let pending = pendingMacRunTasks[workItem], pending.callId == call else { return nil }
        return pending.requester
    }

    var isRunning: Bool { loopTask != nil || sseConnected }

    func attach(transport: any DesktopCloudDeviceToolTransport) {
        stop()
        self.transport = transport
        seenCallIds.removeAll()
        start()
    }

    func detach() {
        stop()
        transport = nil
        seenCallIds.removeAll()
        pendingMacRunTasks.removeAll()
    }

    func start() {
        guard loopTask == nil, transport != nil else { return }
        state = .connecting
        let generation = self.generation
        loopTask = Task { @MainActor [weak self] in
            await self?.runLoop(generation: generation)
        }
    }

    func stop() {
        generation = UUID()
        executor.cancelBlockRuns()
        loopTask?.cancel()
        loopTask = nil
        videoTask?.task.cancel()
        videoTask = nil
        backgroundTask?.cancel()
        backgroundTask = nil
        lastAnnouncement?.cancel()
        lastAnnouncement = nil
        needsAnnouncement = true
        sseConnected = false
        state = .stopped
    }

    /// §2.2: While SSE `/v2/events/stream` is connected, pause the redundant 25s long-poll
    /// loop (`GET /v2/devices/self/calls?wait=25`) and receive calls directly via `enqueueFromSSE(_:)`.
    func setSSEConnected(_ connected: Bool) {
        guard sseConnected != connected else { return }
        sseConnected = connected
        guard transport != nil else { return }
        if connected {
            state = .live
            Task { @MainActor [weak self] in
                await self?.announceCapabilities()
            }
        } else if state != .stopped && state != .revoked {
            needsAnnouncement = true
            start()
        }
    }

    /// Dispatches a `device_call.queued` item delivered over SSE through the exact same executor & dedupe path.
    func enqueueFromSSE(_ item: DesktopDeviceCallItem) {
        guard let transport, state != .stopped, state != .revoked else { return }
        guard !seenCallIds.contains(item.callId) else { return }
        seenCallIds.append(item.callId)
        if seenCallIds.count > 256 { seenCallIds.removeFirst() }
        lastPollAt = Date()
        schedule(item, transport: transport)
    }

    func cancelVideoCall(callId: String) {
        guard let active = videoTask, active.callId == callId else { return }
        videoTask = nil
        active.task.cancel()
    }

    private func schedule(_ item: DesktopDeviceCallItem, transport: any DesktopCloudDeviceToolTransport) {
        let gen = generation
        // Reserve synchronously so a following SSE cancellation can see a just-queued call.
        let video = item.tool == "video.watch" && videoTask == nil ? Task { await executor.execute(item) } : nil
        if let video { videoTask = (item.callId, video) }
        Task { @MainActor [weak self] in
            guard let self, self.generation == gen else { return }
            await self.handle(item, transport: transport, generation: gen, video: video)
        }
    }

    func announceCapabilities() async {
        guard let transport, isRunning else { return }
        let generation = self.generation
        do {
            try await publishCapabilities(to: transport, generation: generation)
        } catch DesktopCloudError.unauthorized {
            handleRevoked(generation: generation)
        } catch {
            if self.generation == generation { needsAnnouncement = true }
        }
    }

    private func publishCapabilities(to transport: any DesktopCloudDeviceToolTransport, generation: UUID) async throws {
        // Serialize consent announcements so an earlier network request cannot restore a revoked capability.
        let preceding = lastAnnouncement
        let id = UUID()
        announcementId = id
        let task = Task { @MainActor in
            _ = await preceding?.result
            guard generation == self.generation, !Task.isCancelled else { throw CancellationError() }
            try await transport.putDeviceCapabilities(executor.buildCapabilitiesPayload(appVersion: appVersion))
        }
        lastAnnouncement = task
        defer { if announcementId == id { lastAnnouncement = nil } }
        try await task.value
    }

    private func runLoop(generation: UUID) async {
        defer { if generation == self.generation { loopTask = nil } }
        while generation == self.generation, !Task.isCancelled, !sseConnected {
            guard let transport else { return }
            do {
                if needsAnnouncement {
                    needsAnnouncement = false
                    try await publishCapabilities(to: transport, generation: generation)
                }
                guard generation == self.generation, !sseConnected else { return }
                state = .live
                let items = try await transport.pollDeviceCalls(waitSeconds: pollWaitSeconds)
                guard generation == self.generation else { return }
                lastPollAt = Date()
                for item in items {
                    guard generation == self.generation else { return }
                    guard !seenCallIds.contains(item.callId) else { continue }
                    seenCallIds.append(item.callId)
                    if seenCallIds.count > 256 { seenCallIds.removeFirst() }
                    if item.tool == "video.watch" {
                        schedule(item, transport: transport)
                    } else if item.tool == "local_mail_delta", backgroundTask == nil {
                        // Continue polling while the only background slot is reading Gmail.
                        backgroundTask = Task { @MainActor in
                            await handle(item, transport: transport, generation: generation)
                            if generation == self.generation { backgroundTask = nil }
                        }
                    } else {
                        await handle(item, transport: transport, generation: generation, backgroundBusy: item.tool == "local_mail_delta")
                    }
                }
            } catch DesktopCloudError.unauthorized {
                handleRevoked(generation: generation)
                return
            } catch {
                guard generation == self.generation, !Task.isCancelled, !sseConnected else { return }
                needsAnnouncement = true
                state = .offline(error.localizedDescription)
                try? await Task.sleep(for: .seconds(backoffSeconds))
            }
        }
    }

    private func handle(_ item: DesktopDeviceCallItem, transport: any DesktopCloudDeviceToolTransport, generation: UUID,
                        backgroundBusy: Bool = false, video: Task<DesktopDeviceCallResultPayload, Never>? = nil) async {
        let consentKey = DesktopDeviceToolExecutor.consentKey(for: item.tool)
        let binding = executor.consentStore.gmailAccountBinding
        let destination = executor.consentStore.state.mailModelDestination
        let wasPaused = executor.consentStore.state.mailPausedReason
        let payload: DesktopDeviceCallResultPayload
        let startedAtMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let reportsProgress = item.tool == "mac_run_task" || item.tool == "block_run"
        if reportsProgress {
            reportingBridge?.start(.call(item.callId), origin: item.originConversationId, workItemId: item.workItemId)
        }
        if backgroundBusy || (item.tool == "video.watch" && video == nil) {
            payload = .init(status: "error", result: .object(["reason": .string("device_busy")]), durationMs: 0)
        } else if let task = video {
            let response = await task.value
            // Cloud cancellation releases the slot immediately. Consent revocation still sends a denial.
            guard generation == self.generation, videoTask?.task == task else { return }
            videoTask = nil
            payload = task.isCancelled || !executor.consentStore.macRunTask
                ? .init(status: "denied", result: .object(["reason": .string("consent_disabled")]), durationMs: response.durationMs)
                : response
        } else {
            payload = await executor.execute(item)
        }
        guard generation == self.generation, !Task.isCancelled else { return }
        handledCallsCount += 1
        func submit() async {
            guard generation == self.generation, !Task.isCancelled else { return }
            do {
                _ = try await transport.submitDeviceCallResult(callId: item.callId, payload: payload)
            } catch DesktopCloudError.unauthorized {
                handleRevoked(generation: generation)
            } catch {
                guard generation == self.generation, !Task.isCancelled,
                      Int64(Date().timeIntervalSince1970 * 1_000) < item.deadlineAt else { return }
                // A lost response may already have been accepted. Replay once before expiry.
                if payload.status == "ok", let consentKey {
                    guard executor.consentStore.consentMap[consentKey] == true else { return }
                    if (consentKey == "mailRead" || consentKey == "mailWatch"),
                       binding != executor.consentStore.gmailAccountBinding || destination != executor.consentStore.state.mailModelDestination { return }
                }
                do {
                    _ = try await transport.submitDeviceCallResult(callId: item.callId, payload: payload)
                } catch DesktopCloudError.unauthorized {
                    handleRevoked(generation: generation)
                } catch {
                    deviceToolLoopLogger.error("Replay submitDeviceCallResult failed for tool \(item.tool, privacy: .public): \(String(describing: type(of: error)), privacy: .public)")
                }
            }
        }
        if item.tool == "mac_run_task", payload.status == "accepted",
           let workItemId = payload.result.objectValue?["workItemId"]?.stringValue, !workItemId.isEmpty {
            onTaskAccepted?()
            reportingBridge?.bindWorkItem(workItemId, callId: item.callId)
            let acceptance = Task { await submit() }
            pendingMacRunTasks[workItemId] = PendingMacRunTask(
                callId: item.callId, workItemId: workItemId,
                targetDeviceId: item.args["targetDeviceId"]?.stringValue ?? item.args["requesterDeviceId"]?.stringValue,
                requester: item.requesterDeviceId, startedAtMs: startedAtMs, acceptance: acceptance
            )
            await acceptance.value
        } else {
            if reportsProgress {
                let cancelled = payload.result.objectValue?["code"] == .string("call_cancelled")
                reportingBridge?.finish(.call(item.callId), phase: cancelled ? "cancelled" : payload.status == "ok" ? "completed" : "failed")
            }
            await submit()
        }
        if generation == self.generation, wasPaused != executor.consentStore.state.mailPausedReason {
            await announceCapabilities()
        }
    }

    /// Stage 2 terminal callback for an accepted `mac_run_task`: posts `status: "ok" | "error"`,
    /// `result.summary`, and inline (<= 64 KiB) or relay-uploaded (> 64 KiB) `attachments` to
    /// `POST /v2/devices/self/calls/{callId}/result`.
    @discardableResult
    func completeMacRunTask(
        workItemId: String,
        succeeded: Bool,
        cancelled: Bool = false,
        summary: String,
        detailText: String? = nil,
        artifacts: [DesktopMacTaskOutputArtifact] = []
    ) async -> Bool {
        guard let pending = pendingMacRunTasks.removeValue(forKey: workItemId),
              let transport else {
            return false
        }
        reportingBridge?.finish(.call(pending.callId), phase: cancelled ? "cancelled" : succeeded ? "completed" : "failed")
        let gen = generation
        let elapsedMs = max(0, Int64(Date().timeIntervalSince1970 * 1_000) - pending.startedAtMs)
        await pending.acceptance.value
        guard generation == gen, !Task.isCancelled else { return false }
        let finalPayload = await executor.buildMacTaskFinalResultPayload(
            callId: pending.callId,
            workItemId: pending.workItemId,
            succeeded: succeeded,
            summary: summary,
            detailText: detailText,
            artifacts: artifacts,
            targetDeviceId: pending.targetDeviceId,
            durationMs: elapsedMs
        )
        guard generation == gen, !Task.isCancelled else { return false }
        do {
            let status = try await transport.submitDeviceCallResult(callId: pending.callId, payload: finalPayload)
            return status == 200
        } catch DesktopCloudError.unauthorized {
            handleRevoked(generation: gen)
            return false
        } catch {
            guard generation == gen, !Task.isCancelled else { return false }
            do {
                let status = try await transport.submitDeviceCallResult(callId: pending.callId, payload: finalPayload)
                return status == 200
            } catch DesktopCloudError.unauthorized {
                handleRevoked(generation: gen)
                return false
            } catch {
                return false
            }
        }
    }

    private func handleRevoked(generation: UUID) {
        guard generation == self.generation else { return }
        detach()
        state = .revoked
        onRevoked?()
    }
}

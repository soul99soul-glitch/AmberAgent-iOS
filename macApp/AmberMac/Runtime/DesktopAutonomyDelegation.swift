import Foundation

/// Bound by the host to the current identity, policy revision and stop token.
/// A grant covers this exact operation only. No fallback to the chat trust profile.
@MainActor struct DesktopAutonomyAuthorization {
    let current: () -> Bool
    let approve: (DesktopToolApproval) async throws -> Bool
    let reverifyBeforeClaim: (@MainActor () async -> Bool)?

    init(
        current: @escaping () -> Bool,
        approve: @escaping (DesktopToolApproval) async throws -> Bool,
        reverifyBeforeClaim: (@MainActor () async -> Bool)? = nil
    ) {
        self.current = current
        self.approve = approve
        self.reverifyBeforeClaim = reverifyBeforeClaim
    }

    func check() throws {
        guard current(), !Task.isCancelled else { throw CancellationError() }
    }

    func request(_ approval: DesktopToolApproval) async throws -> Bool {
        try check()
        let allowed = try await approve(approval)
        try check()
        return allowed
    }

    /// Use a dedicated independent run for interactive approvals, as task_watch does.
    static func interactive(tasks: DesktopAgentTasks, current: @escaping () -> Bool) -> Self {
        Self(current: current) { approval in
            let id = try await tasks.begin(conversationID: UUID(), title: approval.reason, source: .delegation,
                                           independentPolicy: true, cancel: {})
            do {
                guard current() else { throw CancellationError() }
                try await tasks.requestApproval(runID: id, approval: approval)
                let allowed = await tasks.awaitDecision(runID: id, toolID: approval.id)
                let granted = allowed && current() && !Task.isCancelled && !tasks.isCancelled(id)
                await tasks.finish(id, status: granted ? .completed : .cancelled)
                return granted
            } catch {
                await tasks.finish(id, status: .cancelled)
                throw error
            }
        }
    }

    /// Delegated approval for autonomous cross-device delegation (§15.5):
    /// separates real user mandate text from host permission metadata, re-verifies live state on every call,
    /// and falls back to `interactive` on missing/revoked/archived/conflicting mandate, `.ask`, unavailable reviewer,
    /// or cloud reviewer under confirmed local inference.
    static func delegated(
        tasks: DesktopAgentTasks,
        approver: DesktopDelegatedApprover,
        mandate: @escaping @MainActor () async -> DesktopDelegatedApprovalMandate,
        permissions: @escaping @MainActor () -> DesktopDelegatedApprovalPermissions,
        runID: String,
        isLocalInferenceConfirmed: Bool,
        reviewer: @escaping @MainActor () -> (DesktopProviderConfiguration, String)?,
        isLocalReviewer: @escaping @MainActor (DesktopProviderConfiguration, String) -> Bool,
        pairedDeviceIDs: @escaping @MainActor () -> Set<String> = { [] },
        targetPeer: @escaping @MainActor (String) -> DesktopDelegatedApprovalTargetPeer? = { _ in nil },
        current: @escaping () -> Bool
    ) -> Self {
        let fallback = interactive(tasks: tasks, current: current)
        let runState = DesktopDelegatedApprovalRunState()
        @MainActor final class ApprovedSnapshot {
            var mandate: DesktopDelegatedApprovalMandate?
            var permissions: DesktopDelegatedApprovalPermissions?
            var auditID: UUID?
            var auditTime: Date?
            func clear() {
                mandate = nil
                permissions = nil
                auditID = nil
                auditTime = nil
            }
        }
        let approvedSnapshot = ApprovedSnapshot()
        return Self(
            current: current,
            approve: { approval in
                approvedSnapshot.clear()
                guard current() else { throw CancellationError() }
                let resolved = reviewer()
                let ownPaired = pairedDeviceIDs()
                let liveMandate = await mandate()
                let livePermissions = permissions()
                guard current() else { throw CancellationError() }
                let deviceID: String? = {
                    guard let data = approval.arguments.data(using: .utf8),
                          let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
                    return args["deviceId"] as? String
                }()
                let peerInfo = deviceID.flatMap(targetPeer)
                let request = DesktopDelegatedApprovalRequest(
                    runKind: .autonomy,
                    taskID: nil,
                    taskName: "本机自主运行",
                    runID: runID,
                    callID: approval.id,
                    mandate: liveMandate,
                    permissions: livePermissions,
                    targetPeer: peerInfo,
                    tool: approval.name,
                    arguments: approval.arguments,
                    target: DesktopDelegatedApprover.normalizedTarget(
                        tool: approval.name, arguments: approval.arguments, resolvedDeviceName: peerInfo?.deviceName
                    ),
                    effect: DesktopToolRegistry.effect(for: approval.name, arguments: approval.arguments),
                    riskLevel: DesktopToolRegistry.riskLevel(for: approval.name, arguments: approval.arguments),
                    destination: DesktopDelegatedApprover.classifyDestination(
                        tool: approval.name, arguments: approval.arguments,
                        resolvedDeviceName: peerInfo?.deviceName, pairedDeviceIDs: ownPaired
                    ),
                    taintedTurn: false,
                    isProtectedOutboundSink: DesktopTaintGuard.isProtectedSink(toolName: approval.name, arguments: approval.arguments),
                    currentProfile: .cautious
                )
                if isLocalInferenceConfirmed {
                    guard let pair = resolved, isLocalReviewer(pair.0, pair.1) else {
                        let escalation = await approver.recordHostEscalation(
                            request: request,
                            reason: "本机推理审阅开启时禁止使用云端审批模型，已转人工确认。",
                            error: "local_inference_cloud_reviewer_blocked"
                        )
                        do {
                            let granted = try await fallback.request(approval)
                            await approver.auditStore.updateFollowUp(
                                id: escalation.id, at: escalation.time,
                                followUp: granted ? "user_approved" : "user_denied",
                                executionOutcome: granted ? "approved" : "not_executed"
                            )
                            return granted
                        } catch {
                            await approver.auditStore.updateFollowUp(
                                id: escalation.id, at: escalation.time,
                                followUp: "cancelled", executionOutcome: "not_executed"
                            )
                            throw error
                        }
                    }
                }
                let decision = await approver.evaluate(request: request, runState: runState, reviewer: resolved)
                guard current() else { throw CancellationError() }
                switch decision {
                case .allow(_, let auditID, let auditTime):
                    let postMandate = await mandate()
                    let postPermissions = permissions()
                    guard current() else { throw CancellationError() }
                    guard postMandate == liveMandate,
                          postMandate.isUserAuthored,
                          postMandate.state == .active,
                          postPermissions.delegatedApprovalEnabled,
                          postPermissions.enabledGrants.contains(AutonomyGrant.delegation.rawValue) else {
                        do {
                            let granted = try await fallback.request(approval)
                            await approver.auditStore.updateFollowUp(
                                id: auditID, at: auditTime,
                                followUp: granted ? "user_approved" : "user_denied",
                                executionOutcome: granted ? "approved" : "not_executed"
                            )
                            return granted
                        } catch {
                            await approver.auditStore.updateFollowUp(
                                id: auditID, at: auditTime,
                                followUp: "cancelled", executionOutcome: "not_executed"
                            )
                            throw error
                        }
                    }
                    approvedSnapshot.mandate = liveMandate
                    approvedSnapshot.permissions = livePermissions
                    approvedSnapshot.auditID = auditID
                    approvedSnapshot.auditTime = auditTime
                    await approver.auditStore.updateFollowUp(
                        id: auditID, at: auditTime, followUp: "delegate_allowed", executionOutcome: "approved"
                    )
                    return true
                case .deny:
                    return false
                case .ask(_, let auditID, let auditTime):
                    do {
                        let granted = try await fallback.request(approval)
                        await approver.auditStore.updateFollowUp(
                            id: auditID, at: auditTime,
                            followUp: granted ? "user_approved" : "user_denied",
                            executionOutcome: granted ? "approved" : "not_executed"
                        )
                        return granted
                    } catch {
                        await approver.auditStore.updateFollowUp(
                            id: auditID, at: auditTime,
                            followUp: "cancelled", executionOutcome: "not_executed"
                        )
                        throw error
                    }
                }
            },
            reverifyBeforeClaim: {
                guard current(), !Task.isCancelled else { return false }
                guard let approvedMandate = approvedSnapshot.mandate else {
                    // Interactive human approval does not rely on delegated mandate snapshot.
                    return true
                }
                let latestMandate = await mandate()
                let latestPermissions = permissions()
                guard current(), !Task.isCancelled,
                      latestMandate == approvedMandate,
                      latestMandate.isUserAuthored,
                      latestMandate.state == .active,
                      latestPermissions.delegatedApprovalEnabled,
                      latestPermissions.enabledGrants.contains(AutonomyGrant.delegation.rawValue) else {
                    if let id = approvedSnapshot.auditID, let time = approvedSnapshot.auditTime {
                        await approver.auditStore.updateFollowUp(
                            id: id, at: time,
                            followUp: "revoked_before_claim",
                            executionOutcome: "not_executed"
                        )
                    }
                    approvedSnapshot.clear()
                    return false
                }
                return true
            }
        )
    }
}

protocol DesktopAutonomyDelegationMailbox: Sendable {
    // A normal video.watch grant does not cover paid ASR or vision.
    @MainActor var guaranteesLocalVideoProcessing: Bool { get }
    func peers() async throws -> [DesktopCloudClient.PairedDeviceCapabilitiesSnapshot]
    func claim(target: String, call: DesktopAutonomyDelegation.Call) async throws -> CrossDeviceCallResponse
    func fetchDeviceCall(callId: String) async throws -> CrossDeviceCallResponse
    func cancelAutonomyCall(callId: String) async throws -> CrossDeviceCallResponse
}

extension DesktopCloudClient: DesktopAutonomyDelegationMailbox {
    // The current device-call envelope cannot constrain the executor's ASR mode.
    @MainActor var guaranteesLocalVideoProcessing: Bool { false }
    func peers() async throws -> [PairedDeviceCapabilitiesSnapshot] {
        try await fetchDeviceCapabilities()
    }

    func cancelAutonomyCall(callId: String) async throws -> CrossDeviceCallResponse {
        guard UUID(uuidString: callId) != nil else { throw DesktopCloudError.invalidResponse }
        let response = try await sendRawWithHeaders("POST", "/v2/devices/calls/\(callId)/cancel", singleAddress: true)
        if let error = Self.responseError(status: response.status, data: response.data) { throw error }
        return try decode(response.data)
    }

    func claim(target: String, call: DesktopAutonomyDelegation.Call) async throws -> CrossDeviceCallResponse {
        guard let path = target.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
            throw DesktopCloudError.invalidResponse
        }
        let response = try await sendRawWithHeaders("POST", "/v2/devices/\(path)/autonomy-calls",
            rawBody: JSONEncoder().encode(call), singleAddress: true)
        if response.status == 409 {
            let fields: [String: String] = try decode(response.data)
            throw fields["error"] == "already_claimed" ? DesktopAutonomyDelegation.Refusal.alreadyClaimed : .unavailable
        }
        if let error = Self.responseError(status: response.status, data: response.data) { throw error }
        return try decode(response.data)
    }
}

@MainActor struct DesktopAutonomyDelegation {
    typealias Peer = DesktopCloudClient.PairedDeviceCapabilitiesSnapshot
    enum Refusal: Error { case alreadyClaimed, unavailable }

    // These existing RPCs need no message, model prompt, local file or conversation context.
    enum Operation: Equatable {
        case deviceStatus
        case publicVideo(url: String)

        var tool: String { self == .deviceStatus ? "device_status" : "video.watch" }
        var consent: String { self == .deviceStatus ? "deviceStatus" : "macRunTask" }
    }

    struct Call: Encodable, Sendable {
        let workKey: String
        let callId: String
        let tool: String
        let url: String?

        @MainActor init(sharedID: UUID, operation: Operation) throws {
            workKey = DesktopAutonomyDelegation.key(sharedID)
            callId = UUID().uuidString.lowercased()
            tool = operation.tool
            switch operation {
            case .deviceStatus: url = nil
            case .publicVideo(let value):
                guard value.wholeMatch(of: #/https://(youtu\.be/[a-zA-Z0-9_-]{11}|www\.bilibili\.com/video/BV[a-zA-Z0-9]{10})/#) != nil
                else { throw Refusal.unavailable }
                url = value
            }
        }
    }

    enum Outcome: Equatable {
        case declined, unavailable, alreadyClaimed, pending, unknown, receiptLost, failed, completed(CrossDeviceJSONValue)
    }

    let tasks: DesktopAgentTasks
    let mailbox: any DesktopAutonomyDelegationMailbox
    let localDeviceID: String
    let authorization: DesktopAutonomyAuthorization

    private static func key(_ sharedID: UUID) -> String {
        DesktopSynaraWatchMCP.digest("autonomy/" + sharedID.uuidString)
    }

    /// Host checks the current execution window, data locality and authorization. Missing evidence excludes a peer.
    func candidates(_ peers: [Peer], operation: Operation, ready: (Peer) -> Bool?) -> Set<String> {
        guard operation == .deviceStatus || mailbox.guaranteesLocalVideoProcessing else { return [] }
        let grouped = Dictionary(grouping: peers, by: \.deviceId)
        return Set(peers.compactMap { peer in
            guard !localDeviceID.isEmpty, !peer.deviceId.isEmpty, peer.deviceId != localDeviceID,
                  grouped[peer.deviceId]?.count == 1, peer.protocol == "device-tool/1",
                  peer.live, peer.updatedAtMs > 0, peer.tools.contains(operation.tool),
                  peer.consent[operation.consent] == true, ready(peer) == true else { return nil }
            return peer.deviceId
        })
    }

    /// sharedID is the original shared intent/event UUID, never a per-device run, attempt or model-generated ID.
    func delegate(sharedID: UUID, owner: UUID, operation: Operation, ready: (Peer) -> Bool?,
                  choose: (Set<String>) -> String?) async throws -> Outcome {
        try authorization.check()
        let call = try Call(sharedID: sharedID, operation: operation)
        await tasks.waitUntilLoaded()
        if try await tasks.journal.autonomyRecord(call.workKey) != nil { return .alreadyClaimed }
        try authorization.check()
        let options = candidates(try await mailbox.peers(), operation: operation, ready: ready)
        guard !options.isEmpty else { return .unavailable }
        guard let target = choose(options) else { return .declined }
        guard options.contains(target) else { return .unavailable }
        let arguments = ["deviceId": target, "tool": call.tool, "url": call.url].compactMapValues { $0 }
        let approval = DesktopToolApproval(id: call.callId, name: CrossDeviceToolNames.deviceCall,
            arguments: String(decoding: try JSONEncoder().encode(arguments), as: UTF8.self),
            reason: "委托已配对设备执行一次" + (operation == .deviceStatus ? "状态查询" : "公开视频读取"))
        guard try await authorization.request(approval) else { return .declined }

        let fresh = try await mailbox.peers()
        try authorization.check()
        guard candidates(fresh, operation: operation, ready: ready).contains(target) else { return .unavailable }
        if let reverify = authorization.reverifyBeforeClaim, !(await reverify()) {
            return .declined
        }
        try authorization.check()
        guard let record = try await tasks.journal.reserveAutonomy(call, owner: owner, target: target) else {
            return .alreadyClaimed
        }
        tasks.publish(record)
        // Re-verify live delegated authorization as close to mailbox.claim as possible (P1-5).
        // Because claim has not been sent yet, an invalidation here marks the local reservation
        // cleanly cancelled (not executed) instead of outcomeUnknown.
        if !authorization.current() || Task.isCancelled {
            try await cancelUnclaimedReservation(record, outcome: "cancelled_before_claim")
            throw CancellationError()
        }
        if let reverify = authorization.reverifyBeforeClaim, !(await reverify()) {
            try await cancelUnclaimedReservation(record, outcome: "revoked_before_claim")
            return .declined
        }
        if !authorization.current() || Task.isCancelled {
            try await cancelUnclaimedReservation(record, outcome: "cancelled_before_claim")
            throw CancellationError()
        }
        let outcome: Outcome
        do {
            let reply = try await mailbox.claim(target: target, call: call)
            outcome = Self.outcome(reply, for: call.callId)
        } catch Refusal.alreadyClaimed { outcome = .alreadyClaimed }
        catch Refusal.unavailable { outcome = .unavailable }
        catch { outcome = .unknown }
        return try await settle(record, outcome)
    }

    /// Pending or interrupted work can only query the original initiator-only receipt.
    func reconcile(sharedID: UUID, owner: UUID) async throws -> Outcome {
        try authorization.check()
        guard let record = try await tasks.journal.autonomyRecord(Self.key(sharedID)), record.conversationID == owner,
              let call = record.transactions.first, ["started", "outcome_unknown"].contains(call.state)
        else { return .unavailable }
        try authorization.check()
        let outcome: Outcome
        do {
            let response = try await mailbox.fetchDeviceCall(callId: call.id)
            outcome = Self.outcome(response, for: call.id)
        } catch DesktopCloudError.notFound {
            outcome = .receiptLost
        } catch {
            outcome = .unknown
        }
        // Cancelling a local refresh must not cancel an already authorized
        // remote operation. Only an explicit stop or revocation can do that.
        try authorization.check()
        return try await settle(record, outcome)
    }

    func hasOpenCall(_ sharedID: UUID, owner: UUID) async throws -> Bool {
        guard let record = try await tasks.journal.autonomyRecord(Self.key(sharedID)),
              record.conversationID == owner, let call = record.transactions.first else { return false }
        return ["started", "outcome_unknown"].contains(call.state)
    }

    /// Also usable after revocation. Stop only the original call, with the original initiating client.
    @discardableResult
    func stop(sharedID: UUID, owner: UUID) async throws -> Bool {
        guard let record = try await tasks.journal.autonomyRecord(Self.key(sharedID)), record.conversationID == owner,
              let call = record.transactions.first, ["started", "outcome_unknown"].contains(call.state)
        else { return false }
        return try await stop(record, callID: call.id)
    }

    private func stop(_ record: DesktopAgentTask, callID: String) async throws -> Bool {
        tasks.cancel(record.id)
        // The parent may already be cancelled. Cleanup is one bounded request, never another claim.
        let receipt = await Task { try? await mailbox.cancelAutonomyCall(callId: callID) }.value
        let confirmed = receipt?.callId == callID && receipt?.originToolOnly == true && receipt?.isCallCancelled == true
        let updated = try await tasks.journal.change(record.id) { task in
            guard let tx = task.transactions.first, tx.id == callID,
                  ["started", "outcome_unknown"].contains(tx.state) else { throw CancellationError() }
            // The mailbox cannot attest that a device stopped work it already received.
            task.status = .outcomeUnknown
            task.transactions[0].state = "finished"
            task.transactions[0].outcome = confirmed ? "stop_requested" : "stop_unconfirmed"
        }
        tasks.publish(updated)
        return confirmed
    }

    private static func outcome(_ response: CrossDeviceCallResponse, for id: String) -> Outcome {
        guard response.callId == id, response.originToolOnly == true else { return .unknown }
        switch response.status {
        case "pending": return .pending
        case "completed":
            guard response.error == nil, let result = response.result, result.objectValue != nil else { return .unknown }
            return result.objectValue?["ok"] == .bool(false) ? .failed : .completed(result)
        case "failed":
            guard let code = response.error?.code else { return .unknown }
            return ["device_timeout", "outcome_unknown"].contains(code) ? .receiptLost : .failed
        default: return .unknown
        }
    }

    private func cancelUnclaimedReservation(_ record: DesktopAgentTask, outcome: String) async throws {
        let updated = try await tasks.journal.change(record.id) { task in
            guard let tx = task.transactions.first, tx.id == record.transactions.first?.id,
                  ["started", "outcome_unknown"].contains(tx.state) else { return }
            task.status = .cancelled
            task.transactions[0].state = "finished"
            task.transactions[0].outcome = outcome
        }
        tasks.publish(updated)
    }

    private func settle(_ record: DesktopAgentTask, _ outcome: Outcome) async throws -> Outcome {
        guard !tasks.isCancelled(record.id) else { throw CancellationError() }
        if !authorization.current() || Task.isCancelled {
            if let id = record.transactions.first?.id { _ = try await stop(record, callID: id) }
            throw CancellationError()
        }
        let updated = try await tasks.journal.change(record.id) { task in
            guard let tx = task.transactions.first, tx.id == record.transactions.first?.id,
                  ["started", "outcome_unknown"].contains(tx.state) else { throw CancellationError() }
            switch outcome {
            case .pending: return
            case .unknown:
                task.status = .outcomeUnknown
                task.transactions[0].state = "outcome_unknown"
                return
            case .receiptLost: task.status = .outcomeUnknown
            case .completed: task.status = .completed
            case .alreadyClaimed, .declined: task.status = .cancelled
            case .failed, .unavailable: task.status = .failed
            }
            task.transactions[0].state = "finished"
            task.transactions[0].outcome = task.status.rawValue
        }
        tasks.publish(updated)
        try authorization.check()
        guard !tasks.isCancelled(record.id) else { throw CancellationError() }
        return outcome
    }
}

private extension DesktopAgentJournal {
    func autonomyRecord(_ key: String) throws -> DesktopAgentTask? {
        try load().first { $0.executionSource == .delegation && $0.transactions.first?.argsDigest == key }
    }

    // One actor turn from existence check through the durable started marker, before the first POST.
    func reserveAutonomy(_ call: DesktopAutonomyDelegation.Call, owner: UUID, target: String) throws -> DesktopAgentTask? {
        guard try autonomyRecord(call.workKey) == nil else { return nil }
        let transaction = DesktopToolTransaction(id: call.callId, name: call.tool, argsDigest: call.workKey,
            effect: "networkRead", state: "started")
        return try save(DesktopAgentTask(id: UUID(), conversationID: owner, title: "跨设备协作 · " + target,
            status: .running, createdAt: Date(), updatedAt: Date(), transactions: [transaction], executionSource: .delegation))
    }
}

import Foundation

// MARK: - §5.2 Executor-Side Single-Dedup Arbiter

enum PeerDirectInvocationState: String, Codable, Equatable, Sendable {
    case running
    case terminal
    case unknown
}

struct PeerDirectInvocationRecord: Codable, Equatable, Sendable {
    let key: String
    let domainKey: String
    let requesterDeviceId: String
    let executorDeviceId: String
    let invocationId: String
    let tool: String
    let canonicalArgsJSON: String
    let deadlineAt: Int64
    var state: PeerDirectInvocationState
    var status: String?
    var resultJSON: Data?
    var durationMs: Int64?
    var updatedAtMs: Int64
    var screenshotFile: String? = nil
}

/// Executor-side single deduplication arbiter (§5.2).
/// Shared across Direct WSS `rpc.request`, Cloud SSE `device_call.queued`, Cloud long-poll, and APNs wakeup poll.
actor PeerDirectExecutionArbiter {
    static let retentionAfterDeadlineMs: Int64 = 600_000 // D + 10 min
    static let deadlineSkewToleranceMs: Int64 = 15_000 // Matches Android PeerDirectInvocationArbiter clock skew tolerance
    static let maxConcurrentPerDevice = 2
    static let defaultRateLimitPerMinute = 6
    static let interactiveRateLimitPerMinute = 30
    static let rateLimitWindowMs: Int64 = 60_000

    static let iosCallableTools: Set<String> = [
        "block_run", "miniapp_list", "miniapp_read", "miniapp_data_write",
        "device_status",
        "device_clipboard_read",
        "device_clipboard_write",
        "device_media_search",
        "device_media_latest",
        "device_media_read",
        "screen.snapshot",
        "local_calendar_list",
        "local_reminders_list",
    ]

    static let interactiveTools: Set<String> = [
        "device_status",
        "device_wake",
        "android_virtual_screen_run",
        "android_virtual_screen_screenshot",
    ]

    private let persistenceURL: URL?
    private let clockMs: @Sendable () -> Int64
    private let failPersistenceForTesting: @Sendable () -> Bool

    private var records: [String: PeerDirectInvocationRecord] = [:]
    private var runningWaiters: [String: [CheckedContinuation<IOSDeviceCallResultPayload, Never>]] = [:]
    private var rateWindows: [String: [Int64]] = [:] // key = "\(executorId)|\(requesterId)|\(bucket)"

    init(
        persistenceURL: URL? = PeerDirectExecutionArbiter.defaultPersistenceURL(),
        clockMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) },
        failPersistenceForTesting: @escaping @Sendable () -> Bool = { false }
    ) {
        self.persistenceURL = persistenceURL
        self.clockMs = clockMs
        self.failPersistenceForTesting = failPersistenceForTesting
        if let persistenceURL,
           let data = try? Data(contentsOf: persistenceURL),
           var loaded = try? JSONDecoder().decode([String: PeerDirectInvocationRecord].self, from: data) {
            let now = clockMs()
            var mutated = false
            // §5.2: Any unfinished RUNNING record discovered after restart becomes UNKNOWN and MUST NEVER re-execute.
            for (k, var rec) in loaded where rec.state == .running {
                rec.state = .unknown
                rec.updatedAtMs = now
                loaded[k] = rec
                mutated = true
            }
            self.records = loaded
            if mutated {
                if let encoded = try? JSONEncoder().encode(loaded) {
                    try? encoded.write(to: persistenceURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                }
            }
        }
    }

    static func defaultPersistenceURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = support.appendingPathComponent("AmberPeerDirect", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("invocations-v1.json")
    }

    static func maxTimeoutMs(for tool: String) -> Int64 {
        if tool == "screen.snapshot" || tool == "android_virtual_screen_run" || tool == "android_virtual_screen_screenshot" || tool == "mac_run_task" {
            return 60_000
        }
        return 30_000
    }

    static func normalizeInboundArgs(tool: String, args: [String: IOSDeviceToolJSONValue], requesterDeviceId: String?) -> [String: IOSDeviceToolJSONValue] {
        var out = args
        if tool == "screen.snapshot", let req = requesterDeviceId, !req.isEmpty {
            out["targetDeviceId"] = .string(req)
        } else if tool == "android_virtual_screen_screenshot" {
            out["uploadToRelay"] = .bool(false)
        }
        return out
    }

    static func canonicalJSON(_ args: [String: IOSDeviceToolJSONValue]) -> String {
        let obj = args.mapValues(\.jsonAny)
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    /// Unified execution entry for all channels (Direct WSS, Cloud SSE, Cloud long-poll, Cloud APNs wakeup).
    /// Guarantees at-most-once execution for any key `K = (domain, requester, executor, invocationId)` within `D + 600s`.
    func executeDeduplicated(
        domainKey: String,
        requesterDeviceId: String?,
        executorDeviceId: String,
        call: IOSDeviceCallItem,
        isConsentAllowed: @Sendable (String) async -> Bool,
        onAccepted: (@Sendable () async -> Void)? = nil,
        runExecutor: @Sendable (IOSDeviceCallItem) async -> IOSDeviceCallResultPayload
    ) async -> IOSDeviceCallResultPayload {
        pruneExpired(now: clockMs())

        // Legacy call without invocationId runs directly through existing executor semantics (§5.2)
        guard let invocationId = call.invocationId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !invocationId.isEmpty else {
            let normalizedCall = IOSDeviceCallItem(
                callId: call.callId,
                tool: call.tool,
                args: Self.normalizeInboundArgs(tool: call.tool, args: call.args, requesterDeviceId: requesterDeviceId),
                deadlineAt: call.deadlineAt,
                invocationId: nil,
                requesterDeviceId: requesterDeviceId
            )
            return await runExecutor(normalizedCall)
        }

        // §5.2: Reject invocationId when requesterDeviceId is missing/empty
        guard let requester = requesterDeviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !requester.isEmpty else {
            return IOSDeviceCallResultPayload(
                status: "denied",
                result: .object(["code": .string("missing_requester"), "message": .string("缺少已认证的请求设备身份")]),
                durationMs: 0
            )
        }

        guard PeerDirectWireCodec.isValidUUIDv4(invocationId) else {
            return IOSDeviceCallResultPayload(
                status: "error",
                result: .object(["code": .string("invalid_invocation_id"), "message": .string("无效的调用标识")]),
                durationMs: 0
            )
        }

        let normalizedArgs = Self.normalizeInboundArgs(tool: call.tool, args: call.args, requesterDeviceId: requester)
        let canonicalArgs = Self.canonicalJSON(normalizedArgs)
        let dedupKey = "\(domainKey)|\(requester)|\(executorDeviceId)|\(invocationId)"

        // The consent lookup can suspend. Keep lookup of K through durable claim in one actor turn.
        let allowed = await isConsentAllowed(call.tool)
        let now = clockMs()
        // Check existing record for K first (before rate limit & concurrency)
        if var existing = records[dedupKey] {
            guard existing.tool == call.tool,
                  existing.canonicalArgsJSON == canonicalArgs,
                  existing.deadlineAt == call.deadlineAt else {
                return IOSDeviceCallResultPayload(
                    status: "error",
                    result: .object(["code": .string("invocation_conflict"), "message": .string("同一调用标识对应的请求内容或截止时间不一致")]),
                    durationMs: 0
                )
            }

            switch existing.state {
            case .running:
                if now >= existing.deadlineAt {
                    existing.state = .unknown
                    existing.updatedAtMs = now
                    records[dedupKey] = existing
                    _ = persist()
                    return IOSDeviceCallResultPayload(
                        status: "error",
                        result: .object(["code": .string("invocation_unknown"), "message": .string("暂时无法确认执行结果")]),
                        durationMs: 0
                    )
                }
                guard allowed else {
                    return IOSDeviceCallResultPayload(status: "denied", result: .object([:]), durationMs: 0)
                }
                await onAccepted?()
                // The winner may have finished (or been pruned) while we were sending accepted.
                guard let current = records[dedupKey] else {
                    return IOSDeviceCallResultPayload(
                        status: "error",
                        result: .object(["code": .string("invocation_unknown"), "message": .string("暂时无法确认执行结果")]),
                        durationMs: 0
                    )
                }
                if current.state != .running {
                    return decodeStoredPayload(current)
                }
                return await waitForRunningCompletion(key: dedupKey)

            case .terminal:
                // §5.2: Re-verify current consent before replaying cached result
                guard allowed else {
                    return IOSDeviceCallResultPayload(
                        status: "denied",
                        result: .object(["code": .string("device_denied"), "message": .string("目标设备已关闭该能力授权")]),
                        durationMs: 0
                    )
                }
                return decodeStoredPayload(existing)

            case .unknown:
                return IOSDeviceCallResultPayload(
                    status: "error",
                    result: .object(["code": .string("invocation_unknown"), "message": .string("暂时无法确认执行结果")]),
                    durationMs: 0
                )
            }
        }

        // UNSEEN: Validate deadline, static tool intersection, consent, concurrency, rate limit
        guard call.deadlineAt > now else {
            return IOSDeviceCallResultPayload(
                status: "error",
                result: .object(["code": .string("device_timeout"), "message": .string("调用已超过截止时间")]),
                durationMs: 0
            )
        }
        let maxWindow = Self.maxTimeoutMs(for: call.tool)
        guard call.deadlineAt <= now + maxWindow + Self.deadlineSkewToleranceMs else {
            return IOSDeviceCallResultPayload(
                status: "error",
                result: .object(["code": .string("invalid_deadline_at"), "message": .string("调用截止时间超出上限")]),
                durationMs: 0
            )
        }
        guard Self.iosCallableTools.contains(call.tool) else {
            return IOSDeviceCallResultPayload(
                status: "unsupported",
                result: .object(["code": .string("device_unsupported"), "message": .string("目标设备不支持该工具")]),
                durationMs: 0
            )
        }
        guard allowed else {
            return IOSDeviceCallResultPayload(
                status: "denied",
                result: .object(["code": .string("device_denied"), "message": .string("目标设备未开启对应授权开关")]),
                durationMs: 0
            )
        }

        // Shared concurrency limit: max 2 RUNNING per executor device (§5.2)
        let activeCount = records.values.filter { $0.executorDeviceId == executorDeviceId && $0.state == .running }.count
        if activeCount >= Self.maxConcurrentPerDevice {
            return IOSDeviceCallResultPayload(
                status: "error",
                result: .object(["code": .string("rate_limited"), "message": .string("目标设备当前并发调用已达上限")]),
                durationMs: 0
            )
        }

        // Shared rate limit per (executor, requester, bucket)
        let isInteractive = Self.interactiveTools.contains(call.tool)
        let bucket = isInteractive ? "interactive" : "default"
        let limit = isInteractive ? Self.interactiveRateLimitPerMinute : Self.defaultRateLimitPerMinute
        let rateKey = "\(executorDeviceId)|\(requester)|\(bucket)"
        var window = (rateWindows[rateKey] ?? []).filter { now - $0 < Self.rateLimitWindowMs }
        if window.count >= limit {
            rateWindows[rateKey] = window
            return IOSDeviceCallResultPayload(
                status: "error",
                result: .object(["code": .string("rate_limited"), "message": .string("跨设备调用过于频繁，请稍后再试")]),
                durationMs: 0
            )
        }

        // Persist durable RUNNING BEFORE entering executor! If disk write fails, MUST NOT execute (§5.2).
        let record = PeerDirectInvocationRecord(
            key: dedupKey,
            domainKey: domainKey,
            requesterDeviceId: requester,
            executorDeviceId: executorDeviceId,
            invocationId: invocationId,
            tool: call.tool,
            canonicalArgsJSON: canonicalArgs,
            deadlineAt: call.deadlineAt,
            state: .running,
            status: nil,
            resultJSON: nil,
            durationMs: nil,
            updatedAtMs: now
        )
        records[dedupKey] = record
        guard persist() else {
            records.removeValue(forKey: dedupKey)
            return IOSDeviceCallResultPayload(
                status: "error",
                result: .object(["code": .string("storage_unavailable"), "message": .string("本地状态保存失败，未执行该操作")]),
                durationMs: 0
            )
        }
        window.append(now)
        rateWindows[rateKey] = window

        await onAccepted?()

        let normalizedCall = IOSDeviceCallItem(
            callId: call.callId,
            tool: call.tool,
            args: normalizedArgs,
            deadlineAt: call.deadlineAt,
            invocationId: invocationId,
            requesterDeviceId: requester
        )
        let payload = await runExecutor(normalizedCall)

        // Persist TERMINAL state BEFORE notifying waiters (§5.2)
        let finishNow = clockMs()
        if var completed = records[dedupKey] {
            completed.state = .terminal
            completed.status = payload.status
            completed.resultJSON = try? JSONSerialization.data(withJSONObject: payload.result.jsonAny, options: [.sortedKeys, .fragmentsAllowed])
            if let data = payload.screenshotJPEG, let persistenceURL {
                let file = persistenceURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".jpg")
                do {
                    try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    completed.screenshotFile = file.lastPathComponent
                } catch {
                    // Replay without the unavailable media, never repeat the operation.
                    completed.screenshotFile = nil
                }
            }
            completed.durationMs = payload.durationMs
            completed.updatedAtMs = finishNow
            records[dedupKey] = completed
            if !persist() {
                var uncertain = record
                uncertain.state = .unknown
                records[dedupKey] = uncertain
                let unknown = decodeStoredPayload(uncertain)
                notifyWaiters(key: dedupKey, payload: unknown)
                return unknown
            }
        }
        notifyWaiters(key: dedupKey, payload: payload)
        return payload
    }

    func stateForTesting(key: String) -> PeerDirectInvocationState? {
        records[key]?.state
    }

    /// Maps executor `IOSDeviceCallResultPayload` to client `CrossDeviceCallResponse` matching `DeviceToolMailbox.toClientCallResponseLocked` (§4.2).
    static func mapToClientResponse(invocationId: String, payload: IOSDeviceCallResultPayload) -> CrossDeviceCallResponse {
        let converted = convertResultValue(payload.result)
        let obj = converted.objectValue
        switch payload.status.lowercased() {
        case "ok":
            return CrossDeviceCallResponse(
                callId: invocationId,
                status: "completed",
                result: converted,
                error: nil
            )
        case "denied":
            let msg = extractString(obj, key: "message", maxLen: 240) ?? "目标设备拒绝了此次调用"
            return CrossDeviceCallResponse(
                callId: invocationId,
                status: "failed",
                result: nil,
                error: CrossDeviceCallError(code: "device_denied", message: redactErrorMessage(msg))
            )
        case "unsupported":
            let msg = extractString(obj, key: "message", maxLen: 240) ?? "目标设备不支持该工具"
            return CrossDeviceCallResponse(
                callId: invocationId,
                status: "failed",
                result: nil,
                error: CrossDeviceCallError(code: "device_unsupported", message: redactErrorMessage(msg))
            )
        case "device_locked":
            let msg = extractString(obj, key: "message", maxLen: 240) ?? "目标设备已锁屏，暂时无法执行"
            return CrossDeviceCallResponse(
                callId: invocationId,
                status: "failed",
                result: nil,
                error: CrossDeviceCallError(code: "device_locked", message: redactErrorMessage(msg))
            )
        default:
            let code = extractString(obj, key: "code", maxLen: 64)
                ?? extractString(obj, key: "error", maxLen: 64)
                ?? extractString(obj, key: "reason", maxLen: 64)
                ?? "device_error"
            let msg = extractString(obj, key: "message", maxLen: 240) ?? "目标设备执行失败"
            return CrossDeviceCallResponse(
                callId: invocationId,
                status: "failed",
                result: nil,
                error: CrossDeviceCallError(code: code, message: redactErrorMessage(msg))
            )
        }
    }

    private static func redactErrorMessage(_ message: String) -> String {
        let redacted = IOSCredentialRedactor.redactCredentials(message).trimmingCharacters(in: .whitespacesAndNewlines)
        return redacted.isEmpty ? "目标设备执行失败" : String(redacted.prefix(240))
    }

    private static func convertResultValue(_ value: IOSDeviceToolJSONValue) -> CrossDeviceJSONValue {
        switch value {
        case .string(let s): .string(s)
        case .int(let i): .int(i)
        case .double(let d): .double(d)
        case .bool(let b): .bool(b)
        case .object(let o): .object(o.mapValues(convertResultValue))
        case .array(let a): .array(a.map(convertResultValue))
        case .null: .null
        }
    }

    private static func extractString(_ obj: [String: CrossDeviceJSONValue]?, key: String, maxLen: Int) -> String? {
        guard let raw = obj?[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return String(raw.prefix(maxLen))
    }

    private func waitForRunningCompletion(key: String) async -> IOSDeviceCallResultPayload {
        await withCheckedContinuation { cont in
            runningWaiters[key, default: []].append(cont)
        }
    }

    private func notifyWaiters(key: String, payload: IOSDeviceCallResultPayload) {
        guard let waiters = runningWaiters.removeValue(forKey: key) else { return }
        for w in waiters { w.resume(returning: payload) }
    }

    private func decodeStoredPayload(_ rec: PeerDirectInvocationRecord) -> IOSDeviceCallResultPayload {
        if rec.state == .unknown {
            return IOSDeviceCallResultPayload(status: "error", result: .object([
                "code": .string("invocation_unknown"), "message": .string("暂时无法确认执行结果")
            ]), durationMs: 0)
        }
        let jsonVal: IOSDeviceToolJSONValue
        if let data = rec.resultJSON, let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            jsonVal = .from(jsonObject: obj)
        } else {
            jsonVal = .object([:])
        }
        return IOSDeviceCallResultPayload(
            status: rec.status ?? "error",
            result: jsonVal,
            durationMs: rec.durationMs ?? 0,
            screenshotJPEG: rec.screenshotFile.flatMap { name in
                guard let persistenceURL else { return nil }
                return try? Data(contentsOf: persistenceURL.deletingLastPathComponent().appendingPathComponent(name))
            }
        )
    }

    private func pruneExpired(now: Int64) {
        var mutated = false
        for (k, rec) in records where rec.state != .running {
            if now >= rec.deadlineAt + Self.retentionAfterDeadlineMs {
                if let name = rec.screenshotFile, let persistenceURL {
                    try? FileManager.default.removeItem(at: persistenceURL.deletingLastPathComponent().appendingPathComponent(name))
                }
                records.removeValue(forKey: k)
                mutated = true
            }
        }
        if mutated { _ = persist() }
    }

    private func persist() -> Bool {
        if failPersistenceForTesting() { return false }
        guard let persistenceURL else { return true }
        guard let data = try? JSONEncoder().encode(records) else { return false }
        do {
            try data.write(to: persistenceURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            return false
        }
    }
}

// MARK: - §5.1 Initiator Transparent Routing Owner

struct PeerDirectRoutedCallResult: Equatable, Sendable {
    let invocationId: String
    let usedDirect: Bool
    let usedRedelivery: Bool
    let response: CrossDeviceCallResponse
    let directScreenshotPath: String?
}

struct PeerDirectRoutedFileResult: Equatable, Sendable {
    let usedDirect: Bool
    let transferId: String?
    let byteSize: Int64
}

/// Transparent single-owner router (§5.1) for RPC calls, screenshots, and file transfers.
actor PeerDirectRouter {
    static let connectAndAcceptBudgetMs: Int64 = 1_200

    private struct PendingDirectRPC {
        let invocationId: String
        let peerDeviceId: String
        let deadlineAt: Int64
        let tool: String
        var disconnected = false
        var accepted: Bool = false
        var terminalResponse: (CrossDeviceCallResponse, String?)?
        var acceptContinuation: CheckedContinuation<Bool, Never>?
        var acceptTimeoutTask: Task<Void, Never>?
        var terminalContinuation: CheckedContinuation<(CrossDeviceCallResponse, String?)?, Never>?
        var terminalTimeoutTask: Task<Void, Never>?
        var onProgress: (@Sendable (PeerDirectRPCProgressFrame) async -> Void)?
    }

    let sessionManager: PeerDirectSessionManager
    let transferManager: PeerDirectTransferManager
    let clockMs: @Sendable () -> Int64
    let monotonicMs: @Sendable () -> Int64

    private var pendingByInvocationId: [String: PendingDirectRPC] = [:]
    private var activeDomainKey: String = ""

    init(
        sessionManager: PeerDirectSessionManager,
        transferManager: PeerDirectTransferManager,
        clockMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) },
        monotonicMs: @escaping @Sendable () -> Int64 = { Int64(ProcessInfo.processInfo.systemUptime * 1_000) }
    ) {
        self.sessionManager = sessionManager
        self.transferManager = transferManager
        self.clockMs = clockMs
        self.monotonicMs = monotonicMs
    }

    func setActiveDomainKey(_ key: String) {
        activeDomainKey = key
    }

    // MARK: - Inbound RPC Response / Progress Handling

    func handleInboundProgress(_ frame: PeerDirectRPCProgressFrame, fromPeer peerId: String) async {
        guard var pending = pendingByInvocationId[frame.invocationId],
              pending.peerDeviceId == peerId else { return }
        pending.accepted = true
        let acceptCont = pending.acceptContinuation
        pending.acceptContinuation = nil
        pending.acceptTimeoutTask?.cancel()
        pending.acceptTimeoutTask = nil
        let progressCb = pending.onProgress
        pendingByInvocationId[frame.invocationId] = pending
        acceptCont?.resume(returning: true)
        await progressCb?(frame)
    }

    private static let screenshotCapableTools: Set<String> = [
        "screen.snapshot", "android_virtual_screen_screenshot", "android_virtual_screen_run",
    ]

    func acceptsScreenshot(invocationId: String, fromPeer peerId: String) -> Bool {
        guard let pending = pendingByInvocationId[invocationId] else { return false }
        return pending.peerDeviceId == peerId && pending.terminalResponse == nil && !pending.disconnected
            && pending.deadlineAt > clockMs()
            && Self.screenshotCapableTools.contains(pending.tool)
    }

    func handleInboundResponse(_ frame: PeerDirectRPCResponseFrame, fromPeer peerId: String) async {
        var screenshotPath: String?
        if let transferId = frame.transferId,
           let pending = pendingByInvocationId[frame.invocationId],
           pending.peerDeviceId == peerId, pending.terminalResponse == nil,
           Self.screenshotCapableTools.contains(pending.tool),
           let receipt = await transferManager.committedScreenshotReceipt(
               domainKey: activeDomainKey, senderDeviceId: peerId, transferId: transferId
           ), receipt.invocationId == frame.invocationId {
            screenshotPath = receipt.localPath
        }
        // Re-read after the actor hop so a timeout cannot leave a stale continuation.
        guard var pending = pendingByInvocationId[frame.invocationId], pending.terminalResponse == nil,
              pending.peerDeviceId == peerId else { return }
        pending.accepted = true
        let acceptCont = pending.acceptContinuation
        pending.acceptContinuation = nil
        pending.acceptTimeoutTask?.cancel()
        pending.acceptTimeoutTask = nil
        if frame.response.status == "pending" {
            pendingByInvocationId[frame.invocationId] = pending
            acceptCont?.resume(returning: true)
            return
        }

        let resolvedResponse = Self.attachDirectScreenshotIfPresent(
            frame.response,
            transferId: frame.transferId,
            screenshotPath: screenshotPath
        )
        pending.terminalResponse = (resolvedResponse, screenshotPath)
        let termCont = pending.terminalContinuation
        pending.terminalContinuation = nil
        pending.terminalTimeoutTask?.cancel()
        pending.terminalTimeoutTask = nil
        pendingByInvocationId[frame.invocationId] = pending
        acceptCont?.resume(returning: true)
        termCont?.resume(returning: (resolvedResponse, screenshotPath))
    }

    func handlePeerDisconnected(_ peerId: String) {
        for (invId, var pending) in pendingByInvocationId where pending.peerDeviceId == peerId {
            pending.disconnected = true
            let aCont = pending.acceptContinuation
            let tCont = pending.terminalContinuation
            pending.acceptContinuation = nil
            pending.terminalContinuation = nil
            pending.acceptTimeoutTask?.cancel()
            pending.acceptTimeoutTask = nil
            pending.terminalTimeoutTask?.cancel()
            pending.terminalTimeoutTask = nil
            pendingByInvocationId[invId] = pending
            aCont?.resume(returning: false)
            tCont?.resume(returning: nil)
        }
    }

    // MARK: - §5.1 Single-Owner Transparent RPC Invocation

    func invokeDeviceCall(
        targetDeviceId: String,
        request: CrossDeviceCallRequest,
        invocationId: String = UUID().uuidString.lowercased(),
        upstreamDeadlineAtMs: Int64? = nil,
        onProgress: (@Sendable (PeerDirectRPCProgressFrame) async -> Void)? = nil,
        onDeferredResult: (@Sendable (PeerDirectRoutedCallResult) async -> Void)? = nil,
        legacyCloudInvoke: @escaping @Sendable (CrossDeviceCallRequest) async throws -> CrossDeviceCallResponse,
        cloudRedeliveryInvoke: @escaping @Sendable (_ invocationId: String, _ deadlineAt: Int64, _ peerRequest: CrossDeviceCallRequest) async throws -> CrossDeviceCallResponse
    ) async -> PeerDirectRoutedCallResult {
        // The caller's synchronous wait and the operation lifetime are independent.
        let deadline = min(upstreamDeadlineAtMs ?? Int64.max, clockMs() + PeerDirectExecutionArbiter.maxTimeoutMs(for: request.tool))
        let operation = Task {
            await routeDeviceCall(targetDeviceId: targetDeviceId, request: request, invocationId: invocationId,
                                  upstreamDeadlineAtMs: deadline, onProgress: onProgress,
                                  legacyCloudInvoke: legacyCloudInvoke, cloudRedeliveryInvoke: cloudRedeliveryInvoke)
        }
        let pending = PeerDirectRoutedCallResult(
            invocationId: invocationId, usedDirect: true, usedRedelivery: false,
            response: CrossDeviceCallResponse(callId: invocationId, status: "pending"), directScreenshotPath: nil
        )
        if request.waitSeconds > 0 {
            let (results, signal) = AsyncStream<PeerDirectRoutedCallResult>.makeStream()
            let timeout = Task {
                try await Task.sleep(for: .seconds(request.waitSeconds))
                signal.finish()
            }
            Task {
                signal.yield(await operation.value)
                signal.finish()
            }
            defer { timeout.cancel() }
            for await result in results { return result }
        }
        Task {
            let result = await operation.value
            await onDeferredResult?(result)
        }
        return pending
    }

    private func routeDeviceCall(
        targetDeviceId: String,
        request: CrossDeviceCallRequest,
        invocationId: String = UUID().uuidString.lowercased(),
        upstreamDeadlineAtMs: Int64? = nil,
        onProgress: (@Sendable (PeerDirectRPCProgressFrame) async -> Void)? = nil,
        legacyCloudInvoke: @escaping @Sendable (CrossDeviceCallRequest) async throws -> CrossDeviceCallResponse,
        cloudRedeliveryInvoke: @escaping @Sendable (_ invocationId: String, _ deadlineAt: Int64, _ peerRequest: CrossDeviceCallRequest) async throws -> CrossDeviceCallResponse
    ) async -> PeerDirectRoutedCallResult {
        let routeStartMono = monotonicMs()
        let nowWall = clockMs()
        let deadlineAt = upstreamDeadlineAtMs ?? nowWall + PeerDirectExecutionArbiter.maxTimeoutMs(for: request.tool)
        guard deadlineAt > nowWall else { return Self.unconfirmedResult(invocationId: invocationId) }

        // 1. Check direct eligibility BEFORE requiring cloud client (§1 & §5.1)
        let readyOrConnecting: PeerDirectSession?
        if let existing = await sessionManager.readySession(for: targetDeviceId) {
            readyOrConnecting = existing
        } else if await sessionManager.hasTrustedPeer(targetDeviceId) {
            let elapsed = monotonicMs() - routeStartMono
            let remaining = Self.connectAndAcceptBudgetMs - elapsed
            if remaining > 0 {
                readyOrConnecting = await sessionManager.waitForReadySession(peerDeviceId: targetDeviceId, budgetMs: remaining)
            } else {
                readyOrConnecting = nil
            }
        } else {
            readyOrConnecting = nil
        }

        // Zero-send path: no direct session ready within 1.2s budget -> cancel direct eligibility, use legacy Cloud POST
        guard let session = readyOrConnecting else {
            return await runLegacyCloudFallback(invocationId: invocationId, request: request, legacyCloudInvoke: legacyCloudInvoke)
        }

        // Register pending RPC BEFORE writing to socket so early responses are never missed
        pendingByInvocationId[invocationId] = PendingDirectRPC(
            invocationId: invocationId,
            peerDeviceId: targetDeviceId,
            deadlineAt: deadlineAt,
            tool: request.tool,
            onProgress: onProgress
        )
        await updateActiveRPCCount(for: session, peerId: targetDeviceId)
        defer {
            if let removed = pendingByInvocationId.removeValue(forKey: invocationId) {
                removed.acceptTimeoutTask?.cancel()
                removed.terminalTimeoutTask?.cancel()
            }
            Task { [weak self] in
                await self?.updateActiveRPCCount(for: session, peerId: targetDeviceId)
            }
        }

        // Check remaining budget before handing to socket write
        if monotonicMs() - routeStartMono >= Self.connectAndAcceptBudgetMs {
            // Still zero-send!
            return await runLegacyCloudFallback(invocationId: invocationId, request: request, legacyCloudInvoke: legacyCloudInvoke)
        }

        let wireReq = PeerDirectRPCRequestFrame(
            invocationId: invocationId,
            deadlineAt: deadlineAt,
            request: request
        )
        // A stalled socket write also consumes the 1.2 s budget.
        let write = Task {
            do { try await session.sendText(.rpcRequest(wireReq)) }
            catch { timeoutAcceptWaiter(invocationId: invocationId) }
        }
        defer { write.cancel() }

        // Once handed to socket write: wait for first accepted/progress/response within remaining 1,200 ms budget
        let remainingAcceptBudget = max(10, Self.connectAndAcceptBudgetMs - (monotonicMs() - routeStartMono))
        let acceptedOrTerminal = await waitForAcceptOrTerminal(invocationId: invocationId, timeoutMs: remainingAcceptBudget)
        if let settled = pendingByInvocationId[invocationId]?.terminalResponse {
            return PeerDirectRoutedCallResult(
                invocationId: invocationId,
                usedDirect: true,
                usedRedelivery: false,
                response: settled.0,
                directScreenshotPath: settled.1
            )
        }

        if !acceptedOrTerminal {
            // 1,200 ms elapsed without accepted/response OR disconnected -> redeliver ONCE via Cloud with SAME I & D!
            return await raceDirectAndCloudRedelivery(
                invocationId: invocationId,
                deadlineAt: deadlineAt,
                request: request,
                cloudRedeliveryInvoke: cloudRedeliveryInvoke
            )
        }

        let waitBudgetMs = max(1, deadlineAt - clockMs())
        if let terminal = await waitForTerminal(invocationId: invocationId, timeoutMs: waitBudgetMs) {
            return PeerDirectRoutedCallResult(
                invocationId: invocationId,
                usedDirect: true,
                usedRedelivery: false,
                response: terminal.0,
                directScreenshotPath: terminal.1
            )
        }

        guard pendingByInvocationId[invocationId]?.disconnected == true else {
            return Self.unconfirmedResult(invocationId: invocationId)
        }
        return await runCloudRedelivery(invocationId: invocationId, deadlineAt: deadlineAt,
                                        request: request, cloudRedeliveryInvoke: cloudRedeliveryInvoke)
    }

    // MARK: - §5.1 File Transfer Routing

    func sendFileDirect(
        targetDeviceId: String,
        source: any PeerDirectByteSource,
        filename: String,
        mimeType: String,
        transferId: String = UUID().uuidString.lowercased()
    ) async throws -> PeerDirectRoutedFileResult {
        let routeStartMono = monotonicMs()
        let session: PeerDirectSession?
        if let existing = await sessionManager.readySession(for: targetDeviceId) {
            session = existing
        } else if await sessionManager.hasTrustedPeer(targetDeviceId) {
            session = await sessionManager.waitForReadySession(peerDeviceId: targetDeviceId, budgetMs: Self.connectAndAcceptBudgetMs)
        } else {
            session = nil
        }
        guard let session else {
            throw PeerDirectTransferError.notConnected
        }
        let initBudget = max(100, Self.connectAndAcceptBudgetMs - (monotonicMs() - routeStartMono))
        let tid = try await transferManager.sendTransfer(
            peerDeviceId: targetDeviceId,
            transferId: transferId,
            kind: .file,
            filename: filename,
            mimeType: mimeType,
            source: source,
            initReadyBudgetMs: initBudget,
            sendText: { frame in try await session.sendText(frame) },
            sendBinary: { frame in try await session.sendBinary(frame) }
        )
        return PeerDirectRoutedFileResult(usedDirect: true, transferId: tid, byteSize: source.sizeBytes)
    }

    // MARK: - Private Routing Helpers

    private func runLegacyCloudFallback(
        invocationId: String,
        request: CrossDeviceCallRequest,
        legacyCloudInvoke: @Sendable (CrossDeviceCallRequest) async throws -> CrossDeviceCallResponse
    ) async -> PeerDirectRoutedCallResult {
        do {
            let response = try await legacyCloudInvoke(request)
            return PeerDirectRoutedCallResult(
                invocationId: invocationId,
                usedDirect: false,
                usedRedelivery: false,
                response: response,
                directScreenshotPath: nil
            )
        } catch {
            return PeerDirectRoutedCallResult(
                invocationId: invocationId,
                usedDirect: false,
                usedRedelivery: false,
                response: CrossDeviceCallResponse(
                    callId: "",
                    status: "failed",
                    result: nil,
                    error: CrossDeviceCallError(code: "call_failed", message: error.localizedDescription)
                ),
                directScreenshotPath: nil
            )
        }
    }

    private func raceDirectAndCloudRedelivery(
        invocationId: String,
        deadlineAt: Int64,
        request: CrossDeviceCallRequest,
        cloudRedeliveryInvoke: @escaping @Sendable (_ invocationId: String, _ deadlineAt: Int64, _ peerRequest: CrossDeviceCallRequest) async throws -> CrossDeviceCallResponse
    ) async -> PeerDirectRoutedCallResult {
        if let directSettled = pendingByInvocationId[invocationId]?.terminalResponse {
            return PeerDirectRoutedCallResult(
                invocationId: invocationId,
                usedDirect: true,
                usedRedelivery: false,
                response: directSettled.0,
                directScreenshotPath: directSettled.1
            )
        }
        guard clockMs() < deadlineAt else {
            return Self.unconfirmedResult(invocationId: invocationId)
        }
        if pendingByInvocationId[invocationId]?.disconnected == true {
            return await runCloudRedelivery(
                invocationId: invocationId,
                deadlineAt: deadlineAt,
                request: request,
                cloudRedeliveryInvoke: cloudRedeliveryInvoke
            )
        }

        // Direct link is still alive past the 1.2 s accept budget: race direct completion vs single Cloud redelivery (§5.1).
        let (stream, continuation) = AsyncStream<PeerDirectRoutedCallResult>.makeStream()
        let remainingMs = max(1, deadlineAt - clockMs())

        let directTask = Task { [weak self] in
            guard let self else {
                continuation.finish()
                return
            }
            if let terminal = await self.waitForTerminal(invocationId: invocationId, timeoutMs: remainingMs) {
                continuation.yield(
                    PeerDirectRoutedCallResult(
                        invocationId: invocationId,
                        usedDirect: true,
                        usedRedelivery: true,
                        response: terminal.0,
                        directScreenshotPath: terminal.1
                    )
                )
            } else {
                continuation.yield(Self.unconfirmedResult(invocationId: invocationId))
            }
        }

        let cloudTask = Task { [weak self] in
            guard let self else {
                continuation.finish()
                return
            }
            let cloudResult = await self.runCloudRedelivery(
                invocationId: invocationId,
                deadlineAt: deadlineAt,
                request: request,
                cloudRedeliveryInvoke: cloudRedeliveryInvoke
            )
            continuation.yield(cloudResult)
        }

        defer {
            directTask.cancel()
            cloudTask.cancel()
            timeoutTerminalWaiter(invocationId: invocationId)
            continuation.finish()
        }

        var firstUnconfirmed: PeerDirectRoutedCallResult?
        var receivedCount = 0
        for await candidate in stream {
            receivedCount += 1
            if let directSettled = pendingByInvocationId[invocationId]?.terminalResponse {
                return PeerDirectRoutedCallResult(
                    invocationId: invocationId,
                    usedDirect: true,
                    usedRedelivery: true,
                    response: directSettled.0,
                    directScreenshotPath: directSettled.1
                )
            }
            if candidate.response.error?.code != "result_unconfirmed" {
                return candidate
            }
            firstUnconfirmed = candidate
            if receivedCount >= 2 {
                break
            }
        }
        return firstUnconfirmed ?? Self.unconfirmedResult(invocationId: invocationId)
    }

    private func runCloudRedelivery(
        invocationId: String,
        deadlineAt: Int64,
        request: CrossDeviceCallRequest,
        cloudRedeliveryInvoke: @Sendable (_ invocationId: String, _ deadlineAt: Int64, _ peerRequest: CrossDeviceCallRequest) async throws -> CrossDeviceCallResponse
    ) async -> PeerDirectRoutedCallResult {
        guard clockMs() < deadlineAt else {
            return Self.unconfirmedResult(invocationId: invocationId)
        }
        do {
            let response = try await cloudRedeliveryInvoke(invocationId, deadlineAt, request)
            // Legacy server rejection or target unsupported dedup -> preserve original I & show "暂时无法确认结果" (§5.1)
            if response.status == "failed",
               let code = response.error?.code,
               ["peer_direct_unsupported", "invalid_tool", "invalid_call_request", "invocation_unknown"].contains(code) {
                return Self.unconfirmedResult(invocationId: invocationId)
            }
            return PeerDirectRoutedCallResult(
                invocationId: invocationId,
                usedDirect: false,
                usedRedelivery: true,
                response: response,
                directScreenshotPath: nil
            )
        } catch {
            // Unknown server rejection (400/404) or both offline -> preserve original I, never auto-retry with new I
            return Self.unconfirmedResult(invocationId: invocationId)
        }
    }

    private static func unconfirmedResult(invocationId: String) -> PeerDirectRoutedCallResult {
        PeerDirectRoutedCallResult(
            invocationId: invocationId,
            usedDirect: false,
            usedRedelivery: true,
            response: CrossDeviceCallResponse(
                callId: invocationId,
                status: "failed",
                result: nil,
                error: CrossDeviceCallError(code: "result_unconfirmed", message: "暂时无法确认结果")
            ),
            directScreenshotPath: nil
        )
    }

    /// §4.2: Links delivered local binary JPEG into `response.result.screenshot.imageRef` without fabricating a `relayId`.
    /// If control succeeded but screenshot transfer failed, marks image unavailable without re-running control.
    static func attachDirectScreenshotIfPresent(
        _ response: CrossDeviceCallResponse,
        transferId: String?,
        screenshotPath: String?
    ) -> CrossDeviceCallResponse {
        guard response.status == "completed",
              let transferId, !transferId.isEmpty else {
            return response
        }
        var updated = response
        var obj = response.result?.objectValue ?? [:]
        var screenshotObj = obj["screenshot"]?.objectValue ?? [:]
        if let screenshotPath, !screenshotPath.isEmpty {
            updated.localScreenshotPath = screenshotPath
            screenshotObj["imageRef"] = .string(screenshotPath)
            screenshotObj["mimeType"] = .string("image/jpeg")
            screenshotObj["directTransferId"] = .string(transferId)
            // Never synthesize a fake cloud relayId (§4.2)
            screenshotObj.removeValue(forKey: "relayId")
            obj["screenshot"] = .object(screenshotObj)
        } else {
            screenshotObj["imageUnavailable"] = .bool(true)
            screenshotObj["message"] = .string("操作已执行，但画面未送达")
            obj["screenshot"] = .object(screenshotObj)
        }
        updated.result = .object(obj)
        return updated
    }

    private func waitForAcceptOrTerminal(invocationId: String, timeoutMs: Int64) async -> Bool {
        if pendingByInvocationId[invocationId]?.disconnected == true { return false }
        if let pending = pendingByInvocationId[invocationId], pending.accepted || pending.terminalResponse != nil {
            return true
        }
        return await withCheckedContinuation { cont in
            guard var pending = pendingByInvocationId[invocationId] else {
                cont.resume(returning: false)
                return
            }
            pending.acceptContinuation = cont
            pending.acceptTimeoutTask?.cancel()
            pending.acceptTimeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(max(10, timeoutMs))))
                guard !Task.isCancelled else { return }
                await self?.timeoutAcceptWaiter(invocationId: invocationId)
            }
            pendingByInvocationId[invocationId] = pending
        }
    }

    private func timeoutAcceptWaiter(invocationId: String) {
        guard var pending = pendingByInvocationId[invocationId], let cont = pending.acceptContinuation else { return }
        pending.acceptContinuation = nil
        pending.acceptTimeoutTask?.cancel()
        pending.acceptTimeoutTask = nil
        pendingByInvocationId[invocationId] = pending
        cont.resume(returning: pending.accepted || pending.terminalResponse != nil)
    }

    private func waitForTerminal(invocationId: String, timeoutMs: Int64) async -> (CrossDeviceCallResponse, String?)? {
        if let settled = pendingByInvocationId[invocationId]?.terminalResponse {
            return settled
        }
        if pendingByInvocationId[invocationId]?.disconnected == true { return nil }
        return await withCheckedContinuation { cont in
            guard var pending = pendingByInvocationId[invocationId] else {
                cont.resume(returning: nil)
                return
            }
            pending.terminalContinuation = cont
            pending.terminalTimeoutTask?.cancel()
            pending.terminalTimeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(max(10, timeoutMs))))
                guard !Task.isCancelled else { return }
                await self?.timeoutTerminalWaiter(invocationId: invocationId)
            }
            pendingByInvocationId[invocationId] = pending
        }
    }

    private func timeoutTerminalWaiter(invocationId: String) {
        guard var pending = pendingByInvocationId[invocationId], let cont = pending.terminalContinuation else { return }
        pending.terminalContinuation = nil
        pending.terminalTimeoutTask?.cancel()
        pending.terminalTimeoutTask = nil
        pendingByInvocationId[invocationId] = pending
        cont.resume(returning: pending.terminalResponse)
    }

    private func updateActiveRPCCount(for session: PeerDirectSession, peerId: String) async {
        let count = pendingByInvocationId.values.filter { $0.peerDeviceId == peerId }.count
        await session.setActiveRPCCount(count)
    }
}

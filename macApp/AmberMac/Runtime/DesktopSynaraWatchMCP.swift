import AppKit
import CryptoKit

/// Synara's paired External MCP surface. Never open a credential file, launch an
/// unconfigured server, or use the internal provider-session gateway.
@MainActor final class DesktopSynaraWatchMCP {
    typealias Receipt = DesktopWatchReceipt
    struct BindingMismatch: LocalizedError {
        var errorDescription: String? { "Synara 项目、线程或隔离工作区不匹配。" }
    }
    struct Message: Decodable {
        let messageId: String
        let role: String
        let text: String
        let truncated: Bool
    }
    struct ThreadDetail: Decodable {
        let threadId: String
        let projectId: String
        let parentThreadId: String?
        // Optional on older Synara versions. Absence is not proof of membership.
        let sourceThreadId: String?
        let workItemId: String?
        let nextCursor: String?
        let status: String
        let latestTurnState: String?
        let envMode: String
        let worktreePath: String?
        let updatedAt: String
        let archived: Bool
        let messages: [Message]
        var state: Receipt.State {
            if archived || status == "interrupted" { return .cancelled }
            switch status {
            case "waiting-for-approval", "waiting-for-user-input": return .permission
            case "working": return .running
            case "error": return .failed
            case "idle" where latestTurnState == "completed": return .finished
            default: return .pending
            }
        }
    }
    private struct Envelope: Decodable {
        struct Part: Decodable { let type: String; let text: String }
        let content: [Part]
        let isError: Bool?
    }
    private struct Accepted: Decodable { let threadId: String; let messageId: String }
    private let manager: DesktopMCPManager
    private let deviceID: String
    private var sending: [UUID: (key: UUID, task: Task<Void, Never>)] = [:]
    private let clock: () -> Date
    private let verification: DesktopWatchAcceptance.Verifier?

    init(manager: DesktopMCPManager, deviceID: String, clock: @escaping () -> Date = Date.init,
         verification: DesktopWatchAcceptance.Verifier? = nil) {
        self.manager = manager
        self.deviceID = deviceID
        self.clock = clock
        self.verification = verification
    }

    func canRead(_ job: DesktopWatchBinding) -> Bool {
        guard let id = job.mcpServerID, manager.hasDiscoveredTool("synara_read_task", serverID: id),
              let server = manager.store.servers.first(where: { $0.id == id && $0.transport == .stdio }) else { return false }
        return zip(server.arguments, server.arguments.dropFirst()).contains { $0 == "mcp" && $1 == "serve" }
    }

    func canSend(_ job: DesktopWatchBinding) -> Bool {
        guard let id = job.mcpServerID, manager.statusByServer[id] == .connected,
              let server = manager.store.servers.first(where: { $0.id == id && $0.enabled && $0.transport == .stdio })
        else { return false }
        return server.tools.contains { $0.name == "synara_send_message" && $0.enabled }
    }

    private func call<T: Decodable>(_ job: DesktopWatchBinding, name: String, args: [String: Any]) async throws -> T {
        guard let id = job.mcpServerID, let server = manager.store.servers.first(where: { $0.id == id }),
              server.enabled, server.transport == .stdio,
              zip(server.arguments, server.arguments.dropFirst()).contains(where: { $0 == "mcp" && $1 == "serve" }),
              server.tools.contains(where: { $0.name == name && $0.enabled }) else {
            throw DesktopRuntimeError.message("请先连接并授权 Synara 外部 MCP。")
        }
        let raw = try JSONSerialization.data(withJSONObject: ["server_id": id.uuidString, "name": name, "arguments": args])
        try Task.checkCancellation()
        let data = try await manager.perform(name: "mcp_call_tool", argumentsJSON: String(decoding: raw, as: UTF8.self))
        try Task.checkCancellation()
        let envelope = try JSONDecoder().decode(Envelope.self, from: Data(data.utf8))
        guard envelope.isError != true, envelope.content.count == 1,
              let part = envelope.content.first, part.type == "text" else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(T.self, from: Data(part.text.utf8))
    }

    private func read(_ thread: String, job: DesktopWatchBinding, cursor: String? = nil) async throws -> ThreadDetail {
        var args: [String: Any] = ["threadId": thread, "messageLimit": thread == job.hubID ? 100 : 1, "maxMessageChars": 512]
        if let cursor { args["cursor"] = cursor }
        let result: ThreadDetail = try await call(job, name: "synara_read_task", args: args)
        guard result.threadId == thread, result.projectId == job.projectID,
              thread == job.hubID ? result.parentThreadId == nil : result.envMode == "worktree"
        else { throw BindingMismatch() }
        return result
    }

    static func digest(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Same key across clients of one integration. Synara deduplicates by integration,
    /// thread and requestId. The accepted user message (not the local send result) names the winner.
    private func prefix(_ job: DesktopWatchBinding) -> String {
        "amber-watch-" + Self.digest(job.hubID + "\n" + job.workItemID)
    }

    func read(_ watch: DesktopTaskWatch) async throws -> Receipt {
        let job = watch.binding
        let hub = try await read(job.hubID, job: job)
        let marker = prefix(job)
        var children: [ThreadDetail] = []
        for id in job.threadIDs { children.append(try await read(id, job: job)) }
        let dates = try ([hub] + children).map { thread in
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(thread.updatedAt) { return date }
            return try Date.ISO8601FormatStyle().parse(thread.updatedAt)
        }
        let revision = Int64((dates.max() ?? .distantPast).timeIntervalSince1970 * 1000)
        var receipt = Receipt(workItemID: job.workItemID, ownerDeviceID: deviceID, revision: revision, hub: hub.state,
                              threads: Dictionary(uniqueKeysWithValues: children.map { ($0.threadId, $0.state) }))
        guard children.allSatisfy({ child in
            let origins = [child.parentThreadId, child.sourceThreadId].compactMap { $0 }
            return !origins.isEmpty && origins.allSatisfy { $0 == job.hubID } && child.workItemId == job.workItemID
        }) else {
            receipt.readOnlyReason = "工作项与线程归属待核对，仅查看进度"
            return receipt
        }

        var page = hub
        var owners: [String: String] = [:]
        var seen = Set<String>()
        let ownerPrefix = marker + "/owner/"
        while true {
            for message in page.messages where message.role == "user" && message.messageId.hasPrefix("external:") {
                guard message.messageId.count <= 256, DesktopBackgroundWork.redact(message.messageId) == message.messageId else {
                    receipt.readOnlyReason = "认领回执异常，仅查看进度"
                    return receipt
                }
                let header = String(message.text.prefix(256)).components(separatedBy: "\n")[0]
                if header.hasPrefix(ownerPrefix) {
                    let candidate = String(header.dropFirst(ownerPrefix.count))
                    if !candidate.isEmpty && !candidate.contains(where: \.isWhitespace) {
                        owners[candidate] = message.messageId
                    }
                }
                if let pending = watch.awaitingReceipt, header == (pending == marker ? ownerPrefix + deviceID : pending),
                   watch.acceptedMessageID == nil || watch.acceptedMessageID == message.messageId {
                    receipt.acknowledgedRequestID = pending
                }
            }
            guard let cursor = page.nextCursor else { break }
            if (watch.ownerMessageID != nil || !owners.isEmpty) &&
                (watch.awaitingReceipt == nil || receipt.acknowledgedRequestID != nil) { break }
            guard seen.count < 8, seen.insert(cursor).inserted else {
                receipt.readOnlyReason = "历史回执尚未核对完整，仅查看进度"
                return receipt
            }
            page = try await read(job.hubID, job: job, cursor: cursor)
        }
        if let other = owners.keys.first(where: { $0 != deviceID }) {
            receipt.ownerDeviceID = other
            return receipt
        }
        receipt.ownerMessageID = owners[deviceID] ?? watch.ownerMessageID
        guard hub.state != .cancelled, !receipt.threads.values.contains(.cancelled),
              hub.state != .permission, !receipt.threads.values.contains(.permission) else { return receipt }
        if receipt.ownerMessageID == nil {
            receipt.hub = .pending
            if watch.issued[marker] == nil {
                receipt.next = .init(id: marker, action: .dispatch, requiresApproval: true)
            } else { receipt.permissionTool = "尚未确认盯守归属" }
            return receipt
        }
        // Progress and verification both update updatedAt. Only a new repair starts
        // a new verification round, and a receipt must name the whole bound job.
        let repairCount = watch.issued.values.filter { $0 == .repair }.count
        let attempt = Self.digest(([marker, job.targetVersion, job.regression, String(repairCount)] + job.threadIDs.sorted())
            .joined(separator: "\n"))
        receipt.attempt = attempt
        if children.allSatisfy({ $0.state == .finished }), hub.state == .finished, let verification {
            let roots = children.compactMap(\.worktreePath).map { URL(fileURLWithPath: $0) }
            if roots.count == children.count, let proof = await verification(job, attempt) {
                receipt.evidence = await Task.detached(priority: .utility) {
                    proof.checked(for: job, attempt: attempt, excluding: roots)
                }.value
            }
        }
        let phase = receipt.phase(for: job, now: clock())
        if let note = watch.supplementID, !phase.terminal {
            let key = marker + "/supplement/" + note.uuidString
            if watch.issued[key] == nil {
                receipt.next = .init(id: key, action: .supplement, requiresApproval: true)
                return receipt
            }
        }
        if phase == .failed && hub.state != .running && !children.contains(where: { $0.state == .running }) {
            // A still-failed child must not cause another repair on every receipt read.
            let failures = ([hub] + children).filter { $0.state == .failed }.map(\.threadId).sorted()
            let failureKey = failures.isEmpty ? attempt : Self.digest(failures.joined(separator: "\n"))
            receipt.next = .init(id: marker + "/repair/" + failureKey, action: .repair, requiresApproval: true)
        } else if phase == .acceptance {
            receipt.next = .init(id: marker + "/verify/" + attempt, action: .verify, requiresApproval: true)
        }
        return receipt
    }

    func instruction(_ request: Receipt.Request, watch: DesktopTaskWatch) -> String {
        let job = watch.binding
        let target = "任务 \(job.workItemID)，目标 \(job.targetVersion)，回归 \(job.regression)，启动观察 \(job.observationSeconds) 秒。"
        switch request.action {
        case .dispatch:
            return "\(request.id)/owner/\(deviceID)\n由这台 Mac 负责跟进。请核对已有委托与派工，不要重复创建任务。\(target)"
        case .supplement:
            return "\(request.id)\n原委托补充：\(watch.supplement ?? "")"
        case .repair:
            return "\(request.id)\n请在原授权范围内修复失败的子任务并重新构建、回归与运行观察。\(target)"
        case .verify:
            let attempt = request.id.components(separatedBy: "/").last ?? ""
            return "\(request.id)\n请补齐真实验收证据。\(target) 轮次 \(attempt)。须由独立检测器核验安装目标、回归和观察结果，缺证据保持待验收。"
        default: return ""
        }
    }

    enum SendResult {
        case accepted(String), notSent, unknown
    }

    func send(_ request: Receipt.Request, watch: DesktopTaskWatch, valid: @escaping @MainActor () -> Bool,
              completion: @escaping @MainActor (SendResult) -> Void) {
        let message = instruction(request, watch: watch)
        guard !message.isEmpty, sending[watch.id] == nil else { completion(.notSent); return }
        let key = UUID()
        let task = Task {
            defer { if sending[watch.id]?.key == key { sending[watch.id] = nil } }
            guard !Task.isCancelled, valid(), canSend(watch.binding) else { completion(.notSent); return }
            do {
                let reply: Accepted = try await call(watch.binding, name: "synara_send_message",
                    args: ["threadId": watch.binding.hubID, "requestId": request.id, "message": message])
                guard reply.threadId == watch.binding.hubID, reply.messageId.hasPrefix("external:"),
                      reply.messageId.count <= 256, DesktopBackgroundWork.redact(reply.messageId) == reply.messageId
                else { completion(.unknown); return }
                completion(.accepted(reply.messageId))
            } catch is DesktopBlockFailure { completion(.notSent) }
            catch is DesktopRuntimeError { completion(.notSent) }
            catch { completion(.unknown) } // timeout, lost response, cancellation after dispatch
        }
        sending[watch.id] = (key, task)
    }

    func cancel(_ id: UUID) { sending.removeValue(forKey: id)?.task.cancel() }
}

/// Only a host-owned verifier can supply this value. The external protocol has no
/// trusted install/launch attestation today. Never load proof or run a binary from
/// a worker-supplied path, even if the worker's report and file hash agree.
struct DesktopWatchAcceptance: Sendable {
    typealias Verifier = @MainActor (DesktopWatchBinding, String) async -> DesktopWatchAcceptance?
    let binding: DesktopWatchBinding
    let installedExecutable: URL
    let buildSHA256: String
    let runningPID: pid_t
    let runningSHA256: String
    let testsPassed: Bool
    let evidence: DesktopWatchReceipt.Evidence

    func checked(for job: DesktopWatchBinding, attempt: String, excluding roots: [URL]) -> DesktopWatchReceipt.Evidence? {
        let file = installedExecutable.standardizedFileURL.resolvingSymlinksInPath()
        guard binding == job, evidence.attempt == attempt, evidence.installedVersion == job.targetVersion,
              evidence.regression == job.regression, runningSHA256 == buildSHA256,
              let app = NSRunningApplication(processIdentifier: runningPID), !app.isTerminated,
              app.executableURL?.standardizedFileURL.resolvingSymlinksInPath().path == file.path,
              job.targetVersion.count != 64 || job.targetVersion.lowercased() == buildSHA256,
              !roots.contains(where: { file.path.hasPrefix($0.standardizedFileURL.resolvingSymlinksInPath().path + "/") }),
              FileManager.default.isExecutableFile(atPath: file.path),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let bytes = try? Data(contentsOf: file, options: .mappedIfSafe), !bytes.isEmpty,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == buildSHA256
        else { return nil }
        return .init(attempt: attempt, installedVersion: evidence.installedVersion, regression: evidence.regression,
                     passed: testsPassed && evidence.passed, launchedAt: evidence.launchedAt,
                     observedThrough: evidence.observedThrough, relatedErrors: evidence.relatedErrors)
    }
}

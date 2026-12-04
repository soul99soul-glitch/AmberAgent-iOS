import Foundation

/// Fixed Gmail REST method whitelist for community `gws` CLI in M1.
/// Model inputs can never pick arbitrary CLI commands, accounts, or write methods.
enum DesktopGWSMethod: String, Sendable, Equatable, CaseIterable {
    case messagesList = "users.messages.list"
    case messagesGet = "users.messages.get"
    case historyList = "users.history.list"
    case getProfile = "users.getProfile"

    /// Fixed argv prefix passed directly to `Foundation.Process` (never via a shell).
    var argvSubcommand: [String] {
        switch self {
        case .messagesList: ["gmail", "users", "messages", "list"]
        case .messagesGet: ["gmail", "users", "messages", "get"]
        case .historyList: ["gmail", "users", "history", "list"]
        case .getProfile: ["gmail", "users", "getProfile"]
        }
    }
}

struct DesktopProcessInvocation: Equatable, Sendable {
    let executablePath: String
    let arguments: [String]
    let environment: [String: String]
    let timeoutSeconds: TimeInterval
    let maxStdoutBytes: Int
    let maxStderrBytes: Int
}

struct DesktopProcessOutput: Equatable, Sendable {
    let exitCode: Int32
    let stdout: Data
    let stderr: Data
    let timedOut: Bool
    let stdoutTruncated: Bool
}

protocol DesktopDirectProcessExecuting: Sendable {
    func run(_ invocation: DesktopProcessInvocation) async throws -> DesktopProcessOutput
}

/// Launches an absolute binary directly via `Foundation.Process` with a fixed argv array,
/// restricted environment, bounded stdout/stderr pipes, and hard deadline termination.
/// Never invokes `/bin/zsh`, `/bin/sh`, or `DesktopCommandRunner`.
struct DesktopFoundationProcessExecutor: DesktopDirectProcessExecuting {
    private static let forbiddenShellBasenames: Set<String> = ["sh", "zsh", "bash", "dash", "csh", "tcsh", "fish", "env"]

    static func validateExecutablePath(_ path: String) throws -> URL {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"), !trimmed.contains("\u{0}") else {
            throw DesktopGWSAdapterError.invalidExecutable("gws 路径必须为绝对路径")
        }
        let url = URL(fileURLWithPath: trimmed).standardizedFileURL
        let base = url.lastPathComponent.lowercased()
        guard !forbiddenShellBasenames.contains(base) else {
            throw DesktopGWSAdapterError.invalidExecutable("严禁通过 shell 启动 Gmail 适配器")
        }
        return url
    }

    func run(_ invocation: DesktopProcessInvocation) async throws -> DesktopProcessOutput {
        let executableURL = try Self.validateExecutablePath(invocation.executablePath)
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw DesktopGWSAdapterError.binaryMissing(executableURL.path)
        }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = executableURL
                process.arguments = invocation.arguments
                process.environment = invocation.environment
                process.standardInput = FileHandle.nullDevice

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                final class DrainState: @unchecked Sendable {
                    private let lock = NSLock()
                    private var stdoutBuf = Data()
                    private var stderrBuf = Data()
                    private var stdoutTruncated = false
                    private var timedOut = false
                    private var finished = false

                    func appendStdout(_ chunk: Data, limit: Int) {
                        lock.lock()
                        let remaining = limit - stdoutBuf.count
                        if remaining > 0 {
                            stdoutBuf.append(chunk.prefix(remaining))
                        }
                        if chunk.count > max(0, remaining) {
                            stdoutTruncated = true
                        }
                        lock.unlock()
                    }

                    func appendStderr(_ chunk: Data, limit: Int) {
                        lock.lock()
                        let remaining = limit - stderrBuf.count
                        if remaining > 0 {
                            stderrBuf.append(chunk.prefix(remaining))
                        }
                        lock.unlock()
                    }

                    func markTimedOutIfNotFinished() -> Bool {
                        lock.lock()
                        defer { lock.unlock() }
                        if finished { return false }
                        timedOut = true
                        return true
                    }

                    func markFinished() {
                        lock.lock()
                        finished = true
                        lock.unlock()
                    }

                    func snapshot(exitCode: Int32) -> DesktopProcessOutput {
                        lock.lock()
                        defer { lock.unlock() }
                        return DesktopProcessOutput(
                            exitCode: exitCode,
                            stdout: stdoutBuf,
                            stderr: stderrBuf,
                            timedOut: timedOut,
                            stdoutTruncated: stdoutTruncated
                        )
                    }
                }

                let state = DrainState()
                let readGroup = DispatchGroup()
                func startBoundedDrain(_ handle: FileHandle, limit: Int, isStdout: Bool) {
                    readGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        defer { readGroup.leave() }
                        while true {
                            let chunk = handle.availableData
                            if chunk.isEmpty { break }
                            if isStdout {
                                state.appendStdout(chunk, limit: limit)
                            } else {
                                state.appendStderr(chunk, limit: limit)
                            }
                        }
                    }
                }

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: DesktopGWSAdapterError.launchFailed(error.localizedDescription))
                    return
                }

                startBoundedDrain(stdoutPipe.fileHandleForReading, limit: invocation.maxStdoutBytes, isStdout: true)
                startBoundedDrain(stderrPipe.fileHandleForReading, limit: invocation.maxStderrBytes, isStdout: false)

                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
                timer.schedule(deadline: .now() + invocation.timeoutSeconds)
                timer.setEventHandler {
                    guard state.markTimedOutIfNotFinished() else { return }
                    if process.isRunning {
                        process.terminate()
                        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.3) {
                            if process.isRunning {
                                kill(process.processIdentifier, SIGKILL)
                            }
                        }
                    }
                }
                timer.resume()

                process.waitUntilExit()
                state.markFinished()
                timer.cancel()
                readGroup.wait()

                let output = state.snapshot(exitCode: process.terminationStatus)
                continuation.resume(returning: output)
            }
        }
    }
}

enum DesktopGWSAdapterError: Error, Equatable, Sendable {
    case invalidExecutable(String)
    case binaryMissing(String)
    case launchFailed(String)
    case unsupportedVersion
    case timeout
    case deviceLocked
    case reauthRequired(reason: String)
    case policyDenied(reason: String)
    case permissionDenied(reason: String)
    case quotaExceeded(retryAfterSeconds: Int?)
    case rateLimited(retryAfterSeconds: Int?)
    case accountBindingChanged(expected: String, actual: String)
    case historyExpired
    case messageNotFound
    case invalidResponse(String)
    case upstreamError(reason: String)

    var failureCategory: String {
        switch self {
        case .invalidExecutable, .binaryMissing, .launchFailed: "gws_unavailable"
        case .unsupportedVersion: "gws_version_mismatch"
        case .timeout: "timeout"
        case .deviceLocked: "device_locked"
        case .reauthRequired: "invalid_grant"
        case .policyDenied: "policy_denied"
        case .permissionDenied: "permission_denied"
        case .quotaExceeded: "quota_exceeded"
        case .rateLimited: "rate_limited"
        case .accountBindingChanged: "account_binding_changed"
        case .historyExpired: "history_expired"
        case .messageNotFound: "not_found"
        case .invalidResponse: "invalid_response"
        case .upstreamError(let reason): reason
        }
    }

    var retryAfterSeconds: Int? {
        switch self {
        case .quotaExceeded(let retry), .rateLimited(let retry): retry
        default: nil
        }
    }
}

struct DesktopMailSearchFilter: Equatable, Sendable {
    var query: String?
    var from: String?
    var to: String?
    var subject: String?
    var threadId: String?
    var afterEpochSec: Int64?
    var beforeEpochSec: Int64?
    var days: Int = 30
}

struct DesktopMailSearchItem: Equatable, Sendable {
    var mailRef: String
    var threadId: String
    var subject: String
    var from: String
    var date: String
    var receivedAtMs: Int64?

    var jsonObject: [String: Any] {
        var obj: [String: Any] = [
            "mailRef": mailRef,
            "threadId": threadId,
            "subject": subject,
            "from": from,
            "date": date,
        ]
        if let receivedAtMs { obj["receivedAtMs"] = receivedAtMs }
        return obj
    }
}

struct DesktopMailCoverage: Equatable, Sendable {
    var fromEpochSec: Int64
    var toEpochSec: Int64
    var timezone: String
    var hasMore: Bool
    var returnedCount: Int

    var jsonObject: [String: Any] {
        [
            "fromEpochSec": fromEpochSec,
            "toEpochSec": toEpochSec,
            "timezone": timezone,
            "hasMore": hasMore,
            "returnedCount": returnedCount,
        ]
    }
}

struct DesktopMailSearchResult: Equatable, Sendable {
    var items: [DesktopMailSearchItem]
    var coverage: DesktopMailCoverage
    var hasMore: Bool
    var truncated: Bool
    var capturedAtMs: Int64

    var jsonObject: [String: Any] {
        [
            "items": items.map(\.jsonObject),
            "coverage": coverage.jsonObject,
            "hasMore": hasMore,
            "truncated": truncated,
            "capturedAtMs": capturedAtMs,
        ]
    }
}

struct DesktopMailWatchFilter: Equatable, Sendable {
    var from: String?
    var subject: String?
    var threadId: String?
    var keywords: [String] = []
}

struct DesktopMailDeltaItem: Equatable, Sendable {
    var mailRef: String
    var threadId: String
    var subject: String
    var from: String
    var date: String
    var receivedAtMs: Int64?
    var excerpt: String
    var changeType: String = "messageAdded"
    var rediscoveredAfterGap: Bool = false

    var jsonObject: [String: Any] {
        var obj: [String: Any] = [
            "mailRef": mailRef,
            "threadId": threadId,
            "subject": subject,
            "from": from,
            "date": date,
            "excerpt": excerpt,
            "changeType": changeType,
            "rediscoveredAfterGap": rediscoveredAfterGap,
        ]
        if let receivedAtMs { obj["receivedAtMs"] = receivedAtMs }
        return obj
    }
}

struct DesktopMailDeltaResult: Equatable, Sendable {
    var historyId: String
    var nextPageToken: String?
    var items: [DesktopMailDeltaItem]
    var skippedUnavailableCount: Int
    var rebuiltFromExpiredHistory: Bool
    var gapDetected: Bool
    var gapFromMs: Int64?
    var gapToMs: Int64?
    var truncated: Bool
    var capturedAtMs: Int64

    var jsonObject: [String: Any] {
        var obj: [String: Any] = [
            "historyId": historyId,
            "items": items.map(\.jsonObject),
            "skippedUnavailableCount": skippedUnavailableCount,
            "rebuiltFromExpiredHistory": rebuiltFromExpiredHistory,
            "gapDetected": gapDetected,
            "truncated": truncated,
            "capturedAtMs": capturedAtMs,
        ]
        if let nextPageToken { obj["nextPageToken"] = nextPageToken }
        if let gapFromMs { obj["gapFromMs"] = gapFromMs }
        if let gapToMs { obj["gapToMs"] = gapToMs }
        return obj
    }
}

struct DesktopMailReadResult: Equatable, Sendable {
    var mailRef: String
    var threadId: String
    var subject: String
    var from: String
    var date: String
    var receivedAtMs: Int64?
    var excerpt: String
    var truncated: Bool
    var capturedAtMs: Int64

    var jsonObject: [String: Any] {
        var obj: [String: Any] = [
            "mailRef": mailRef,
            "threadId": threadId,
            "subject": subject,
            "from": from,
            "date": date,
            "excerpt": excerpt,
            "truncated": truncated,
            "capturedAtMs": capturedAtMs,
        ]
        if let receivedAtMs { obj["receivedAtMs"] = receivedAtMs }
        return obj
    }
}

/// Direct no-shell Gmail adapter backed by a fixed community `gws` executable.
/// Strictly enforces:
/// - Absolute executable path + fixed argv array + JSON `--params` (no shell)
/// - Isolated Amber config directory & restricted environment (no inherited token/proxy overrides)
/// - Fixed method whitelist (`users.messages.list`, `users.messages.get`, `users.getProfile`)
/// - Local sanitization (strips headers, credentials, OTP codes, long reply chains, attachments; clips <= 200 chars)
/// - Explicit account binding verification & structured error mapping
final class DesktopGWSGmailAdapter: Sendable {
    @TaskLocal static var callDeadline: ContinuousClock.Instant?
    static let supportedVersion = "0.22.5"
    static let maxExcerptChars = 200
    static let defaultTimeoutSeconds: TimeInterval = 7.5
    static let maxTimeoutSeconds: TimeInterval = 14.0
    static let maxStdoutBytes = 512 * 1024
    static let maxStderrBytes = 64 * 1024

    let executablePath: String
    let configDirectory: String
    let expectedAccountBinding: String?
    let timeZone: TimeZone
    private let executor: any DesktopDirectProcessExecuting
    private let nowProvider: @Sendable () -> Date

    init(
        executablePath: String,
        configDirectory: String,
        expectedAccountBinding: String? = nil,
        timeZone: TimeZone = .current,
        executor: any DesktopDirectProcessExecuting = DesktopFoundationProcessExecutor(),
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.executablePath = executablePath.hasPrefix("/")
            ? URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().path : executablePath
        self.configDirectory = configDirectory
        self.expectedAccountBinding = expectedAccountBinding?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .nilIfEmpty
        self.timeZone = timeZone
        self.executor = executor
        self.nowProvider = nowProvider
    }

    // MARK: - Restricted environment & argv builders (pure, unit-tested)

    func buildEnvironment() -> [String: String] {
        let home = NSHomeDirectory()
        return [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "HOME": home,
            "LANG": "en_US.UTF-8",
            "TZ": timeZone.identifier,
            "XDG_CONFIG_HOME": configDirectory,
            "GOOGLE_WORKSPACE_CLI_CONFIG_DIR": configDirectory,
            "NO_COLOR": "1",
        ]
    }

    func buildInvocation(
        method: DesktopGWSMethod,
        params: [String: Any],
        timeoutSeconds: TimeInterval = DesktopGWSGmailAdapter.defaultTimeoutSeconds
    ) throws -> DesktopProcessInvocation {
        _ = try DesktopFoundationProcessExecutor.validateExecutablePath(executablePath)
        var boundParams = params
        if method != .getProfile, let expectedAccountBinding {
            // The active gws login can change between getProfile and a subsequent list/get.
            boundParams["userId"] = expectedAccountBinding
        }
        let paramsData = try JSONSerialization.data(withJSONObject: boundParams, options: [.sortedKeys])
        guard let paramsJSON = String(data: paramsData, encoding: .utf8) else {
            throw DesktopGWSAdapterError.invalidResponse("params_encoding_failed")
        }
        return DesktopProcessInvocation(
            executablePath: executablePath,
            arguments: method.argvSubcommand + ["--params", paramsJSON, "--format", "json"],
            environment: buildEnvironment(),
            timeoutSeconds: try Self.processTimeout(timeoutSeconds, deadline: Self.callDeadline),
            maxStdoutBytes: Self.maxStdoutBytes,
            maxStderrBytes: Self.maxStderrBytes
        )
    }

    private static func processTimeout(_ timeoutSeconds: TimeInterval, deadline: ContinuousClock.Instant?) throws -> TimeInterval {
        var clampedTimeout = min(timeoutSeconds, Self.maxTimeoutSeconds)
        if let deadline {
            let remaining = ContinuousClock.now.duration(to: deadline).components
            clampedTimeout = min(clampedTimeout, Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18)
        }
        guard clampedTimeout > 0, !Task.isCancelled else { throw DesktopGWSAdapterError.timeout }
        return clampedTimeout
    }

    private func verifySupportedVersion(timeoutSeconds: TimeInterval) async throws {
        _ = try DesktopFoundationProcessExecutor.validateExecutablePath(executablePath)
        let version = try await executor.run(DesktopProcessInvocation(
            executablePath: executablePath, arguments: ["--version"], environment: ["LANG": "C"],
            timeoutSeconds: try Self.processTimeout(timeoutSeconds, deadline: Self.callDeadline),
            maxStdoutBytes: 1_024, maxStderrBytes: 1_024
        ))
        if version.timedOut { throw DesktopGWSAdapterError.timeout }
        // The release prints its version on the first line and a support notice on the second.
        guard version.exitCode == 0, !version.stdoutTruncated,
              String(decoding: version.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).first == "gws \(Self.supportedVersion)" else {
            throw DesktopGWSAdapterError.unsupportedVersion
        }
    }

    static func buildGmailQuery(
        filter: DesktopMailSearchFilter,
        now: Date
    ) -> (query: String, fromEpochSec: Int64, toEpochSec: Int64) {
        let nowSec = Int64(now.timeIntervalSince1970)
        let days = min(max(1, filter.days), 365)
        let fromSec = filter.afterEpochSec ?? (nowSec - Int64(days) * 86_400)
        let toSec = filter.beforeEpochSec ?? nowSec

        var clauses: [String] = []
        if let from = sanitizeQueryToken(filter.from) {
            clauses.append("from:\(quoteIfNeeded(from))")
        }
        if let to = sanitizeQueryToken(filter.to) {
            clauses.append("to:\(quoteIfNeeded(to))")
        }
        if let subject = sanitizeQueryToken(filter.subject) {
            clauses.append("subject:\(quoteIfNeeded(subject))")
        }
        clauses.append("after:\(fromSec)")
        if let explicitBefore = filter.beforeEpochSec {
            clauses.append("before:\(explicitBefore)")
        }
        if let q = sanitizeQueryToken(filter.query) {
            clauses.append(q)
        }
        return (clauses.joined(separator: " "), fromSec, toSec)
    }

    // MARK: - Operations

    func fetchProfile(timeoutSeconds: TimeInterval = 4.0) async throws -> (email: String, historyId: String) {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeoutSeconds))
        try await verifySupportedVersion(timeoutSeconds: timeoutSeconds)
        let invocation = try buildInvocation(
            method: .getProfile,
            params: ["userId": "me"],
            timeoutSeconds: try Self.processTimeout(timeoutSeconds, deadline: deadline)
        )
        let json = try await runAndDecodeJSON(invocation)
        guard let email = (json["emailAddress"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !email.isEmpty else {
            throw DesktopGWSAdapterError.invalidResponse("missing_profile_email")
        }
        if let expected = expectedAccountBinding, expected != email {
            throw DesktopGWSAdapterError.accountBindingChanged(expected: expected, actual: email)
        }
        let historyId: String
        if let str = json["historyId"] as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            historyId = str.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let num = json["historyId"] as? NSNumber {
            historyId = num.stringValue
        } else {
            historyId = ""
        }
        return (email, historyId)
    }

    func verifyAccountBinding(timeoutSeconds: TimeInterval = 4.0) async throws -> String {
        try await fetchProfile(timeoutSeconds: timeoutSeconds).email
    }

    func search(
        filter: DesktopMailSearchFilter,
        limit: Int = 5,
        timeoutSeconds: TimeInterval = DesktopGWSGmailAdapter.defaultTimeoutSeconds
    ) async throws -> DesktopMailSearchResult {
        let now = nowProvider()
        let capturedAtMs = Int64(now.timeIntervalSince1970 * 1_000)
        let clampedLimit = min(max(1, limit), 5)

        if expectedAccountBinding != nil {
            _ = try await verifyAccountBinding(timeoutSeconds: min(3.0, timeoutSeconds * 0.4))
        } else {
            try await verifySupportedVersion(timeoutSeconds: timeoutSeconds)
        }

        let built = Self.buildGmailQuery(filter: filter, now: now)
        let requestedThread = filter.threadId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let listParams: [String: Any] = [
            "userId": "me",
            "q": built.query,
            "maxResults": clampedLimit,
            "fields": "messages(id,threadId),nextPageToken",
        ]

        let listInvocation = try buildInvocation(
            method: .messagesList,
            params: listParams,
            timeoutSeconds: timeoutSeconds * 0.5
        )
        let listJSON = try await runAndDecodeJSON(listInvocation)
        let hasMore = (listJSON["nextPageToken"] as? String)?.isEmpty == false
        let rawMessages = listJSON["messages"] as? [[String: Any]] ?? []

        // Deduplicate strictly by messageId while preserving threadId separately.
        var seenMessageIDs = Set<String>()
        var targetIDs: [(id: String, threadId: String)] = []
        for entry in rawMessages {
            guard let id = entry["id"] as? String, !id.isEmpty else { continue }
            guard seenMessageIDs.insert(id).inserted else { continue }
            let threadId = (entry["threadId"] as? String) ?? ""
            if let requestedThread, threadId != requestedThread { continue }
            targetIDs.append((id: id, threadId: threadId))
            if targetIDs.count == clampedLimit { break }
        }

        var items: [DesktopMailSearchItem] = []
        var anyTruncated = hasMore
        for entry in targetIDs {
            let getParams: [String: Any] = [
                "userId": "me",
                "id": entry.id,
                "format": "metadata",
                "fields": "id,threadId,internalDate,payload(headers)",
                "metadataHeaders": ["From", "Subject", "Date"],
            ]
            let getInvocation = try buildInvocation(
                method: .messagesGet,
                params: getParams,
                timeoutSeconds: min(3.5, timeoutSeconds * 0.5)
            )
            do {
                let msgJSON = try await runAndDecodeJSON(getInvocation)
                items.append(Self.parseSearchItem(msgJSON, fallbackID: entry.id, fallbackThreadID: entry.threadId))
            } catch DesktopGWSAdapterError.messageNotFound {
                // This page was only partially readable.
                anyTruncated = true
                continue
            }
        }

        let coverage = DesktopMailCoverage(
            fromEpochSec: built.fromEpochSec,
            toEpochSec: built.toEpochSec,
            timezone: timeZone.identifier,
            hasMore: hasMore,
            returnedCount: items.count
        )
        return DesktopMailSearchResult(
            items: items,
            coverage: coverage,
            hasMore: hasMore,
            truncated: anyTruncated,
            capturedAtMs: capturedAtMs
        )
    }

    func read(
        mailRef: String,
        timeoutSeconds: TimeInterval = DesktopGWSGmailAdapter.defaultTimeoutSeconds
    ) async throws -> DesktopMailReadResult {
        let cleanRef = mailRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRef.isEmpty, cleanRef.count <= 128 else {
            throw DesktopGWSAdapterError.invalidResponse("invalid_mail_ref")
        }
        if expectedAccountBinding != nil {
            _ = try await verifyAccountBinding(timeoutSeconds: min(3.0, timeoutSeconds * 0.35))
        } else {
            try await verifySupportedVersion(timeoutSeconds: timeoutSeconds)
        }
        let capturedAtMs = Int64(nowProvider().timeIntervalSince1970 * 1_000)
        let params: [String: Any] = [
            "userId": "me",
            "id": cleanRef,
            "format": "full",
        ]
        let invocation = try buildInvocation(
            method: .messagesGet,
            params: params,
            timeoutSeconds: timeoutSeconds
        )
        let msgJSON = try await runAndDecodeJSON(invocation)
        return Self.parseReadResult(msgJSON, requestedRef: cleanRef, capturedAtMs: capturedAtMs)
    }

    /// Opaque to the cloud. Older checkpoints contain a raw Gmail page token.
    private struct DeltaPosition: Codable {
        struct Recovery: Codable {
            let historyId: String
            let capturedAtMs: Int64
            var scanning: Bool
        }

        var pageToken: String?
        var afterMessageId: String?
        var recovery: Recovery?

        private static let prefix = "amber-delta-v1."

        static func resume(_ token: String?) throws -> Self {
            guard let token, token.hasPrefix(prefix) else { return Self(pageToken: token) }
            guard let data = Data(base64Encoded: String(token.dropFirst(prefix.count))),
                  let position = try? JSONDecoder().decode(Self.self, from: data),
                  position.recovery.map({ $0.capturedAtMs >= 0 && !$0.historyId.isEmpty }) ?? true else {
                throw DesktopGWSAdapterError.invalidResponse("invalid_delta_continuation")
            }
            return position
        }

        func token() throws -> String? {
            if recovery == nil, afterMessageId == nil { return pageToken }
            return Self.prefix + (try JSONEncoder().encode(self)).base64EncodedString()
        }
    }

    func fetchMailDelta(
        startHistoryId: String?,
        continuation: String? = nil,
        filter: DesktopMailWatchFilter,
        lastFullCheckAtMs: Int64? = nil,
        windowStartMs: Int64? = nil,
        windowEndMs: Int64? = nil,
        maxMatches: Int = 5,
        timeoutSeconds: TimeInterval = DesktopGWSGmailAdapter.defaultTimeoutSeconds
    ) async throws -> DesktopMailDeltaResult {
        let profile = try await fetchProfile(timeoutSeconds: min(3.0, timeoutSeconds * 0.35))
        guard !profile.historyId.isEmpty else { throw DesktopGWSAdapterError.invalidResponse("missing_profile_history_id") }
        // Include mail received while reading the recovery baseline in the rescan interval.
        let capturedAtMs = Int64(nowProvider().timeIntervalSince1970 * 1_000)

        var result = DesktopMailDeltaResult(
            historyId: profile.historyId, nextPageToken: nil, items: [], skippedUnavailableCount: 0,
            rebuiltFromExpiredHistory: false, gapDetected: false, truncated: false, capturedAtMs: capturedAtMs
        )
        guard let start = startHistoryId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
            return result // Arm from the current mailbox position.
        }
        guard ([filter.from, filter.subject, filter.threadId].compactMap { $0 } + filter.keywords)
            .contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw DesktopGWSAdapterError.invalidResponse("missing_mail_watch_filter")
        }

        let limit = min(max(1, maxMatches), 5)
        var position = try DeltaPosition.resume(continuation)
        var fromMs = windowStartMs
        var throughMs = windowEndMs
        let page: [String: Any]
        while true {
            let scanning = position.recovery?.scanning == true
            var params: [String: Any] = ["userId": "me"]
            if let recovery = position.recovery {
                result.rebuiltFromExpiredHistory = true
                let snapshot = min(recovery.capturedAtMs, capturedAtMs)
                let desiredStart = lastFullCheckAtMs ?? windowStartMs ?? (snapshot - 72 * 3_600_000)
                let scanStart = max(desiredStart, windowStartMs ?? desiredStart, snapshot - 7 * 86_400_000)
                result.gapDetected = desiredStart < scanStart
                result.gapFromMs = result.gapDetected ? desiredStart : nil
                result.gapToMs = result.gapDetected ? scanStart : nil
                if scanning {
                    fromMs = scanStart
                    let scanEnd = min(windowEndMs ?? snapshot, snapshot)
                    throughMs = scanEnd
                    if scanStart > scanEnd { page = [:]; break }
                    // Gmail query bounds have second precision. Verify the exact interval after get.
                    let search = DesktopMailSearchFilter(
                        query: filter.keywords.joined(separator: " ").nilIfEmpty, from: filter.from,
                        subject: filter.subject, afterEpochSec: scanStart / 1_000 - 1,
                        beforeEpochSec: scanEnd / 1_000 + 1
                    )
                    params["q"] = Self.buildGmailQuery(filter: search, now: Date(timeIntervalSince1970: Double(snapshot) / 1_000)).query
                    params["maxResults"] = limit
                }
            }
            if !scanning {
                params["startHistoryId"] = position.recovery?.historyId ?? start
                params["historyTypes"] = ["messageAdded"]
                params["maxResults"] = 100
            }
            if let token = position.pageToken { params["pageToken"] = token }
            let invocation = try buildInvocation(
                method: scanning ? .messagesList : .historyList, params: params, timeoutSeconds: min(5, timeoutSeconds)
            )
            do {
                page = try await runAndDecodeJSON(invocation)
                break
            } catch let error as DesktopGWSAdapterError {
                if position.pageToken != nil, Self.isRejectedDeltaPage(error) {
                    // The cloud deduplicates replayed messages from the last complete checkpoint.
                    position.pageToken = nil
                    position.afterMessageId = nil
                    continue
                }
                guard !scanning, error == .messageNotFound else { throw error }
                position = DeltaPosition(recovery: .init(historyId: profile.historyId, capturedAtMs: capturedAtMs, scanning: true))
            }
        }

        let scanning = position.recovery?.scanning == true
        let candidates: [[String: Any]]
        if let recovery = position.recovery, scanning {
            candidates = page["messages"] as? [[String: Any]] ?? []
            result.historyId = recovery.historyId
        } else {
            guard let pageHighWater = (page["historyId"] as? String)?.nilIfEmpty ?? (page["historyId"] as? NSNumber)?.stringValue else {
                throw DesktopGWSAdapterError.invalidResponse("missing_history_id")
            }
            result.historyId = pageHighWater
            candidates = (page["history"] as? [[String: Any]] ?? []).flatMap { record in
                (record["messagesAdded"] as? [[String: Any]] ?? []).compactMap { $0["message"] as? [String: Any] }
            }
        }

        var seen = Set<String>()
        let messages = candidates.compactMap { msg -> (id: String, thread: String?)? in
            guard let id = msg["id"] as? String, !id.isEmpty, seen.insert(id).inserted else { return nil }
            return (id, msg["threadId"] as? String)
        }
        // Replay the original page. A disappeared marker restarts the page safely.
        let resumeIndex = position.afterMessageId.flatMap { lastId in
            messages.firstIndex { $0.id == lastId }
        }.map { $0 + 1 } ?? 0
        var reads = 0
        for (id, candidateThread) in messages.dropFirst(resumeIndex) {
            if let thread = filter.threadId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
               let candidateThread, !candidateThread.isEmpty, candidateThread != thread {
                position.afterMessageId = id
                continue
            }
            if result.items.count == limit || reads == 5 {
                result.nextPageToken = try position.token()
                result.truncated = true
                return result
            }
            reads += 1
            let get = try buildInvocation(
                method: .messagesGet, params: ["userId": "me", "id": id, "format": "full"],
                timeoutSeconds: min(3.5, timeoutSeconds)
            )
            do {
                let json = try await runAndDecodeJSON(get)
                let read = Self.parseReadResult(json, requestedRef: id, capturedAtMs: capturedAtMs)
                if Self.matchesWatchFilter(read, filter: filter, message: json) {
                    if fromMs != nil || throughMs != nil, read.receivedAtMs == nil {
                        throw DesktopGWSAdapterError.invalidResponse("missing_internal_date")
                    }
                    if let date = read.receivedAtMs, date < (fromMs ?? .min) || date > (throughMs ?? .max) {
                        position.afterMessageId = id
                        continue
                    }
                    let provenNew = lastFullCheckAtMs.map { (read.receivedAtMs ?? .min) > $0 } ?? false
                    result.items.append(DesktopMailDeltaItem(
                        mailRef: read.mailRef, threadId: read.threadId, subject: read.subject, from: read.from,
                        date: read.date, receivedAtMs: read.receivedAtMs, excerpt: read.excerpt,
                        rediscoveredAfterGap: scanning && !provenNew
                    ))
                }
            } catch DesktopGWSAdapterError.messageNotFound {
                result.skippedUnavailableCount += 1
            }
            position.afterMessageId = id
        }

        position.afterMessageId = nil
        position.pageToken = (page["nextPageToken"] as? String)?.nilIfEmpty
        if position.pageToken == nil {
            if scanning {
                // Scan is durable before catching changes that arrived since the saved profile watermark.
                position.recovery?.scanning = false
            } else {
                position.recovery = nil
            }
        }
        result.nextPageToken = try position.token()
        result.truncated = result.nextPageToken != nil
        return result
    }

    private static func isRejectedDeltaPage(_ error: DesktopGWSAdapterError) -> Bool {
        switch error {
        case .messageNotFound, .upstreamError("http_400"), .upstreamError("invalid_argument"), .upstreamError("bad_request"):
            return true
        default:
            return false
        }
    }

    private static func matchesWatchFilter(_ read: DesktopMailReadResult, filter: DesktopMailWatchFilter, message: [String: Any]) -> Bool {
        let headers = extractSafeHeaders(from: message)
        if let from = filter.from?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmpty {
            let sender = (headers["from"] ?? read.from).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if from.contains("@") {
                func mailbox(_ header: String) -> String {
                    guard header.hasSuffix(">"), let start = header.lastIndex(of: "<") else { return header }
                    return String(header[header.index(after: start)..<header.index(before: header.endIndex)])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                guard mailbox(sender) == mailbox(from) else { return false }
            } else if !sender.contains(from) {
                return false
            }
        }
        let subject = sanitizeHeaderValue(headers["subject"] ?? "", maxChars: .max).lowercased()
        if let query = filter.subject?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmpty,
           !subject.contains(query) { return false }
        if let threadId = filter.threadId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            if read.threadId != threadId { return false }
        }
        let keywords = filter.keywords.compactMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmpty }
        let preview = "\(subject)\n\(read.from)\n\(read.excerpt)".lowercased()
        let missing = keywords.filter { !preview.contains($0) }
        if missing.isEmpty { return true }
        guard read.truncated, let body = extractPlainTextBody(from: message["payload"] as? [String: Any]) else { return false }
        // The 200-character disclosure limit is independent of the local keyword search.
        let fullText = sanitizeExcerpt(body, maxChars: .max).text.lowercased()
        return missing.allSatisfy { fullText.contains($0) }
    }

    // MARK: - Parsing, Sanitization & Error Mapping

    private func runAndDecodeJSON(_ invocation: DesktopProcessInvocation) async throws -> [String: Any] {
        let output = try await executor.run(invocation)
        if output.timedOut {
            throw DesktopGWSAdapterError.timeout
        }
        if output.exitCode != 0 {
            throw Self.mapError(exitCode: output.exitCode, stdout: output.stdout, stderr: output.stderr)
        }
        guard !output.stdoutTruncated, let decoded = try? JSONSerialization.jsonObject(with: output.stdout) as? [String: Any] else {
            throw DesktopGWSAdapterError.invalidResponse("malformed_json_output")
        }
        if let errorObj = decoded["error"] as? [String: Any] {
            throw Self.mapJSONError(errorObj)
        }
        return decoded
    }

    static func mapError(exitCode: Int32, stdout: Data, stderr: Data) -> DesktopGWSAdapterError {
        let combined = [
            String(decoding: stderr, as: UTF8.self),
            String(decoding: stdout, as: UTF8.self),
        ].joined(separator: "\n")
        let lower = combined.lowercased()

        // 1. Keychain lock / non-interactive background access error
        if lower.contains("errsecinteractionnotallowed")
            || lower.contains("user interaction is not allowed")
            || lower.contains("keychain is locked")
            || lower.contains("-25308") {
            return .deviceLocked
        }

        // 2. Structured JSON error object from gws/Gmail REST API
        for candidate in [stdout, stderr] {
            if let obj = (try? JSONSerialization.jsonObject(with: candidate)) as? [String: Any],
               let errObj = (obj["error"] as? [String: Any]) ?? (obj["code"] != nil ? obj : nil) {
                return mapJSONError(errObj)
            }
        }

        // 3. OAuth invalid_grant / revoked / expired
        if lower.contains("invalid_grant")
            || lower.contains("token has been expired or revoked")
            || lower.contains("reauth")
            || lower.contains("unauthorized")
            || lower.contains("401") {
            return .reauthRequired(reason: "invalid_grant")
        }

        // 4. 429 rate limit
        if lower.contains("429") || lower.contains("too many requests") {
            return .rateLimited(retryAfterSeconds: parseRetryAfterSeconds(combined) ?? 60)
        }

        // 5. 403 policy vs permission vs quota
        if lower.contains("403") || lower.contains("forbidden") {
            return classify403(lower: lower, retryAfter: parseRetryAfterSeconds(combined))
        }

        // 6. 404 message not found
        if lower.contains("404") || lower.contains("not found") {
            return .messageNotFound
        }

        return .upstreamError(reason: "exit_\(exitCode)")
    }

    private static func mapJSONError(_ errorObj: [String: Any]) -> DesktopGWSAdapterError {
        let code = (errorObj["code"] as? Int) ?? Int((errorObj["code"] as? String) ?? "") ?? 0
        let message = (errorObj["message"] as? String) ?? ""
        let status = (errorObj["status"] as? String) ?? ""
        let reasons: [String] = (errorObj["errors"] as? [[String: Any]] ?? []).compactMap { $0["reason"] as? String }
        let combined = ([message, status, errorObj["reason"] as? String ?? ""] + reasons).joined(separator: " ")
        let lower = combined.lowercased()
        let retryAfter = (errorObj["retryAfter"] as? Int) ?? parseRetryAfterSeconds(combined)

        if lower.contains("invalid_grant") || code == 401 {
            return .reauthRequired(reason: "invalid_grant")
        }
        if code == 429 || lower.contains("resource_exhausted") {
            return .rateLimited(retryAfterSeconds: retryAfter ?? 60)
        }
        if code == 403 {
            return classify403(lower: lower, retryAfter: retryAfter)
        }
        if code == 404 {
            return .messageNotFound
        }
        return .upstreamError(reason: status.isEmpty ? "http_\(code)" : status.lowercased())
    }

    private static func classify403(lower: String, retryAfter: Int?) -> DesktopGWSAdapterError {
        if lower.contains("ratelimitexceeded")
            || lower.contains("userratelimitexceeded")
            || lower.contains("dailylimitexceeded")
            || lower.contains("quota") {
            return .quotaExceeded(retryAfterSeconds: retryAfter ?? 60)
        }
        if lower.contains("accessnotconfigured")
            || lower.contains("org_policy")
            || lower.contains("domain")
            || lower.contains("admin")
            || lower.contains("policy") {
            return .policyDenied(reason: "policy_denied")
        }
        return .permissionDenied(reason: "insufficient_permissions")
    }

    private static func parseRetryAfterSeconds(_ text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: #"(?i)retry[_\- ]?after[:=\s]+(\d+)"#) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let swiftRange = Range(match.range(at: 1), in: text),
              let secs = Int(text[swiftRange]) else { return nil }
        return min(max(1, secs), 3_600)
    }

    static func parseSearchItem(
        _ msgJSON: [String: Any],
        fallbackID: String,
        fallbackThreadID: String
    ) -> DesktopMailSearchItem {
        let id = (msgJSON["id"] as? String) ?? fallbackID
        let threadId = (msgJSON["threadId"] as? String) ?? fallbackThreadID
        let headers = extractSafeHeaders(from: msgJSON)
        let receivedAtMs = (msgJSON["internalDate"] as? String).flatMap(Int64.init)
            ?? (msgJSON["internalDate"] as? Int64)
        return DesktopMailSearchItem(
            mailRef: id,
            threadId: threadId,
            subject: sanitizeHeaderValue(headers["subject"] ?? "", maxChars: 160),
            from: sanitizeHeaderValue(headers["from"] ?? "", maxChars: 160),
            date: sanitizeHeaderValue(headers["date"] ?? "", maxChars: 64),
            receivedAtMs: receivedAtMs
        )
    }

    static func parseReadResult(
        _ msgJSON: [String: Any],
        requestedRef: String,
        capturedAtMs: Int64
    ) -> DesktopMailReadResult {
        let id = (msgJSON["id"] as? String) ?? requestedRef
        let threadId = (msgJSON["threadId"] as? String) ?? ""
        let headers = extractSafeHeaders(from: msgJSON)
        let receivedAtMs = (msgJSON["internalDate"] as? String).flatMap(Int64.init)
            ?? (msgJSON["internalDate"] as? Int64)
        let plainBody = extractPlainTextBody(from: msgJSON["payload"] as? [String: Any])
        let (excerpt, truncated) = sanitizeExcerpt(plainBody ?? "", maxChars: maxExcerptChars)
        return DesktopMailReadResult(
            mailRef: id,
            threadId: threadId,
            subject: sanitizeHeaderValue(headers["subject"] ?? "", maxChars: 160),
            from: sanitizeHeaderValue(headers["from"] ?? "", maxChars: 160),
            date: sanitizeHeaderValue(headers["date"] ?? "", maxChars: 64),
            receivedAtMs: receivedAtMs,
            excerpt: excerpt,
            truncated: truncated || plainBody == nil,
            capturedAtMs: capturedAtMs
        )
    }

    /// Extracts ONLY From / Subject / Date headers; all Received / DKIM / Reply-To / CC / X-* headers are dropped.
    private static func extractSafeHeaders(from msgJSON: [String: Any]) -> [String: String] {
        guard let payload = msgJSON["payload"] as? [String: Any],
              let headers = payload["headers"] as? [[String: Any]] else { return [:] }
        var result: [String: String] = [:]
        for header in headers {
            guard let name = (header["name"] as? String)?.lowercased(),
                  let value = header["value"] as? String else { continue }
            if name == "from" || name == "subject" || name == "date" {
                result[name] = value
            }
        }
        return result
    }

    /// Recursively picks the first `text/plain` body (ignoring attachments and HTML/images).
    private static func extractPlainTextBody(from payload: [String: Any]?) -> String? {
        guard let payload else { return nil }
        let filename = (payload["filename"] as? String) ?? ""
        let headers = payload["headers"] as? [[String: Any]] ?? []
        let attached = headers.contains { header in
            (header["name"] as? String)?.lowercased() == "content-disposition"
                && (header["value"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("attachment") == true
        }
        if !filename.isEmpty || attached { return nil }
        let mimeType = ((payload["mimeType"] as? String) ?? "").lowercased()
        if mimeType == "text/plain",
           let body = payload["body"] as? [String: Any],
           let encoded = body["data"] as? String,
           let decoded = decodeBase64URL(encoded) {
            return decoded
        }
        if mimeType.hasPrefix("multipart/"), let parts = payload["parts"] as? [[String: Any]] {
            for part in parts {
                if let text = extractPlainTextBody(from: part), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return text
                }
            }
        }
        return nil
    }

    /// Strips quoted reply chains, OTP/verification codes, credentials, tracking URLs, and clips to `maxChars`.
    static func sanitizeExcerpt(_ raw: String, maxChars: Int = maxExcerptChars) -> (text: String, truncated: Bool) {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        // 1. Cut long quoted reply chains
        var keptLines: [String] = []
        var strippedReplyChain = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(">")
                || trimmed.hasPrefix("-----Original Message-----")
                || trimmed.hasPrefix("---------- Forwarded message")
                || (trimmed.hasPrefix("On ") && trimmed.hasSuffix("wrote:"))
                || trimmed.hasPrefix("发件人:")
                || trimmed.hasPrefix("发件人：") {
                strippedReplyChain = true
                break
            }
            keptLines.append(line)
        }
        text = keptLines.joined(separator: "\n")

        // 2. Redact credentials/tokens via shared redactor
        text = DesktopHistoryRedaction.redact(text)

        // 3. Redact OTP / verification codes (4-8 digits adjacent to OTP keywords)
        let otpPatterns = [
            #"(?i)(verification\s*code|security\s*code|login\s*code|sign[- ]in\s*code|authentication\s*code|passcode|otp|one[- ]time\s*(?:password|passcode|code))\s*[:：is为\s-]{0,6}\b\d{4,8}\b"#,
            #"(验证码|校验码|动态码|安全码|登录码)\s*[:：为是\s-]{0,6}\d{4,8}"#,
        ]
        for pattern in otpPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(text.startIndex..., in: text)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1: «已脱敏»")
            }
        }

        // Many sign-in messages put the digits before the label in the subject.
        text = text.replacingOccurrences(
            of: #"(?i)(?<![0-9])[0-9]{4,8}(?![0-9])(?=.{0,35}(?:verification code|security code|login code|one[- ]time (?:pass)?(?:word|code)|passcode|otp|验证码|校验码|动态码|安全码|登录码))"#,
            with: DesktopHistoryRedaction.mask, options: .regularExpression
        )

        // 4. Strip URLs / tracking links
        if let urlRegex = try? NSRegularExpression(pattern: #"https?://\S+"#) {
            let range = NSRange(text.startIndex..., in: text)
            text = urlRegex.stringByReplacingMatches(in: text, range: range, withTemplate: "[link]")
        }

        // 5. Collapse whitespace and clip to <= maxChars
        let collapsed = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if collapsed.count > maxChars {
            return (String(collapsed.prefix(maxChars)), true)
        }
        return (collapsed, strippedReplyChain)
    }

    private static func sanitizeHeaderValue(_ raw: String, maxChars: Int) -> String {
        sanitizeExcerpt(raw, maxChars: maxChars).text
    }

    private static func sanitizeQueryToken(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func quoteIfNeeded(_ value: String) -> String {
        guard value.contains(" ") else { return value }
        let escaped = value.replacingOccurrences(of: "\"", with: "")
        return "\"\(escaped)\""
    }

    private static func decodeBase64URL(_ encoded: String) -> String? {
        var b64 = encoded.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
        let rem = b64.count % 4
        if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

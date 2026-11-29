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

                let lock = NSLock()
                var stdoutBuf = Data()
                var stderrBuf = Data()
                var stdoutTruncated = false
                var timedOut = false
                var finished = false

                let readGroup = DispatchGroup()
                func startBoundedDrain(_ handle: FileHandle, limit: Int, isStdout: Bool) {
                    readGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        defer { readGroup.leave() }
                        while true {
                            let chunk = handle.availableData
                            if chunk.isEmpty { break }
                            lock.lock()
                            if isStdout {
                                let remaining = limit - stdoutBuf.count
                                if remaining > 0 {
                                    stdoutBuf.append(chunk.prefix(remaining))
                                }
                                if chunk.count > max(0, remaining) {
                                    stdoutTruncated = true
                                }
                            } else {
                                let remaining = limit - stderrBuf.count
                                if remaining > 0 {
                                    stderrBuf.append(chunk.prefix(remaining))
                                }
                            }
                            lock.unlock()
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
                timer.schedule(deadline: .now() + max(0.2, invocation.timeoutSeconds))
                timer.setEventHandler {
                    lock.lock()
                    let alreadyDone = finished
                    if !alreadyDone { timedOut = true }
                    lock.unlock()
                    guard !alreadyDone else { return }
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
                lock.lock()
                finished = true
                lock.unlock()
                timer.cancel()
                readGroup.wait()

                lock.lock()
                let output = DesktopProcessOutput(
                    exitCode: process.terminationStatus,
                    stdout: stdoutBuf,
                    stderr: stderrBuf,
                    timedOut: timedOut,
                    stdoutTruncated: stdoutTruncated
                )
                lock.unlock()
                continuation.resume(returning: output)
            }
        }
    }
}

enum DesktopGWSAdapterError: Error, Equatable, Sendable {
    case invalidExecutable(String)
    case binaryMissing(String)
    case launchFailed(String)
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
    var snippet: String

    var jsonObject: [String: Any] {
        var obj: [String: Any] = [
            "mailRef": mailRef,
            "threadId": threadId,
            "subject": subject,
            "from": from,
            "date": date,
            "snippet": snippet,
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
        self.executablePath = executablePath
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
        let paramsData = try JSONSerialization.data(withJSONObject: params, options: [.sortedKeys])
        guard let paramsJSON = String(data: paramsData, encoding: .utf8) else {
            throw DesktopGWSAdapterError.invalidResponse("params_encoding_failed")
        }
        let clampedTimeout = min(max(0.5, timeoutSeconds), Self.maxTimeoutSeconds)
        return DesktopProcessInvocation(
            executablePath: executablePath,
            arguments: method.argvSubcommand + ["--params", paramsJSON, "--format", "json"],
            environment: buildEnvironment(),
            timeoutSeconds: clampedTimeout,
            maxStdoutBytes: Self.maxStdoutBytes,
            maxStderrBytes: Self.maxStderrBytes
        )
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
        let invocation = try buildInvocation(
            method: .getProfile,
            params: ["userId": "me"],
            timeoutSeconds: timeoutSeconds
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
        }

        let built = Self.buildGmailQuery(filter: filter, now: now)
        var listParams: [String: Any] = [
            "userId": "me",
            "q": built.query,
            "maxResults": clampedLimit,
        ]
        if let threadId = filter.threadId?.trimmingCharacters(in: .whitespacesAndNewlines), !threadId.isEmpty {
            listParams["q"] = "\(built.query) rfc822msgid:\(threadId)".trimmingCharacters(in: .whitespaces)
        }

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
                "metadataHeaders": ["From", "Subject", "Date"],
            ]
            let getInvocation = try buildInvocation(
                method: .messagesGet,
                params: getParams,
                timeoutSeconds: min(3.5, timeoutSeconds * 0.5)
            )
            do {
                let msgJSON = try await runAndDecodeJSON(getInvocation)
                let parsed = Self.parseSearchItem(msgJSON, fallbackID: entry.id, fallbackThreadID: entry.threadId)
                items.append(parsed.item)
                if parsed.truncated { anyTruncated = true }
            } catch DesktopGWSAdapterError.messageNotFound {
                // Message vanished between list and get; skip without failing whole search.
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

    /// Scoped Gmail incremental delta via `users.history.list` (M2b, §2.5-2.6):
    /// - Strictly inspects `messagesAdded` only (label-only changes never emit new progress).
    /// - Filters locally against narrow watch criteria (`from` / `subject` / `threadId` / `keywords`).
    /// - Preserves opaque string `historyId` and `nextPageToken` without advancing high-water mid-pagination.
    /// - Distinguishes expired history 404 (rebuilds baseline within authorized window & honestly reports gaps)
    ///   from single-message 404 (skips unavailable message and increments `skippedUnavailableCount`).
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
        let now = nowProvider()
        let capturedAtMs = Int64(now.timeIntervalSince1970 * 1_000)
        let clampedMax = min(max(1, maxMatches), 5)

        let profile = try await fetchProfile(timeoutSeconds: min(3.0, timeoutSeconds * 0.35))
        let cleanStart = startHistoryId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        guard let startCursor = cleanStart else {
            // Initial baseline arming: record current high-water historyId without replaying historical inbox.
            return DesktopMailDeltaResult(
                historyId: profile.historyId,
                nextPageToken: nil,
                items: [],
                skippedUnavailableCount: 0,
                rebuiltFromExpiredHistory: false,
                gapDetected: false,
                gapFromMs: nil,
                gapToMs: nil,
                truncated: false,
                capturedAtMs: capturedAtMs
            )
        }

        var params: [String: Any] = [
            "userId": "me",
            "startHistoryId": startCursor,
            "historyTypes": ["messageAdded"],
            "maxResults": 100,
        ]
        if let token = continuation?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            params["pageToken"] = token
        }

        let historyInvocation = try buildInvocation(
            method: .historyList,
            params: params,
            timeoutSeconds: min(5.0, timeoutSeconds * 0.5)
        )

        let historyJSON: [String: Any]
        do {
            historyJSON = try await runAndDecodeJSON(historyInvocation)
        } catch DesktopGWSAdapterError.messageNotFound {
            // 404 on users.history.list specifically indicates an expired/invalid historyId cursor (§2.6).
            return try await rebuildFromExpiredHistory(
                newHighWater: profile.historyId,
                filter: filter,
                lastFullCheckAtMs: lastFullCheckAtMs,
                windowStartMs: windowStartMs,
                windowEndMs: windowEndMs,
                maxMatches: clampedMax,
                capturedAtMs: capturedAtMs,
                timeoutSeconds: timeoutSeconds
            )
        }

        let pageHistoryId: String
        if let str = historyJSON["historyId"] as? String, !str.isEmpty {
            pageHistoryId = str
        } else if let num = historyJSON["historyId"] as? NSNumber {
            pageHistoryId = num.stringValue
        } else {
            pageHistoryId = profile.historyId.isEmpty ? startCursor : profile.historyId
        }
        let nextPageToken = (historyJSON["nextPageToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        // Extract ONLY messagesAdded; label additions/removals never produce new progress.
        let historyRecords = historyJSON["history"] as? [[String: Any]] ?? []
        var addedMessageIDs: [(id: String, threadId: String)] = []
        var seenIDs = Set<String>()
        for rec in historyRecords {
            guard let added = rec["messagesAdded"] as? [[String: Any]] else { continue }
            for entry in added {
                guard let msg = entry["message"] as? [String: Any],
                      let id = msg["id"] as? String, !id.isEmpty else { continue }
                guard seenIDs.insert(id).inserted else { continue }
                let threadId = (msg["threadId"] as? String) ?? ""
                addedMessageIDs.append((id: id, threadId: threadId))
            }
        }

        var matched: [DesktopMailDeltaItem] = []
        var skippedUnavailable = 0
        var truncated = nextPageToken != nil
        for candidate in addedMessageIDs {
            if matched.count >= clampedMax {
                truncated = true
                break
            }
            if let filterThread = filter.threadId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
               !candidate.threadId.isEmpty,
               candidate.threadId != filterThread {
                continue
            }
            let getInv = try buildInvocation(
                method: .messagesGet,
                params: ["userId": "me", "id": candidate.id, "format": "full"],
                timeoutSeconds: min(3.5, timeoutSeconds * 0.45)
            )
            do {
                let msgJSON = try await runAndDecodeJSON(getInv)
                let parsed = Self.parseReadResult(msgJSON, requestedRef: candidate.id, capturedAtMs: capturedAtMs)
                if Self.matchesWatchFilter(parsed, filter: filter) {
                    matched.append(
                        DesktopMailDeltaItem(
                            mailRef: parsed.mailRef,
                            threadId: parsed.threadId,
                            subject: parsed.subject,
                            from: parsed.from,
                            date: parsed.date,
                            receivedAtMs: parsed.receivedAtMs,
                            excerpt: parsed.excerpt,
                            changeType: "messageAdded",
                            rediscoveredAfterGap: false
                        )
                    )
                }
            } catch DesktopGWSAdapterError.messageNotFound {
                // Single-message 404: message vanished/deleted; skip without failing whole page (§2.6).
                skippedUnavailable += 1
                continue
            }
        }

        return DesktopMailDeltaResult(
            historyId: pageHistoryId,
            nextPageToken: nextPageToken,
            items: matched,
            skippedUnavailableCount: skippedUnavailable,
            rebuiltFromExpiredHistory: false,
            gapDetected: false,
            gapFromMs: nil,
            gapToMs: nil,
            truncated: truncated,
            capturedAtMs: capturedAtMs
        )
    }

    private func rebuildFromExpiredHistory(
        newHighWater: String,
        filter: DesktopMailWatchFilter,
        lastFullCheckAtMs: Int64?,
        windowStartMs: Int64?,
        windowEndMs: Int64?,
        maxMatches: Int,
        capturedAtMs: Int64,
        timeoutSeconds: TimeInterval
    ) async throws -> DesktopMailDeltaResult {
        let effectiveEndMs = min(windowEndMs ?? capturedAtMs, capturedAtMs)
        let desiredStartMs = lastFullCheckAtMs ?? windowStartMs ?? (capturedAtMs - 72 * 3_600_000)
        // Authorized bounded rescan window capped at 7 days (§2.6).
        let maxRescanFloorMs = capturedAtMs - 7 * 86_400_000
        let authorizedFloorMs = max(windowStartMs ?? maxRescanFloorMs, maxRescanFloorMs)
        let effectiveStartMs = max(desiredStartMs, authorizedFloorMs)
        let exceededWindow = desiredStartMs < authorizedFloorMs

        let searchFilter = DesktopMailSearchFilter(
            query: filter.keywords.joined(separator: " ").nilIfEmpty,
            from: filter.from,
            subject: filter.subject,
            threadId: filter.threadId,
            afterEpochSec: effectiveStartMs / 1_000,
            beforeEpochSec: (effectiveEndMs / 1_000) + 60,
            days: 7
        )
        let built = Self.buildGmailQuery(filter: searchFilter, now: Date(timeIntervalSince1970: Double(capturedAtMs) / 1_000.0))
        let listInv = try buildInvocation(
            method: .messagesList,
            params: ["userId": "me", "q": built.query, "maxResults": maxMatches],
            timeoutSeconds: min(4.0, timeoutSeconds * 0.45)
        )
        let listJSON = try await runAndDecodeJSON(listInv)
        let hasMore = (listJSON["nextPageToken"] as? String)?.isEmpty == false
        let rawMessages = listJSON["messages"] as? [[String: Any]] ?? []

        var items: [DesktopMailDeltaItem] = []
        var skippedUnavailable = 0
        var seenIDs = Set<String>()
        for entry in rawMessages {
            guard let id = entry["id"] as? String, !id.isEmpty, seenIDs.insert(id).inserted else { continue }
            let getInv = try buildInvocation(
                method: .messagesGet,
                params: ["userId": "me", "id": id, "format": "full"],
                timeoutSeconds: min(3.0, timeoutSeconds * 0.35)
            )
            do {
                let msgJSON = try await runAndDecodeJSON(getInv)
                let parsed = Self.parseReadResult(msgJSON, requestedRef: id, capturedAtMs: capturedAtMs)
                if Self.matchesWatchFilter(parsed, filter: filter) {
                    let strictlyAfterLastCheck: Bool
                    if let lastCheck = lastFullCheckAtMs, let recv = parsed.receivedAtMs {
                        strictlyAfterLastCheck = recv > lastCheck
                    } else {
                        strictlyAfterLastCheck = false
                    }
                    items.append(
                        DesktopMailDeltaItem(
                            mailRef: parsed.mailRef,
                            threadId: parsed.threadId,
                            subject: parsed.subject,
                            from: parsed.from,
                            date: parsed.date,
                            receivedAtMs: parsed.receivedAtMs,
                            excerpt: parsed.excerpt,
                            changeType: "messageAdded",
                            rediscoveredAfterGap: !strictlyAfterLastCheck
                        )
                    )
                }
            } catch DesktopGWSAdapterError.messageNotFound {
                skippedUnavailable += 1
            }
            if items.count >= maxMatches { break }
        }

        // Catch up any changes that arrived while rescanning from `newHighWater` (§2.6).
        var finalHighWater = newHighWater
        if !newHighWater.isEmpty {
            let catchupInv = try buildInvocation(
                method: .historyList,
                params: ["userId": "me", "startHistoryId": newHighWater, "historyTypes": ["messageAdded"], "maxResults": 20],
                timeoutSeconds: min(2.5, timeoutSeconds * 0.25)
            )
            if let catchupJSON = try? await runAndDecodeJSON(catchupInv) {
                if let str = catchupJSON["historyId"] as? String, !str.isEmpty {
                    finalHighWater = str
                }
                let records = catchupJSON["history"] as? [[String: Any]] ?? []
                for rec in records {
                    for added in (rec["messagesAdded"] as? [[String: Any]] ?? []) {
                        guard items.count < maxMatches,
                              let msg = added["message"] as? [String: Any],
                              let id = msg["id"] as? String, !id.isEmpty,
                              seenIDs.insert(id).inserted else { continue }
                        let getInv = try buildInvocation(
                            method: .messagesGet,
                            params: ["userId": "me", "id": id, "format": "full"],
                            timeoutSeconds: 2.5
                        )
                        if let msgJSON = try? await runAndDecodeJSON(getInv) {
                            let parsed = Self.parseReadResult(msgJSON, requestedRef: id, capturedAtMs: capturedAtMs)
                            if Self.matchesWatchFilter(parsed, filter: filter) {
                                items.append(
                                    DesktopMailDeltaItem(
                                        mailRef: parsed.mailRef,
                                        threadId: parsed.threadId,
                                        subject: parsed.subject,
                                        from: parsed.from,
                                        date: parsed.date,
                                        receivedAtMs: parsed.receivedAtMs,
                                        excerpt: parsed.excerpt,
                                        changeType: "messageAdded",
                                        rediscoveredAfterGap: false
                                    )
                                )
                            }
                        }
                    }
                }
            }
        }

        let gapDetected = exceededWindow || hasMore
        return DesktopMailDeltaResult(
            historyId: finalHighWater,
            nextPageToken: nil,
            items: items,
            skippedUnavailableCount: skippedUnavailable,
            rebuiltFromExpiredHistory: true,
            gapDetected: gapDetected,
            gapFromMs: gapDetected ? desiredStartMs : nil,
            gapToMs: gapDetected ? effectiveStartMs : nil,
            truncated: hasMore,
            capturedAtMs: capturedAtMs
        )
    }

    static func matchesWatchFilter(_ read: DesktopMailReadResult, filter: DesktopMailWatchFilter) -> Bool {
        if let from = filter.from?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmpty {
            if !read.from.lowercased().contains(from) { return false }
        }
        if let subject = filter.subject?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmpty {
            if !read.subject.lowercased().contains(subject) { return false }
        }
        if let threadId = filter.threadId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            if read.threadId != threadId { return false }
        }
        let haystack = "\(read.subject)\n\(read.from)\n\(read.excerpt)".lowercased()
        for kw in filter.keywords {
            let trimmed = kw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !trimmed.isEmpty && !haystack.contains(trimmed) {
                return false
            }
        }
        return true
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
        guard let decoded = try? JSONSerialization.jsonObject(with: output.stdout) as? [String: Any] else {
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
        let combined = ([message, status] + reasons).joined(separator: " ")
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
    ) -> (item: DesktopMailSearchItem, truncated: Bool) {
        let id = (msgJSON["id"] as? String) ?? fallbackID
        let threadId = (msgJSON["threadId"] as? String) ?? fallbackThreadID
        let headers = extractSafeHeaders(from: msgJSON)
        let receivedAtMs = (msgJSON["internalDate"] as? String).flatMap(Int64.init)
            ?? (msgJSON["internalDate"] as? Int64)
        let rawSnippet = (msgJSON["snippet"] as? String) ?? ""
        let (cleanSnippet, truncated) = sanitizeExcerpt(rawSnippet, maxChars: maxExcerptChars)
        let item = DesktopMailSearchItem(
            mailRef: id,
            threadId: threadId,
            subject: sanitizeHeaderValue(headers["subject"] ?? "", maxChars: 160),
            from: sanitizeHeaderValue(headers["from"] ?? "", maxChars: 160),
            date: sanitizeHeaderValue(headers["date"] ?? "", maxChars: 64),
            receivedAtMs: receivedAtMs,
            snippet: cleanSnippet
        )
        return (item, truncated)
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
            ?? (msgJSON["snippet"] as? String)
            ?? ""
        let (excerpt, truncated) = sanitizeExcerpt(plainBody, maxChars: maxExcerptChars)
        return DesktopMailReadResult(
            mailRef: id,
            threadId: threadId,
            subject: sanitizeHeaderValue(headers["subject"] ?? "", maxChars: 160),
            from: sanitizeHeaderValue(headers["from"] ?? "", maxChars: 160),
            date: sanitizeHeaderValue(headers["date"] ?? "", maxChars: 64),
            receivedAtMs: receivedAtMs,
            excerpt: excerpt,
            truncated: truncated,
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
        if !filename.isEmpty { return nil } // Never read attachments
        let mimeType = ((payload["mimeType"] as? String) ?? "").lowercased()
        if mimeType == "text/plain",
           let body = payload["body"] as? [String: Any],
           let encoded = body["data"] as? String,
           let decoded = decodeBase64URL(encoded) {
            return decoded
        }
        if let parts = payload["parts"] as? [[String: Any]] {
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
            #"(?i)(verification\s*code|security\s*code|login\s*code|passcode|otp|one[- ]time\s*code)\s*[:：is为\s-]{0,6}\b\d{4,8}\b"#,
            #"(验证码|校验码|动态码|安全码)\s*[:：为是\s-]{0,6}\d{4,8}"#,
        ]
        for pattern in otpPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(text.startIndex..., in: text)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1: «已脱敏»")
            }
        }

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
        let clean = DesktopHistoryRedaction.redact(raw)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.count > maxChars ? String(clean.prefix(maxChars)) : clean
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

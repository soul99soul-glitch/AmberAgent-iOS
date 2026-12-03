import Foundation

/// Pure incremental SSE parser (RFC 8895) supporting `id:`, `event:`, `data:`, and `: ping` comments.
struct DesktopSSEParser: Sendable {
    private var currentId: String?
    private var currentEvent: String?
    private var dataLines: [String] = []

    mutating func feedLine(_ rawLine: String) -> DesktopCloudSSEFrame? {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        if line.isEmpty {
            return flushFrame()
        }
        if line.hasPrefix(":") {
            // Comment / heartbeat line (e.g. `: ping 1733238020123`)
            return nil
        }
        let field: String
        let value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[..<colon])
            var rest = line[line.index(after: colon)...]
            if rest.first == " " { rest = rest.dropFirst() }
            value = String(rest)
        } else {
            field = line
            value = ""
        }
        switch field {
        case "id":
            if !value.contains("\0") { currentId = value }
        case "event":
            currentEvent = value
        case "data":
            dataLines.append(value)
        default:
            break
        }
        return nil
    }

    mutating func flushFrame() -> DesktopCloudSSEFrame? {
        defer {
            currentId = nil
            currentEvent = nil
            dataLines.removeAll(keepingCapacity: true)
        }
        guard !dataLines.isEmpty else { return nil }
        return DesktopCloudSSEFrame(
            id: currentId,
            event: (currentEvent?.isEmpty == false) ? currentEvent! : "message",
            data: dataLines.joined(separator: "\n")
        )
    }

    /// Computes reconnect backoff: 1s -> 2s -> 4s -> 8s -> 15s with ±20% jitter.
    static func backoffSeconds(attempt: Int, jitterUnit: Double = Double.random(in: -1.0...1.0)) -> TimeInterval {
        let schedule: [TimeInterval] = [1, 2, 4, 8, 15]
        let base = schedule[min(max(0, attempt), schedule.count - 1)]
        let clampedJitter = max(-1.0, min(1.0, jitterUnit))
        return max(0.2, base * (1.0 + 0.2 * clampedJitter))
    }
}

/// Persistent SSE event stream client for `GET /v2/events/stream`.
/// Reuses `DesktopCloudPinningDelegate` SPKI TLS pinning, enforces 45s read watchdog,
/// exponential backoff (1s->2s->4s->8s->15s ±20%), 404 silent degradation, and 401 revocation.
@MainActor final class DesktopCloudEventStreamClient {
    enum ConnectionState: Equatable, Sendable {
        case stopped
        case connecting
        case connected
        case reconnecting
        case unsupported404
        case revoked401
    }

    private(set) var state: ConnectionState = .stopped {
        didSet {
            if state != oldValue {
                onStateChange?(state)
            }
        }
    }
    private(set) var lastEventSeq: Int64 = 0
    var deviceState: String = "active"

    var onFrame: (@MainActor (DesktopCloudSSEFrame) async -> Void)?
    var onStateChange: (@MainActor (ConnectionState) -> Void)?

    private var connection: DesktopCloudConnection?
    private var token: String?
    private var streamTask: Task<Void, Never>?
    private var generation = UUID()
    private let watchdogSeconds: TimeInterval

    init(watchdogSeconds: TimeInterval = 45) {
        self.watchdogSeconds = max(1, watchdogSeconds)
    }

    func updateLastEventSeq(_ seq: Int64) {
        if seq > lastEventSeq {
            lastEventSeq = seq
        }
    }

    func resetCursor(to seq: Int64) {
        lastEventSeq = max(0, seq)
    }

    func updateDeviceState(_ newValue: String) {
        guard deviceState != newValue else { return }
        deviceState = newValue
        guard let connection, let token, state != .unsupported404, state != .revoked401 else { return }
        start(connection: connection, token: token, initialSeq: lastEventSeq)
    }

    func start(connection: DesktopCloudConnection, token: String, initialSeq: Int64 = 0) {
        stop()
        self.connection = connection
        self.token = token
        self.lastEventSeq = max(0, initialSeq)
        let gen = UUID()
        generation = gen
        state = .connecting
        streamTask = Task { @MainActor [weak self] in
            await self?.runLoop(generation: gen)
        }
    }

    func stop() {
        generation = UUID()
        streamTask?.cancel()
        streamTask = nil
        connection = nil
        token = nil
        state = .stopped
    }

    private func runLoop(generation: UUID) async {
        var attempt = 0
        while generation == self.generation, !Task.isCancelled {
            guard let connection, let token else { return }
            state = attempt == 0 ? .connecting : .reconnecting

            let outcome = await connectOnce(connection: connection, token: token, generation: generation)
            guard generation == self.generation, !Task.isCancelled else { return }

            switch outcome {
            case .unsupported404:
                state = .unsupported404
                return
            case .revoked401:
                state = .revoked401
                return
            case .disconnectedAfterLive:
                attempt = 0
                state = .reconnecting
                let delay = DesktopSSEParser.backoffSeconds(attempt: attempt)
                attempt += 1
                try? await Task.sleep(for: .seconds(delay))
            case .failedToConnect:
                state = .reconnecting
                let delay = DesktopSSEParser.backoffSeconds(attempt: attempt)
                attempt += 1
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private enum ConnectOutcome {
        case unsupported404
        case revoked401
        case disconnectedAfterLive
        case failedToConnect
    }

    private func connectOnce(
        connection: DesktopCloudConnection,
        token: String,
        generation: UUID
    ) async -> ConnectOutcome {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = watchdogSeconds
        config.timeoutIntervalForResource = 0
        config.waitsForConnectivity = false
        let session = URLSession(
            configuration: config,
            delegate: DesktopCloudPinningDelegate(fingerprint: connection.fingerprint),
            delegateQueue: nil
        )
        defer { session.invalidateAndCancel() }

        let seq = lastEventSeq
        let query = seq > 0
            ? "/v2/events/stream?after=\(seq)&deviceState=\(deviceState)"
            : "/v2/events/stream?deviceState=\(deviceState)"

        for address in connection.addrs {
            guard generation == self.generation, !Task.isCancelled else { return .failedToConnect }
            let host = address.contains(":") ? "[\(address)]" : address
            guard let url = URL(string: "https://\(host):\(connection.port)\(query)") else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            if seq > 0 {
                request.setValue(String(seq), forHTTPHeaderField: "Last-Event-ID")
            }

            do {
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse else { continue }
                if http.statusCode == 404 {
                    return .unsupported404
                }
                if http.statusCode == 401 {
                    return .revoked401
                }
                guard (200..<300).contains(http.statusCode) else {
                    continue
                }
                guard generation == self.generation, !Task.isCancelled else { return .failedToConnect }
                state = .connected

                var parser = DesktopSSEParser()
                let activityTracker = SSEActivityTracker()
                let watchdogTimeout = watchdogSeconds
                let watchdog = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(5))
                        guard !Task.isCancelled else { return }
                        if await activityTracker.elapsedSinceLastByte() >= watchdogTimeout {
                            session.invalidateAndCancel()
                            return
                        }
                    }
                }
                defer { watchdog.cancel() }

                var lineBuffer = Data()
                for try await byte in bytes {
                    guard generation == self.generation, !Task.isCancelled else { break }
                    await activityTracker.markActivity()
                    if byte == 0x0A { // '\n'
                        let line = String(decoding: lineBuffer, as: UTF8.self)
                        lineBuffer.removeAll(keepingCapacity: true)
                        if let frame = parser.feedLine(line) {
                            await onFrame?(frame)
                            if generation == self.generation, !Task.isCancelled,
                               let idStr = frame.id, let parsed = Int64(idStr) {
                                updateLastEventSeq(parsed)
                            }
                        }
                    } else {
                        lineBuffer.append(byte)
                        // Guard against runaway lines without newline (> 2 MiB)
                        if lineBuffer.count > 2 * 1024 * 1024 {
                            lineBuffer.removeAll(keepingCapacity: false)
                            break
                        }
                    }
                }
                return .disconnectedAfterLive
            } catch {
                if Task.isCancelled { return .failedToConnect }
                continue
            }
        }
        return .failedToConnect
    }
}

private actor SSEActivityTracker {
    private var lastByteAt = ContinuousClock.now

    func markActivity() {
        lastByteAt = ContinuousClock.now
    }

    func elapsedSinceLastByte() -> TimeInterval {
        let elapsed = lastByteAt.duration(to: ContinuousClock.now)
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }
}

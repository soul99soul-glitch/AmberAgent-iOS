import CryptoKit
import Darwin
import Foundation
@preconcurrency import GatewayTransport
import Network
import Security

/// Thread-safe store for short-lived LAN acceleration tickets issued via cloud SSE (`lan_ticket.issued`).
final class DesktopLanTicketStore: @unchecked Sendable {
    struct TicketRecord: Equatable, Sendable {
        var ticketId: String
        var secretHash: String
        var requesterDeviceId: String
        var scope: String
        var expiresAtMs: Int64
        var filename: String?
        var mimeType: String?
        var sizeBytes: Int64?
        var storedFilePath: String?
    }

    enum ValidationResult: Equatable, Sendable {
        case valid(TicketRecord)
        case unauthorized
        case expired
        case forbiddenScope
    }

    private let lock = NSLock()
    private var tickets: [String: TicketRecord] = [:]
    private var lastScreenFrameAtByTicket: [String: TimeInterval] = [:]
    private let nowMs: @Sendable () -> Int64

    init(nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) }) {
        self.nowMs = nowMs
    }

    func register(_ event: DesktopLanTicketIssuedEvent, storedFilePath: String? = nil) {
        lock.withLock {
            pruneLocked(now: nowMs())
            tickets[event.ticketId] = TicketRecord(
                ticketId: event.ticketId,
                secretHash: event.secretHash.lowercased(),
                requesterDeviceId: event.requesterDeviceId,
                scope: event.scope,
                expiresAtMs: event.expiresAtMs,
                filename: event.filename,
                mimeType: event.mimeType,
                sizeBytes: event.sizeBytes,
                storedFilePath: storedFilePath
            )
        }
    }

    func attachFilePath(_ path: String, for ticketId: String) {
        lock.withLock {
            tickets[ticketId]?.storedFilePath = path
        }
    }

    func validate(headerValue: String?, expectedTicketId: String, requiredScope: String) -> ValidationResult {
        guard let raw = headerValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              let dot = raw.firstIndex(of: ".") else {
            return .unauthorized
        }
        let headerTicketId = String(raw[..<dot])
        let secret = String(raw[raw.index(after: dot)...])
        guard !headerTicketId.isEmpty, !secret.isEmpty, headerTicketId == expectedTicketId else {
            return .unauthorized
        }
        let computedHex = Self.sha256Hex(secret)
        let computedBase64 = Self.sha256Base64(secret)
        let computedBase64URL = Self.sha256Base64URL(secret)

        return lock.withLock {
            let now = nowMs()
            guard let record = tickets[expectedTicketId] else {
                return .unauthorized
            }
            let expected = record.secretHash
            let hashMatch = Self.constantTimeEquals(computedHex, expected)
                || Self.constantTimeEquals(computedBase64.lowercased(), expected)
                || Self.constantTimeEquals(computedBase64URL.lowercased(), expected)
            guard hashMatch else {
                return .unauthorized
            }
            guard now < record.expiresAtMs else {
                tickets.removeValue(forKey: expectedTicketId)
                return .expired
            }
            guard record.scope == requiredScope else {
                return .forbiddenScope
            }
            return .valid(record)
        }
    }

    /// Enforces <= 5 fps rate limit per `screen_peek` ticket (200 ms minimum spacing).
    func allowScreenFrame(ticketId: String, nowSec: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        lock.withLock {
            if let last = lastScreenFrameAtByTicket[ticketId], nowSec < last + 0.2 {
                return false
            }
            lastScreenFrameAtByTicket[ticketId] = nowSec
            return true
        }
    }

    private func pruneLocked(now: Int64) {
        tickets = tickets.filter { $0.value.expiresAtMs > now }
        lastScreenFrameAtByTicket = lastScreenFrameAtByTicket.filter { tickets[$0.key] != nil }
    }

    static func sha256Hex(_ secret: String) -> String {
        SHA256.hash(data: Data(secret.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Base64(_ secret: String) -> String {
        Data(SHA256.hash(data: Data(secret.utf8))).base64EncodedString()
    }

    static func sha256Base64URL(_ secret: String) -> String {
        sha256Base64(secret)
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }
}

/// §3.3 Data-plane-only HTTPS accelerator on port 47823.
/// Exposes ONLY:
/// - `PUT /lan/v1/transfers/{ticketId}` (stream upload <= 512 MiB to managed directory)
/// - `GET /lan/v1/transfers/{ticketId}` (stream download)
/// - `GET /lan/v1/screen/{ticketId}?maxEdgePx=1280` (JPEG frame, <= 5 fps)
/// Strictly no control-plane routes, no pairing, no device token checks.
final class DesktopLanAccelServer: @unchecked Sendable {
    static let defaultPort: UInt16 = 47823
    static let maxTransferBytes: Int64 = 512 * 1024 * 1024
    private static let maxHeaderBytes = 64 * 1024
    private static let maxConnections = 16

    let ticketStore: DesktopLanTicketStore
    private let transfersDirectory: URL
    private let tlsIdentityURL: URL
    private let requestedPort: UInt16
    private let bindAddresses: [String]?
    private let queue = DispatchQueue(label: "app.amber.macos.lanAccel")
    private let lock = NSLock()
    private var listeners: [String: NWListener] = [:]
    private var openConnections = 0
    private var activeFingerprint: String?
    private var boundPort: UInt16?

    /// Invoked on `GET /lan/v1/screen/{ticketId}?maxEdgePx=...` to capture a JPEG frame when consented.
    var screenFrameProvider: (@Sendable (_ maxEdgePx: Int) async -> Data?)?
    /// Invoked after a `PUT /lan/v1/transfers/{ticketId}` finishes streaming to disk.
    var onTransferReceived: (@Sendable (_ ticket: DesktopLanTicketStore.TicketRecord, _ savedURL: URL, _ sizeBytes: Int64) -> Void)?

    init(
        port: UInt16 = defaultPort,
        ticketStore: DesktopLanTicketStore = DesktopLanTicketStore(),
        transfersDirectory: URL? = nil,
        tlsIdentityURL: URL? = nil,
        bindAddresses: [String]? = nil
    ) {
        self.requestedPort = port
        self.bindAddresses = bindAddresses
        self.ticketStore = ticketStore
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.transfersDirectory = transfersDirectory ?? baseDir.appendingPathComponent("AmberMacLanTransfers", isDirectory: true)
        self.tlsIdentityURL = tlsIdentityURL ?? baseDir.appendingPathComponent("Amber/lan-accel-tls.p12")
    }

    var currentPort: UInt16? {
        lock.withLock { boundPort }
    }

    var currentFingerprint: String? {
        lock.withLock { activeFingerprint }
    }

    func currentDescriptor() -> DesktopLanAccelDescriptor? {
        lock.withLock {
            guard let port = boundPort, let fp = activeFingerprint, !listeners.isEmpty else { return nil }
            return DesktopLanAccelDescriptor(
                enabled: true,
                addresses: listeners.keys.sorted(),
                port: Int(port),
                spkiFingerprint: fp
            )
        }
    }

    func start() throws {
        let addresses = bindAddresses ?? Self.localLanAddresses()
        if lock.withLock({ Set(addresses) == Set(listeners.keys) }) { return }
        stop()
        guard !addresses.isEmpty else { return }
        try FileManager.default.createDirectory(at: transfersDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tlsIdentityURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tls = try TLSIdentity.loadOrCreate(at: tlsIdentityURL, commonName: "Amber LAN Accel")
        guard let secIdentity = sec_identity_create(tls.identity) else {
            throw DesktopCloudError.server("无法初始化局域网加速证书")
        }
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, secIdentity)
        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
        let parameters = NWParameters(tls: tlsOptions)
        parameters.allowLocalEndpointReuse = true
        parameters.acceptLocalOnly = true
        var port = NWEndpoint.Port(rawValue: requestedPort) ?? .any
        var started: [String: NWListener] = [:]
        var lastError: Error?
        for address in addresses {
            let configuration = parameters.copy()
            configuration.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address), port: port)
            do {
                let listener = try startListener(using: configuration)
                port = listener.port ?? port
                started[address] = listener
            } catch {
                lastError = error
            }
        }
        if started.isEmpty, let lastError { throw lastError }
        lock.withLock {
            listeners = started
            activeFingerprint = tls.fingerprint
            boundPort = port.rawValue == 0 ? nil : port.rawValue
        }
    }

    private func startListener(using parameters: NWParameters) throws -> NWListener {
        let newListener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var startError: Error?
        newListener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case .failed(let err): startError = err; ready.signal()
            default: break
            }
        }
        newListener.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        newListener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else {
            newListener.cancel()
            throw DesktopCloudError.server("启动局域网加速超时")
        }
        if let startError {
            newListener.cancel()
            throw startError
        }
        return newListener
    }

    func stop() {
        let current = lock.withLock { () -> [NWListener] in
            let old = Array(listeners.values)
            listeners.removeAll()
            activeFingerprint = nil
            boundPort = nil
            return old
        }
        for listener in current { listener.cancel() }
    }

    // MARK: - Streaming Connection Handling

    private func accept(_ connection: NWConnection) {
        guard openConnections < Self.maxConnections else {
            connection.cancel()
            return
        }
        openConnections += 1
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .failed: connection?.cancel()
            case .cancelled: self?.openConnections = max(0, (self?.openConnections ?? 1) - 1)
            default: break
            }
        }
        connection.start(queue: queue)
        receiveHeaders(connection, buffer: Data())
    }

    private struct ParsedHead {
        var method: String
        var path: String
        var query: [String: String]
        var headers: [String: String]
        var contentLength: Int64
    }

    private func receiveHeaders(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let marker = buf.range(of: Data("\r\n\r\n".utf8)) {
                guard marker.upperBound <= Self.maxHeaderBytes else {
                    self.sendJSON(connection, status: 413, object: ["error": "headers_too_large"])
                    return
                }
                guard let head = Self.parseHead(Data(buf[..<marker.lowerBound])) else {
                    self.sendJSON(connection, status: 400, object: ["error": "bad_request"])
                    return
                }
                let initialBody = Data(buf[marker.upperBound...])
                self.dispatch(connection: connection, head: head, initialBody: initialBody)
                return
            }
            if buf.count > Self.maxHeaderBytes {
                self.sendJSON(connection, status: 413, object: ["error": "headers_too_large"])
                return
            }
            if error != nil || isComplete {
                connection.cancel()
                return
            }
            self.receiveHeaders(connection, buffer: buf)
        }
    }

    private func dispatch(connection: NWConnection, head: ParsedHead, initialBody: Data) {
        let ticketHeader = head.headers["x-amber-lan-ticket"]
        if head.path.hasPrefix("/lan/v1/transfers/") {
            let ticketId = String(head.path.dropFirst("/lan/v1/transfers/".count))
            guard !ticketId.isEmpty, !ticketId.contains("/") else {
                sendJSON(connection, status: 404, object: ["error": "not_found"])
                return
            }
            if head.method == "PUT" {
                handleUpload(connection: connection, head: head, ticketId: ticketId, ticketHeader: ticketHeader, initialBody: initialBody)
                return
            }
            if head.method == "GET" {
                handleDownload(connection: connection, ticketId: ticketId, ticketHeader: ticketHeader)
                return
            }
            sendJSON(connection, status: 405, object: ["error": "method_not_allowed"])
            return
        }

        if head.path.hasPrefix("/lan/v1/screen/"), head.method == "GET" {
            let ticketId = String(head.path.dropFirst("/lan/v1/screen/".count))
            guard !ticketId.isEmpty, !ticketId.contains("/") else {
                sendJSON(connection, status: 404, object: ["error": "not_found"])
                return
            }
            handleScreenPeek(connection: connection, head: head, ticketId: ticketId, ticketHeader: ticketHeader)
            return
        }

        // Strict data-plane boundary: no other routes exist.
        sendJSON(connection, status: 404, object: ["error": "not_found"])
    }

    private func handleUpload(
        connection: NWConnection,
        head: ParsedHead,
        ticketId: String,
        ticketHeader: String?,
        initialBody: Data
    ) {
        let record: DesktopLanTicketStore.TicketRecord
        switch ticketStore.validate(headerValue: ticketHeader, expectedTicketId: ticketId, requiredScope: "file_upload") {
        case .valid(let r): record = r
        case .unauthorized: sendJSON(connection, status: 401, object: ["error": "invalid_ticket"]); return
        case .expired: sendJSON(connection, status: 410, object: ["error": "ticket_expired"]); return
        case .forbiddenScope: sendJSON(connection, status: 403, object: ["error": "scope_mismatch"]); return
        }
        guard head.contentLength >= 0, head.contentLength <= Self.maxTransferBytes else {
            sendJSON(connection, status: 413, object: ["error": "payload_too_large"])
            return
        }
        if let expected = record.sizeBytes, head.contentLength != expected {
            sendJSON(connection, status: 400, object: ["error": "content_length_mismatch"])
            return
        }
        let safeFilename = Self.sanitizeFilename(record.filename ?? "lan-transfer.bin")
        let dir = transfersDirectory.appendingPathComponent(Self.sanitizeFilename(ticketId), isDirectory: true)
        let dest = dir.appendingPathComponent(safeFilename)
        guard isManagedTransfer(dest) else {
            sendJSON(connection, status: 403, object: ["error": "invalid_transfer_path"])
            return
        }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: dest.path, contents: nil)
            let handle = try FileHandle(forWritingTo: dest)
            let initialCount = Int64(initialBody.count)
            if initialCount > head.contentLength {
                try? handle.close()
                try? FileManager.default.removeItem(at: dest)
                sendJSON(connection, status: 400, object: ["error": "content_length_mismatch"])
                return
            }
            if !initialBody.isEmpty {
                try handle.write(contentsOf: initialBody)
            }
            if initialCount == head.contentLength {
                try handle.close()
                ticketStore.attachFilePath(dest.path, for: ticketId)
                onTransferReceived?(record, dest, initialCount)
                sendJSON(connection, status: 200, object: [
                    "received": true,
                    "ticketId": ticketId,
                    "sizeBytes": initialCount,
                    "filename": safeFilename,
                ])
                return
            }
            streamUploadBody(
                connection: connection,
                handle: handle,
                dest: dest,
                record: record,
                received: initialCount,
                expected: head.contentLength
            )
        } catch {
            sendJSON(connection, status: 500, object: ["error": "storage_failed"])
        }
    }

    private func streamUploadBody(
        connection: NWConnection,
        handle: FileHandle,
        dest: URL,
        record: DesktopLanTicketStore.TicketRecord,
        received: Int64,
        expected: Int64
    ) {
        let remaining = expected - received
        let chunkMax = Int(min(remaining, 256 * 1024))
        connection.receive(minimumIncompleteLength: 1, maximumLength: max(1, chunkMax)) { [weak self] data, _, isComplete, error in
            guard let self else {
                try? handle.close()
                return
            }
            var total = received
            if let data, !data.isEmpty {
                let allowed = Int(min(Int64(data.count), expected - total))
                do {
                    try handle.write(contentsOf: data.prefix(allowed))
                    total += Int64(allowed)
                } catch {
                    try? handle.close()
                    try? FileManager.default.removeItem(at: dest)
                    self.sendJSON(connection, status: 500, object: ["error": "storage_failed"])
                    return
                }
            }
            if total >= expected {
                try? handle.close()
                self.ticketStore.attachFilePath(dest.path, for: record.ticketId)
                self.onTransferReceived?(record, dest, total)
                self.sendJSON(connection, status: 200, object: [
                    "received": true,
                    "ticketId": record.ticketId,
                    "sizeBytes": total,
                    "filename": dest.lastPathComponent,
                ])
                return
            }
            if error != nil || isComplete {
                try? handle.close()
                try? FileManager.default.removeItem(at: dest)
                connection.cancel()
                return
            }
            self.streamUploadBody(connection: connection, handle: handle, dest: dest, record: record, received: total, expected: expected)
        }
    }

    private func handleDownload(connection: NWConnection, ticketId: String, ticketHeader: String?) {
        let record: DesktopLanTicketStore.TicketRecord
        switch ticketStore.validate(headerValue: ticketHeader, expectedTicketId: ticketId, requiredScope: "file_download") {
        case .valid(let r): record = r
        case .unauthorized: sendJSON(connection, status: 401, object: ["error": "invalid_ticket"]); return
        case .expired: sendJSON(connection, status: 410, object: ["error": "ticket_expired"]); return
        case .forbiddenScope: sendJSON(connection, status: 403, object: ["error": "scope_mismatch"]); return
        }
        guard let path = record.storedFilePath,
              isManagedTransfer(URL(fileURLWithPath: path)),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
              fileSize <= Self.maxTransferBytes,
              let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            sendJSON(connection, status: 404, object: ["error": "file_not_found"])
            return
        }
        let mime = record.mimeType ?? "application/octet-stream"
        let headerText = "HTTP/1.1 200 OK\r\nContent-Type: \(mime)\r\nContent-Length: \(fileSize)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(headerText.utf8), completion: .contentProcessed { [weak self] err in
            guard let self, err == nil else {
                try? handle.close()
                connection.cancel()
                return
            }
            self.streamDownloadBody(connection: connection, handle: handle)
        })
    }

    private func streamDownloadBody(connection: NWConnection, handle: FileHandle) {
        let chunk = (try? handle.read(upToCount: 256 * 1024)) ?? Data()
        if chunk.isEmpty {
            try? handle.close()
            connection.cancel()
            return
        }
        connection.send(content: chunk, completion: .contentProcessed { [weak self] err in
            guard let self, err == nil else {
                try? handle.close()
                connection.cancel()
                return
            }
            self.streamDownloadBody(connection: connection, handle: handle)
        })
    }

    private func handleScreenPeek(
        connection: NWConnection,
        head: ParsedHead,
        ticketId: String,
        ticketHeader: String?
    ) {
        switch ticketStore.validate(headerValue: ticketHeader, expectedTicketId: ticketId, requiredScope: "screen_peek") {
        case .valid: break
        case .unauthorized: sendJSON(connection, status: 401, object: ["error": "invalid_ticket"]); return
        case .expired: sendJSON(connection, status: 410, object: ["error": "ticket_expired"]); return
        case .forbiddenScope: sendJSON(connection, status: 403, object: ["error": "scope_mismatch"]); return
        }
        guard ticketStore.allowScreenFrame(ticketId: ticketId) else {
            sendJSON(connection, status: 429, object: ["error": "rate_limited"])
            return
        }
        let maxEdgePx = min(2048, max(256, Int(head.query["maxEdgePx"] ?? "") ?? 1280))
        guard let provider = screenFrameProvider else {
            sendJSON(connection, status: 503, object: ["error": "screen_unavailable"])
            return
        }
        Task { [weak self] in
            guard let self else { return }
            if let jpeg = await provider(maxEdgePx), !jpeg.isEmpty {
                self.queue.async {
                    self.sendBytes(connection, status: 200, contentType: "image/jpeg", body: jpeg)
                }
            } else {
                self.queue.async {
                    self.sendJSON(connection, status: 403, object: ["error": "screen_denied"])
                }
            }
        }
    }

    // MARK: - HTTP Helpers

    private static func parseHead(_ data: Data) -> ParsedHead? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var lines = text.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let parts = lines.removeFirst().split(separator: " ")
        guard parts.count == 3 else { return nil }
        let method = String(parts[0])
        let target = String(parts[1])
        let path: String
        var query: [String: String] = [:]
        if let qIdx = target.firstIndex(of: "?") {
            path = String(target[..<qIdx])
            let rawQuery = String(target[target.index(after: qIdx)...])
            for pair in rawQuery.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard let key = kv.first else { continue }
                let k = String(key).removingPercentEncoding ?? String(key)
                let v = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
                if query[k] == nil { query[k] = v }
            }
        } else {
            path = target
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let key = line[..<colon].lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }
        let contentLength = Int64(headers["content-length"] ?? "0") ?? -1
        return ParsedHead(method: method, path: path, query: query, headers: headers, contentLength: contentLength)
    }

    private func sendJSON(_ connection: NWConnection, status: Int, object: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        sendBytes(connection, status: status, contentType: "application/json", body: body)
    }

    private func sendBytes(_ connection: NWConnection, status: Int, contentType: String, body: Data) {
        let reason: String = switch status {
        case 200: "OK"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 410: "Gone"
        case 413: "Payload Too Large"
        case 429: "Too Many Requests"
        case 503: "Service Unavailable"
        default: "Status"
        }
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func sanitizeFilename(_ raw: String) -> String {
        let leaf = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? "file"
        if leaf.isEmpty || leaf == "." || leaf == ".." { return "file" }
        return leaf
    }

    private func isManagedTransfer(_ file: URL) -> Bool {
        let directory = transfersDirectory.resolvingSymlinksInPath().path
        let path = file.deletingLastPathComponent().resolvingSymlinksInPath().path
        let resolvedFile = file.resolvingSymlinksInPath()
        return path.hasPrefix(directory + "/") && resolvedFile.deletingLastPathComponent().path == path
    }

    static func localLanAddresses() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            defer { freeifaddrs(ifaddr) }
            var cursor: UnsafeMutablePointer<ifaddrs>? = first
            while let ptr = cursor {
                defer { cursor = ptr.pointee.ifa_next }
                let flags = Int32(ptr.pointee.ifa_flags)
                guard (flags & IFF_UP) != 0, (flags & (IFF_LOOPBACK | IFF_POINTOPOINT)) == 0,
                      let addr = ptr.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else {
                    continue
                }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(decoding: host.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
                    let fields = ip.split(separator: ".").compactMap { UInt8($0) }
                    if fields.count == 4,
                       fields[0] == 10 || (fields[0] == 172 && (16...31).contains(fields[1]))
                           || (fields[0] == 192 && fields[1] == 168),
                       !result.contains(ip) {
                        result.append(ip)
                    }
                }
            }
        }
        return result
    }
}

/// §3.3 LAN acceleration client with strict 1.5s connect timeout and SPKI pinning.
enum DesktopLanAccelClient {
    static let connectTimeoutSeconds: TimeInterval = 1.5

    static func uploadFile(
        fileURL: URL,
        ticket: DesktopLanTicketResponse,
        mimeType: String,
        timeoutSeconds: TimeInterval = connectTimeoutSeconds
    ) async -> Bool {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = false
        let session = URLSession(
            configuration: config,
            delegate: DesktopCloudPinningDelegate(fingerprint: ticket.lanAccel.spkiFingerprint),
            delegateQueue: nil
        )
        defer { session.invalidateAndCancel() }

        let encodedTicketId = ticket.ticketId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ticket.ticketId
        for address in ticket.lanAccel.addresses {
            let host = address.contains(":") ? "[\(address)]" : address
            guard let url = URL(string: "https://\(host):\(ticket.lanAccel.port)/lan/v1/transfers/\(encodedTicketId)") else {
                continue
            }
            var request = URLRequest(url: url)
            request.httpMethod = "PUT"
            request.setValue(mimeType, forHTTPHeaderField: "Content-Type")
            request.setValue("\(ticket.ticketId).\(ticket.secret)", forHTTPHeaderField: "X-Amber-Lan-Ticket")
            do {
                let (_, response) = try await session.upload(for: request, fromFile: fileURL)
                if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    return true
                }
            } catch {
                if Task.isCancelled { return false }
                continue
            }
        }
        return false
    }

    static func downloadFile(
        ticket: DesktopLanTicketResponse,
        destinationURL: URL,
        timeoutSeconds: TimeInterval = connectTimeoutSeconds
    ) async -> Bool {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = false
        let session = URLSession(
            configuration: config,
            delegate: DesktopCloudPinningDelegate(fingerprint: ticket.lanAccel.spkiFingerprint),
            delegateQueue: nil
        )
        defer { session.invalidateAndCancel() }

        let encodedTicketId = ticket.ticketId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ticket.ticketId
        for address in ticket.lanAccel.addresses {
            let host = address.contains(":") ? "[\(address)]" : address
            guard let url = URL(string: "https://\(host):\(ticket.lanAccel.port)/lan/v1/transfers/\(encodedTicketId)") else {
                continue
            }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("\(ticket.ticketId).\(ticket.secret)", forHTTPHeaderField: "X-Amber-Lan-Ticket")
            do {
                let (tempURL, response) = try await session.download(for: request)
                if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if FileManager.default.fileExists(atPath: destinationURL.path) {
                        try FileManager.default.removeItem(at: destinationURL)
                    }
                    try FileManager.default.moveItem(at: tempURL, to: destinationURL)
                    return true
                }
            } catch {
                if Task.isCancelled { return false }
                continue
            }
        }
        return false
    }

    static func fetchScreenFrame(
        ticket: DesktopLanTicketResponse,
        maxEdgePx: Int = 1280,
        timeoutSeconds: TimeInterval = connectTimeoutSeconds
    ) async -> Data? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds + 2.0
        config.waitsForConnectivity = false
        let session = URLSession(
            configuration: config,
            delegate: DesktopCloudPinningDelegate(fingerprint: ticket.lanAccel.spkiFingerprint),
            delegateQueue: nil
        )
        defer { session.invalidateAndCancel() }

        let encodedTicketId = ticket.ticketId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ticket.ticketId
        for address in ticket.lanAccel.addresses {
            let host = address.contains(":") ? "[\(address)]" : address
            guard let url = URL(string: "https://\(host):\(ticket.lanAccel.port)/lan/v1/screen/\(encodedTicketId)?maxEdgePx=\(maxEdgePx)") else {
                continue
            }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("\(ticket.ticketId).\(ticket.secret)", forHTTPHeaderField: "X-Amber-Lan-Ticket")
            do {
                let (data, response) = try await session.data(for: request)
                if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty {
                    return data
                }
            } catch {
                if Task.isCancelled { return nil }
                continue
            }
        }
        return nil
    }
}

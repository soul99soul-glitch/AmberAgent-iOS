import Foundation
import GatewayCore
import Network
import Security

public struct HTTPRequest: Sendable {
    public var method: String
    public var path: String
    public var query: String?
    public var headers: [String: String]
    public var body: Data

    public init(method: String, path: String, query: String? = nil, headers: [String: String], body: Data) {
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
    }

    public var bearerToken: String? {
        guard let value = headers["authorization"], value.count > 7,
              value.prefix(7).lowercased() == "bearer " else { return nil }
        return String(value.dropFirst(7))
    }

    public var queryParameters: [String: String] {
        guard let query, !query.isEmpty else { return [:] }
        var result: [String: String] = [:]
        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let rawKey = String(parts[0]).replacingOccurrences(of: "+", with: " ")
            let key = rawKey.removingPercentEncoding ?? rawKey
            let rawValue = parts.count > 1 ? String(parts[1]).replacingOccurrences(of: "+", with: " ") : ""
            let value = rawValue.removingPercentEncoding ?? rawValue
            if result[key] == nil { result[key] = value }
        }
        return result
    }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var body: Data
    public var headers: [String: String]

    public init(status: Int, body: Data = Data(), headers: [String: String] = [:]) {
        self.status = status
        self.body = body
        self.headers = headers
    }

    public static func json(_ status: Int, _ object: Any, headers: [String: String] = [:]) -> HTTPResponse {
        HTTPResponse(
            status: status,
            body: (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data(),
            headers: headers
        )
    }

    public static func error(_ status: Int, _ message: String, headers: [String: String] = [:]) -> HTTPResponse {
        json(status, ["error": message], headers: headers)
    }
}

/// One request per connection (`Connection: close`), JSON bodies up to 100KB (+ headers),
/// and up to 12MB for `/v2/relay/items` and `/v2/dialogue/*` attachment endpoints.
public final class HTTPServer {
    public typealias Handler = (HTTPRequest, @escaping (HTTPResponse) -> Void) -> Void

    static let maxRequest = 128 * 1024
    static let maxLargeRequest = 12 * 1024 * 1024
    static let maxHeaderBytes = 64 * 1024
    /// Clients read for 25 s, so a slow handler still answers before they give up and retry another address.
    static let connectionTimeout: TimeInterval = 20
    /// Long-poll event streams may wait up to 25 s before answering.
    static let longPollConnectionTimeout: TimeInterval = 35
    /// Reachable from the internet through the VPS tunnel: cap open sockets so idle connections can't exhaust
    /// the daemon's descriptors (hook socket, registry writes, push requests share them).
    static let maxConnections = 32

    private let listener: NWListener
    private let queue: DispatchQueue
    private let handler: Handler
    /// Touched only on `queue`.
    private var openConnections = 0

    public init(port: UInt16, identity: SecIdentity?, queue: DispatchQueue, handler: @escaping Handler) throws {
        let parameters: NWParameters
        if let identity, let secIdentity = sec_identity_create(identity) {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, secIdentity)
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
            parameters = NWParameters(tls: tls)
        } else {
            parameters = .tcp
        }
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters, on: port == 0 ? .any : NWEndpoint.Port(rawValue: port)!)
        self.queue = queue
        self.handler = handler
    }

    public var port: UInt16? { listener.port?.rawValue }

    /// Blocks until the listener is ready (or failed) so callers can report bind errors synchronously.
    /// Must not be called on `queue`.
    public func start() throws {
        let ready = DispatchSemaphore(value: 0)
        var failure: Error?
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case .failed(let error): failure = error; ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        if let failure { throw failure }
    }

    public func stop() {
        listener.cancel()
    }

    private func accept(_ connection: NWConnection) {
        guard openConnections < Self.maxConnections else { return connection.cancel() }
        openConnections += 1
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .failed: connection?.cancel()
            case .cancelled: self?.openConnections -= 1
            default: break
            }
        }
        connection.start(queue: queue)
        let timeoutWork = DispatchWorkItem { [weak connection] in connection?.cancel() }
        queue.asyncAfter(deadline: .now() + Self.connectionTimeout, execute: timeoutWork)
        receive(connection, buffer: Data(), timeoutWork: timeoutWork)
    }

    private func receive(_ connection: NWConnection, buffer: Data, timeoutWork: DispatchWorkItem) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self, connection] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.count > Self.maxLargeRequest + Self.maxHeaderBytes {
                return self.respond(connection, .error(413, "request too large"))
            }
            switch Self.parse(buffer) {
            case .complete(let request):
                timeoutWork.cancel()
                let handlerTimeout = request.path == "/v2/devices/self/events"
                    ? Self.longPollConnectionTimeout
                    : Self.connectionTimeout
                let handlerWork = DispatchWorkItem { [weak connection] in connection?.cancel() }
                self.queue.asyncAfter(deadline: .now() + handlerTimeout, execute: handlerWork)
                self.handler(request) { response in
                    self.respond(connection, response)
                }
            case .tooLarge:
                self.respond(connection, .error(413, "request too large"))
            case .invalid:
                self.respond(connection, .error(400, "bad request"))
            case .incomplete:
                if error != nil || isComplete {
                    timeoutWork.cancel()
                    return connection.cancel()
                }
                self.receive(connection, buffer: buffer, timeoutWork: timeoutWork)
            }
        }
    }

    private func respond(_ connection: NWConnection, _ response: HTTPResponse) {
        let reason = [
            200: "OK", 201: "Created", 202: "Accepted",
            400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
            409: "Conflict", 413: "Payload Too Large",
            500: "Internal Server Error", 502: "Bad Gateway",
            503: "Service Unavailable", 504: "Gateway Timeout"
        ][response.status] ?? "Status"
        let hasContentType = response.headers.keys.contains { $0.lowercased() == "content-type" }
        var head = "HTTP/1.1 \(response.status) \(reason)\r\n"
        if !hasContentType {
            head += "Content-Type: application/json\r\n"
        }
        for (name, value) in response.headers.sorted(by: { $0.key < $1.key }) {
            let safeName = name.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            let safeValue = value.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            if !safeName.isEmpty {
                head += "\(safeName): \(safeValue)\r\n"
            }
        }
        head += "Content-Length: \(response.body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + response.body, completion: .contentProcessed { _ in connection.cancel() })
    }

    enum ParseResult {
        case incomplete
        case tooLarge
        case invalid
        case complete(HTTPRequest)
    }

    static func allowsLargeBody(method: String, path: String) -> Bool {
        guard method == "POST" else { return false }
        if path == "/v2/relay/items" || path == "/v2/relay" || path == "/v2/dialogue/messages" { return true }
        guard path.hasPrefix("/v2/work-items/") else { return false }
        let parts = path.dropFirst("/v2/work-items/".count).split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && parts[1] == "inputs"
    }

    static func parse(_ buffer: Data) -> ParseResult {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            return buffer.count > maxHeaderBytes ? .tooLarge : .incomplete
        }
        guard end.upperBound <= maxHeaderBytes else { return .tooLarge }
        guard let head = String(data: buffer[..<end.lowerBound], encoding: .utf8) else { return .invalid }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count == 3 else { return .invalid }
        let method = String(requestLine[0])
        let rawTarget = String(requestLine[1])
        let path: String
        let query: String?
        if let qIndex = rawTarget.firstIndex(of: "?") {
            path = String(rawTarget[..<qIndex])
            query = String(rawTarget[rawTarget.index(after: qIndex)...])
        } else {
            path = rawTarget
            query = nil
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return .invalid }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0 else { return .invalid }
        let bodyLimit: Int
        if method == "POST", path == "/v2/handoff" {
            bodyLimit = HandoffStore.maxHttpBodyBytes
        } else {
            bodyLimit = allowsLargeBody(method: method, path: path) ? maxLargeRequest : maxRequest - end.upperBound
        }
        guard length <= bodyLimit else { return .tooLarge }
        let body = buffer[end.upperBound...]
        guard body.count >= length else { return .incomplete }
        return .complete(HTTPRequest(method: method, path: path, query: query, headers: headers, body: Data(body.prefix(length))))
    }
}

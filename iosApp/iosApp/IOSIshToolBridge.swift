#if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES || DEBUG
import Foundation
import Network
import UIKit

/// One listener per foreground command. Only the guest process environment contains
/// credentials. The helper is constant, including when shell tracing is enabled.
final class IOSIshToolBridge: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "app.amber.ish.callback")
    private let lock = NSLock()
    private var token: String? = UUID().uuidString + UUID().uuidString
    private var connections = [ObjectIdentifier: NWConnection]()
    private var tasks = [ObjectIdentifier: Task<Void, Never>]()
    private let tools: IOSJsSandboxTools
    private var backgroundObserver: NSObjectProtocol?

    init(tools: IOSJsSandboxTools) throws {
        self.tools = tools
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: nil) { [weak self] _ in self?.close() }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, self.accept(connection) else { connection.cancel(); return }
            connection.start(queue: self.queue)
            self.receive(connection, buffer: Data())
        }
    }

    func start() async throws -> [String: String] {
        let stream = AsyncThrowingStream<UInt16, Error> { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let port = self?.listener.port?.rawValue { continuation.yield(port) }
                    continuation.finish()
                case .failed(let error): continuation.finish(throwing: error)
                case .cancelled: continuation.finish(throwing: CancellationError())
                default: break
                }
            }
            listener.start(queue: queue)
        }
        for try await port in stream {
            try Task.checkCancellation()
            guard let token = lock.withLock({ token }) else { break }
            return ["AMBER_TOOL_PORT": String(port), "AMBER_TOOL_TOKEN": token,
                    "PATH": "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": "/root"]
        }
        throw CancellationError()
    }

    func close() {
        let active = lock.withLock {
            token = nil
            defer { connections.removeAll(); tasks.removeAll() }
            return (Array(connections.values), Array(tasks.values))
        }
        if let observer = lock.withLock({ defer { backgroundObserver = nil }; return backgroundObserver }) {
            NotificationCenter.default.removeObserver(observer)
        }
        listener.cancel()
        active.0.forEach { $0.cancel() }
        active.1.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) -> Bool {
        lock.withLock {
            guard token != nil, connections.count < 8 else { return false }
            connections[ObjectIdentifier(connection)] = connection
            return true
        }
    }

    private func finish(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        lock.withLock {
            connections[id] = nil
            tasks[id] = nil
        }
        connection.cancel()
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
            guard let self else { return }
            guard let data, error == nil, buffer.count + data.count <= 128 * 1024 else {
                self.finish(connection)
                return
            }
            let next = buffer + data
            guard next.last == 10 else {
                if done { self.finish(connection) }
                else { self.receive(connection, buffer: next) }
                return
            }
            let line = String(decoding: next.dropLast(), as: UTF8.self)
            self.lock.withLock {
                guard self.token != nil else { return }
                self.tasks[ObjectIdentifier(connection)] = Task { [weak self] in
                    guard let self else { return }
                    let response = await self.reply(line)
                    connection.send(content: Data((response + "\n").utf8), completion: .contentProcessed { _ in
                        self.finish(connection)
                    })
                }
            }
        }
    }

    func reply(_ line: String) async -> String {
        let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 3, lock.withLock({ token == fields[0] }),
              tools.availableToolNames.contains(fields[1]),
              let bytes = Data(base64Encoded: fields[2]), bytes.range(of: Data(fields[0].utf8)) == nil,
              (try? JSONSerialization.jsonObject(with: bytes)) is [String: Any],
              !Task.isCancelled, let text = await tools.hostCall(fields[1], String(decoding: bytes, as: UTF8.self)),
              !Task.isCancelled, lock.withLock({ token != nil }) else { return #"1 {"ok":false,"error":"denied"}"# }
        let value = (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)) ?? text
        guard let encoded = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed) else {
            return #"1 {"ok":false,"error":"invalid_result"}"#
        }
        let status = (try? IOSBlockCall.checkResult(text)) == nil ? "1 " : "0 "
        return status + String(decoding: encoded, as: UTF8.self)
    }

    static let helper = #"""
    amber_dir=$(mktemp -d) || exit 1
    trap 'rm -f "$amber_dir/amber-tool"; rmdir "$amber_dir"' EXIT
    cat > "$amber_dir/amber-tool" <<'AMBER_TOOL'
    #!/bin/sh
    set +x
    [ "$1" = call ] && [ -n "$2" ] || exit 2
    if [ "$#" -gt 2 ]; then input=$3; else input=$(cat); fi
    [ -n "$input" ] || input='{}'
    payload=$(printf '%s' "$input" | busybox base64 | tr -d '\n')
    reply=$(printf '%s\t%s\t%s\n' "$AMBER_TOOL_TOKEN" "$2" "$payload" | /usr/bin/nc 127.0.0.1 "$AMBER_TOOL_PORT") || exit 1
    case "$reply" in
      '0 '*) printf '%s\n' "${reply#0 }" ;;
      '1 '*) printf '%s\n' "${reply#1 }"; exit 1 ;;
      *) exit 1 ;;
    esac
    AMBER_TOOL
    chmod 700 "$amber_dir/amber-tool" || exit 1
    export PATH="$amber_dir:$PATH"

    """#
}
#endif

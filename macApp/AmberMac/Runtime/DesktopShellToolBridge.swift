import Darwin
import Foundation
@preconcurrency import GatewayCore
@preconcurrency import GatewayTransport

/// A command owns its endpoint and the only credential accepted there. UnixSocketServer
/// serializes requests on its queue. The condition also lets cancellation wake that queue
/// without waiting on a host call (e.g. a pending approval on the main actor).
final class DesktopShellToolBridge: @unchecked Sendable {
    private let queue = DispatchQueue(label: "amber.shell.tool")
    private let directory = "/tmp/amber-\(UUID().uuidString)"
    private var endpoint: String { directory + "/tool.sock" }
    private var cli: String { directory + "/amber-tool" }
    private let hostCall: DesktopPluginHostCall
    private var server: UnixSocketServer?
    private let condition = NSCondition()
    private var token: String? = UUID().uuidString
    private var pending: Task<Void, Never>?
    private var reply: Data?
    private var failure: Error?

    init(gateway: URL, hostCall: @escaping DesktopPluginHostCall) throws {
        self.hostCall = hostCall
        // Short private path for sockaddr_un. Never reuse a pre-existing directory.
        guard mkdir(directory, 0o700) == 0 else { throw DesktopRuntimeError.message("无法建立命令工具目录。") }
        do {
            try FileManager.default.createSymbolicLink(atPath: cli, withDestinationPath: gateway.path)
            let socket = UnixSocketServer(path: endpoint, queue: queue, respond: { [weak self] in self?.respond($0) })
            if let asr = DesktopTinyASR.local {
                // Expose only the optional CLI in the command's private PATH, even for GUI launches.
                try? FileManager.default.createSymbolicLink(atPath: directory + "/tinyasr", withDestinationPath: asr.executable.path)
            }
            server = socket
            try socket.start()
        } catch {
            stop()
            throw error
        }
    }

    func environment(login: [String: String]?, inherited: [String: String], inputsJSON: String?) -> [String: String] {
        var env = DesktopLoginEnvironment.filtered(login ?? inherited)
        let path = login?["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = directory + ":" + path
        env["AMBER_INPUTS"] = inputsJSON ?? "{}"
        env[ShellToolRequest.endpointKey] = endpoint
        env[ShellToolRequest.tokenKey] = condition.withLock { token }
        return env
    }

    func checkFailure() throws {
        if let error = condition.withLock({ failure }) { throw error }
    }

    func stop() {
        condition.lock()
        guard token != nil else { condition.unlock(); return }
        token = nil
        let task = pending
        pending = nil
        if task != nil { failure = DesktopBlockFailure("命令已退出，仍在执行的工具结果未知。", kind: .unknown) }
        condition.signal()
        condition.unlock()
        task?.cancel()
        // Revoke even if a client has connected but has not finished writing.
        unlink(endpoint)
        unlink(directory + "/tinyasr")
        unlink(cli)
        rmdir(directory)
        queue.async { [self] in server?.stop(); server = nil }
    }

    private func respond(_ data: Data) -> Data? {
        guard let request = try? JSONDecoder().decode(ShellToolRequest.self, from: data),
              let encoded = try? JSONEncoder().encode(request.arguments) else { return nil }
        let input = String(decoding: encoded, as: UTF8.self)
        condition.lock()
        defer { condition.unlock() }
        guard let expected = token, request.token == expected, failure == nil,
              !request.name.isEmpty, !request.name.contains(expected), !input.contains(expected) else { return nil }
        reply = nil
        pending = Task { [weak self, hostCall, name = request.name] in
            do {
                try Task.checkCancellation()
                let output = try await hostCall(name, input)
                let bytes = Data(output.utf8)
                let parsed = try? JSONDecoder().decode(GatewayCore.JSONValue.self, from: bytes)
                let response = try parsed == nil ? JSONEncoder().encode(output) : bytes
                guard response.count <= UnixSocketServer.maxMessageSize else {
                    throw DesktopBlockFailure("工具回复过大，命令已停止，请先核对执行结果。", kind: .unknown)
                }
                self?.finish(response, error: nil)
            } catch {
                let value = GatewayCore.JSONValue.object(["ok": .bool(false), "error": .string(error.localizedDescription)])
                self?.finish(try? JSONEncoder().encode(value), error: error)
            }
        }
        while token != nil && pending != nil { condition.wait() }
        return token == nil ? nil : reply
    }

    private func finish(_ data: Data?, error: Error?) {
        condition.withLock {
            guard token != nil else { return }
            reply = data
            failure = error
            pending = nil
            condition.signal()
        }
    }
}

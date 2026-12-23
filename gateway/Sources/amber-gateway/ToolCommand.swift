import Foundation
import GatewayCore
import GatewayTransport

enum ToolCommand {
    static func run(_ args: [String]) -> Int32 {
        guard (2...3).contains(args.count), args[0] == "call", !args[1].isEmpty else {
            return fail("usage: amber-tool call <tool> [JSON]", status: 64)
        }
        let environment = ProcessInfo.processInfo.environment
        guard let endpoint = environment[ShellToolRequest.endpointKey], !endpoint.isEmpty,
              let token = environment[ShellToolRequest.tokenKey], !token.isEmpty else {
            return fail("tool_bridge_unavailable")
        }
        let input: Data
        if args.count == 3 && args[2] != "-" {
            input = Data(args[2].utf8)
        } else {
            input = isatty(STDIN_FILENO) == 1 ? Data() :
                FileHandle.standardInput.readData(ofLength: UnixSocketServer.maxMessageSize + 1)
        }
        guard let arguments = try? JSONDecoder().decode([String: JSONValue].self, from: input.isEmpty ? Data("{}".utf8) : input) else {
            return fail("expected_json_object", status: 64)
        }
        let request = ShellToolRequest(token: token, name: args[1], arguments: arguments)
        guard let payload = try? JSONEncoder().encode(request), payload.count <= UnixSocketServer.maxMessageSize else {
            return fail("invalid_or_oversized_request", status: 64)
        }
        // The shell's deadline normally closes the channel first. A lost reply is never retried.
        guard let reply = UnixSocketClient.request(payload, to: endpoint, timeout: 3600),
              let result = try? JSONDecoder().decode(JSONValue.self, from: reply),
              let line = try? JSONEncoder().encode(result) else {
            return fail("tool_outcome_unknown")
        }
        // One JSON line per call, including tools whose native response is pretty-printed.
        FileHandle.standardOutput.write(line + Data([10]))
        guard case .object(let object) = result else { return 0 }
        if object["ok"] == .bool(false) || object["isError"] == .bool(true) { return 1 }
        if case .string(let status) = object["status"],
           ["failed", "denied", "cancelled", "outcome_unknown", "durability_failure", "pending"].contains(status) { return 1 }
        switch object["error"] {
        case nil, .null, .bool(false): return 0
        case .string(let text): return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : 1
        case .object(let fields): return fields.isEmpty ? 0 : 1
        case .array(let values): return values.isEmpty ? 0 : 1
        default: return 1
        }
    }

    private static func fail(_ message: String, status: Int32 = 1) -> Int32 {
        if let data = try? JSONEncoder().encode(JSONValue.object(["ok": .bool(false), "error": .string(message)])) {
            FileHandle.standardOutput.write(data + Data([10]))
        }
        return status
    }
}

import Foundation
import GatewayCore

/// Local to one shell invocation. This protocol does not use the persistent gateway control socket.
public struct ShellToolRequest: Codable, Sendable {
    public static let endpointKey = "AMBER_TOOL_SOCKET"
    public static let tokenKey = "AMBER_TOOL_TOKEN"
    public let token: String
    public let name: String
    public let arguments: [String: JSONValue]

    public init(token: String, name: String, arguments: [String: JSONValue]) {
        self.token = token
        self.name = name
        self.arguments = arguments
    }
}

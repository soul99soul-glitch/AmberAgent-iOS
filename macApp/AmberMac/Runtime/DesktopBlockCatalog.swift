import CryptoKit
import Foundation

/// A block may continue after an ordinary tool error. These failures must cross every parent.
struct DesktopBlockFailure: LocalizedError, Equatable, Sendable {
    enum Kind: Sendable { case denied, unknown, durability }
    let message: String
    let kind: Kind
    init(_ message: String, kind: Kind = .denied) {
        self.message = message
        self.kind = kind
    }
    var errorDescription: String? { message }

    static func failureStatus(for code: String) -> String? {
        switch code {
        case "device_denied", "denied", "permission_denied", "capability_denied", "approval_denied",
             "approval_required", "device_tool_forbidden", "cycle_detected", "depth_exceeded",
             "egress_authorization_required", "pending_confirmation":
            "denied"
        case "call_cancelled", "cancelled": "cancelled"
        case "durability_failure", "ledger_failed": "durability_failure"
        case "pending", "device_timeout", "call_failed", "outcome_unknown", "unknown_after_action", "timeout", "timed_out":
            "outcome_unknown"
        default: nil
        }
    }

    // A completed device transport can still carry a failed tool result.
    static func checkResult(_ fields: [String: DesktopRecipeJSONValue], tool: String, message: String) throws {
        try checkFailure(fields, deviceCall: tool == "device_call", message: message)
        if tool == "device_call", fields["status"] == .string("completed"), case .object(let result) = fields["result"] {
            try checkFailure(result, deviceCall: true, message: message)
            if result["ok"] == .bool(false) || result["isError"] == .bool(true) || result["status"] == .string("failed") {
                throw DesktopRuntimeError.message(message)
            }
        }
    }

    private static func checkFailure(_ fields: [String: DesktopRecipeJSONValue], deviceCall: Bool, message: String) throws {
        let error = fields["error"]
        let code: DesktopRecipeJSONValue?
        if case .object(let info) = error { code = info["code"] } else { code = error }
        for value in [code, fields["code"], fields["status"]] {
            guard case .string(let key) = value, deviceCall || key != "pending",
                  let status = failureStatus(for: key) else { continue }
            switch status {
            case "outcome_unknown": throw Self(message, kind: .unknown)
            case "durability_failure": throw Self(message, kind: .durability)
            default: throw Self(message)
            }
        }
        if fields["timed_out"] == .bool(true) { throw Self(message, kind: .unknown) }
        if fields["fatal"] == .bool(true) || fields["denied"] == .bool(true) || fields["cancelled"] == .bool(true) {
            throw Self(message)
        }
    }
}

enum DesktopBlockStack {
    struct Frame: Sendable, Equatable {
        let name: String
        let hash: String?
    }
    static let maxDepth = 4
    @TaskLocal static var frames: [Frame] = []

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func adding(_ id: String, hash: String?) throws -> [Frame] {
        guard !frames.contains(where: { $0.name == id }) else {
            throw DesktopBlockFailure("cycle_detected: \(id)")
        }
        guard frames.count < maxDepth else { throw DesktopBlockFailure("depth_exceeded: \(id)") }
        return frames + [Frame(name: id, hash: hash)]
    }

    @MainActor static func withBlock<T: Sendable>(_ id: String, hash: String? = nil,
        operation: @MainActor () async throws -> T) async throws -> T {
        try await $frames.withValue(adding(id, hash: hash), operation: operation)
    }
}

@MainActor final class DesktopBlockCatalog {
    let recipes: DesktopRecipeStore
    let scripts: DesktopScriptStore

    init(recipes: DesktopRecipeStore, plugins: DesktopPluginStore) {
        self.recipes = recipes
        scripts = DesktopScriptStore(directory: recipes.directory)
        // Loading parses structure only. Resolve dependencies against all enabled declarations,
        // independent of the order in which the filesystem returned the packages.
        recipes.currentTools = { [weak self, weak plugins] in
            guard let self, let plugins else { return [] }
            return plugins.activeRecipeRegisteredTools().union(self.declarations.map(\.name))
        }
    }

    var declarations: [DesktopToolDeclaration] {
        let list = DesktopToolRegistry.declaration("recipes_list", "列出本机 Recipe、启用状态与调用名。", properties: [:])
        let enabled = recipes.recipes.filter(\.enabled).map { item in
            let inputs = item.manifest.inputs
            let properties = inputs.mapValues { input -> [String: DesktopRecipeJSONValue] in
                var field: [String: DesktopRecipeJSONValue] = ["type": .string(input.rawValue)]
                field["default"] = input.defaultValue
                return field
            }
            let schema = DesktopRecipeJSONValue.object([
                "type": .string("object"), "additionalProperties": .bool(false),
                "properties": .object(properties.mapValues(DesktopRecipeJSONValue.object)),
                "required": .array(inputs.keys.sorted().filter { inputs[$0]?.defaultValue == nil }.map(DesktopRecipeJSONValue.string))
            ])
            return DesktopToolDeclaration(name: "recipe__" + item.id, description: item.manifest.description,
                parametersJSON: (try? DesktopJSON.encode(schema)) ?? "{}", needsApproval: false)
        }
        return [list] + enabled + scripts.declarations
    }

    func listRecipes() throws -> String {
        if let error = recipes.loadError { throw DesktopRuntimeError.message(error) }
        let items = recipes.recipes.map { item in
            DesktopRecipeJSONValue.object([
                "name": .string(item.id), "version": .string(item.manifest.version),
                "description": .string(item.manifest.description), "enabled": .bool(item.enabled),
                "allowRemote": .bool(item.manifest.allowRemote == true), "tool_id": .string("recipe__" + item.id)
            ])
        }
        return try DesktopJSON.encode(DesktopRecipeJSONValue.object(["ok": .bool(true), "recipes": .array(items)]))
    }

    func recipe(_ id: String) throws -> DesktopInstalledRecipe {
        guard recipes.loadError == nil,
              let item = recipes.recipes.first(where: { $0.id == id && $0.enabled }) else {
            throw DesktopBlockFailure("Recipe 未安装或已停用。")
        }
        return item
    }

    func remoteName(_ requested: String) -> String? {
        let candidates = requested.hasPrefix("recipe__") || requested.hasPrefix("script__")
            ? [requested] : ["recipe__" + requested, "script__" + requested]
        let allowed = candidates.filter { name in
            if name.hasPrefix("recipe__") {
                return (try? recipe(String(name.dropFirst(8))))?.manifest.allowRemote == true
            }
            return (try? scripts.script(named: String(name.dropFirst(8))))?.allowRemote == true
        }
        return allowed.count == 1 ? allowed[0] : nil
    }
}

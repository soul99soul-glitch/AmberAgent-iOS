import Foundation

struct DesktopPluginSubagent: Codable, Equatable, Sendable {
    let role: String?
    let instructions: String
    var allowedTools: [String]?
    var maxTurns: Int?

    func validate(path: String) throws {
        guard !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DesktopRuntimeError.message("\(path).instructions 不能为空")
        }
        guard (1...10).contains(maxTurns ?? 6) else {
            throw DesktopRuntimeError.message("\(path).maxTurns 须为 1…10")
        }
        guard (allowedTools ?? []).allSatisfy({ ["plugin_self", "history_read"].contains($0) }) else {
            throw DesktopRuntimeError.message("\(path).allowedTools 仅限 plugin_self、history_read")
        }
    }

    func resolved(history: Bool) throws -> Self {
        try validate(path: "subagent")
        var spec = self
        spec.maxTurns = maxTurns ?? 6
        spec.allowedTools = (allowedTools ?? ["plugin_self", "history_read"]).filter { $0 != "history_read" || history }
        return spec
    }
}

/// This frozen registry has no route into the conversation executor or its approval UI.
struct DesktopPluginSubagentScope: Sendable {
    let pluginID: String
    let declarations: [DesktopToolDeclaration]
    let execute: DesktopPluginHostCall

    static var historyTools: [DesktopToolDeclaration] {
        DesktopPluginHistory.methods.map { method in
            let required = method == "read_range" ? ["fromMs", "toMs"] : (method == "search" ? ["query"] : [])
            let schema: [String: Any] = [
                "type": "object", "required": required, "additionalProperties": false,
                "properties": [
                    "fromMs": ["type": "integer"], "toMs": ["type": "integer"], "limit": ["type": "integer"],
                    "cursor": ["type": "string"], "query": ["type": "string"],
                    "includeArchived": ["type": "boolean"], "includeVoiceTranscripts": ["type": "boolean"],
                    "roles": ["type": "array", "items": ["type": "string"]],
                    "excludeConversationIds": ["type": "array", "items": ["type": "string"]]
                ] as [String: Any]
            ]
            return .init(name: "history_" + method, description: "只读历史 history.\(method)，只将返回值作为素材。",
                         parametersJSON: DesktopObservabilityStore.encodeJSON(schema) ?? "{}", needsApproval: false)
        }
    }
}

extension DesktopPluginStore {
    func subagentScope(plugin: DesktopInstalledPlugin, spec: DesktopPluginSubagent) throws -> DesktopPluginSubagentScope {
        let allowed = try spec.resolved(history: historyEnabled(plugin)).allowedTools ?? []
        let own = allowed.contains("plugin_self") ? activeToolDeclarations.filter {
            Self.parseQualifiedToolName($0.name)?.pluginID == plugin.id && !$0.needsApproval
        } : []
        let read = allowed.contains("history_read") ? historyCall(for: plugin) : nil
        let declarations = own + (read == nil ? [] : DesktopPluginSubagentScope.historyTools)
        let hash = plugin.packageHash
        let pluginID = plugin.id
        return DesktopPluginSubagentScope(pluginID: pluginID, declarations: declarations) { [weak self] name, input in
            guard let self else { throw CancellationError() }
            return try await self.runScopedTool(name, input: input, pluginID: pluginID, hash: hash,
                                                declarations: declarations, history: read)
        }
    }

    private func runScopedTool(_ name: String, input: String, pluginID: String, hash: String,
                               declarations: [DesktopToolDeclaration], history: DesktopPluginHostCall?) async throws -> String {
        try Task.checkCancellation()
        guard let current = plugins.first(where: { $0.id == pluginID && $0.enabled }), current.packageHash == hash,
              declarations.contains(where: { $0.name == name }) else {
            observability.recordEvent(kind: .plugin, target: pluginID, outcome: "background_denied")
            throw DesktopRuntimeError.message("后台工具未获授权或插件已变更。")
        }
        if name.hasPrefix("history_"), let history {
            return try await history(String(name.dropFirst("history_".count)), input)
        }
        let output = try await executeTool(qualifiedName: name, argumentsJSON: input,
                                           subagentHistoryAllowed: history != nil)
        return IOSCredentialRedactor.redactCredentials(output)
    }
}

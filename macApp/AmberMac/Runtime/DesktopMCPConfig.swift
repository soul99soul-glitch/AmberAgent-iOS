import Foundation

// app_config / extensions uses the same server IDs, store and connections as Settings.
enum DesktopMCPConfig {
    static let fields = ["name", "command", "args", "env", "enabled"]
    static let createFields = fields + ["mcpServers"]
    static let editFields = fields + ["refresh", "reconnect"]
    static let processFields: Set<String> = ["command", "args", "env", "mcpServers", "refresh", "reconnect"]

    static func patch(_ input: [String: Any]) -> [String: Any] {
        if let key = input["key"] as? String, let value = input["value"] { return [key: value] }
        return input["values"] as? [String: Any] ?? [:]
    }

    static func modifiesCredentials(_ values: [String: Any], editing: Bool) -> Bool {
        // Replacing an existing environment can also delete credentials by omission.
        func hasSecret(_ entry: [String: Any]) -> Bool {
            guard let env = entry["env"] as? [String: Any] else { return false }
            return env.keys.contains(where: IOSCredentialRedactor.isHeaderSensitive)
        }
        let entries = values["mcpServers"] as? [String: [String: Any]]
        return (editing && values["env"] != nil) || hasSecret(values) || entries?.values.contains(where: hasSecret) == true
    }

    // Keep the original invocation in memory for execution only. The approval, journal,
    // displayed transcript and the next model request all use this same projection.
    static func publicArguments(_ raw: String) -> String {
        guard var input = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { return "{}" }
        guard input["domain"] as? String == "extensions" else { return raw }
        var values = patch(input)
        guard !processFields.isDisjoint(with: values.keys) else { return raw }
        func masked(_ entry: [String: Any]) -> [String: Any] {
            var safe = entry
            if let env = entry["env"] as? [String: Any] {
                safe["env"] = env.mapValues { _ in DesktopHistoryRedaction.mask }
            } else if entry["env"] != nil { safe["env"] = DesktopHistoryRedaction.mask }
            if entry["args"] != nil { safe["args"] = DesktopHistoryRedaction.mask }
            return safe
        }
        if let entries = values["mcpServers"] as? [String: [String: Any]] {
            values["mcpServers"] = entries.mapValues(masked)
        } else if values["mcpServers"] != nil { values["mcpServers"] = DesktopHistoryRedaction.mask }
        input["values"] = masked(values)
        input["key"] = nil
        input["value"] = nil
        let safe = IOSCredentialRedactor.redactToolPayload(input)
        guard let data = try? JSONSerialization.data(withJSONObject: safe, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    static func flag(_ raw: Any?) -> Bool? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}

@MainActor extension DesktopMCPManager {
    func stdioValues(_ server: DesktopMCPServer) -> [String: Any] {
        // Positional arguments can carry opaque credentials. Return their count only.
        let secrets = (Array(server.environment.values) + Array(server.headers.values)).filter { !$0.isEmpty }
        func safe(_ text: String) -> String {
            let masked = secrets.reduce(text) { $0.replacingOccurrences(of: $1, with: DesktopHistoryRedaction.mask) }
            return DesktopHistoryRedaction.redact(IOSCredentialRedactor.redactCredentials(masked))
        }
        return [
            "id": server.id.uuidString, "transport": server.transport.rawValue,
            "name": safe(server.name), "command": safe(server.command), "enabled": server.enabled,
            "argumentCount": server.arguments.count, "envKeys": server.environment.keys.sorted().map(safe),
            "credentialsAvailable": store.credentialsAvailable(id: server.id),
            "connection": (statusByServer[server.id] ?? .idle).title,
            "tools": server.tools.map { ["name": safe($0.name), "enabled": $0.enabled] as [String: Any] },
            "writable": DesktopMCPConfig.editFields
        ]
    }

    func manageStdio(action: String, id: String?, patch: [String: Any]) async throws -> [String: Any] {
        let failure: (String) -> [String: Any] = { ["ok": false, "status": $0] }
        var result: [String: Any] = ["ok": true, "domain": "extensions", "status": "ok", "effective": "immediate"]
        var server = DesktopMCPServer(transport: .stdio)
        if let id {
            guard let uuid = UUID(uuidString: id),
                  let existing = store.servers.first(where: { $0.id == uuid && $0.transport == .stdio })
            else { return failure("unsupported") }
            server = existing
            result["before"] = stdioValues(existing)
        } else {
            guard action == "upsert" else { return failure("invalid_request") }
            if let raw = patch["mcpServers"] {
                guard patch.count == 1, let entries = raw as? [String: [String: Any]], !entries.isEmpty,
                      entries.values.allSatisfy({ entry in
                          entry["command"] is String &&
                          entry.keys.allSatisfy { ["type", "command", "args", "env", "enabled"].contains($0) } &&
                          (entry["type"] == nil || entry["type"] as? String == "stdio") &&
                          (entry["enabled"] == nil || DesktopMCPConfig.flag(entry["enabled"]) != nil)
                      }) else { return failure("invalid_value") }
                do {
                    let imported = try store.importServers(entries)
                    result["after"] = imported.map(stdioValues)
                    return result
                } catch { return failure("import_failed") }
            }
        }

        if patch["refresh"] != nil || patch["reconnect"] != nil {
            guard id != nil, patch.count == 1, DesktopMCPConfig.flag(patch["refresh"] ?? patch["reconnect"]) == true
            else { return failure("invalid_request") }
            guard server.enabled else { return failure("disabled") }
            guard store.credentialsAvailable(id: server.id) else { return failure("requires_user_action") }
            do { try await connect(id: server.id, refresh: patch["refresh"] != nil) }
            catch is CancellationError { throw CancellationError() }
            catch { return failure("refresh_failed") }
        } else {
            guard patch.keys.allSatisfy(DesktopMCPConfig.fields.contains) else { return failure("unsupported") }
            if let raw = patch["enabled"] {
                guard let enabled = DesktopMCPConfig.flag(raw) else { return failure("invalid_value") }
                server.enabled = enabled
            }
            if id != nil && patch.count == 1 && patch["enabled"] != nil {
                do { try store.setEnabled(id: server.id, enabled: server.enabled) }
                catch { return failure("failed") }
                if !server.enabled { disconnect(id: server.id) }
            } else {
                guard store.credentialsAvailable(id: server.id) else { return failure("requires_user_action") }
                guard let name = (patch["name"] ?? server.name) as? String,
                      let command = (patch["command"] ?? server.command) as? String,
                      let args = (patch["args"] ?? server.arguments) as? [String],
                      let env = (patch["env"] ?? server.environment) as? [String: String]
                else { return failure("invalid_value") }
                server.name = name
                server.command = command
                server.arguments = args
                server.environment = env
                do { try server.validate() } catch { return failure("invalid_value") }
                do { try store.upsert(server) } catch { return failure("failed") }
                disconnect(id: server.id)
            }
        }
        guard let saved = store.servers.first(where: { $0.id == server.id }) else { return failure("readback_mismatch") }
        result["id"] = saved.id.uuidString
        result["after"] = stdioValues(saved)
        return result
    }
}

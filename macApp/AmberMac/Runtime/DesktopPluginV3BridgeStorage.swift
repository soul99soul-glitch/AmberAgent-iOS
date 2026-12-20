import Foundation

// MARK: - Bridge RPC: `storage` Namespace

extension DesktopPluginStore {
    func handleStorageBridgeCall(
        plugin: DesktopInstalledPlugin,
        method: String,
        args: [Any]
    ) throws -> String {
        try requirePermission(plugin: plugin, permission: "storage")
        var currentStorage = readPluginStorage(pluginID: plugin.id)
        switch method {
        case "get":
            let key = (args.first as? String) ?? ""
            return try Self.encodeAnyJSON(currentStorage[key] ?? "")
        case "set":
            let key = (args.first as? String) ?? ""
            let val: String
            if args.count > 1 {
                if let str = args[1] as? String {
                    val = str
                } else if JSONSerialization.isValidJSONObject(args[1]),
                          let data = try? JSONSerialization.data(withJSONObject: args[1], options: [.sortedKeys]) {
                    val = String(decoding: data, as: UTF8.self)
                } else {
                    val = String(describing: args[1])
                }
            } else {
                val = ""
            }
            currentStorage[key] = val
            writePluginStorage(pluginID: plugin.id, storage: currentStorage)
            rebuildProjections()
            broadcastPluginEvent(pluginID: plugin.id, event: "storage:changed", payload: ["key": key, "value": val])
            return "true"
        case "remove":
            let key = (args.first as? String) ?? ""
            currentStorage.removeValue(forKey: key)
            writePluginStorage(pluginID: plugin.id, storage: currentStorage)
            rebuildProjections()
            broadcastPluginEvent(pluginID: plugin.id, event: "storage:changed", payload: ["key": key, "removed": true])
            return "true"
        case "keys":
            return try Self.encodeAnyJSON(Array(currentStorage.keys).sorted())
        case "all":
            return try Self.encodeAnyJSON(currentStorage)
        default:
            throw DesktopRuntimeError.message("未知的 storage 方法：\(method)")
        }
    }

    /// Cross-platform global `storage.{get,set,delete,keys}` (plugin-scoped KV, max 1 MiB, no workspace permission required).
    func handleKVBridgeCall(
        plugin: DesktopInstalledPlugin,
        method: String,
        args: [Any]
    ) throws -> String {
        try requirePermission(plugin: plugin, permission: "storage")
        var currentStorage = readPluginStorage(pluginID: plugin.id)
        switch method {
        case "get":
            guard let key = args.first as? String, !key.isEmpty else {
                return "null"
            }
            guard let raw = currentStorage[key] else {
                return "null"
            }
            return try Self.encodeAnyJSON(raw)
        case "set":
            guard let key = args.first as? String, !key.isEmpty else {
                throw DesktopRuntimeError.message("storage.set: key must be a non-empty string")
            }
            guard args.count > 1, let jsonString = args[1] as? String else {
                throw DesktopRuntimeError.message("storage.set: value must be JSON-serializable")
            }
            currentStorage[key] = jsonString
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let encoded = try encoder.encode(currentStorage)
            guard encoded.count <= Self.maxKVStorageBytes else {
                throw DesktopRuntimeError.message("storage.set: quota exceeded (max 1 MiB)")
            }
            writePluginStorage(pluginID: plugin.id, storage: currentStorage)
            rebuildProjections()
            return "true"
        case "delete":
            guard let key = args.first as? String, !key.isEmpty else {
                return "false"
            }
            let existed = currentStorage.removeValue(forKey: key) != nil
            if existed {
                writePluginStorage(pluginID: plugin.id, storage: currentStorage)
                rebuildProjections()
            }
            return existed ? "true" : "false"
        case "keys":
            return try Self.encodeAnyJSON(Array(currentStorage.keys).sorted())
        default:
            throw DesktopRuntimeError.message("未知的 kv 方法：\(method)")
        }
    }
}

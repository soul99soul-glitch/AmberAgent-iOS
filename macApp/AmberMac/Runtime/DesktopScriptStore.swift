import CryptoKit
import Foundation

private struct DesktopScriptRequest: Decodable {
    let name: String
    let schema, runtime, code, description, expected_hash: String?
    let enabled, allowRemote: Bool?
}

struct DesktopScriptManifest: Encodable, Sendable {
    let schema = "amber.script.v1"
    let name, runtime, code, description: String
    let enabled, allowRemote: Bool
    fileprivate(set) var hash = ""

    // The digest describes the complete file, including enablement and remote access.
    private enum CodingKeys: String, CodingKey {
        case schema, name, runtime, code, description, enabled, allowRemote
    }

    fileprivate init(_ request: DesktopScriptRequest, previous: Self? = nil) throws {
        guard request.schema == nil || request.schema == schema else {
            throw DesktopRuntimeError.message("脚本 schema 须为 amber.script.v1。")
        }
        guard let runtime = request.runtime, runtime == "js" || runtime == "shell" else {
            throw DesktopRuntimeError.message("Mac 脚本 runtime 须为 js 或 shell。")
        }
        guard let code = request.code, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !code.contains("\0") else { throw DesktopRuntimeError.message("脚本 code 无效。") }
        name = request.name
        self.runtime = runtime
        self.code = code
        description = request.description ?? previous?.description ?? name
        enabled = request.enabled ?? previous?.enabled ?? true
        allowRemote = request.allowRemote ?? previous?.allowRemote ?? false
    }

    fileprivate var metadata: [String: Any] {
        ["schema": schema, "name": name, "description": description, "runtime": runtime,
         "enabled": enabled, "allowRemote": allowRemote, "tool_id": "script__\(name)", "hash": hash]
    }
}

@MainActor
final class DesktopScriptStore {
    private let root: URL
    private let files = FileManager.default
    private let sizeLimit = 1_024 * 1_024
    private(set) var scripts: [DesktopScriptManifest] = []

    init(directory: URL) {
        root = directory.appendingPathComponent("scripts", isDirectory: true)
        // scripts_list retries and reports unreadable packages without hiding healthy scripts.
        _ = try? reload()
    }

    private static let management: [DesktopToolDeclaration] = [
        DesktopToolRegistry.declaration("scripts_list", "列出本机脚本、启用状态、哈希与可用运行时。", properties: [:]),
        DesktopToolRegistry.declaration("script_read", "读取命名脚本源码及当前 hash。", properties: ["name": "string"], required: ["name"]),
        DesktopToolDeclaration(name: "script_write",
            description: "创建或原地更新脚本，更新须提供当前 expected_hash。新脚本默认本机启用，allowRemote 默认 false。JS 函数体用 inputs、amber.call(name,args) 和 return；shell 用 AMBER_INPUTS 和 amber-tool call，向 stdout 输出 JSON。",
            parametersJSON: #"{"type":"object","properties":{"schema":{"type":"string","enum":["amber.script.v1"]},"name":{"type":"string","pattern":"^[a-z][a-z0-9_]{0,31}$"},"description":{"type":"string"},"runtime":{"type":"string","enum":["js","shell"]},"code":{"type":"string"},"enabled":{"type":"boolean"},"allowRemote":{"type":"boolean"},"expected_hash":{"type":"string"}},"required":["name","runtime","code"],"additionalProperties":false}"#,
            needsApproval: true),
        DesktopToolRegistry.declaration("script_delete", "按名称和当前 expected_hash 删除本机脚本。",
            properties: ["name": "string", "expected_hash": "string"], required: ["name", "expected_hash"], approval: true)
    ]

    var declarations: [DesktopToolDeclaration] {
        Self.management + scripts.filter(\.enabled).map {
            DesktopToolDeclaration(name: "script__" + $0.name, description: $0.description,
                parametersJSON: #"{"type":"object","properties":{},"additionalProperties":true}"#,
                needsApproval: $0.runtime == "shell")
        }
    }

    func script(named name: String) throws -> DesktopScriptManifest {
        let current: DesktopScriptManifest?
        do { current = try read(name) }
        catch { throw DesktopBlockFailure(error.localizedDescription) }
        guard let script = current, script.enabled else {
            throw DesktopBlockFailure("脚本不存在或已停用。")
        }
        guard scripts.contains(where: { $0.name == name && $0.hash == script.hash }) else {
            throw DesktopBlockFailure("脚本已变更，请用 scripts_list 刷新后再执行。")
        }
        return script
    }

    func executeManagement(name: String, argumentsJSON: String) throws -> String {
        if name == "scripts_list" {
            let errors = try reload()
            return try response(["scripts": scripts.map(\.metadata), "runtimes": ["js", "shell"], "errors": errors])
        }
        let request = try DesktopJSON.decode(DesktopScriptRequest.self, from: argumentsJSON)
        let current = try read(request.name)
        switch name {
        case "script_read":
            guard let current else { throw DesktopRuntimeError.message("脚本不存在。") }
            var result = current.metadata
            result["code"] = current.code
            return try response(result)
        case "script_write", "script_delete":
            // No suspension between comparing the on-disk revision and committing the change.
            guard request.expected_hash?.lowercased() == current?.hash else {
                throw DesktopRuntimeError.message("脚本版本冲突，请先用 script_read 核对当前 hash，再传入 expected_hash。")
            }
            let file = try location(request.name)
            let folder = file.deletingLastPathComponent()
            if name == "script_delete" {
                guard current != nil else { throw DesktopRuntimeError.message("脚本不存在。") }
                try files.removeItem(at: file)
                // Only an empty package directory may be removed. Preserve any sibling files.
                _ = rmdir(folder.path)
                scripts.removeAll { $0.name == request.name }
                return try response(["deleted": request.name])
            }
            var script = try DesktopScriptManifest(request, previous: current)
            let data = Data(try DesktopJSON.encode(script).utf8)
            guard data.count <= sizeLimit else { throw DesktopRuntimeError.message("脚本超过 1 MB。") }
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            script.hash = digest(data)
            scripts.removeAll { $0.name == script.name }
            scripts.append(script)
            scripts.sort { $0.name < $1.name }
            return try response(script.metadata)
        default:
            throw DesktopRuntimeError.message("未知的脚本管理工具。")
        }
    }

    private func response(_ fields: [String: Any]) throws -> String {
        var payload = fields
        payload["ok"] = true
        return String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self)
    }

    private func reload() throws -> [String: String] {
        var loaded: [DesktopScriptManifest] = []
        var errors: [String: String] = [:]
        if try exists(root, as: .typeDirectory) {
            for name in try files.contentsOfDirectory(atPath: root.path).sorted() where !name.hasPrefix(".") {
                do {
                    if let script = try read(name) { loaded.append(script) }
                } catch { errors[name] = error.localizedDescription }
            }
        }
        scripts = loaded
        return errors
    }

    private func read(_ name: String) throws -> DesktopScriptManifest? {
        let file = try location(name)
        guard try exists(file, as: .typeRegular) else { return nil }
        let values = try file.resourceValues(forKeys: [.fileSizeKey])
        guard let size = values.fileSize, size <= sizeLimit else { throw DesktopRuntimeError.message("脚本超过 1 MB。") }
        let data = try Data(contentsOf: file)
        let request = try JSONDecoder().decode(DesktopScriptRequest.self, from: data)
        guard request.schema != nil, request.name == name else { throw DesktopRuntimeError.message("脚本缺少 schema 或目录名与 name 不一致。") }
        var script = try DesktopScriptManifest(request)
        script.hash = digest(data)
        return script
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func location(_ name: String) throws -> URL {
        guard name.range(of: "^[a-z][a-z0-9_]{0,31}$", options: .regularExpression) == name.startIndex..<name.endIndex else {
            throw DesktopRuntimeError.message("脚本 name 无效。")
        }
        let folder = root.appendingPathComponent(name, isDirectory: true)
        _ = try exists(root, as: .typeDirectory)
        _ = try exists(folder, as: .typeDirectory)
        return folder.appendingPathComponent("script.json")
    }

    private func exists(_ url: URL, as type: FileAttributeType) throws -> Bool {
        do {
            let attributes = try files.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == type else {
                throw DesktopRuntimeError.message("脚本路径类型错误或包含符号链接。")
            }
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
    }
}

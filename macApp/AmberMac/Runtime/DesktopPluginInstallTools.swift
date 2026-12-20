import Foundation

struct DesktopPreparedPluginInstall: Equatable, Sendable {
    enum InstallKind: Equatable, Sendable {
        case fresh
        case upgrade(previousVersion: String)
        case overwrite(previousVersion: String)

        var actionCode: String {
            switch self {
            case .fresh: "install"
            case .upgrade: "upgrade"
            case .overwrite: "overwrite"
            }
        }

        var actionLabel: String {
            switch self {
            case .fresh: "新增安装"
            case .upgrade: "升级安装"
            case .overwrite: "覆盖安装"
            }
        }

        var previousVersion: String? {
            switch self {
            case .fresh: nil
            case .upgrade(let v), .overwrite(let v): v
            }
        }
    }

    let sourceURL: URL
    let manifest: DesktopPluginManifest
    let installKind: InstallKind
    let versionComparison: String?
    let approvalReason: String
}


@MainActor
extension DesktopPluginStore {
    private func workspaceItem(path rawPath: String, workspaceDirectory: URL?) throws -> URL {
        let rootDirectory = workspaceDirectory ?? self.workspaceDirectory
        var trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/workspace/") {
            trimmed = String(trimmed.dropFirst("/workspace/".count))
        }
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0"),
              !trimmed.contains("//") else {
            throw DesktopRuntimeError.message("工作区插件路径无效或包含越界访问：\(rawPath)")
        }
        if trimmed.count > 1, trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw DesktopRuntimeError.message("工作区插件路径无效或包含越界访问：\(rawPath)")
        }

        let fm = FileManager.default
        if let kind = try? fm.attributesOfItem(atPath: rootDirectory.path)[.type],
           kind as? FileAttributeType == .typeSymbolicLink {
            throw DesktopRuntimeError.message("工作区路径不能包含符号链接。")
        }
        let standardizedRoot = rootDirectory.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent(rootDirectory.lastPathComponent, isDirectory: true)

        var current = standardizedRoot
        for component in components {
            current.appendPathComponent(String(component))
            if let kind = try? fm.attributesOfItem(atPath: current.path)[.type],
               kind as? FileAttributeType == .typeSymbolicLink {
                throw DesktopRuntimeError.message("工作区插件路径不能包含符号链接：\(rawPath)")
            }
        }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: current.path, isDirectory: &isDir) else {
            throw DesktopRuntimeError.message("工作区中找不到插件路径：\(rawPath)")
        }
        let resolvedCurrent = current.standardizedFileURL.resolvingSymlinksInPath()
        guard resolvedCurrent.path.hasPrefix(standardizedRoot.path + "/") else {
            throw DesktopRuntimeError.message("插件路径越出了当前会话工作区：\(rawPath)")
        }

        return resolvedCurrent
    }

    func resolveWorkspacePluginSource(path rawPath: String, workspaceDirectory: URL? = nil) throws -> URL {
        let current = try workspaceItem(path: rawPath, workspaceDirectory: workspaceDirectory)
        let standardizedRoot = (workspaceDirectory ?? self.workspaceDirectory).resolvingSymlinksInPath()
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: current.path, isDirectory: &isDir) else {
            throw DesktopRuntimeError.message("插件目录不存在。")
        }
        let manifestURL: URL
        let scriptURL: URL
        if isDir.boolValue {
            if let entries = try? fm.contentsOfDirectory(atPath: current.path) {
                for entry in entries {
                    let entryURL = current.appendingPathComponent(entry)
                    if let kind = try? fm.attributesOfItem(atPath: entryURL.path)[.type],
                       kind as? FileAttributeType == .typeSymbolicLink {
                        throw DesktopRuntimeError.message("工作区插件目录不能包含符号链接：\(entry)")
                    }
                }
            }
            manifestURL = current.appendingPathComponent("plugin.json")
            scriptURL = current.appendingPathComponent("main.js")
        } else {
            guard current.lastPathComponent == "plugin.json" else {
                throw DesktopRuntimeError.message("插件安装路径须为插件目录或 plugin.json：\(rawPath)")
            }
            manifestURL = current
            scriptURL = current.deletingLastPathComponent().appendingPathComponent("main.js")
        }

        if let kind = try? fm.attributesOfItem(atPath: manifestURL.path)[.type],
           kind as? FileAttributeType == .typeSymbolicLink {
            throw DesktopRuntimeError.message("工作区插件文件不能是符号链接：plugin.json")
        }
        guard fm.fileExists(atPath: manifestURL.path) else {
            throw DesktopRuntimeError.message("插件目录缺少 plugin.json。")
        }
        guard manifestURL.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(standardizedRoot.path + "/") else {
            throw DesktopRuntimeError.message("plugin.json 越出了当前会话工作区。")
        }

        if let attrs = try? fm.attributesOfItem(atPath: scriptURL.path) {
            if attrs[.type] as? FileAttributeType == .typeSymbolicLink {
                throw DesktopRuntimeError.message("工作区插件脚本不能是符号链接：main.js")
            }
            guard scriptURL.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(standardizedRoot.path + "/") else {
                throw DesktopRuntimeError.message("main.js 越出了当前会话工作区。")
            }
        }

        return isDir.boolValue ? current : current.deletingLastPathComponent()
    }

    func preparePluginInstall(argumentsJSON: String, workspaceDirectory: URL? = nil) throws -> DesktopPreparedPluginInstall {
        guard let data = argumentsJSON.data(using: .utf8),
              let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DesktopRuntimeError.message("plugin_install 参数须为合法 JSON 对象。")
        }
        let rawPath = ((args["path"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawPath.isEmpty else {
            throw DesktopRuntimeError.message("plugin_install 缺少必填参数 path。")
        }
        let overwrite = (args["overwrite"] as? Bool) == true
        let sourceURL = try resolveWorkspacePluginSource(path: rawPath, workspaceDirectory: workspaceDirectory)
        let plan = try inspectPluginPackage(at: sourceURL)
        let manifest = plan.manifest

        let installKind: DesktopPreparedPluginInstall.InstallKind
        let versionComparison: String?
        if let existing = plugins.first(where: { $0.id == manifest.id && !$0.isBuiltIn }) {
            let oldVersion = existing.manifest.version
            let newVersion = manifest.version
            let comparison = "v\(oldVersion) → v\(newVersion)"
            let isUpgrade = Self.compareVersions(newVersion, oldVersion) == .orderedDescending
            let kind: DesktopPreparedPluginInstall.InstallKind = isUpgrade
                ? .upgrade(previousVersion: oldVersion)
                : .overwrite(previousVersion: oldVersion)
            guard overwrite else {
                throw DesktopRuntimeError.message(
                    "同名插件「\(manifest.name)」（\(manifest.id)）已安装（\(kind.actionLabel)：\(comparison)）。不能静默覆盖，请核对版本差异后显式传入 overwrite=true。"
                )
            }
            installKind = kind
            versionComparison = comparison
        } else {
            installKind = .fresh
            versionComparison = nil
        }

        let approvalReason = Self.buildInstallApprovalReason(
            manifest: manifest,
            installKind: installKind,
            versionComparison: versionComparison,
            permissionSummary: manifest.isV3 ? plan.humanReadableSummaryLines : []
        )
        return DesktopPreparedPluginInstall(
            sourceURL: sourceURL,
            manifest: manifest,
            installKind: installKind,
            versionComparison: versionComparison,
            approvalReason: approvalReason
        )
    }

    func executePluginInstall(argumentsJSON: String, workspaceDirectory: URL? = nil) throws -> String {
        let prepared = try preparePluginInstall(argumentsJSON: argumentsJSON, workspaceDirectory: workspaceDirectory)
        let installedID = try importPlugin(from: prepared.sourceURL)
        let installed = plugins.first(where: { $0.id == installedID })
        let enabled = installed?.enabled ?? true
        let qualifiedTools = prepared.manifest.tools.map { tool in
            installed?.qualifiedToolName(tool.name) ?? "plugin__\(installedID)__\(tool.name)"
        }
        let summaryMessage: String
        if let comparison = prepared.versionComparison {
            summaryMessage = "已完成\(prepared.installKind.actionLabel)「\(prepared.manifest.name)」（\(installedID)，\(comparison)），当前状态：\(enabled ? "已启用" : "已停用")。"
        } else {
            summaryMessage = "已安装插件「\(prepared.manifest.name)」（\(installedID)，v\(prepared.manifest.version)），当前状态：\(enabled ? "已启用" : "已停用")。"
        }
        var payload: [String: Any] = [
            "ok": true,
            "id": installedID,
            "name": prepared.manifest.name,
            "version": prepared.manifest.version,
            "enabled": enabled,
            "action": prepared.installKind.actionCode,
            "action_label": prepared.installKind.actionLabel,
            "version_comparison": prepared.versionComparison ?? "v\(prepared.manifest.version)",
            "tools": qualifiedTools,
            "message": summaryMessage
        ]
        if let previousVersion = prepared.installKind.previousVersion {
            payload["previous_version"] = previousVersion
        }
        return try Self.encodeJSONObject(payload)
    }

    func executePluginList() throws -> String {
        let items: [[String: Any]] = plugins.map { plugin in
            let tools: [[String: Any]] = plugin.manifest.tools.map { tool in
                [
                    "name": tool.name,
                    "qualified_name": plugin.qualifiedToolName(tool.name),
                    "effect": tool.effect.rawValue
                ]
            }
            return [
                "id": plugin.id,
                "name": plugin.manifest.name,
                "version": plugin.manifest.version,
                "enabled": plugin.enabled,
                "is_built_in": plugin.isBuiltIn,
                "package_hash": plugin.packageHash,
                "description": plugin.manifest.description,
                "schema": plugin.manifest.schema,
                "permissions": DesktopPluginPermissionCatalog.canonicalPermissions(for: plugin.manifest).sorted(),
                "approved_permissions": approvedPermissions(for: plugin.id).sorted(),
                "views": plugin.manifest.ui.views.map { ["id": $0.id, "title": $0.title, "slot": $0.slot.rawValue, "entry": $0.entry] },
                "tools": tools,
                "capabilities": [
                    "networkDomains": plugin.manifest.capabilities.networkDomains,
                    "workspaceReadPrefixes": plugin.manifest.capabilities.workspaceReadPrefixes,
                    "workspaceWritePrefixes": plugin.manifest.capabilities.workspaceWritePrefixes
                ]
            ]
        }
        return try Self.encodeJSONObject([
            "ok": true,
            "count": items.count,
            "enabled_count": plugins.filter(\.enabled).count,
            "plugins": items
        ])
    }

    nonisolated static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        if lhs == rhs { return .orderedSame }
        let lhsParts = lhs.split(whereSeparator: { $0 == "." || $0 == "-" })
        let rhsParts = rhs.split(whereSeparator: { $0 == "." || $0 == "-" })
        let count = max(lhsParts.count, rhsParts.count)
        for index in 0..<count {
            let lPart = index < lhsParts.count ? String(lhsParts[index]) : "0"
            let rPart = index < rhsParts.count ? String(rhsParts[index]) : "0"
            if let lNum = Int(lPart), let rNum = Int(rPart) {
                if lNum != rNum {
                    return lNum < rNum ? .orderedAscending : .orderedDescending
                }
            } else if lPart != rPart {
                return lPart.localizedStandardCompare(rPart)
            }
        }
        return .orderedSame
    }

    nonisolated private static func buildInstallApprovalReason(
        manifest: DesktopPluginManifest,
        installKind: DesktopPreparedPluginInstall.InstallKind,
        versionComparison: String?,
        permissionSummary: [String]
    ) -> String {
        let header: String
        switch installKind {
        case .fresh:
            header = "即将安装插件「\(manifest.name)」（ID: \(manifest.id)，版本 v\(manifest.version)）"
        case .upgrade:
            header = "即将升级已有插件「\(manifest.name)」（ID: \(manifest.id)，版本 \(versionComparison ?? "v\(manifest.version)")）"
        case .overwrite:
            header = "即将覆盖已有插件「\(manifest.name)」（ID: \(manifest.id)，版本 \(versionComparison ?? "v\(manifest.version)")）"
        }

        let networkSummary: String
        if manifest.capabilities.networkDomains.isEmpty {
            networkSummary = "网络权限：无外部网络访问"
        } else {
            networkSummary = "网络权限：仅限访问 HTTPS 域名 \(manifest.capabilities.networkDomains.joined(separator: "、"))"
        }

        var workspaceParts: [String] = []
        if !manifest.capabilities.workspaceReadPrefixes.isEmpty {
            workspaceParts.append("读取工作区前缀 [\(manifest.capabilities.workspaceReadPrefixes.joined(separator: ", "))]")
        }
        if !manifest.capabilities.workspaceWritePrefixes.isEmpty {
            workspaceParts.append("写入工作区前缀 [\(manifest.capabilities.workspaceWritePrefixes.joined(separator: ", "))]")
        }
        let workspaceSummary = workspaceParts.isEmpty
            ? "工作区文件权限：无工作区文件读写权限"
            : "工作区文件权限：\(workspaceParts.joined(separator: "，"))"

        let toolsSummary: String
        if manifest.tools.isEmpty {
            toolsSummary = "注册工具：无"
        } else {
            let list = manifest.tools.map { "\($0.name)(\($0.effect.rawValue))" }.joined(separator: "、")
            toolsSummary = "注册工具：\(list)"
        }

        let v3Summary = permissionSummary.isEmpty ? "" : "v3 权限：" + permissionSummary.joined(separator: "；") + "；"
        return "\(header)。申请权限 — \(v3Summary) \(networkSummary)；\(workspaceSummary)；\(toolsSummary)。请在 Mac 上核对后批准或拒绝。"
    }

    // MARK: - Cross-Platform Dynamic Plugin Management Tools (§1 & §3.5)

    private static func nonEmptyOptionalString(_ args: [String: Any], keys: String...) -> String? {
        for key in keys {
            if let raw = args[key] as? String {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    static func pluginScript(in directory: URL, manifest: DesktopPluginManifest) throws -> String {
        let root = directory.resolvingSymlinksInPath()
        func read(_ path: String) throws -> String {
            let url = root.appendingPathComponent(path)
            guard url.resolvingSymlinksInPath().path == url.path,
                  try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw DesktopRuntimeError.message("插件脚本须为包内普通文件：\(path)")
            }
            return try String(contentsOf: url, encoding: .utf8)
        }
        var source = ""
        if FileManager.default.fileExists(atPath: root.appendingPathComponent(manifest.main).path) {
            source = try read(manifest.main)
        } else if manifest.tools.contains(where: { $0.scriptPath == nil }) && !manifest.isV3 {
            throw DesktopRuntimeError.message("插件缺少入口脚本 \(manifest.main)。")
        }
        for tool in manifest.tools {
            guard let script = tool.scriptPath else { continue }
            source += "\nfunction \(tool.entry)(input) {\n\(try read(script))\n}\n"
        }
        return source
    }

    // Keep the bytes shown for approval private until the decision, including V3 assets.
    final class ImportSnapshot: Sendable {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

        init() throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        func unpack(_ url: URL) throws {
            struct Archive: Decodable {
                struct Member: Decodable { let path: String; let dataBase64: String }
                let schema: String
                let files: [Member]
            }
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, let size = values.fileSize, size <= 2 * 1024 * 1024 else {
                throw DesktopRuntimeError.message("插件归档须为 2 MiB 以内的文件。")
            }
            let archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: url))
            guard archive.schema == "amber.plugin.archive.v1", (1...32).contains(archive.files.count) else {
                throw DesktopRuntimeError.message("归档版本或文件数量无效。")
            }
            var total = 0
            for member in archive.files {
                let path = member.path
                guard DesktopPluginManifest.isValidRelativeAssetPath(path),
                      path == path.trimmingCharacters(in: .whitespacesAndNewlines),
                      let data = Data(base64Encoded: member.dataBase64),
                      data.count <= 256 * 1024, total + data.count <= 1024 * 1024 else {
                    throw DesktopRuntimeError.message("插件归档包含无效路径或超限文件。")
                }
                total += data.count
                let file = directory.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file, options: .withoutOverwriting)
            }
        }
    }

    struct PreparedImport: Sendable {
        let prepared: DesktopPreparedPluginInstall
        let candidateHash: String
        let enableOnImport: Bool
        let snapshot: ImportSnapshot
    }

    private func candidate(at url: URL, manifest: DesktopPluginManifest) throws -> DesktopInstalledPlugin {
        DesktopInstalledPlugin(manifest: manifest, scriptSource: try Self.pluginScript(in: url, manifest: manifest),
                               enabled: true, isBuiltIn: false)
    }

    func preparePluginImport(argumentsJSON: String, workspaceDirectory: URL? = nil) throws -> PreparedImport {
        guard let data = argumentsJSON.data(using: .utf8),
              let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DesktopRuntimeError.message("plugin_import 参数须为合法 JSON 对象。")
        }
        let workspacePath = Self.nonEmptyOptionalString(args, keys: "workspace_directory", "path")
        let archivePath = Self.nonEmptyOptionalString(args, keys: "archive_path")
        if workspacePath != nil && archivePath != nil {
            throw DesktopRuntimeError.message("plugin_import 不能同时提供 workspace_directory 与 archive_path，请只提供其中一项。")
        }
        let snapshot = try ImportSnapshot()
        if let archivePath {
            try snapshot.unpack(workspaceItem(path: archivePath, workspaceDirectory: workspaceDirectory))
        } else if let workspacePath {
            let source = try resolveWorkspacePluginSource(path: workspacePath, workspaceDirectory: workspaceDirectory)
            try Self.copyPluginPackageContents(from: source, to: snapshot.directory)
        } else {
            throw DesktopRuntimeError.message("plugin_import 需要 workspace_directory 或 archive_path。")
        }
        let sourceURL = snapshot.directory
        let plan = try inspectPluginPackage(at: sourceURL)
        let manifest = plan.manifest
        let hash = try candidate(at: sourceURL, manifest: manifest).packageHash
        if let expectedHash = Self.nonEmptyOptionalString(args, keys: "expected_candidate_hash", "expected_hash"),
           expectedHash.lowercased() != hash.lowercased() {
            throw DesktopRuntimeError.message("插件候选包哈希不匹配（期望 \(expectedHash)，实际 \(hash)）。")
        }

        let overwriteExplicit = args["overwrite"] as? Bool
        let enableOnImport = (args["enable"] as? Bool) ?? true
        let installKind: DesktopPreparedPluginInstall.InstallKind
        let versionComparison: String?
        if let existing = plugins.first(where: { $0.id == manifest.id && !$0.isBuiltIn }) {
            let oldVersion = existing.manifest.version
            let newVersion = manifest.version
            let comparison = "v\(oldVersion) → v\(newVersion)"
            let isUpgrade = Self.compareVersions(newVersion, oldVersion) == .orderedDescending
            let kind: DesktopPreparedPluginInstall.InstallKind = isUpgrade
                ? .upgrade(previousVersion: oldVersion)
                : .overwrite(previousVersion: oldVersion)
            if overwriteExplicit == false {
                throw DesktopRuntimeError.message(
                    "同名插件「\(manifest.name)」（\(manifest.id)）已安装（\(kind.actionLabel)：\(comparison)），且 overwrite=false。"
                )
            }
            installKind = kind
            versionComparison = comparison
        } else {
            installKind = .fresh
            versionComparison = nil
        }

        let approvalReason = Self.buildInstallApprovalReason(
            manifest: manifest,
            installKind: installKind,
            versionComparison: versionComparison,
            permissionSummary: manifest.isV3 ? plan.humanReadableSummaryLines : []
        )
        let prepared = DesktopPreparedPluginInstall(
            sourceURL: sourceURL,
            manifest: manifest,
            installKind: installKind,
            versionComparison: versionComparison,
            approvalReason: approvalReason
        )
        return PreparedImport(prepared: prepared, candidateHash: hash, enableOnImport: enableOnImport, snapshot: snapshot)
    }

    func executePluginImport(argumentsJSON: String, workspaceDirectory: URL? = nil) throws -> String {
        try installPreparedImport(preparePluginImport(argumentsJSON: argumentsJSON, workspaceDirectory: workspaceDirectory))
    }

    func installPreparedImport(_ item: PreparedImport) throws -> String {
        let prepared = item.prepared
        let hash = item.candidateHash
        let enableOnImport = item.enableOnImport
        let installedID = try withExtendedLifetime(item.snapshot) {
            try importPlugin(from: prepared.sourceURL, enabled: enableOnImport)
        }
        let installed = plugins.first(where: { $0.id == installedID })
        let enabled = installed?.enabled ?? enableOnImport
        let qualifiedTools = prepared.manifest.tools.map { tool in
            installed?.qualifiedToolName(tool.name) ?? "plugin__\(installedID)__\(tool.name)"
        }
        var payload: [String: Any] = [
            "ok": true,
            "id": installedID,
            "name": prepared.manifest.name,
            "version": prepared.manifest.version,
            "enabled": enabled,
            "candidate_hash": hash,
            "package_hash": installed?.packageHash ?? hash,
            "action": prepared.installKind.actionCode,
            "tools": qualifiedTools
        ]
        if let previousVersion = prepared.installKind.previousVersion {
            payload["previous_version"] = previousVersion
        }
        return try Self.encodeJSONObject(payload)
    }

    func executePluginValidate(argumentsJSON: String, workspaceDirectory: URL? = nil) throws -> String {
        guard let data = argumentsJSON.data(using: .utf8),
              let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DesktopRuntimeError.message("plugin_validate 参数须为合法 JSON 对象。")
        }
        guard let rawPath = Self.nonEmptyOptionalString(args, keys: "workspace_directory", "path") else {
            throw DesktopRuntimeError.message("plugin_validate 缺少必填参数 workspace_directory。")
        }
        let sourceURL = try resolveWorkspacePluginSource(path: rawPath, workspaceDirectory: workspaceDirectory)
        let plan = try inspectPluginPackage(at: sourceURL)
        let manifest = plan.manifest
        let hash = try candidate(at: sourceURL, manifest: manifest).packageHash
        return try Self.encodeJSONObject([
            "ok": true,
            "id": manifest.id,
            "name": manifest.name,
            "version": manifest.version,
            "schema": manifest.schema,
            "candidate_hash": hash,
            "tools": manifest.tools.map { "plugin__\(manifest.id)__\($0.name)" }
        ])
    }

    func executePluginTest(argumentsJSON: String, workspaceDirectory: URL? = nil,
                           runID: String? = nil, catalog: [DesktopObservabilityCatalogEntry]? = nil,
                           hostCall: DesktopPluginHostCall? = nil) async throws -> String {
        guard let data = argumentsJSON.data(using: .utf8),
              let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DesktopRuntimeError.message("plugin_test 参数须为合法 JSON 对象。")
        }
        guard let rawPath = Self.nonEmptyOptionalString(args, keys: "workspace_directory", "path") else {
            throw DesktopRuntimeError.message("plugin_test 缺少必填参数 workspace_directory。")
        }
        guard let toolName = Self.nonEmptyOptionalString(args, keys: "tool", "tool_name") else {
            throw DesktopRuntimeError.message("plugin_test 缺少必填参数 tool。")
        }
        let sourceURL = try resolveWorkspacePluginSource(path: rawPath, workspaceDirectory: workspaceDirectory)
        let (manifest, _, _) = try Self.loadAndValidateImportSource(from: sourceURL)
        guard let tool = manifest.tools.first(where: { $0.name == toolName }) else {
            throw DesktopRuntimeError.message("候选插件 \(manifest.id) 不包含工具 \(toolName)。")
        }
        let ephemeralPlugin = try candidate(at: sourceURL, manifest: manifest)
        let hash = ephemeralPlugin.packageHash
        let inputsObj = (args["inputs"] as? [String: Any]) ?? (args["arguments"] as? [String: Any]) ?? [:]
        let inputsData = try JSONSerialization.data(withJSONObject: inputsObj, options: [.sortedKeys])
        if let issue = try DesktopPluginJSONSchema.decode(jsonString: tool.parametersJSON).validateJSONData(inputsData).first {
            throw DesktopRuntimeError.message("试运行输入不符合 input_schema（\(issue)）。")
        }
        let rawOutput = try await evaluateJSTool(
            plugin: ephemeralPlugin,
            tool: tool,
            argumentsData: inputsData,
            workspaceDirectory: workspaceDirectory,
            invocation: .init(hostCall: hostCall, runID: runID, catalog: catalog, mode: .candidate)
        )
        let parsedResult = try JSONSerialization.jsonObject(with: Data(rawOutput.utf8), options: .fragmentsAllowed)
        var payload: [String: Any] = [
            "ok": true,
            "id": manifest.id,
            "tool": tool.name,
            "candidate_hash": hash,
            "candidate_test": true,
            "registered": false,
            "result": parsedResult
        ]
        if let expected = args["expected_result"] {
            let expectedData = try JSONSerialization.data(withJSONObject: expected, options: [.fragmentsAllowed])
            let actualData = try JSONSerialization.data(withJSONObject: parsedResult, options: [.fragmentsAllowed])
            let expectedVal = try? JSONDecoder().decode(DesktopRecipeJSONValue.self, from: expectedData)
            let actualVal = try? JSONDecoder().decode(DesktopRecipeJSONValue.self, from: actualData)
            let matched = expectedVal != nil && expectedVal == actualVal
            payload["expected_match"] = matched
            if !matched {
                payload["ok"] = false
                payload["error"] = "实际结果与 expected_result 不一致。"
            }
        }
        return try Self.encodeJSONObject(payload)
    }

    func executePluginEnable(argumentsJSON: String) throws -> String {
        try executePluginToggle(argumentsJSON: argumentsJSON, enabled: true)
    }

    func executePluginDisable(argumentsJSON: String) throws -> String {
        try executePluginToggle(argumentsJSON: argumentsJSON, enabled: false)
    }

    private func executePluginToggle(argumentsJSON: String, enabled: Bool) throws -> String {
        guard let data = argumentsJSON.data(using: .utf8),
              let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DesktopRuntimeError.message("插件启停参数须为合法 JSON 对象。")
        }
        guard let id = Self.nonEmptyOptionalString(args, keys: "id", "plugin_id") else {
            throw DesktopRuntimeError.message("缺少必填参数 id。")
        }
        guard let plugin = plugins.first(where: { $0.id == id }) else {
            throw DesktopRuntimeError.message("找不到插件：\(id)。")
        }
        if let expectedHash = Self.nonEmptyOptionalString(args, keys: "expected_hash", "expected_candidate_hash"),
           expectedHash.lowercased() != plugin.packageHash.lowercased() {
            throw DesktopRuntimeError.message("插件哈希不匹配。")
        }
        try setPluginEnabled(id, enabled: enabled)
        return try Self.encodeJSONObject([
            "ok": true,
            "id": id,
            "enabled": enabled
        ])
    }

    func executePluginDelete(argumentsJSON: String) throws -> String {
        guard let data = argumentsJSON.data(using: .utf8),
              let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DesktopRuntimeError.message("plugin_delete 参数须为合法 JSON 对象。")
        }
        guard let id = Self.nonEmptyOptionalString(args, keys: "id", "plugin_id") else {
            throw DesktopRuntimeError.message("plugin_delete 缺少必填参数 id。")
        }
        guard let plugin = plugins.first(where: { $0.id == id }) else {
            throw DesktopRuntimeError.message("找不到插件：\(id)。")
        }
        if let expectedHash = Self.nonEmptyOptionalString(args, keys: "expected_hash", "expected_candidate_hash"),
           expectedHash.lowercased() != plugin.packageHash.lowercased() {
            throw DesktopRuntimeError.message("插件哈希不匹配。")
        }
        try removePlugin(id: id)
        return try Self.encodeJSONObject([
            "ok": true,
            "id": id,
            "deleted": true
        ])
    }

    nonisolated static func executePluginSDK() throws -> String {
        let payload: [String: Any] = [
            "ok": true,
            "schemas": [DesktopPluginManifest.schemaV1, DesktopPluginManifest.schemaV2, DesktopPluginManifest.schemaV3],
            "workflow": [
                "先用 tool_search / plugins_list / plugin_list 检查已有能力。",
                "在工作区创建 plugin.json，声明 tools[].script 为 scripts/*.js（接收 input 并 return JSON 的同步函数体），或用 main.js 和 entry。先 plugin_validate，再用 plugin_test 离线试跑。",
                "调用 plugin_import(workspace_directory 或 archive_path，amber.plugin.archive.v1) 一步导入并默认启用（审批通过或全自动模式下生效），或使用 plugin_install / plugin_enable / plugin_disable / plugin_delete 管理。"
            ],
            "json_schema_keywords": [
                "type", "properties", "required", "items", "additionalProperties", "enum", "description",
                "minItems", "maxItems", "minLength", "maxLength", "minimum", "maximum", "default"
            ],
            "javascript_globals": [
                "tools": "在 tools[].host_tools 中声明，再调用 tools.<name>(args)。支持 tool_search、tools_list、get_time_info、plugins_list、plugin_sdk 和权限范围内的 workspace_file_list/read/write。候选试运行不访问工作区或网络。",
                "storage": "插件专属持久化 KV（上限 1 MiB，无需工作区权限）：storage.get(key) / storage.set(key, value) / storage.delete(key) / storage.keys()。",
                "http": "受控 HTTPS 请求（仅允许 capabilities.networkDomains 白名单含重定向校验，响应上限 512 KiB）：http.fetch(url, { method, headers, body, timeoutMs }) -> { ok, status, headers, text, json }。",
                "host": [
                    "host.catalog()": "深冻结只读工具元数据快照 [{ name, description, parameters, required, needsApproval, source }]。",
                    "host.plugins()": "深冻结只读已安装插件脱敏元数据 [{ id, name, version, enabled, tools, packageHash, errorCode }]。",
                    "host.executionHistory({ scope, limit })": "当前任务（scope='current_task'，默认 limit=100，范围 1...200）工具执行元数据（精确 8 字段：callId, toolName, sequence, status, durationMs, errorCode, verificationStatus, verificationOf；不含原始参数或输出正文）。",
                    "host.metrics(options?)": "有上限环形窗口（上限 300 条，scope='recent'|'current_task'，可选 sinceMs）成功率/失败率/平均耗时/P95 耗时与按工具统计。",
                    "host.events(options?)": "白名单生命周期事件（上限 150 条，limit 默认 50 范围 1...150，kind 仅限 approval|plugin|mcp|cross_device|lifecycle，可选 sinceMs），返回 [{ ts, kind, target, outcome, code }]。"
                ],
                "amber": "保留完整 macOS Plugin V3 兼容桥（amber.settings / amber.storage / amber.http / amber.workspace / amber.commands / amber.events / amber.ui / amber.agent）。"
            ],
            "limits": [
                "max_kv_bytes": DesktopPluginStore.maxKVStorageBytes,
                "max_http_response_bytes": DesktopPluginStore.maxHTTPResponseBytes,
                "max_execution_history_ring": DesktopObservabilityStore.maxExecutionEntries,
                "max_events_ring": DesktopObservabilityStore.maxEventEntries
            ]
        ]
        return try Self.encodeJSONObject(payload)
    }

}

import CryptoKit
import Foundation

struct IOSPluginPackage: Equatable {
    let manifest: IOSPluginManifest
    let tools: [IOSPluginResolvedTool]
    let primitiveTools: Set<String>
    let permissionEnvelope: IOSToolEffectClass
    let hash: String
    let fileHashes: [String: String]
    /// Canonical bytes. JSON files are re-encoded before hashing and storage.
    let files: [String: Data]
}

struct IOSInstalledPlugin: Equatable {
    let package: IOSPluginPackage
    let isEnabled: Bool
    let installedAtMs: Int64
    let updatedAtMs: Int64
}

struct IOSUnreadablePlugin: Equatable, Sendable {
    let id: String
    let reason: String
}

struct IOSPluginInventory: Equatable {
    let installed: [IOSInstalledPlugin]
    let unreadable: [IOSUnreadablePlugin]
}

struct IOSPluginPackagePreparation: Equatable {
    let base: IOSPluginPackage?
    let candidate: IOSPluginPackage
    let permissionExpanded: Bool
}

struct IOSPluginApplyReceipt: Equatable {
    let id: String
    let hash: String
    let changed: Bool
    let enabled: Bool
    let permissionExpanded: Bool
}

struct IOSPluginLifecycleReceipt: Equatable {
    let id: String
    let hash: String
    let changed: Bool
}

// MARK: - Single-file state (`Documents/plugins/state.json`)

private struct IOSPluginStateEntry: Codable, Equatable {
    var enabled: Bool
    var installedAtMs: Int64
    var updatedAtMs: Int64
}

private struct IOSPluginStateFile: Codable, Equatable {
    var schema: String = "amber.plugin.state.v1"
    var plugins: [String: IOSPluginStateEntry] = [:]
}

// MARK: - Plugin-scoped KV storage (`Documents/plugins/.data/<id>.json`)

final class IOSPluginKVStore: @unchecked Sendable {
    static let maxBytes = 1024 * 1024

    private let lock = NSLock()
    private let fileURL: URL?
    private let fileManager: FileManager
    private var memoryValues: [String: Any] = [:]

    /// Disk-backed store for an installed plugin (`<base>/plugins/.data/<pluginId>.json`).
    init(baseDirectory: URL, pluginId: String, fileManager: FileManager = .default) {
        self.fileURL = baseDirectory
            .appendingPathComponent("plugins", isDirectory: true)
            .appendingPathComponent(".data", isDirectory: true)
            .appendingPathComponent("\(pluginId).json", isDirectory: false)
        self.fileManager = fileManager
    }

    /// Ephemeral in-memory store used during `plugin_test` so candidate tests never pollute disk.
    init(ephemeral: Bool = true, fileManager: FileManager = .default) {
        self.fileURL = nil
        self.fileManager = fileManager
    }

    func get(key: String) -> String? {
        lock.withLock {
            let dict = loadLocked()
            guard let value = dict[key] else { return nil }
            guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) else {
                return nil
            }
            return String(data: data, encoding: .utf8)
        }
    }

    func set(key: String, valueJSON: String) -> String? {
        guard !key.isEmpty else { return "key 不能为空。" }
        guard let valueData = valueJSON.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: valueData, options: [.fragmentsAllowed]) else {
            return "value 不是合法 JSON。"
        }
        return lock.withLock {
            var dict = loadLocked()
            dict[key] = parsed
            do {
                try saveLocked(dict)
                return nil
            } catch {
                return error.localizedDescription
            }
        }
    }

    func delete(key: String) -> Bool {
        lock.withLock {
            var dict = loadLocked()
            guard dict.removeValue(forKey: key) != nil else { return false }
            try? saveLocked(dict)
            return true
        }
    }

    func keys() -> [String] {
        lock.withLock {
            loadLocked().keys.sorted()
        }
    }

    private func loadLocked() -> [String: Any] {
        guard let fileURL else { return memoryValues }
        guard let data = try? Data(contentsOf: fileURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return object
    }

    private func saveLocked(_ dict: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
        guard data.count <= Self.maxBytes else {
            throw NSError(
                domain: "IOSPluginKVStore",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "插件存储超过 \(Self.maxBytes) 字节上限。"]
            )
        }
        guard let fileURL else {
            memoryValues = dict
            return
        }
        try fileManager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: [.atomic])
    }
}

// MARK: - Plugin file store

struct IOSPluginFileStore {
    private static let mutationLock = NSLock()

    let baseDirectory: URL
    private let fileManager: FileManager
    private let catalog: IOSRecipeCatalogLookup

    init(
        baseDirectory: URL,
        fileManager: FileManager = .default,
        catalog: @escaping IOSRecipeCatalogLookup = IOSDynamicToolRegistry.primitiveCatalogEntry
    ) {
        self.baseDirectory = baseDirectory
        self.fileManager = fileManager
        self.catalog = catalog
    }

    var pluginsDirectory: URL {
        baseDirectory.appendingPathComponent("plugins", isDirectory: true)
    }

    var stateFileURL: URL {
        pluginsDirectory.appendingPathComponent("state.json", isDirectory: false)
    }

    var dataDirectory: URL {
        pluginsDirectory.appendingPathComponent(".data", isDirectory: true)
    }

    private var legacyDisabledDirectory: URL {
        pluginsDirectory.appendingPathComponent(".disabled", isDirectory: true)
    }

    /// Validates a candidate package in isolation without reading any live plugin slot.
    func validateCandidate(files: [String: Data]) throws -> IOSPluginPackage {
        try makePackage(files: files)
    }

    func validateArchive(data: Data) throws -> (package: IOSPluginPackage, files: [String: Data]) {
        let files = try IOSPluginArchiveCodec.decode(data)
        return (try makePackage(files: files), files)
    }

    func preparePlugin(files: [String: Data]) throws -> IOSPluginPackagePreparation {
        let candidate = try makePackage(files: files)
        // Tolerate a corrupted live slot so re-importing can heal it without self-locking.
        let base = try? installedPackage(id: candidate.manifest.id)
        return IOSPluginPackagePreparation(
            base: base,
            candidate: candidate,
            permissionExpanded: base.map { Self.permissionsExpanded(from: $0, to: candidate) } ?? true
        )
    }

    func prepareArchive(data: Data) throws -> (preparation: IOSPluginPackagePreparation, files: [String: Data]) {
        let files = try IOSPluginArchiveCodec.decode(data)
        return (try preparePlugin(files: files), files)
    }

    @discardableResult
    func applyPlugin(
        files: [String: Data],
        enable: Bool = true,
        expectedBaseHash: String? = nil,
        expectedCandidateHash: String? = nil
    ) throws -> IOSPluginApplyReceipt {
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }

        let candidate = try makePackage(files: files)
        if let expected = expectedCandidateHash?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expected.isEmpty,
           candidate.hash != expected {
            throw IOSPluginFileStoreError.candidateChanged
        }
        let base = try? installedPackage(id: candidate.manifest.id)
        if let expectedBase = expectedBaseHash?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expectedBase.isEmpty,
           base?.hash != expectedBase {
            throw IOSPluginFileStoreError.baseChanged
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        var state = loadStateFile()
        let wasEnabled = resolvedEnabled(id: candidate.manifest.id, state: state)
        let expanded = base.map { Self.permissionsExpanded(from: $0, to: candidate) } ?? true

        if base?.hash == candidate.hash {
            let changed = wasEnabled != enable || state.plugins[candidate.manifest.id] == nil
            if changed {
                let installedAt = state.plugins[candidate.manifest.id]?.installedAtMs ?? nowMs
                state.plugins[candidate.manifest.id] = IOSPluginStateEntry(
                    enabled: enable,
                    installedAtMs: installedAt,
                    updatedAtMs: nowMs
                )
                try saveStateFile(state)
                cleanupLegacyDisabledMarker(id: candidate.manifest.id)
            }
            return IOSPluginApplyReceipt(
                id: candidate.manifest.id,
                hash: candidate.hash,
                changed: changed,
                enabled: enable,
                permissionExpanded: false
            )
        }

        try fileManager.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        let staging = pluginsDirectory.appendingPathComponent(
            ".\(candidate.manifest.id)-stage-\(UUID().uuidString)",
            isDirectory: true
        )
        try writePackage(candidate, to: staging)
        var removeStaging = true
        defer { if removeStaging { try? fileManager.removeItem(at: staging) } }

        let live = pluginDirectory(id: candidate.manifest.id)
        if itemExists(at: live) {
            if isSymlink(at: live) {
                try fileManager.removeItem(at: live)
                try fileManager.moveItem(at: staging, to: live)
            } else {
                _ = try fileManager.replaceItemAt(live, withItemAt: staging)
            }
        } else {
            try fileManager.moveItem(at: staging, to: live)
        }
        removeStaging = false

        let installedAt = state.plugins[candidate.manifest.id]?.installedAtMs ?? nowMs
        state.plugins[candidate.manifest.id] = IOSPluginStateEntry(
            enabled: enable,
            installedAtMs: installedAt,
            updatedAtMs: nowMs
        )
        try saveStateFile(state)
        cleanupLegacyDisabledMarker(id: candidate.manifest.id)

        return IOSPluginApplyReceipt(
            id: candidate.manifest.id,
            hash: candidate.hash,
            changed: true,
            enabled: enable,
            permissionExpanded: expanded
        )
    }

    func readLivePlugin(id: String) throws -> IOSPluginPackage {
        guard IOSRecipeNames.isValidRecipeName(id) else {
            throw IOSPluginFileStoreError.invalidPluginId
        }
        return try makePackage(files: readPackageFiles(at: pluginDirectory(id: id)))
    }

    func listPluginInventory() -> IOSPluginInventory {
        guard let names = try? fileManager.contentsOfDirectory(atPath: pluginsDirectory.path) else {
            return IOSPluginInventory(installed: [], unreadable: [])
        }
        let state = loadStateFile()
        var installed: [IOSInstalledPlugin] = []
        var unreadable: [IOSUnreadablePlugin] = []

        for name in names.sorted() {
            guard !name.hasPrefix("."), name != "state.json" else { continue }
            let entryURL = pluginsDirectory.appendingPathComponent(name)
            guard isDirectoryOrSymlink(at: entryURL) else { continue }
            guard IOSRecipeNames.isValidRecipeName(name) else {
                unreadable.append(IOSUnreadablePlugin(
                    id: name,
                    reason: IOSPluginFileStoreError.invalidPluginId.localizedDescription
                ))
                continue
            }
            do {
                let package = try readLivePlugin(id: name)
                let record = state.plugins[name]
                let enabled = resolvedEnabled(id: name, state: state)
                installed.append(IOSInstalledPlugin(
                    package: package,
                    isEnabled: enabled,
                    installedAtMs: record?.installedAtMs ?? 0,
                    updatedAtMs: record?.updatedAtMs ?? 0
                ))
            } catch {
                unreadable.append(IOSUnreadablePlugin(
                    id: name,
                    reason: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                ))
            }
        }
        return IOSPluginInventory(installed: installed, unreadable: unreadable)
    }

    func listInstalledPlugins() -> [IOSInstalledPlugin] {
        listPluginInventory().installed
    }

    func pluginExists(id: String) -> Bool {
        guard IOSRecipeNames.isValidRecipeName(id) else { return false }
        return itemExists(at: pluginDirectory(id: id))
    }

    func isPluginEnabled(id: String) -> Bool {
        guard IOSRecipeNames.isValidRecipeName(id), itemExists(at: pluginDirectory(id: id)) else {
            return false
        }
        return resolvedEnabled(id: id, state: loadStateFile())
    }

    @discardableResult
    func setPluginEnabled(
        id: String,
        enabled: Bool,
        expectedHash: String? = nil
    ) throws -> IOSPluginLifecycleReceipt {
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }

        guard IOSRecipeNames.isValidRecipeName(id) else {
            throw IOSPluginFileStoreError.invalidPluginId
        }
        let live = pluginDirectory(id: id)
        guard itemExists(at: live) else {
            throw IOSPluginFileStoreError.missing
        }
        let liveHash = (try? readLivePlugin(id: id))?.hash ?? ""
        if let expected = expectedHash?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expected.isEmpty,
           liveHash != expected {
            throw IOSPluginFileStoreError.baseChanged
        }

        var state = loadStateFile()
        let wasEnabled = resolvedEnabled(id: id, state: state)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let installedAt = state.plugins[id]?.installedAtMs ?? nowMs
        let changed = wasEnabled != enabled || state.plugins[id] == nil
        if changed {
            state.plugins[id] = IOSPluginStateEntry(
                enabled: enabled,
                installedAtMs: installedAt,
                updatedAtMs: nowMs
            )
            try saveStateFile(state)
            cleanupLegacyDisabledMarker(id: id)
        }
        return IOSPluginLifecycleReceipt(id: id, hash: liveHash, changed: wasEnabled != enabled)
    }

    @discardableResult
    func deletePlugin(id: String, expectedHash: String? = nil) throws -> IOSPluginLifecycleReceipt {
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }

        guard IOSRecipeNames.isValidRecipeName(id) else {
            throw IOSPluginFileStoreError.invalidPluginId
        }
        let live = pluginDirectory(id: id)
        var state = loadStateFile()
        let existsOnDisk = itemExists(at: live)
        let existsInState = state.plugins[id] != nil
        guard existsOnDisk || existsInState else {
            throw IOSPluginFileStoreError.missing
        }

        let liveHash = (try? readLivePlugin(id: id))?.hash ?? ""
        if let expected = expectedHash?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expected.isEmpty,
           liveHash != expected {
            throw IOSPluginFileStoreError.baseChanged
        }

        if existsOnDisk {
            try fileManager.removeItem(at: live)
        }
        if state.plugins.removeValue(forKey: id) != nil {
            try? saveStateFile(state)
        }
        // Clean up plugin KV data and any legacy hidden artifacts.
        try? fileManager.removeItem(at: dataFileURL(id: id))
        cleanupLegacyArtifacts(id: id)

        return IOSPluginLifecycleReceipt(id: id, hash: liveHash, changed: true)
    }

    func dataFileURL(id: String) -> URL {
        dataDirectory.appendingPathComponent("\(id).json", isDirectory: false)
    }

    // MARK: Validation / hashing

    private func makePackage(files rawFiles: [String: Data]) throws -> IOSPluginPackage {
        guard !rawFiles.isEmpty, rawFiles.count <= IOSPluginLimits.maxFiles else {
            throw IOSPluginFileStoreError.fileBudgetExceeded
        }
        var files: [String: Data] = [:]
        for (path, data) in rawFiles {
            guard IOSPluginValidator.isCanonicalPackagePath(path), isAllowedPackagePath(path) else {
                throw IOSPluginFileStoreError.invalidPath(path)
            }
            guard data.count <= IOSPluginLimits.maxFileBytes else {
                throw IOSPluginFileStoreError.fileBudgetExceeded
            }
            files[path] = data
        }
        guard files.values.reduce(0, { $0 + $1.count }) <= IOSPluginLimits.maxPackageBytes,
              let manifestData = files["plugin.json"] else {
            throw IOSPluginFileStoreError.fileBudgetExceeded
        }
        let manifest: IOSPluginManifest
        do { manifest = try IOSPluginManifest.decode(manifestData) }
        catch let error as DecodingError {
            let keys: [CodingKey]
            let message: String
            switch error {
            case .keyNotFound(let key, let context):
                keys = context.codingPath + [key]
                message = "缺少必填字段。"
            case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
                keys = context.codingPath
                message = context.debugDescription
            @unknown default:
                keys = []
                message = error.localizedDescription
            }
            let path = keys.reduce("plugin.json") { path, key in
                key.intValue.map { "\(path)[\($0)]" } ?? "\(path).\(key.stringValue)"
            }
            throw IOSPluginFileStoreError.invalidManifest("\(path)：\(message)")
        } catch {
            throw IOSPluginFileStoreError.invalidManifest(error.localizedDescription)
        }
        guard IOSRecipeNames.isValidRecipeName(manifest.id) else {
            throw IOSPluginFileStoreError.invalidPluginId
        }
        files["plugin.json"] = try manifest.canonicalJSONData()

        var recipes: [String: IOSRecipeManifest] = [:]
        for path in files.keys.sorted() where path.hasPrefix("recipes/") {
            guard let data = files[path] else { continue }
            let recipe: IOSRecipeManifest
            do { recipe = try IOSRecipeManifest.decode(data) }
            catch { throw IOSPluginFileStoreError.invalidRecipe(path) }
            recipes[path] = recipe
            files[path] = try recipe.canonicalJSONData()
        }
        var scripts: [String: String] = [:]
        for path in files.keys.sorted() where path.hasPrefix("scripts/") {
            guard let data = files[path], let source = String(data: data, encoding: .utf8) else {
                throw IOSPluginFileStoreError.invalidScript(path)
            }
            scripts[path] = source
        }
        let validation = IOSPluginValidator.validate(
            manifest: manifest,
            recipes: recipes,
            scripts: scripts,
            catalog: catalog
        )
        guard validation.isValid, let envelope = validation.permissionEnvelope else {
            throw IOSPluginFileStoreError.validationFailed(validation.issues)
        }
        let fileHashes = Dictionary(uniqueKeysWithValues: files.map { path, data in
            (path, Self.sha256(data))
        })
        var hasher = SHA256()
        hasher.update(data: IOSPluginLimits.packageHashDomain)
        for path in files.keys.sorted() {
            guard let data = files[path] else { continue }
            hasher.update(data: Self.lengthData(path.utf8.count))
            hasher.update(data: Data(path.utf8))
            hasher.update(data: Self.lengthData(data.count))
            hasher.update(data: data)
        }
        let hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return IOSPluginPackage(
            manifest: manifest,
            tools: validation.tools,
            primitiveTools: validation.primitiveTools,
            permissionEnvelope: envelope,
            hash: hash,
            fileHashes: fileHashes,
            files: files
        )
    }

    private func readPackageFiles(at directory: URL) throws -> [String: Data] {
        // Reject when the plugin root directory itself is a symlink (while allowing ancestor
        // OS symlinks such as /var -> /private/var on iOS).
        guard itemExists(at: directory) else {
            throw IOSPluginFileStoreError.missing
        }
        guard !isSymlink(at: directory) else {
            throw IOSPluginFileStoreError.invalidPath(directory.lastPathComponent)
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw IOSPluginFileStoreError.missing
        }
        let canonicalRoot = directory.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        guard let enumerator = fileManager.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: []
        ) else { throw IOSPluginFileStoreError.missing }
        var files: [String: Data] = [:]
        while let url = enumerator.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true else {
                throw IOSPluginFileStoreError.invalidPath(url.lastPathComponent)
            }
            guard values.isRegularFile == true else { continue }
            let canonicalFile = url.resolvingSymlinksInPath().standardizedFileURL
            guard canonicalFile.path.hasPrefix(rootPrefix) else {
                throw IOSPluginFileStoreError.invalidPath(url.lastPathComponent)
            }
            let path = String(canonicalFile.path.dropFirst(rootPrefix.count))
            guard IOSPluginValidator.isCanonicalPackagePath(path) else {
                throw IOSPluginFileStoreError.invalidPath(path)
            }
            files[path] = try Data(contentsOf: canonicalFile, options: [.mappedIfSafe])
        }
        return files
    }

    private func writePackage(_ package: IOSPluginPackage, to directory: URL) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        for path in package.files.keys.sorted() {
            guard let data = package.files[path] else { continue }
            let url = directory.appendingPathComponent(path)
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic])
        }
    }

    private func loadStateFile() -> IOSPluginStateFile {
        guard let data = try? Data(contentsOf: stateFileURL),
              let decoded = try? JSONDecoder().decode(IOSPluginStateFile.self, from: data) else {
            return IOSPluginStateFile()
        }
        return decoded
    }

    private func saveStateFile(_ state: IOSPluginStateFile) throws {
        try fileManager.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(state)
        try data.write(to: stateFileURL, options: [.atomic])
    }

    private func resolvedEnabled(id: String, state: IOSPluginStateFile) -> Bool {
        if let record = state.plugins[id] {
            return record.enabled
        }
        // Smooth migration: legacy `.disabled/<id>` marker marks disabled; existing live
        // packages without a marker (such as pre-existing `Documents/plugins/cap_radar`) stay enabled.
        return !fileManager.fileExists(atPath: legacyDisabledDirectory.appendingPathComponent(id).path)
    }

    private func cleanupLegacyDisabledMarker(id: String) {
        let marker = legacyDisabledDirectory.appendingPathComponent(id)
        if fileManager.fileExists(atPath: marker.path) {
            try? fileManager.removeItem(at: marker)
        }
    }

    private func cleanupLegacyArtifacts(id: String) {
        cleanupLegacyDisabledMarker(id: id)
        try? fileManager.removeItem(at: pluginsDirectory.appendingPathComponent(".previous/\(id)"))
        try? fileManager.removeItem(at: pluginsDirectory.appendingPathComponent(".metadata/\(id).json"))
        try? fileManager.removeItem(at: pluginsDirectory.appendingPathComponent(".health/\(id).json"))
    }

    private func itemExists(at url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        if fileManager.fileExists(atPath: path) { return true }
        return (try? fileManager.attributesOfItem(atPath: path)) != nil
    }

    private func isSymlink(at url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        guard let attrs = try? fileManager.attributesOfItem(atPath: path) else { return false }
        return (attrs[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    private func isDirectoryOrSymlink(at url: URL) -> Bool {
        if isSymlink(at: url) { return true }
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private func installedPackage(id: String) throws -> IOSPluginPackage? {
        do { return try readLivePlugin(id: id) }
        catch IOSPluginFileStoreError.missing { return nil }
    }

    private func pluginDirectory(id: String) -> URL {
        pluginsDirectory.appendingPathComponent(id, isDirectory: true)
    }

    private func isAllowedPackagePath(_ path: String) -> Bool {
        path == "plugin.json" || path == "README.md"
            || (path.hasPrefix("recipes/") && path.hasSuffix(".json"))
            || (path.hasPrefix("scripts/") && ["js", "sh", "py"].contains(URL(fileURLWithPath: path).pathExtension))
            || path.hasPrefix("assets/")
    }

    private static func permissionsExpanded(from old: IOSPluginPackage, to new: IOSPluginPackage) -> Bool {
        let oldCaps = old.manifest.capabilities
        let newCaps = new.manifest.capabilities
        return !new.primitiveTools.isSubset(of: old.primitiveTools)
            || !Set(newCaps.workspaceReadPrefixes).isSubset(of: Set(oldCaps.workspaceReadPrefixes))
            || !Set(newCaps.workspaceWritePrefixes).isSubset(of: Set(oldCaps.workspaceWritePrefixes))
            || !Set(newCaps.networkDomains).isSubset(of: Set(oldCaps.networkDomains))
            || !Set(newCaps.webMountActions).isSubset(of: Set(oldCaps.webMountActions))
            || !Set(newCaps.localRuntimes).isSubset(of: Set(oldCaps.localRuntimes))
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func lengthData(_ length: Int) -> Data {
        var value = UInt64(length).bigEndian
        return Data(bytes: &value, count: MemoryLayout<UInt64>.size)
    }
}

enum IOSPluginFileStoreError: LocalizedError, Equatable {
    case invalidManifest(String)
    case invalidPluginId
    case invalidRecipe(String)
    case invalidScript(String)
    case invalidPath(String)
    case fileBudgetExceeded
    case validationFailed([String])
    case missing
    case baseChanged
    case candidateChanged
    case archiveInvalid(String)

    var errorDescription: String? {
        switch self {
        case .invalidManifest(let details): "plugin.json 不符合 amber.plugin.v1：\(details)"
        case .invalidPluginId: "插件 id 无效。"
        case .invalidRecipe(let path): "\(path) 不是合法的 amber.recipe.v1。"
        case .invalidScript(let path): "\(path) 不是合法的 UTF-8 脚本。"
        case .invalidPath(let path): "插件路径不安全或不受支持：\(path)。"
        case .fileBudgetExceeded: "插件包超过文件数、单文件或总大小上限。"
        case .validationFailed(let issues): issues.joined(separator: "；")
        case .missing: "插件不存在。"
        case .baseChanged: "插件已在预览后发生变化，请重新预览。"
        case .candidateChanged: "候选插件已在预览后发生变化，请重新预览。"
        case .archiveInvalid(let reason): "插件归档无效：\(reason)"
        }
    }
}

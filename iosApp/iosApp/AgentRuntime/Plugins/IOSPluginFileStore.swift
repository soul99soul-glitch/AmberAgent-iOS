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
    var events: [String: IOSPluginEventState]?
    var historyGrantHash: String?
}

private struct IOSPluginStateFile: Codable, Equatable {
    var schema: String = "amber.plugin.state.v1"
    var plugins: [String: IOSPluginStateEntry] = [:]
}

// MARK: - Plugin-scoped KV storage (`Documents/plugins/.data/<id>.json`)

final class IOSPluginKVStore: @unchecked Sendable {
    static let maxBytes = 1024 * 1024

    // Disk stores are recreated per invocation. Serialize read-modify-write with
    // other invocations and with removal of the owning package.
    private let lock: NSLock
    private let fileURL: URL?
    private let fileManager: FileManager
    private var memoryValues: [String: Any] = [:]

    /// Disk-backed store for an installed plugin (`<base>/plugins/.data/<pluginId>.json`).
    init(baseDirectory: URL, pluginId: String, fileManager: FileManager = .default) {
        self.lock = IOSPluginFileStore.mutationLock
        self.fileURL = baseDirectory
            .appendingPathComponent("plugins", isDirectory: true)
            .appendingPathComponent(".data", isDirectory: true)
            .appendingPathComponent("\(pluginId).json", isDirectory: false)
        self.fileManager = fileManager
    }

    /// Ephemeral in-memory store used during `plugin_test` so candidate tests never pollute disk.
    init(ephemeral: Bool = true, fileManager: FileManager = .default) {
        self.lock = NSLock()
        self.fileURL = nil
        self.fileManager = fileManager
    }

    func get(key: String) -> String? {
        lock.withLock {
            guard let value = try? loadLocked()[key] else { return nil }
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
            do {
                var dict = try loadLocked()
                dict[key] = parsed
                try saveLocked(dict)
                return nil
            } catch {
                return error.localizedDescription
            }
        }
    }

    func delete(key: String) -> Bool {
        lock.withLock {
            guard var dict = try? loadLocked(), dict.removeValue(forKey: key) != nil else { return false }
            return (try? saveLocked(dict)) != nil
        }
    }

    func keys() -> [String] {
        lock.withLock {
            (try? loadLocked().keys.sorted()) ?? []
        }
    }

    private func loadLocked() throws -> [String: Any] {
        guard let fileURL else { return memoryValues }
        let directory = fileURL.deletingLastPathComponent()
        let plugins = directory.deletingLastPathComponent()
        let id = fileURL.deletingPathExtension().lastPathComponent
        let live = plugins.appendingPathComponent(id, isDirectory: true)
        guard !plugins.isPackageSymlink, !directory.isPackageSymlink, !fileURL.isPackageSymlink,
              !live.isPackageSymlink, fileManager.fileExists(atPath: live.path) else {
            throw IOSPluginFileStoreError.invalidPath(id)
        }
        guard fileManager.fileExists(atPath: fileURL.path) else { return [:] }
        let data = try Data(contentsOf: fileURL)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw IOSPluginFileStoreError.invalidPath(fileURL.lastPathComponent)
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
    fileprivate static let mutationLock = NSLock()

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
        let package = try makePackage(files: files)
        try package.manifest.validateEventSyntax(files: files)
        return package
    }

    func validateArchive(data: Data) throws -> (package: IOSPluginPackage, files: [String: Data]) {
        let files = try IOSPluginArchiveCodec.decode(data)
        return (try validateCandidate(files: files), files)
    }

    func preparePlugin(files: [String: Data]) throws -> IOSPluginPackagePreparation {
        let candidate = try validateCandidate(files: files)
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

        try checkPluginsDirectory()
        let candidate = try validateCandidate(files: files)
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
        var state = try loadStateFile()
        let wasEnabled = resolvedEnabled(id: candidate.manifest.id, state: state)
        let expanded = base.map { Self.permissionsExpanded(from: $0, to: candidate) } ?? true

        let id = candidate.manifest.id
        let previous = state.plugins[id]?.events
        let historyGrant = candidate.manifest.capabilities.historyRead ? candidate.hash : nil
        let events = candidate.manifest.events.map { item in
            IOSPluginEventState(pluginId: id, hash: candidate.hash, item: item, now: Date(), previous: previous?[item.id])
        }
        let records = events.isEmpty ? nil : Dictionary(uniqueKeysWithValues: events.map { ($0.id, $0) })
        if base?.hash == candidate.hash {
            let changed = wasEnabled != enable || state.plugins[candidate.manifest.id] == nil
            if changed || records != nil || historyGrant != nil {
                let installedAt = state.plugins[candidate.manifest.id]?.installedAtMs ?? nowMs
                state.plugins[candidate.manifest.id] = IOSPluginStateEntry(
                    enabled: enable,
                    installedAtMs: installedAt,
                    updatedAtMs: nowMs, events: records, historyGrantHash: historyGrant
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
        var removeStaging = true
        defer { if removeStaging { try? fileManager.removeItem(at: staging) } }
        try writePackage(candidate, to: staging)

        let live = pluginDirectory(id: candidate.manifest.id)
        if itemExists(at: live) {
            if live.isPackageSymlink {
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
            updatedAtMs: nowMs, events: records, historyGrantHash: historyGrant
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
        try checkPluginsDirectory()
        guard IOSRecipeNames.isValidRecipeName(id) else {
            throw IOSPluginFileStoreError.invalidPluginId
        }
        let package = try makePackage(files: readPackageFiles(at: pluginDirectory(id: id)))
        guard package.manifest.id == id else {
            throw IOSPluginFileStoreError.invalidManifest("清单 id 与插件目录 \(id) 不一致。")
        }
        return package
    }

    func listPluginInventory() -> IOSPluginInventory {
        guard !pluginsDirectory.isPackageSymlink,
              let names = try? fileManager.contentsOfDirectory(atPath: pluginsDirectory.path) else {
            return IOSPluginInventory(installed: [], unreadable: [])
        }
        let state = try? loadStateFile()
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
                let record = state?.plugins[name]
                let enabled = state.map { resolvedEnabled(id: name, state: $0) } ?? false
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
        guard !pluginsDirectory.isPackageSymlink, IOSRecipeNames.isValidRecipeName(id) else { return false }
        return itemExists(at: pluginDirectory(id: id))
    }

    func isPluginEnabled(id: String) -> Bool {
        guard (try? readLivePlugin(id: id)) != nil, let state = try? loadStateFile() else {
            return false
        }
        return resolvedEnabled(id: id, state: state)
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
        let live = try readLivePlugin(id: id)
        let liveHash = live.hash
        if let expected = expectedHash?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expected.isEmpty,
           liveHash != expected {
            throw IOSPluginFileStoreError.baseChanged
        }

        var state = try loadStateFile()
        let wasEnabled = resolvedEnabled(id: id, state: state)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let installedAt = state.plugins[id]?.installedAtMs ?? nowMs
        let changed = wasEnabled != enabled || state.plugins[id] == nil
        if changed {
            let historyGrant = state.plugins[id]?.historyGrantHash
            var records = state.plugins[id]?.events
            for item in live.manifest.events {
                records?[item.id]?.resetSchedule(at: Date())
            }
            state.plugins[id] = IOSPluginStateEntry(
                enabled: enabled,
                installedAtMs: installedAt,
                updatedAtMs: nowMs, events: records, historyGrantHash: historyGrant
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

        try checkPluginsDirectory()
        guard IOSRecipeNames.isValidRecipeName(id) else {
            // Only remove invalid names actually enumerated by the inventory.
            // Never use them to construct state, data or legacy paths.
            guard expectedHash == nil, listPluginInventory().unreadable.contains(where: { $0.id == id }) else {
                throw IOSPluginFileStoreError.invalidPluginId
            }
            try fileManager.removeItem(at: pluginDirectory(id: id))
            return IOSPluginLifecycleReceipt(id: id, hash: "", changed: true)
        }
        let live = pluginDirectory(id: id)
        var state = try loadStateFile()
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
        if !dataDirectory.isPackageSymlink {
            try? fileManager.removeItem(at: dataFileURL(id: id))
        }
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
        let entries = Set(manifest.events.compactMap { $0.scriptPath(manifest.tools) })
        for path in files.keys.sorted() where path.hasPrefix("scripts/") || entries.contains(path) {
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
        guard !directory.isPackageSymlink else {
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

    private func loadStateFile() throws -> IOSPluginStateFile {
        // Only a missing file is a legacy installation. A failed read must not
        // silently reactivate disabled plugins or discard their records.
        guard !stateFileURL.isPackageSymlink else { throw IOSPluginFileStoreError.invalidPath("state.json") }
        guard itemExists(at: stateFileURL) else { return IOSPluginStateFile() }
        let data = try Data(contentsOf: stateFileURL)
        return try JSONDecoder().decode(IOSPluginStateFile.self, from: data)
    }

    func hasHistoryGrant(id: String, hash: String) -> Bool {
        Self.mutationLock.withLock {
            guard !pluginsDirectory.isPackageSymlink, let record = try? loadStateFile().plugins[id] else { return false }
            return record.enabled && record.historyGrantHash == hash
        }
    }

    func eventStates(includeDisabled: Bool = false) throws -> [IOSPluginEventState] {
        try Self.mutationLock.withLock {
            try checkPluginsDirectory()
            let records = try loadStateFile().plugins
            return records.values.filter { includeDisabled || $0.enabled }.flatMap {
                Array(($0.events ?? [:]).values)
            }.sorted { ($0.pluginId, $0.id) < ($1.pluginId, $1.id) }
        }
    }

    // Compare the revision under the same lock as package replacement and enable/disable.
    func saveEvent(_ record: IOSPluginEventState, replacing old: IOSPluginEventState) throws {
        try Self.mutationLock.withLock {
            try checkPluginsDirectory()
            var state = try loadStateFile()
            guard state.plugins[old.pluginId]?.events?[old.id] == old else {
                throw IOSPluginFileStoreError.baseChanged
            }
            state.plugins[old.pluginId]?.events?[old.id] = record
            try saveStateFile(state, reschedule: record.revision != old.revision)
        }
    }

    static let eventsChanged = Notification.Name("AmberPluginEventsChanged")

    private func saveStateFile(_ state: IOSPluginStateFile, reschedule: Bool = true) throws {
        try fileManager.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(state)
        try data.write(to: stateFileURL, options: [.atomic])
        let directory = baseDirectory
        Task { @MainActor in
            NotificationCenter.default.post(name: Self.eventsChanged, object: directory)
            if reschedule && directory.standardizedFileURL == URL.documentsDirectory.standardizedFileURL {
                await IOSWakeScheduler.shared.refreshScheduling()
            }
        }
    }

    private func resolvedEnabled(id: String, state: IOSPluginStateFile) -> Bool {
        if let record = state.plugins[id] {
            return record.enabled
        }
        // Smooth migration: legacy `.disabled/<id>` marker marks disabled; existing live
        // packages without a marker (such as pre-existing `Documents/plugins/cap_radar`) stay enabled.
        return !legacyDisabledDirectory.isPackageSymlink && !itemExists(at: legacyDisabledDirectory.appendingPathComponent(id))
    }

    private func cleanupLegacyDisabledMarker(id: String) {
        guard !legacyDisabledDirectory.isPackageSymlink else { return }
        let marker = legacyDisabledDirectory.appendingPathComponent(id)
        if fileManager.fileExists(atPath: marker.path) {
            try? fileManager.removeItem(at: marker)
        }
    }

    private func cleanupLegacyArtifacts(id: String) {
        cleanupLegacyDisabledMarker(id: id)
        for name in [".previous", ".metadata", ".health"] {
            let directory = pluginsDirectory.appendingPathComponent(name, isDirectory: true)
            guard !directory.isPackageSymlink else { continue }
            try? fileManager.removeItem(at: directory.appendingPathComponent(name == ".previous" ? id : "\(id).json"))
        }
    }

    private func itemExists(at url: URL) -> Bool {
        url.isPackageSymlink || fileManager.fileExists(atPath: url.path)
    }

    private func checkPluginsDirectory() throws {
        guard !pluginsDirectory.isPackageSymlink else { throw IOSPluginFileStoreError.invalidPath("plugins") }
    }

    private func isDirectoryOrSymlink(at url: URL) -> Bool {
        if url.isPackageSymlink { return true }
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
        path == "plugin.json" || path == "README.md" || path.hasSuffix(".js")
            || (path.hasPrefix("recipes/") && path.hasSuffix(".json"))
            || (path.hasPrefix("scripts/") && ["js", "sh", "py"].contains(URL(fileURLWithPath: path).pathExtension))
            || path.hasPrefix("assets/")
    }

    private static func permissionsExpanded(from old: IOSPluginPackage, to new: IOSPluginPackage) -> Bool {
        let oldCaps = old.manifest.capabilities
        let newCaps = new.manifest.capabilities
        return (!new.manifest.events.isEmpty && old.manifest.events.isEmpty)
            || (newCaps.historyRead && (!oldCaps.historyRead
                || !Set(oldCaps.historyExcludedConversationIds).isSubset(of: Set(newCaps.historyExcludedConversationIds))))
            || !new.primitiveTools.isSubset(of: old.primitiveTools)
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

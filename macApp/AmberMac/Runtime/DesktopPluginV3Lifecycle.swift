import Foundation
import JavaScriptCore

// MARK: - Persistent Background Plugin JS Runtime Host (v3 Lifecycle + Events + Dynamic Registration)

@MainActor
final class DesktopPluginRuntimeHost {
    let pluginID: String
    private(set) var context: JSContext?
    private weak var store: DesktopPluginStore?
    private(set) var isLoaded = false
    private(set) var onloadCount = 0
    private(set) var onunloadCount = 0
    private(set) var dynamicTools: [String: DesktopPluginDynamicTool] = [:]
    private(set) var dynamicCommands: [String: DesktopPluginCommandManifest] = [:]
    private(set) var dynamicViews: [String: DesktopPluginViewManifest] = [:]
    private(set) var eventListenerCounts: [String: Int] = [:]
    private(set) var watchedWorkspacePrefixes: Set<String> = []
    private nonisolated(unsafe) var directoryWatcherSource: DispatchSourceFileSystemObject?
    private nonisolated(unsafe) var workspaceWatcherSources: [String: DispatchSourceFileSystemObject] = [:]
    /// Effect of the tool currently executing in this runtime (nil outside tool execution).
    private(set) var currentToolEffect: DesktopToolEffect?
    private(set) var currentInvocation: DesktopPluginInvocation?
    /// Workspace the bridge resolves relative paths against.
    private(set) var currentWorkspaceDirectory: URL?

    private let toolQueue = DispatchQueue(label: "amber.plugin.tool", qos: .userInitiated)
    private var invocationTail: Task<Void, Never>?
    private var lifecycleID = UUID()
    private var evaluatingTool = false
    private var queuedEvents = 0

    deinit {
        directoryWatcherSource?.cancel()
        workspaceWatcherSources.values.forEach { $0.cancel() }
    }

    init(pluginID: String, store: DesktopPluginStore) {
        self.pluginID = pluginID
        self.store = store
    }

    func start(plugin: DesktopInstalledPlugin, workspaceDirectory: URL) throws {
        stop()
        guard let ctx = JSContext() else {
            throw DesktopRuntimeError.message("无法创建插件 \(plugin.manifest.name) 的常驻 JavaScript 运行时。")
        }
        self.context = ctx
        currentWorkspaceDirectory = workspaceDirectory
        currentToolEffect = nil
        var loadException: String?
        ctx.exceptionHandler = { _, exception in
            loadException = exception?.toString() ?? "未知 JavaScript 异常"
        }

        installBridge(into: ctx, plugin: plugin)
        if !plugin.scriptSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ctx.evaluateScript(plugin.scriptSource)
            if let loadException {
                self.context = nil
                throw DesktopRuntimeError.message("插件 \(plugin.manifest.name) 主脚本加载失败：\(loadException)")
            }
        }

        if let onloadFn = ctx.objectForKeyedSubscript("onload"), !onloadFn.isUndefined, !onloadFn.isNull {
            _ = onloadFn.call(withArguments: [])
            if let loadException {
                self.context = nil
                throw DesktopRuntimeError.message("插件 \(plugin.manifest.name) onload 执行失败：\(loadException)")
            }
            onloadCount += 1
        }
        isLoaded = true
    }

    func stop() {
        stopWatchers()
        if let ctx = context, isLoaded {
            if evaluatingTool || queuedEvents > 0 {
                let box = PluginJSContext(ctx)
                toolQueue.async { Self.runOnUnload(box.context) }
            } else if Self.runOnUnload(ctx) {
                onunloadCount += 1
            }
        }
        lifecycleID = UUID()
        evaluatingTool = false
        currentInvocation = nil
        currentToolEffect = nil
        context = nil
        isLoaded = false
        dynamicTools.removeAll()
        dynamicCommands.removeAll()
        dynamicViews.removeAll()
        eventListenerCounts.removeAll()
        watchedWorkspacePrefixes.removeAll()
    }

    func stopWatchers() {
        directoryWatcherSource?.cancel()
        directoryWatcherSource = nil
        workspaceWatcherSources.values.forEach { $0.cancel() }
        workspaceWatcherSources.removeAll()
    }

    func startDirectoryHotReloadWatcher(folderURL: URL, onModified: @escaping @MainActor () -> Void) {
        directoryWatcherSource?.cancel()
        let fd = open(folderURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        var lastSignature = Self.pluginSourceSignature(in: folderURL)
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend, .attrib],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self, !self.evaluatingTool else { return }
                let currentSignature = Self.pluginSourceSignature(in: folderURL)
                guard currentSignature != lastSignature else { return }
                lastSignature = currentSignature
                onModified()
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        directoryWatcherSource = source
    }

    private static func pluginSourceSignature(in folderURL: URL) -> [String] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return urls.compactMap { url in
            let name = url.lastPathComponent
            if name == "storage.json" || name.hasPrefix(".") { return nil }
            let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mtime = vals?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
            let size = vals?.fileSize ?? 0
            return "\(name):\(size):\(mtime)"
        }.sorted()
    }

    func emitEvent(name: String, payload: [String: Any]) {
        guard let ctx = context, isLoaded else { return }
        if evaluatingTool || queuedEvents > 0 {
            let owner = lifecycleID
            let event = PluginEventJob(context: PluginJSContext(ctx), name: name, payload: payload)
            queuedEvents += 1
            toolQueue.async { [weak self] in
                let current = try? Self.bridgeOnMain { [weak self] in self?.lifecycleID == owner }
                if current == true { Self.runEvent(event) }
                Task { @MainActor [weak self] in self?.queuedEvents -= 1 }
            }
            return
        }
        Self.runEvent(PluginEventJob(context: PluginJSContext(ctx), name: name, payload: payload))
    }

    func invokeTool(
        plugin: DesktopInstalledPlugin,
        tool: DesktopPluginToolManifest,
        arguments: [String: Any],
        workspaceDirectory: URL,
        invocation: DesktopPluginInvocation = .init()
    ) async throws -> String {
        if !isLoaded || context == nil {
            try start(plugin: plugin, workspaceDirectory: workspaceDirectory)
        }
        let owner = lifecycleID
        let previous = invocationTail
        let call = Task { @MainActor in
            await previous?.value
            try Task.checkCancellation()
            guard lifecycleID == owner, let ctx = context else {
                throw DesktopRuntimeError.message("插件 \(plugin.manifest.name) 运行时已重载。")
            }
            let job = PluginToolJob(context: PluginJSContext(ctx), tool: tool, arguments: arguments)
            return try await runTool(job, owner: owner, workspaceDirectory: workspaceDirectory, invocation: invocation)
        }
        invocationTail = Task { _ = await call.result }
        return try await withTaskCancellationHandler { try await call.value } onCancel: { call.cancel() }
    }

    private func runTool(_ job: PluginToolJob, owner: UUID, workspaceDirectory: URL, invocation: DesktopPluginInvocation) async throws -> String {
        let previousWorkspace = currentWorkspaceDirectory
        evaluatingTool = true
        defer {
            if lifecycleID == owner {
                currentWorkspaceDirectory = previousWorkspace
                currentToolEffect = nil
                currentInvocation = nil
                evaluatingTool = false
            }
        }
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let result = PluginToolResult(continuation)
        toolQueue.async { [weak self] in
            let current = try? Self.bridgeOnMain { [weak self] in
                guard let self, self.lifecycleID == owner else { return false }
                self.currentWorkspaceDirectory = workspaceDirectory
                self.currentToolEffect = job.tool.effect
                self.currentInvocation = invocation
                return true
            }
            if current == true {
                Self.evaluateTool(job, result: result)
            } else {
                result.offer(.failure(DesktopRuntimeError.message("插件运行时已重载。")))
                result.didReturn()
            }
        }
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            continuation.finish(throwing: PluginInvocationTimeout())
        }
        defer { deadline.cancel() }
        do {
            var iterator = stream.makeAsyncIterator()
            guard let value = try await iterator.next(), !Task.isCancelled else { throw CancellationError() }
            guard lifecycleID == owner else { throw DesktopRuntimeError.message("插件运行时已重载。") }
            return value
        } catch {
            if lifecycleID == owner && (error is CancellationError || error is PluginInvocationTimeout) { stop() }
            throw error
        }
    }

    nonisolated private static func runOnUnload(_ ctx: JSContext) -> Bool {
        guard let entry = ctx.objectForKeyedSubscript("onunload"), !entry.isUndefined, !entry.isNull else { return false }
        _ = entry.call(withArguments: [])
        return true
    }

    nonisolated private static func runEvent(_ event: PluginEventJob) {
        let ctx = event.context.context
        guard let emit = ctx.objectForKeyedSubscript("__amberEmitEvent"), !emit.isUndefined else { return }
        _ = emit.call(withArguments: [event.name, event.payload])
    }

    nonisolated private static func evaluateTool(_ job: PluginToolJob, result: PluginToolResult) {
        defer { result.didReturn() }
        let ctx = job.context.context
        let tool = job.tool
        var exception: String?
        ctx.exceptionHandler = { _, value in exception = value?.toString() ?? "未知工具脚本异常" }
        defer { ctx.exceptionHandler = nil }
        let output: JSValue?
        if let registry = ctx.objectForKeyedSubscript("__amberInvokeRegisteredTool"), !registry.isUndefined,
           ctx.objectForKeyedSubscript("__amberHasRegisteredTool")?.call(withArguments: [tool.name])?.toBool() == true {
            output = registry.call(withArguments: [tool.name, job.arguments])
        } else if let entry = ctx.objectForKeyedSubscript(tool.entry), !entry.isUndefined, !entry.isNull {
            output = entry.call(withArguments: [job.arguments])
        } else {
            result.offer(.failure(DesktopRuntimeError.message("插件缺少入口函数 \(tool.entry)。")))
            return
        }
        guard let output, exception == nil else {
            result.offer(.failure(DesktopRuntimeError.message(exception ?? "插件工具未返回结果。")))
            return
        }
        if output.isObject, let then = output.forProperty("then"), !then.isUndefined, !then.isNull {
            let success: @convention(block) (JSValue) -> Void = { value in
                result.offer(.success(Self.stringifyJSValue(value, in: ctx)))
            }
            let failure: @convention(block) (JSValue) -> Void = { reason in
                result.offer(.failure(DesktopRuntimeError.message(reason.toString() ?? "插件工具 Promise 被拒绝。")))
            }
            _ = output.invokeMethod("then", withArguments: [unsafeBitCast(success, to: AnyObject.self),
                unsafeBitCast(failure, to: AnyObject.self)])
            if let exception { result.offer(.failure(DesktopRuntimeError.message(exception))) }
        } else {
            result.offer(.success(Self.stringifyJSValue(output, in: ctx)))
        }
    }

    nonisolated private static func stringifyJSValue(_ value: JSValue, in ctx: JSContext) -> String {
        if let json = ctx.objectForKeyedSubscript("JSON")?.objectForKeyedSubscript("stringify")?
            .call(withArguments: [value])?.toString(), json != "undefined" { return json }
        return value.toString() ?? "{}"
    }

    nonisolated private static func bridgeOnMain<T: Sendable>(_ call: @escaping @MainActor @Sendable () throws -> T) throws -> T {
        if Thread.isMainThread { return try MainActor.assumeIsolated(call) }
        return try DispatchQueue.main.sync { try MainActor.assumeIsolated(call) }
    }

    private func installBridge(into ctx: JSContext, plugin: DesktopInstalledPlugin) {
        guard let store else { return }
        let pluginID = plugin.id
        let fallbackWorkspace = currentWorkspaceDirectory ?? store.workspaceDirectory
        let historyReader = store.historyCall(for: plugin)

        let owner = lifecycleID
        let dispatchSyncBlock: @convention(block) (String, String, String) -> String = { [weak store, weak self] namespace, method, argsJSON in
            do {
                if !Thread.isMainThread {
                    try Self.bridgeOnMain { [weak self, weak store] in
                        guard let self, self.lifecycleID == owner else { throw CancellationError() }
                        guard let history = self.currentInvocation?.subagentHistoryAllowed else { return }
                        guard ["storage", "kv", "host", "http"].contains(namespace) ||
                              (namespace == "settings" && method == "get") || (namespace == "history" && history) else {
                            store?.observability.recordEvent(kind: .plugin, target: pluginID, outcome: "background_denied")
                            throw DesktopRuntimeError.message("后台子代理禁止调用该宿主接口。")
                        }
                    }
                }
                if namespace == "history" {
                    guard let historyReader else { throw DesktopRuntimeError.message("未授权 history.read") }
                    return try DesktopPluginStore.blockingHostCall(historyReader, name: method, input: argsJSON,
                                                                    deadline: .now() + .seconds(20))
                }
                if namespace == "http", !Thread.isMainThread {
                    let (request, host, allowedDomains, timeoutSec, transport) = try Self.bridgeOnMain { [weak self, weak store] in
                        guard let self, let store, self.lifecycleID == owner,
                              let current = store.plugins.first(where: { $0.id == pluginID && $0.enabled }) else {
                            throw DesktopRuntimeError.message("插件宿主已释放或停用。")
                        }
                        let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [Any]) ?? []
                        let (request, host, allowedDomains, timeoutSec) = try store.prepareHTTPSyncBridgeCall(plugin: current, method: method,
                            args: args, activeToolEffect: self.currentToolEffect)
                        return (request, host, allowedDomains, timeoutSec, store.httpTransport)
                    }
                    return try DesktopPluginStore.performSynchronousHTTPRequest(
                        request: request,
                        host: host,
                        transport: transport,
                        allowedDomains: allowedDomains,
                        timeoutSeconds: timeoutSec
                    )
                }
                return try Self.bridgeOnMain { [weak self, weak store] in
                    guard let self, let store, self.lifecycleID == owner else {
                        throw DesktopRuntimeError.message("插件宿主已释放。")
                    }
                    let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [Any]) ?? []
                    return try store.performSynchronousBridgeCall(pluginID: pluginID, runtimeHost: self, namespace: namespace,
                        method: method, args: args, workspaceDirectory: self.currentWorkspaceDirectory ?? fallbackWorkspace,
                        activeToolEffect: self.currentToolEffect)
                }
            } catch {
                let code = DesktopPluginBridgeErrorCode.classify(error).rawValue
                return "__AMBER_ERR__:\(code):\(error.localizedDescription)"
            }
        }

        ctx.setObject(dispatchSyncBlock, forKeyedSubscript: "__amberDispatchSync" as NSString)

        let bootstrap = DesktopPluginWebViewBridgeScript.backgroundContextBootstrapJS(isV3: plugin.manifest.isV3)
        ctx.evaluateScript(bootstrap)
        ctx.evaluateScript(DesktopPluginStore.sandboxRestrictions)
    }

    func registerDynamicTool(_ tool: DesktopPluginDynamicTool) {
        dynamicTools[tool.manifest.name] = tool
    }

    func registerDynamicCommand(_ command: DesktopPluginCommandManifest) {
        dynamicCommands[command.id] = command
    }

    func registerDynamicView(_ view: DesktopPluginViewManifest) {
        dynamicViews[view.id] = view
    }

    func recordEventSubscription(event: String, delta: Int) {
        let current = eventListenerCounts[event] ?? 0
        eventListenerCounts[event] = max(0, current + delta)
    }

    func addWorkspaceWatch(prefix: String, workspaceDirectory: URL, onChanged: @escaping @MainActor (String) -> Void) {
        watchedWorkspacePrefixes.insert(prefix)
        guard workspaceWatcherSources[prefix] == nil else { return }
        // Watch the prefix directory itself when it exists (DispatchSource is not recursive), else the workspace root.
        let trimmed = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        var target = workspaceDirectory
        if !trimmed.isEmpty {
            let candidate = workspaceDirectory.appendingPathComponent(trimmed, isDirectory: true)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                target = candidate
            }
        }
        try? FileManager.default.createDirectory(at: workspaceDirectory, withIntermediateDirectories: true)
        let fd = open(target.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend],
            queue: .main
        )
        source.setEventHandler {
            Task { @MainActor in
                onChanged(prefix)
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        workspaceWatcherSources[prefix] = source
    }
}

/// A JSContext is leased to one serial worker for an invocation. Lifecycle remains on MainActor.
private struct PluginJSContext: @unchecked Sendable {
    let context: JSContext
    init(_ context: JSContext) { self.context = context }
}

private struct PluginToolJob: @unchecked Sendable {
    let context: PluginJSContext
    let tool: DesktopPluginToolManifest
    let arguments: [String: Any]
}

private struct PluginEventJob: @unchecked Sendable {
    let context: PluginJSContext
    let name: String
    let payload: [String: Any]
}

private struct PluginInvocationTimeout: LocalizedError {
    var errorDescription: String? { "插件工具执行超时。" }
}

private final class PluginToolResult: @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: AsyncThrowingStream<String, Error>.Continuation
    private var result: Result<String, Error>?
    private var returned = false

    init(_ continuation: AsyncThrowingStream<String, Error>.Continuation) { self.continuation = continuation }

    func offer(_ outcome: Result<String, Error>) {
        lock.withLock {
            guard result == nil else { return }
            result = outcome
            if returned { finish(outcome) }
        }
    }

    func didReturn() {
        lock.withLock {
            returned = true
            if let result { finish(result) }
        }
    }

    private func finish(_ outcome: Result<String, Error>) {
        switch outcome {
        case .success(let value): continuation.yield(value); continuation.finish()
        case .failure(let error): continuation.finish(throwing: error)
        }
    }
}

// MARK: - DesktopPluginStore Lifecycle, Hot Reload & Event Broadcasting

extension DesktopPluginStore {
    @discardableResult
    func ensureRuntimeHost(for plugin: DesktopInstalledPlugin) -> DesktopPluginRuntimeHost {
        if let existing = runtimeHosts[plugin.id] {
            if !existing.isLoaded {
                try? existing.start(plugin: plugin, workspaceDirectory: workspaceDirectory)
            }
            return existing
        }
        let host = DesktopPluginRuntimeHost(pluginID: plugin.id, store: self)
        runtimeHosts[plugin.id] = host
        try? host.start(plugin: plugin, workspaceDirectory: workspaceDirectory)
        if plugin.manifest.devReload && !plugin.isBuiltIn {
            let folder = directory.appendingPathComponent(plugin.id, isDirectory: true)
            host.startDirectoryHotReloadWatcher(folderURL: folder) { [weak self] in
                try? self?.reloadPlugin(id: plugin.id)
            }
        }
        return host
    }

    func reloadPlugin(id: String) throws {
        guard let index = plugins.firstIndex(where: { $0.id == id }) else {
            throw DesktopRuntimeError.message("找不到插件：\(id)。")
        }
        let existing = plugins[index]
        guard !existing.isBuiltIn else {
            rebuildProjections()
            return
        }
        if let host = runtimeHosts[id] {
            host.stop()
        }
        let folder = directory.appendingPathComponent(id, isDirectory: true)
        let manifestURL = folder.appendingPathComponent("plugin.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw DesktopRuntimeError.message("插件目录缺少 plugin.json：\(id)")
        }
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(DesktopPluginManifest.self, from: data)
        try manifest.validated(installed: true)
        let script = try Self.pluginScript(in: folder, manifest: manifest)
        let updatedPlugin = DesktopInstalledPlugin(
            manifest: manifest,
            scriptSource: script,
            enabled: existing.enabled,
            isBuiltIn: false,
            lastSyncStatus: existing.lastSyncStatus,
            eventScripts: try manifest.eventScripts(in: folder, mainSource: script)
        )
        var nextPlugins = plugins
        nextPlugins[index] = updatedPlugin
        plugins = nextPlugins
        pluginReloadRevisions[id, default: 0] += 1
        syncEvents(reset: id)

        if updatedPlugin.enabled && updatedPlugin.manifest.isV3 {
            let host = runtimeHosts[id] ?? DesktopPluginRuntimeHost(pluginID: id, store: self)
            runtimeHosts[id] = host
            try host.start(plugin: updatedPlugin, workspaceDirectory: workspaceDirectory)
            if updatedPlugin.manifest.devReload {
                host.startDirectoryHotReloadWatcher(folderURL: folder) { [weak self] in
                    try? self?.reloadPlugin(id: id)
                }
            }
        }
        rebuildProjections()
    }

    func registerWebViewCoordinator(_ coordinator: DesktopPluginWebViewCoordinator) {
        let key = "\(coordinator.pluginID):\(coordinator.viewID)"
        webViewCoordinators[key] = coordinator
    }

    func unregisterWebViewCoordinator(pluginID: String, viewID: String) {
        let key = "\(pluginID):\(viewID)"
        webViewCoordinators.removeValue(forKey: key)
    }

    func broadcastPluginEvent(pluginID: String, event: String, payload: [String: Any]) {
        guard let plugin = plugins.first(where: { $0.id == pluginID && $0.enabled }) else { return }
        if plugin.manifest.isV3, event != "theme:changed", !hasPermission(plugin: plugin, permission: "events") {
            // workspace.watch callbacks ride on workspace:changed and only need workspace.read.
            let isWatchDelivery = event == "workspace:changed" && hasPermission(plugin: plugin, permission: "workspace.read")
            if !isWatchDelivery { return }
        }
        runtimeHosts[pluginID]?.emitEvent(name: event, payload: payload)
        let payloadJSON = (try? Self.encodeAnyJSON(payload)) ?? "{}"
        for (key, coordinator) in webViewCoordinators where key.hasPrefix("\(pluginID):") {
            coordinator.pushEvent(name: event, payloadJSON: payloadJSON)
        }
    }

    func broadcastHostEvent(_ event: String, payload: [String: Any]) {
        if event == "theme:changed", let isDark = payload["isDark"] as? Bool {
            isDarkThemeActive = isDark
        }
        for plugin in plugins where plugin.enabled {
            var enriched = payload
            if event == "theme:changed" {
                enriched["theme"] = isDarkThemeActive ? "dark" : "light"
                enriched["css"] = DesktopPluginThemeCSS.stylesheet(isDark: isDarkThemeActive)
            }
            broadcastPluginEvent(pluginID: plugin.id, event: event, payload: enriched)
        }
    }

    nonisolated static func encodeAnyJSON(_ value: Any) throws -> String {
        if let str = value as? String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            let data = try encoder.encode(str)
            return String(decoding: data, as: UTF8.self)
        }
        if let boolVal = value as? Bool {
            return boolVal ? "true" : "false"
        }
        if let intVal = value as? Int {
            return String(intVal)
        }
        if let doubleVal = value as? Double {
            return String(doubleVal)
        }
        if JSONSerialization.isValidJSONObject(value) {
            let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
            return String(decoding: data, as: UTF8.self)
        }
        let fallback = try JSONEncoder().encode(String(describing: value))
        return String(decoding: fallback, as: UTF8.self)
    }
}

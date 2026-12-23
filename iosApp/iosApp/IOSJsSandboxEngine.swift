import Foundation
import JavaScriptCore

/// P3-b: one evaluation's nested-tools bridge. `tools.{name}` functions are
/// injected for `availableToolNames` (the whitelist = the current round's
/// visible tool set minus the exec exclusions) — every other name is
/// `undefined` on the JS side, and calling it is a plain JS TypeError.
/// P3-d: the same whitelist + `toolDescriptions` also feed the frozen
/// `ALL_TOOLS` discovery global (`[{name, description}]`), so discovery
/// metadata and callability are one source and can never disagree.
///
/// The bridge is SYNCHRONOUS by JSC's nature: a native block runs inline on
/// the evaluation thread with no event-loop pump, so `tools.x(args)` blocks
/// the JS thread until the host execution finishes (no await/Promise needed;
/// concurrent `Promise.all` across tools is not supported — batch concurrency
/// goes through the synchronous `parallel()` global instead). The host
/// execution runs off the JS queue (on the MainActor),
/// so the block must never deadlock the JS thread against a MainActor that
/// is itself waiting on the JS queue — see `runEvaluation`'s sync bridge.
struct IOSJsSandboxTools: Sendable {
    let availableToolNames: [String]
    let callableNames: Set<String>

    /// Executes one whitelisted nested tool call on the host. Receives the
    /// arguments as a JSON string; returns the tool output text (usually a
    /// JSON payload), or nil when the host cannot execute the call right now
    /// (e.g. no nested runner in this execution context) — the JS side then
    /// sees `Error("tool not available in exec")`.
    let hostCall: @MainActor (String, String) async -> String?

    /// P3-d: per-tool discovery descriptions for the `ALL_TOOLS` global, keyed
    /// by whitelisted name. Defaults to empty (name-only bridges still get
    /// ALL_TOOLS entries with an empty description). The engine derives
    /// ALL_TOOLS strictly from `availableToolNames` + this dictionary, so the
    /// discovery metadata can never disagree with what is callable.
    let toolDescriptions: [String: String]

    /// Per-tool input JSON Schema (JSON text) for `ALL_TOOLS[i].parameters`,
    /// keyed by whitelisted name. Missing/invalid entries surface as `null`,
    /// so scripts can read argument names instead of guessing them.
    let toolSchemas: [String: String]

    init(
        availableToolNames: [String],
        hostCall: @escaping @MainActor (String, String) async -> String?,
        callableNames: Set<String>? = nil,
        toolDescriptions: [String: String] = [:],
        toolSchemas: [String: String] = [:]
    ) {
        self.availableToolNames = availableToolNames
        self.callableNames = callableNames ?? Set(availableToolNames)
        self.hostCall = hostCall
        self.toolDescriptions = toolDescriptions
        self.toolSchemas = toolSchemas
    }
}

/// `jev` global bridge: `askBatch` receives a JSON array of
/// `{state, questions}` requests and returns a JSON array of the same length
/// (each entry `{answers, model}` or `{error}`). Only installed when the host
/// decided Jev may be used from scripts in this evaluation.
struct IOSJsSandboxJev: Sendable {
    let askBatch: @Sendable (String) async -> String
}

/// P3-c: session-scoped `store`/`load` bridge, installed as JS globals on
/// every cell evaluation. Values cross the boundary as JSON-encoded strings;
/// `store` returns nil on success or an error message (the JS side throws it).
struct IOSJsSandboxStore: Sendable {
    let load: @Sendable (String) async -> String?
    let store: @Sendable (String, String) async -> String?
}

/// Plugin-only JS capabilities: persistent KV `storage`, domain-scoped `http.fetch`,
/// and read-only `host.{catalog,plugins,executionHistory,metrics,events}()`.
struct IOSJsSandboxPluginBridge: Sendable {
    let kvStore: IOSPluginKVStore?
    /// `(url, optionsJSON) -> responseJSON` (or `{"__error": "..."}` on policy/network failure).
    let httpFetch: (@Sendable (String, String) async -> String)?
    /// Pre-captured immutable JSON array string for `host.catalog()`.
    var eventContextJSON: String?
    var history: IOSPluginHistory?
    let catalogJSON: String?
    /// Read-only `host.plugins()` JSON array supplier.
    let pluginsProvider: (@Sendable () -> String)?
    /// Read-only `host.executionHistory({ scope, limit })` JSON array supplier.
    let executionHistoryProvider: (@Sendable (_ scope: String, _ limit: Int) -> String)?
    /// Read-only `host.metrics({ scope, sinceMs })` JSON object supplier.
    let metricsProvider: (@Sendable (_ scope: String, _ sinceMs: Int64?) -> String)?
    /// Read-only `host.events({ limit, kind, sinceMs })` JSON array supplier.
    let eventsProvider: (@Sendable (_ limit: Int, _ kind: String?, _ sinceMs: Int64?) -> String)?
    let deadline: Date

    init(
        kvStore: IOSPluginKVStore? = nil,
        httpFetch: (@Sendable (String, String) async -> String)? = nil,
        catalogJSON: String? = nil,
        pluginsProvider: (@Sendable () -> String)? = nil,
        executionHistoryProvider: (@Sendable (_ scope: String, _ limit: Int) -> String)? = nil,
        metricsProvider: (@Sendable (_ scope: String, _ sinceMs: Int64?) -> String)? = nil,
        eventsProvider: (@Sendable (_ limit: Int, _ kind: String?, _ sinceMs: Int64?) -> String)? = nil,
        deadline: Date = Date(timeIntervalSinceNow: 10)
    ) {
        self.kvStore = kvStore
        self.httpFetch = httpFetch
        self.catalogJSON = catalogJSON
        self.pluginsProvider = pluginsProvider
        self.executionHistoryProvider = executionHistoryProvider
        self.metricsProvider = metricsProvider
        self.eventsProvider = eventsProvider
        self.deadline = deadline
    }
}

/// P3-c: per-evaluation availability gate for the nested `tools` bridge.
/// The engine closes it the moment the caller abandons the evaluation
/// (timeout yield or run cancellation); every subsequent `tools.*` call in
/// the still-running script then fails with an honest "cell yielded" error
/// instead of dispatching to a host execution context that is no longer
/// valid for this run.
final class IOSJsNestedToolsGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true
    private var pending: Task<Void, Never>?

    func track(_ task: Task<Void, Never>) {
        let accepted = lock.withLock {
            if open { pending = task }
            return open
        }
        if !accepted { task.cancel() }
    }

    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return open
    }

    func close() {
        lock.lock()
        open = false
        let task = pending
        pending = nil
        lock.unlock()
        task?.cancel()
    }
}

/// P3-a: result of one `exec` sandbox evaluation.
///
/// - `success`: the last expression's value JSON-ified (`result`) plus the
///   captured console output (`logs`, each entry prefixed `[LOG]`/`[INFO]`/
///   `[WARN]`/`[ERROR]` to mirror Android `eval_javascript`'s `setConsole`).
/// - `failure`: the script threw / the host refused the script (never crashes).
/// - `timedOut`: the caller-side watchdog fired; the runaway script keeps
///   running on its own queue until it naturally finishes (see the engine's
///   abandon semantics below) and its context is never reused.
enum IOSJsSandboxResult: Sendable, Equatable {
    case success(result: String, logs: [String])
    case failure(message: String)
    case timedOut(timeoutMs: Int)
}

/// P3-a: JavaScriptCore sandbox engine for the `exec` tool (pure evaluation,
/// no tools bridge — that is P3-b).
///
/// Safety/threading contract (JSC contexts are NOT thread-safe):
/// - Every evaluation creates a fresh `JSVirtualMachine` + `JSContext` on a
///   dedicated serial `DispatchQueue`, evaluates there, and releases both on
///   that same queue. A context is never shared or reused.
/// - Each evaluation gets its OWN queue, so a runaway script only blocks its
///   own thread; subsequent evaluations keep working (the CPU burn of a
///   runaway continues until the script naturally ends — see timeout below).
/// - Only a minimal `console` is injected. `require`/`process`/`fetch`/fs are
///   never defined, so `typeof` reports `undefined` (verified by contract
///   tests). No network, no DOM, no module imports.
///
/// Timeout = ABANDON semantics. JavaScriptCore has no public terminate
/// API, so a script that runs past `timeout_ms` cannot be force-killed:
/// the caller-side watchdog fires, the caller receives `.timedOut` and the
/// evaluation's (eventual) result is discarded — the context is dropped and
/// never reused. The runaway JS keeps consuming CPU on its own background
/// thread until it finishes by itself. Accepted for v1 (P3-a); device-level
/// verification of JSC termination limits is tracked as a real-device risk
/// (AGENT_ORCHESTRATION_ADOPTION_PLAN P3.5).
final class IOSJsSandboxEngine: @unchecked Sendable {

    static let defaultTimeoutMs = 10000
    static let defaultMaxOutputChars = 10000

    /// `parallel()` limits: default/maximum host-side concurrency and the
    /// maximum number of calls in one batch.
    static let defaultParallelConcurrency = 4
    static let maxParallelConcurrency = 8
    static let maxParallelCalls = 500

    /// timeout_ms clamp (declaration contract: [1000, 30000], default 10000).
    static func clampTimeoutMs(_ value: Int) -> Int {
        min(max(value, 1000), 30000)
    }

    /// P3-c: evaluates `code`. The returned value is the FIRST outcome the
    /// caller sees (success / failure / timedOut / cancelled). `completion`,
    /// when provided, is invoked EXACTLY ONCE with the evaluation's FINAL
    /// result — including after a timeout yield or a mid-run cancellation,
    /// where the caller already got `.timedOut`/failure while the script kept
    /// running on its own queue (abandon semantics). `completion` never fires
    /// while the script is still running, so a cell can capture the eventual
    /// output even though the caller has moved on.
    ///
    /// `store`, when provided, installs the session-scoped `store`/`load` JS
    /// globals. Both are handed to the cell registry on every exec call (P3-c).
    func evaluate(
        code: String,
        timeoutMs: Int = IOSJsSandboxEngine.defaultTimeoutMs,
        maxOutputChars: Int = IOSJsSandboxEngine.defaultMaxOutputChars,
        tools: IOSJsSandboxTools? = nil,
        store: IOSJsSandboxStore? = nil,
        jev: IOSJsSandboxJev? = nil,
        pluginBridge: IOSJsSandboxPluginBridge? = nil,
        restrictedPluginMode: Bool = false,
        completion: (@Sendable (IOSJsSandboxResult) -> Void)? = nil
    ) async -> IOSJsSandboxResult {
        let safeTimeoutMs = max(timeoutMs, 1)
        let box = IOSJsEvalBox(completion: completion)
        // One gate per evaluation: the nested-tools bridge stays open while
        // the script runs in its first (non-abandoned) window, and closes on
        // the timeout/cancel abandon so post-yield `tools.*` calls fail
        // honestly instead of reaching a stale run's host execution.
        let gate = IOSJsNestedToolsGate()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                box.register(continuation)
                box.startWatchdog(timeoutMs: safeTimeoutMs) {
                    gate.close()
                }
                // Dedicated serial queue per evaluation: a runaway script only
                // poisons its own queue/thread; the next evaluation starts a
                // fresh queue (and fresh VM/context) and keeps working.
                let queue = DispatchQueue(
                    label: "app.amber.ios.jssandbox.\(UUID().uuidString)",
                    qos: .userInitiated
                )
                // A cancel that landed before the queue starts must not run the
                // script at all (the box dedups with the onCancel handler).
                if Task.isCancelled {
                    gate.close()
                    box.finish(.failure(message: "exec evaluation cancelled"), evaluationFinished: true)
                } else {
                    queue.async {
                        let result = Self.runEvaluation(
                            code: code,
                            maxOutputChars: maxOutputChars,
                            tools: tools,
                            store: store,
                            jev: jev,
                            pluginBridge: pluginBridge,
                            restrictedPluginMode: restrictedPluginMode,
                            gate: gate
                        )
                        box.finish(result, evaluationFinished: true)
                    }
                }
            }
        } onCancel: {
            // The calling run was cancelled (e.g. the user stopped generation):
            // abandon the evaluation the same way as a timeout — the caller gets
            // a prompt failure, the JS keeps running on its own queue, and the
            // nested bridge closes so its post-cancel `tools.*` calls fail
            // honestly. The completion listener still receives the final result.
            gate.close()
            box.finish(.failure(message: "exec evaluation cancelled"), evaluationFinished: false)
        }
    }

    /// Serializes a sandbox result into the tool-output payload JSON and
    /// applies `max_output_chars` truncation (plain prefix cut; default
    /// 10000). Never throws.
    static func toolPayload(_ result: IOSJsSandboxResult, maxOutputChars: Int) -> String {
        let object: [String: Any]
        switch result {
        case .success(let value, let logs):
            object = ["result": value, "logs": logs]
        case .failure(let message):
            object = ["error": message]
        case .timedOut(let ms):
            object = ["error": "exec timed out after \(ms) ms"]
        }
        let payload = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            .map { String(data: $0, encoding: .utf8) ?? "" }
            ?? #"{"error":"exec payload serialization failed"}"#
        let limit = max(maxOutputChars, 1)
        guard payload.count > limit else { return payload }
        return String(payload.prefix(limit))
    }

    // MARK: - Evaluation (runs on the evaluation's own serial queue)

    #if DEBUG
    /// Test hook invoked right after creating the per-evaluation `JSContext` and `JSVirtualMachine`
    /// so regression tests can verify both objects deallocate cleanly after `evaluate` returns.
    nonisolated(unsafe) static var onContextCreatedForTesting: ((JSContext, JSVirtualMachine) -> Void)?
    #endif

    /// Clearable host bridge holder so JS closures (including non-configurable `jev`) drop
    /// every native host reference immediately when `runEvaluation` exits.
    private final class EvaluationBridgeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _logs: IOSJsLogCollector?
        private var _tools: IOSJsSandboxTools?
        private var _store: IOSJsSandboxStore?
        private var _jev: IOSJsSandboxJev?
        private var _pluginBridge: IOSJsSandboxPluginBridge?
        private var _gate: IOSJsNestedToolsGate?

        init(
            logs: IOSJsLogCollector,
            tools: IOSJsSandboxTools?,
            store: IOSJsSandboxStore?,
            jev: IOSJsSandboxJev?,
            pluginBridge: IOSJsSandboxPluginBridge?,
            gate: IOSJsNestedToolsGate?
        ) {
            self._logs = logs
            self._tools = tools
            self._store = store
            self._jev = jev
            self._pluginBridge = pluginBridge
            self._gate = gate
        }

        var logs: IOSJsLogCollector? { lock.withLock { _logs } }
        var tools: IOSJsSandboxTools? { lock.withLock { _tools } }
        var store: IOSJsSandboxStore? { lock.withLock { _store } }
        var jev: IOSJsSandboxJev? { lock.withLock { _jev } }
        var pluginBridge: IOSJsSandboxPluginBridge? { lock.withLock { _pluginBridge } }
        var gate: IOSJsNestedToolsGate? { lock.withLock { _gate } }

        func clear() {
            lock.withLock {
                _logs = nil
                _tools = nil
                _store = nil
                _jev = nil
                _pluginBridge = nil
                _gate = nil
            }
        }
    }

    private static func runEvaluation(
        code: String,
        maxOutputChars: Int,
        tools: IOSJsSandboxTools? = nil,
        store: IOSJsSandboxStore? = nil,
        jev: IOSJsSandboxJev? = nil,
        pluginBridge: IOSJsSandboxPluginBridge? = nil,
        restrictedPluginMode: Bool = false,
        gate: IOSJsNestedToolsGate? = nil
    ) -> IOSJsSandboxResult {
        autoreleasepool {
            guard let virtualMachine = JSVirtualMachine(),
                  let context = JSContext(virtualMachine: virtualMachine) else {
                return .failure(message: "could not create JavaScriptCore context")
            }
            #if DEBUG
            onContextCreatedForTesting?(context, virtualMachine)
            #endif

            let logs = IOSJsLogCollector(maxCharacters: max(maxOutputChars, 1))
            let bridgeBox = EvaluationBridgeBox(
                logs: logs,
                tools: tools,
                store: store,
                jev: jev,
                pluginBridge: pluginBridge,
                gate: gate
            )
            defer { bridgeBox.clear() }

            // Native sink for the JS console shim: `__amberConsoleSink(level, text)`.
            // Runs synchronously on this queue while evaluateScript executes.
            let sink: @convention(block) (JSValue, JSValue) -> Void = { levelValue, textValue in
                let level = levelValue.toString() ?? "LOG"
                let text = textValue.toString() ?? ""
                bridgeBox.logs?.append("[\(level)] \(text)")
            }
            context.setObject(sink, forKeyedSubscript: "__amberConsoleSink" as NSString)

            // Install a minimal console (log/info/warn/error) as a JS shim so
            // multi-argument calls join like Android's QuickJS console. The sink is
            // captured into the shim's closure before the global is removed. The
            // pristine JSON.stringify is captured too — user code that overwrites
            // the global later must not tamper with console formatting or the
            // result serialization below.
            context.evaluateScript("""
            (function () {
              const sink = globalThis.__amberConsoleSink;
              const stringify = JSON.stringify;
              const join = (args) => Array.from(args)
                .map((a) => (a !== null && typeof a === 'object') ? stringify(a) : String(a))
                .join(' ');
              const make = (level) => function () { sink(level, join(arguments)); };
              globalThis.console = { log: make('LOG'), info: make('INFO'), warn: make('WARN'), error: make('ERROR') };
            })();
            delete globalThis.__amberConsoleSink;
            """)

            if let tools {
                installNestedTools(tools, bridgeBox: bridgeBox, into: context)
                if !restrictedPluginMode {
                    installParallel(bridgeBox: bridgeBox, into: context)
                }
            }

            if jev != nil {
                installJev(bridgeBox: bridgeBox, into: context)
            }

            if store != nil {
                installStoreGlobals(bridgeBox: bridgeBox, into: context)
            }

            if let pluginBridge {
                installPluginBridge(pluginBridge, bridgeBox: bridgeBox, into: context)
            }

            if restrictedPluginMode {
                context.evaluateScript("globalThis.eval = undefined; globalThis.Function = undefined;")
            }

            // A shim failure must not be mistaken for the user script's exception.
            context.exception = nil

            let pristineStringify = context.globalObject
                .objectForKeyedSubscript("JSON")?
                .objectForKeyedSubscript("stringify")
            let value = context.evaluateScript(code)
            if let exception = context.exception {
                return .failure(message: exception.toString() ?? "unknown script error")
            }
            return .success(result: Self.jsonify(value, stringify: pristineStringify), logs: logs.snapshot())
        }
    }

    /// P3-b: installs the `tools` global for one evaluation.
    ///
    /// Deadlock argument for the synchronous bridge (each queue is a thread):
    /// - The native block `__amberNestedToolCall` runs inline on THIS
    ///   evaluation's serial queue while evaluateScript executes.
    /// - The block hands the host execution to the MainActor
    ///   (`Task { @MainActor in ... }`) and blocks this JS thread on a
    ///   semaphore until the host finishes.
    /// - The MainActor never blocks on the JS queue: the caller of
    ///   `evaluate` is suspended at an await while the evaluation runs, and
    ///   the evaluation's own continuation is resumed from this queue AFTER
    ///   the script (and every nested call) finished. So the host call always
    ///   gets to run, and the semaphore always gets signaled.
    /// - Timeout/cancel keep the P3-a abandon semantics: the caller receives
    ///   `.timedOut`/failure while the JS thread stays blocked in the nested
    ///   call until the host call completes (nested tool time counts into the
    ///   cell's total timeout, since the watchdog covers the whole
    ///   evaluation). The context is dropped and never reused.
    private static func installNestedTools(
        _ tools: IOSJsSandboxTools,
        bridgeBox: EvaluationBridgeBox,
        into context: JSContext
    ) {
        context.setObject(
            tools.availableToolNames as NSArray,
            forKeyedSubscript: "__amberToolsWhitelist" as NSString
        )
        context.setObject(
            tools.toolDescriptions as NSDictionary,
            forKeyedSubscript: "__amberToolDescriptions" as NSString
        )
        context.setObject(
            tools.toolSchemas as NSDictionary,
            forKeyedSubscript: "__amberToolSchemas" as NSString
        )
        let nestedCall: @convention(block) (JSValue, JSValue) -> JSValue? = { nameValue, argsJSONValue in
            guard let currentContext = JSContext.current() else { return nil }
            let name = nameValue.toString() ?? ""
            let argumentsJSON = argsJSONValue.toString() ?? "{}"
            guard let tools = bridgeBox.tools, bridgeBox.gate?.isOpen ?? true else {
                currentContext.exception = currentContext.objectForKeyedSubscript("Error")
                    .call(withArguments: ["tool not available in exec: nested tools unavailable after the exec call yielded or was abandoned"])
                return JSValue(undefinedIn: currentContext)
            }
            guard tools.callableNames.contains(name) else {
                currentContext.exception = currentContext.objectForKeyedSubscript("Error")
                    .call(withArguments: ["tool not available in exec: \(name)"])
                return JSValue(undefinedIn: currentContext)
            }
            let semaphore = DispatchSemaphore(value: 0)
            let resultBox = IOSJsNestedToolResultBox()
            let gate = bridgeBox.gate
            let task = Task { @MainActor in
                guard gate?.isOpen != false && !Task.isCancelled else { semaphore.signal(); return }
                let output = await tools.hostCall(name, argumentsJSON)
                resultBox.store(output)
                semaphore.signal()
            }
            gate?.track(task)
            let output = resultBox.waitForValue(semaphore: semaphore)
            if let output {
                return JSValue(object: output, in: currentContext)
            }
            currentContext.exception = currentContext.objectForKeyedSubscript("Error")
                .call(withArguments: ["tool not available in exec: \(name)"])
            return JSValue(undefinedIn: currentContext)
        }
        context.setObject(nestedCall, forKeyedSubscript: "__amberNestedToolCall" as NSString)

        context.evaluateScript("""
        (function () {
          const whitelist = globalThis.__amberToolsWhitelist;
          const stringify = JSON.stringify;
          const callNative = globalThis.__amberNestedToolCall;
          const toolsObj = {};
          for (let i = 0; i < whitelist.length; i++) {
            const name = whitelist[i];
            toolsObj[name] = function (args) {
              const argJSON = stringify(args === undefined ? null : args);
              const raw = callNative(name, argJSON);
              try { return JSON.parse(raw); } catch (e) { return raw; }
            };
          }
          globalThis.tools = toolsObj;
          globalThis.amber = Object.freeze({ call(name, args = {}) {
            const raw = callNative(String(name), stringify(args));
            try { return JSON.parse(raw); } catch (_) { return raw; }
          } });
          // P3-d: ALL_TOOLS discovery metadata, derived from the SAME whitelist
          // array as `tools` (callability and discoverability can never
          // disagree), with each tool's round declaration description. Frozen
          // (array + entries) and made non-writable/non-configurable so a
          // script cannot tamper with its own view and mislead itself or a
          // later cell about what is callable.
          const descriptions = globalThis.__amberToolDescriptions || {};
          // Input JSON Schema per tool (deep-frozen like the entry itself);
          // null when the host has no parseable schema for that tool.
          const schemas = globalThis.__amberToolSchemas || {};
          const parse = JSON.parse;
          const deepFreeze = (value) => {
            if (value !== null && typeof value === 'object') {
              Object.keys(value).forEach((key) => deepFreeze(value[key]));
              Object.freeze(value);
            }
            return value;
          };
          const schemaOf = (name) => {
            const raw = schemas[name];
            if (typeof raw !== 'string') { return null; }
            try { return deepFreeze(parse(raw)); } catch (e) { return null; }
          };
          const entries = [];
          for (let i = 0; i < whitelist.length; i++) {
            entries.push(Object.freeze({
              name: whitelist[i],
              description: descriptions[whitelist[i]] || '',
              parameters: schemaOf(whitelist[i])
            }));
          }
          Object.defineProperty(globalThis, 'ALL_TOOLS', {
            value: Object.freeze(entries),
            writable: false,
            configurable: false,
            enumerable: true
          });
        })();
        delete globalThis.__amberNestedToolCall;
        delete globalThis.__amberToolsWhitelist;
        delete globalThis.__amberToolDescriptions;
        delete globalThis.__amberToolSchemas;
        """)
    }

    /// Installs `parallel(calls, {concurrency})`: one SYNCHRONOUS JS call that
    /// runs several whitelisted nested tool calls concurrently on the host
    /// (bounded, default 4, max 8) and returns their outputs in call order.
    /// A failed/unavailable call yields `{error}` in its slot instead of
    /// failing the whole batch. Same deadlock argument as `tools.*`: the JS
    /// thread blocks on a semaphore while the batch runs on the MainActor.
    /// Approval-requiring tools are still resolved one card at a time by the
    /// host's nested runner.
    private static func installParallel(
        bridgeBox: EvaluationBridgeBox,
        into context: JSContext
    ) {
        let parallelCall: @convention(block) (JSValue, JSValue) -> JSValue? = { callsValue, concurrencyValue in
            guard let currentContext = JSContext.current() else { return nil }
            let gate = bridgeBox.gate
            guard let tools = bridgeBox.tools, gate?.isOpen ?? true else {
                currentContext.exception = currentContext.objectForKeyedSubscript("Error")
                    .call(withArguments: ["tool not available in exec: nested tools unavailable after the exec call yielded or was abandoned"])
                return JSValue(undefinedIn: currentContext)
            }
            let callsJSON = callsValue.toString() ?? "[]"
            guard let data = callsJSON.data(using: .utf8),
                  let rawCalls = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
                currentContext.exception = currentContext.objectForKeyedSubscript("Error")
                    .call(withArguments: ["parallel: calls must be an array of {tool, args}"])
                return JSValue(undefinedIn: currentContext)
            }
            let calls: [(name: String, arguments: String)] = rawCalls.map {
                (($0["tool"] as? String) ?? "", ($0["args"] as? String) ?? "null")
            }
            let raw = concurrencyValue.isNumber ? concurrencyValue.toDouble() : .nan
            let concurrency = raw.isNaN
                ? defaultParallelConcurrency
                : Int(min(max(raw, 1), Double(maxParallelConcurrency)))
            let whitelist = Set(tools.availableToolNames)
            let semaphore = DispatchSemaphore(value: 0)
            let resultBox = IOSJsNestedToolResultBox()
            let batch = Task { @MainActor in
                let entries = await runBounded(count: calls.count, concurrency: concurrency) { index -> IOSJsBatchEntry in
                    let call = calls[index]
                    guard whitelist.contains(call.name) else {
                        return .error("tool not available in exec: \(call.name)")
                    }
                    guard gate?.isOpen ?? true else {
                        return .error("tool not available in exec: nested tools unavailable after the exec call yielded or was abandoned")
                    }
                    guard let output = await tools.hostCall(call.name, call.arguments) else {
                        return .error("tool not available in exec: \(call.name)")
                    }
                    return .ok(output)
                }
                let payload = (try? JSONSerialization.data(withJSONObject: entries.map(\.jsonObject)))
                    .flatMap { String(data: $0, encoding: .utf8) }
                resultBox.store(payload ?? "[]")
                semaphore.signal()
            }
            gate?.track(batch)
            let output = resultBox.waitForValue(semaphore: semaphore) ?? "[]"
            return JSValue(object: output, in: currentContext)
        }
        context.setObject(parallelCall, forKeyedSubscript: "__amberParallelCall" as NSString)

        context.evaluateScript("""
        (function () {
          const stringify = JSON.stringify;
          const parse = JSON.parse;
          const isArray = Array.isArray;
          const callNative = globalThis.__amberParallelCall;
          const maxCalls = \(maxParallelCalls);
          globalThis.parallel = function (calls, options) {
            if (!isArray(calls)) { throw new Error('parallel: calls must be an array of {tool, args}'); }
            if (calls.length > maxCalls) { throw new Error('parallel: at most ' + maxCalls + ' calls per batch'); }
            const wire = calls.map(function (call) {
              if (call === null || typeof call !== 'object' || typeof call.tool !== 'string') {
                throw new Error('parallel: each call must be {tool: string, args: object}');
              }
              return { tool: call.tool, args: stringify(call.args === undefined ? null : call.args) };
            });
            const concurrency = options && typeof options.concurrency === 'number' ? options.concurrency : undefined;
            const entries = parse(callNative(stringify(wire), concurrency));
            return entries.map(function (entry) {
              if (!entry.ok) { return { error: entry.error }; }
              try { return parse(entry.output); } catch (e) { return entry.output; }
            });
          };
        })();
        delete globalThis.__amberParallelCall;
        """)
    }

    /// Installs the `jev` global: `jev.askAll([{state, questions}])` returns
    /// one result per request (`{answers, model}` or `{error}`);
    /// `jev.ask(request)` returns a single result and throws on error. The
    /// host batches all requests through the Jev coordinator (chunking,
    /// slots, budgets, metrics). Blocked after the evaluation was abandoned so
    /// a yielded script cannot keep spending Jev budget.
    private static func installJev(
        bridgeBox: EvaluationBridgeBox,
        into context: JSContext
    ) {
        let jevCall: @convention(block) (JSValue) -> JSValue? = { requestsValue in
            guard let currentContext = JSContext.current() else { return nil }
            guard let jev = bridgeBox.jev, bridgeBox.gate?.isOpen ?? true else {
                currentContext.exception = currentContext.objectForKeyedSubscript("Error")
                    .call(withArguments: ["jev unavailable after the exec call yielded or was abandoned"])
                return JSValue(undefinedIn: currentContext)
            }
            let requestsJSON = requestsValue.toString() ?? "[]"
            let semaphore = DispatchSemaphore(value: 0)
            let resultBox = IOSJsNestedToolResultBox()
            Task {
                resultBox.store(await jev.askBatch(requestsJSON))
                semaphore.signal()
            }
            let output = resultBox.waitForValue(semaphore: semaphore) ?? "[]"
            return JSValue(object: output, in: currentContext)
        }
        context.setObject(jevCall, forKeyedSubscript: "__amberJevCall" as NSString)

        context.evaluateScript("""
        (function () {
          const stringify = JSON.stringify;
          const parse = JSON.parse;
          const isArray = Array.isArray;
          const callNative = globalThis.__amberJevCall;
          const askAll = function (requests) {
            if (!isArray(requests)) { throw new Error('jev.askAll: requests must be an array'); }
            const results = parse(callNative(stringify(requests)));
            if (!isArray(results)) {
              throw new Error('jev: ' + ((results && results.error) || 'invalid host response'));
            }
            return results;
          };
          const ask = function (request) {
            const result = askAll([request])[0];
            if (!result || result.error) { throw new Error('jev.ask: ' + ((result && result.error) || 'no result')); }
            return result;
          };
          Object.defineProperty(globalThis, 'jev', {
            value: Object.freeze({ ask: ask, askAll: askAll }),
            writable: false,
            configurable: false,
            enumerable: true
          });
        })();
        delete globalThis.__amberJevCall;
        """)
    }

    /// Runs `count` async jobs with at most `concurrency` in flight and
    /// returns their results in index order.
    static func runBounded<T: Sendable>(
        count: Int,
        concurrency: Int,
        _ body: @escaping @Sendable (Int) async -> T
    ) async -> [T] {
        guard count > 0 else { return [] }
        var results = [T?](repeating: nil, count: count)
        await withTaskGroup(of: (Int, T).self) { group in
            var next = 0
            let initial = min(max(concurrency, 1), count)
            while next < initial {
                let index = next
                group.addTask { (index, await body(index)) }
                next += 1
            }
            for await (index, value) in group {
                results[index] = value
                if next < count {
                    let queued = next
                    group.addTask { (queued, await body(queued)) }
                    next += 1
                }
            }
        }
        return results.compactMap { $0 }
    }

    /// P3-c: installs the session-scoped `store(key, value)` / `load(key)`
    /// globals. Values are JSON-serializable; the shim serializes with the
    /// pristine JSON.stringify and hands the JSON text to the native sync
    /// bridge (same semaphore pattern as the nested-tools bridge; the registry
    /// actor never blocks on the JS queue, so there is no deadlock). `load` of
    /// a missing key returns `undefined`; a non-JSON-serializable value or a
    /// capacity overflow surfaces as a thrown JS Error.
    private static func installStoreGlobals(
        bridgeBox: EvaluationBridgeBox,
        into context: JSContext
    ) {
        let storeCall: @convention(block) (JSValue, JSValue) -> JSValue? = { keyValue, jsonValue in
            guard let currentContext = JSContext.current() else { return nil }
            guard let store = bridgeBox.store else {
                return JSValue(object: "store unavailable", in: currentContext)
            }
            let key = keyValue.toString() ?? ""
            let json = jsonValue.toString() ?? ""
            let semaphore = DispatchSemaphore(value: 0)
            let resultBox = IOSJsNestedToolResultBox()
            Task {
                let error = await store.store(key, json)
                resultBox.store(error)
                semaphore.signal()
            }
            let error = resultBox.waitForValue(semaphore: semaphore)
            if let error {
                return JSValue(object: error, in: currentContext)
            }
            return JSValue(nullIn: currentContext)
        }
        let loadCall: @convention(block) (JSValue) -> JSValue? = { keyValue in
            guard let currentContext = JSContext.current() else { return nil }
            guard let store = bridgeBox.store else {
                return JSValue(undefinedIn: currentContext)
            }
            let key = keyValue.toString() ?? ""
            let semaphore = DispatchSemaphore(value: 0)
            let resultBox = IOSJsNestedToolResultBox()
            Task {
                let value = await store.load(key)
                resultBox.store(value)
                semaphore.signal()
            }
            let value = resultBox.waitForValue(semaphore: semaphore)
            if let value {
                return JSValue(object: value, in: currentContext)
            }
            return JSValue(undefinedIn: currentContext)
        }
        context.setObject(storeCall, forKeyedSubscript: "__amberStoreCall" as NSString)
        context.setObject(loadCall, forKeyedSubscript: "__amberLoadCall" as NSString)

        context.evaluateScript("""
        (function () {
          const stringify = JSON.stringify;
          const callStore = globalThis.__amberStoreCall;
          const callLoad = globalThis.__amberLoadCall;
          globalThis.store = function (key, value) {
            if (typeof key !== 'string') { throw new Error('store: key must be a string'); }
            const json = stringify(value);
            if (typeof json !== 'string') { throw new Error('store: value must be JSON-serializable'); }
            const error = callStore(key, json);
            if (error) { throw new Error('store: ' + error); }
          };
          globalThis.load = function (key) {
            const raw = callLoad(key);
            if (raw === undefined || raw === null) { return undefined; }
            try { return JSON.parse(raw); } catch (e) { return undefined; }
          };
        })();
        delete globalThis.__amberStoreCall;
        delete globalThis.__amberLoadCall;
        """)
    }

    private static func sinceMilliseconds(_ value: JSValue) -> Int64? {
        guard value.isNumber else { return nil }
        let ms = value.toDouble()
        guard ms.isFinite else { return nil }
        return Int64(exactly: ms.rounded(.towardZero)) ?? (ms < 0 ? .min : .max)
    }

    private static func installPluginBridge(
        _ bridge: IOSJsSandboxPluginBridge,
        bridgeBox: EvaluationBridgeBox,
        into context: JSContext
    ) {
        if bridge.kvStore != nil {
            let getCall: @convention(block) (JSValue) -> JSValue? = { keyValue in
                guard let currentContext = JSContext.current() else { return nil }
                guard let kv = bridgeBox.pluginBridge?.kvStore else {
                    return JSValue(nullIn: currentContext)
                }
                let key = keyValue.toString() ?? ""
                if let raw = kv.get(key: key) {
                    return JSValue(object: raw, in: currentContext)
                }
                return JSValue(nullIn: currentContext)
            }
            let setCall: @convention(block) (JSValue, JSValue) -> JSValue? = { keyValue, jsonValue in
                guard let currentContext = JSContext.current() else { return nil }
                guard bridgeBox.gate?.isOpen == true, let kv = bridgeBox.pluginBridge?.kvStore else {
                    return JSValue(object: "storage unavailable", in: currentContext)
                }
                let key = keyValue.toString() ?? ""
                let valueJSON = jsonValue.toString() ?? ""
                if let error = kv.set(key: key, valueJSON: valueJSON) {
                    return JSValue(object: error, in: currentContext)
                }
                return JSValue(nullIn: currentContext)
            }
            let deleteCall: @convention(block) (JSValue) -> JSValue? = { keyValue in
                guard let currentContext = JSContext.current() else { return nil }
                guard bridgeBox.gate?.isOpen == true, let kv = bridgeBox.pluginBridge?.kvStore else {
                    return JSValue(bool: false, in: currentContext)
                }
                return JSValue(bool: kv.delete(key: keyValue.toString() ?? ""), in: currentContext)
            }
            let keysCall: @convention(block) () -> JSValue? = {
                guard let currentContext = JSContext.current() else { return nil }
                let keys = bridgeBox.pluginBridge?.kvStore?.keys() ?? []
                return JSValue(object: keys as NSArray, in: currentContext)
            }
            context.setObject(getCall, forKeyedSubscript: "__amberKVGet" as NSString)
            context.setObject(setCall, forKeyedSubscript: "__amberKVSet" as NSString)
            context.setObject(deleteCall, forKeyedSubscript: "__amberKVDelete" as NSString)
            context.setObject(keysCall, forKeyedSubscript: "__amberKVKeys" as NSString)
            context.evaluateScript("""
            (function () {
              const stringify = JSON.stringify;
              const parse = JSON.parse;
              const nativeGet = globalThis.__amberKVGet;
              const nativeSet = globalThis.__amberKVSet;
              const nativeDelete = globalThis.__amberKVDelete;
              const nativeKeys = globalThis.__amberKVKeys;
              Object.defineProperty(globalThis, 'storage', {
                value: Object.freeze({
                  get: function (key) {
                    if (typeof key !== 'string' || !key) { return null; }
                    const raw = nativeGet(key);
                    if (raw === null || raw === undefined) { return null; }
                    try { return parse(raw); } catch (e) { return null; }
                  },
                  set: function (key, value) {
                    if (typeof key !== 'string' || !key) { throw new Error('storage.set: key must be a non-empty string'); }
                    const json = stringify(value);
                    if (typeof json !== 'string') { throw new Error('storage.set: value must be JSON-serializable'); }
                    const err = nativeSet(key, json);
                    if (err) { throw new Error('storage.set: ' + err); }
                  },
                  delete: function (key) {
                    if (typeof key !== 'string' || !key) { return false; }
                    return Boolean(nativeDelete(key));
                  },
                  keys: function () {
                    return Array.from(nativeKeys() || []);
                  }
                }),
                writable: false,
                configurable: false,
                enumerable: true
              });
            })();
            delete globalThis.__amberKVGet;
            delete globalThis.__amberKVSet;
            delete globalThis.__amberKVDelete;
            delete globalThis.__amberKVKeys;
            """)
        }

        if bridge.httpFetch != nil {
            let fetchCall: @convention(block) (JSValue, JSValue) -> JSValue? = { urlValue, optionsValue in
                guard let currentContext = JSContext.current() else { return nil }
                guard let plugin = bridgeBox.pluginBridge, let httpFetch = plugin.httpFetch, bridgeBox.gate?.isOpen == true else {
                    return JSValue(object: #"{"__error":"http.fetch unavailable after script yielded or was cancelled"}"#, in: currentContext)
                }
                let url = urlValue.toString() ?? ""
                let optionsJSON = optionsValue.toString() ?? "{}"
                let semaphore = DispatchSemaphore(value: 0)
                let resultBox = IOSJsNestedToolResultBox()
                let request = Task {
                    let responseJSON = await httpFetch(url, optionsJSON)
                    resultBox.store(responseJSON)
                    semaphore.signal()
                }
                let timeout = DispatchTime.now() + max(0, plugin.deadline.timeIntervalSinceNow)
                guard let output = resultBox.waitForValue(semaphore: semaphore, timeout: timeout) else {
                    request.cancel()
                    return JSValue(object: #"{"__error":"http.fetch timed out"}"#, in: currentContext)
                }
                return JSValue(object: output, in: currentContext)
            }
            context.setObject(fetchCall, forKeyedSubscript: "__amberPluginHTTPFetch" as NSString)
            context.evaluateScript("""
            (function () {
              const stringify = JSON.stringify;
              const parse = JSON.parse;
              const nativeFetch = globalThis.__amberPluginHTTPFetch;
              Object.defineProperty(globalThis, 'http', {
                value: Object.freeze({
                  fetch: function (url, options) {
                    if (typeof url !== 'string' || !url.trim()) {
                      throw new Error('http.fetch: url must be a non-empty string');
                    }
                    const optsJSON = stringify(options && typeof options === 'object' ? options : {});
                    const raw = nativeFetch(url, optsJSON);
                    const parsed = parse(raw);
                    if (parsed && typeof parsed.__error === 'string') {
                      throw new Error(parsed.__error);
                    }
                    return parsed;
                  }
                }),
                writable: false,
                configurable: false,
                enumerable: true
              });
            })();
            delete globalThis.__amberPluginHTTPFetch;
            """)
        }

        if bridge.history != nil {
            let query: @convention(block) (JSValue, JSValue) -> JSValue? = { operation, args in
                guard let current = JSContext.current(), bridgeBox.gate?.isOpen == true,
                      let plugin = bridgeBox.pluginBridge, let history = plugin.history else { return nil }
                let name = operation.toString() ?? ""
                let input = args.toString() ?? "{}"
                let semaphore = DispatchSemaphore(value: 0)
                let result = IOSJsNestedToolResultBox()
                let request = Task { @MainActor in
                    result.store(await history.call(name, arguments: input))
                    semaphore.signal()
                }
                let deadline = DispatchTime.now() + max(0, plugin.deadline.timeIntervalSinceNow)
                guard let value = result.waitForValue(semaphore: semaphore, timeout: deadline) else {
                    request.cancel()
                    return nil
                }
                return JSValue(object: value, in: current)
            }
            context.setObject(query, forKeyedSubscript: "__amberPluginHistory" as NSString)
        }
        let hasHostBridge = bridge.history != nil || bridge.catalogJSON != nil || bridge.eventContextJSON != nil
            || bridge.pluginsProvider != nil
            || bridge.executionHistoryProvider != nil
            || bridge.metricsProvider != nil
            || bridge.eventsProvider != nil

        if hasHostBridge {
            context.setObject((bridge.eventContextJSON ?? "null") as NSString, forKeyedSubscript: "__amberEventJSON" as NSString)
            context.setObject((bridge.catalogJSON ?? "[]") as NSString, forKeyedSubscript: "__amberHostCatalogJSON" as NSString)

            let pluginsCall: @convention(block) () -> JSValue? = {
                guard let currentContext = JSContext.current(), bridgeBox.gate?.isOpen == true else { return nil }
                let raw = bridgeBox.pluginBridge?.pluginsProvider?() ?? "[]"
                return JSValue(object: raw, in: currentContext)
            }
            let historyCall: @convention(block) (JSValue, JSValue) -> JSValue? = { scopeValue, limitValue in
                guard let currentContext = JSContext.current(), bridgeBox.gate?.isOpen == true else { return nil }
                let scope = (!scopeValue.isNull && !scopeValue.isUndefined && scopeValue.isString)
                    ? (scopeValue.toString() ?? "current_task")
                    : "current_task"
                let limit = (!limitValue.isNull && !limitValue.isUndefined && limitValue.isNumber)
                    ? Int(limitValue.toInt32())
                    : 100
                let raw = bridgeBox.pluginBridge?.executionHistoryProvider?(scope, limit) ?? "[]"
                return JSValue(object: raw, in: currentContext)
            }
            let metricsCall: @convention(block) (JSValue, JSValue) -> JSValue? = { scopeValue, sinceValue in
                guard let currentContext = JSContext.current(), bridgeBox.gate?.isOpen == true else { return nil }
                let scope = (!scopeValue.isNull && !scopeValue.isUndefined && scopeValue.isString)
                    ? (scopeValue.toString() ?? "recent")
                    : "recent"
                let sinceMs = sinceMilliseconds(sinceValue)
                let raw = bridgeBox.pluginBridge?.metricsProvider?(scope, sinceMs) ?? "{}"
                return JSValue(object: raw, in: currentContext)
            }
            let eventsCall: @convention(block) (JSValue, JSValue, JSValue) -> JSValue? = { limitValue, kindValue, sinceValue in
                guard let currentContext = JSContext.current(), bridgeBox.gate?.isOpen == true else { return nil }
                let limit = (!limitValue.isNull && !limitValue.isUndefined && limitValue.isNumber)
                    ? Int(limitValue.toInt32())
                    : 50
                let kind: String? = (!kindValue.isNull && !kindValue.isUndefined && kindValue.isString)
                    ? kindValue.toString()
                    : nil
                let sinceMs = sinceMilliseconds(sinceValue)
                let raw = bridgeBox.pluginBridge?.eventsProvider?(limit, kind, sinceMs) ?? "[]"
                return JSValue(object: raw, in: currentContext)
            }

            context.setObject(pluginsCall, forKeyedSubscript: "__amberHostPlugins" as NSString)
            context.setObject(historyCall, forKeyedSubscript: "__amberHostExecutionHistory" as NSString)
            context.setObject(metricsCall, forKeyedSubscript: "__amberHostMetrics" as NSString)
            context.setObject(eventsCall, forKeyedSubscript: "__amberHostEvents" as NSString)

            context.evaluateScript("""
            (function () {
              const rawCatalog = globalThis.__amberHostCatalogJSON;
              const nativePlugins = globalThis.__amberHostPlugins;
              const nativeHistory = globalThis.__amberHostExecutionHistory;
              const nativeMetrics = globalThis.__amberHostMetrics;
              const nativeEvents = globalThis.__amberHostEvents;
              const parse = JSON.parse;
              const freeze = Object.freeze;
              const keys = Object.keys;
              const isFiniteNum = Number.isFinite;
              const trunc = Math.trunc;
              const min = Math.min, max = Math.max;
              const boundedLimit = (value, fallback, upper) =>
                isFiniteNum(value) ? min(upper, max(1, trunc(value))) : fallback;
              const deepFreeze = (value) => {
                if (value !== null && typeof value === 'object') {
                  const names = keys(value);
                  for (let i = 0; i < names.length; ++i) deepFreeze(value[names[i]]);
                  freeze(value);
                }
                return value;
              };
              const catalogSnapshot = deepFreeze(parse(rawCatalog));
              const event = deepFreeze(parse(globalThis.__amberEventJSON));
              delete globalThis.__amberEventJSON;
              const historyCall = globalThis.__amberPluginHistory;
              delete globalThis.__amberPluginHistory;
              const stringify = JSON.stringify;
              const read = name => options => deepFreeze(parse(historyCall(name, stringify(options ?? {}))));
              let pluginSnapshot;
              Object.defineProperty(globalThis, 'host', {
                value: freeze({
                  ...(historyCall ? {history: freeze({
                    list_days: read('list_days'), read_range: read('read_range'), delta: read('delta'), search: read('search')
                  })} : {}),
                  eventContext: function () { return event; },
                  catalog: function () { return catalogSnapshot; },
                  plugins: function () { return pluginSnapshot ??= deepFreeze(parse(nativePlugins())); },
                  executionHistory: function (options) {
                    const opts = (options && typeof options === 'object') ? options : {};
                    const scope = (typeof opts.scope === 'string' && opts.scope) ? opts.scope : 'current_task';
                    const limit = boundedLimit(opts.limit, 100, 200);
                    return deepFreeze(parse(nativeHistory(scope, limit)));
                  },
                  metrics: function (options) {
                    const opts = (options && typeof options === 'object') ? options : {};
                    const scope = (typeof opts.scope === 'string' && opts.scope) ? opts.scope : 'recent';
                    const sinceMs = (typeof opts.sinceMs === 'number' && isFiniteNum(opts.sinceMs)) ? trunc(opts.sinceMs) : null;
                    return deepFreeze(parse(nativeMetrics(scope, sinceMs)));
                  },
                  events: function (options) {
                    const opts = (options && typeof options === 'object') ? options : {};
                    const limit = boundedLimit(opts.limit, 50, 150);
                    const kind = (typeof opts.kind === 'string' && opts.kind) ? opts.kind : null;
                    const sinceMs = (typeof opts.sinceMs === 'number' && isFiniteNum(opts.sinceMs)) ? trunc(opts.sinceMs) : null;
                    return deepFreeze(parse(nativeEvents(limit, kind, sinceMs)));
                  }
                }),
                writable: false,
                configurable: false,
                enumerable: true
              });
            })();
            delete globalThis.__amberHostCatalogJSON;
            delete globalThis.__amberHostPlugins;
            delete globalThis.__amberHostExecutionHistory;
            delete globalThis.__amberHostMetrics;
            delete globalThis.__amberHostEvents;
            """)
        }
    }

    private static func jsonify(_ value: JSValue?, stringify: JSValue?) -> String {
        // Mirror Android's null mapping: undefined/null become JSON `null`.
        guard let value else { return "null" }
        if value.isUndefined || value.isNull { return "null" }
        guard let stringify, !stringify.isUndefined, !stringify.isNull,
              let stringified = stringify.call(withArguments: [value]) else {
            return "null"
        }
        if stringified.isUndefined || stringified.isNull { return "null" }
        return stringified.toString() ?? "null"
    }
}

/// Console capture buffer for one evaluation. The JS sink block may only be
/// invoked on the evaluation's own queue, but strict concurrency requires the
/// captured value to be Sendable — the lock makes it safe regardless.
private final class IOSJsLogCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let maxCharacters: Int
    private let maxEntries: Int
    private var entries: [String] = []
    private var characterCount = 0

    init(maxCharacters: Int, maxEntries: Int = 256) {
        self.maxCharacters = max(maxCharacters, 1)
        self.maxEntries = max(maxEntries, 1)
    }

    func append(_ entry: String) {
        lock.lock()
        defer { lock.unlock() }
        guard entries.count < maxEntries, characterCount < maxCharacters else { return }
        let remaining = maxCharacters - characterCount
        let bounded = String(entry.prefix(remaining))
        entries.append(bounded)
        characterCount += bounded.count
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

/// P3-b: thread-safe result box for one synchronous nested-tool call. The JS
/// thread waits on the semaphore while the host executes on the MainActor;
/// `store` happens-before `signal`, and `waitForValue` reads under the same
/// lock, so the value is always observed fully written.
private final class IOSJsNestedToolResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    func store(_ value: String?) {
        lock.lock()
        self.value = value
        lock.unlock()
    }

    /// Blocks the calling (JS) thread until `store` has been called.
    func waitForValue(semaphore: DispatchSemaphore, timeout: DispatchTime = .distantFuture) -> String? {
        guard semaphore.wait(timeout: timeout) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// One `parallel()` slot result crossing from the host back to the JS thread.
enum IOSJsBatchEntry: Sendable, Equatable {
    case ok(String)
    case error(String)

    var jsonObject: [String: Any] {
        switch self {
        case .ok(let output): ["ok": true, "output": output]
        case .error(let message): ["ok": false, "error": message]
        }
    }
}

/// Thread-safe box that mediates between the evaluation completion, the
/// caller-side watchdog and task cancellation — exactly one outcome is ever
/// delivered to the caller, and (P3-c) exactly one final-result delivery goes
/// to the completion listener.
private final class IOSJsEvalBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<IOSJsSandboxResult, Never>?
    private var delivered: IOSJsSandboxResult?
    private var completed = false
    private var completion: (@Sendable (IOSJsSandboxResult) -> Void)?
    private var completionDelivered = false
    private var watchdogTask: Task<Void, Never>?

    init(completion: (@Sendable (IOSJsSandboxResult) -> Void)?) {
        self.completion = completion
    }

    func register(_ continuation: CheckedContinuation<IOSJsSandboxResult, Never>) {
        lock.lock()
        if let delivered {
            lock.unlock()
            continuation.resume(returning: delivered)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func startWatchdog(timeoutMs: Int, onAbandon: @escaping @Sendable () -> Void) {
        let task = Task.detached { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutMs) * 1_000_000)
            onAbandon()
            self?.finish(.timedOut(timeoutMs: timeoutMs), evaluationFinished: false)
        }
        lock.lock()
        if completed {
            lock.unlock()
            task.cancel()
        } else {
            watchdogTask = task
            lock.unlock()
        }
    }

    /// Delivers `result` to the caller (first call wins; later calls are
    /// deduplicated — the timeout/cancel paths race with the natural end).
    /// `evaluationFinished: true` additionally fires the completion listener
    /// exactly once, even when the caller already received an early
    /// `.timedOut`/cancel outcome (the script kept running on its own queue).
    func finish(_ result: IOSJsSandboxResult, evaluationFinished: Bool) {
        var resume: CheckedContinuation<IOSJsSandboxResult, Never>?
        var cancelWatchdog: Task<Void, Never>?
        var storeDelivered: IOSJsSandboxResult?
        var completionResume: (@Sendable (IOSJsSandboxResult) -> Void)?
        var completionResult: IOSJsSandboxResult?
        lock.lock()
        if !completed {
            completed = true
            resume = continuation
            continuation = nil
            cancelWatchdog = watchdogTask
            watchdogTask = nil
            if resume == nil {
                // Cancellation raced ahead of registration: deliver on register().
                storeDelivered = result
            }
        }
        if evaluationFinished && !completionDelivered {
            completionDelivered = true
            completionResume = completion
            completion = nil
            completionResult = result
        }
        lock.unlock()
        cancelWatchdog?.cancel()
        if let completionResume, let completionResult {
            completionResume(completionResult)
        }
        if let resume {
            resume.resume(returning: result)
        } else if storeDelivered != nil {
            lock.lock()
            delivered = result
            lock.unlock()
        }
    }
}

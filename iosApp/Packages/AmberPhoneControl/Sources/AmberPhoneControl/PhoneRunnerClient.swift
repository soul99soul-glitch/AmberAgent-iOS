import CryptoKit
import Foundation

/// Performance heuristics inspired by Poki 0.5.4 (zero private APIs):
/// - Lightweight AX tree (<=300 nodes) for 10 heavy-list apps and first read after app launch.
/// - 2.0s hard timeout for full trees with automatic lightweight retry.
/// - Action-tiered settle budgets replacing flat 700ms sleeps.
/// - Adaptive settle skip when the previous tree read already spans the settle window.
public enum PhoneControlPerformancePolicy {
    public static let lightweightMaxNodes = 300
    public static let fullTreeHardTimeoutSeconds: TimeInterval = 2.0
    public static let settleTreeReuseWindowMs: Double = 350.0

    /// 10 heavy-list Chinese/social/ecommerce apps whose full AX trees can contain thousands of cells.
    public static let heavyListBundleIDs: Set<String> = [
        "com.tencent.xin",              // 微信
        "com.xingin.discover",          // 小红书
        "com.taobao.taobao4iphone",     // 淘宝
        "com.ss.iphone.ugc.aweme",      // 抖音
        "com.xunmeng.pinduoduo",        // 拼多多
        "com.360buy.jdmobile",          // 京东
        "com.meituan.imeituan",         // 美团
        "com.meituan.itakeaway",        // 美团外卖
        "tv.danmaku.bilianime",         // 哔哩哔哩
        "com.sina.weibo",               // 微博
        "com.alipay.iphoneclient",      // 支付宝
    ]

    public static func isHeavyListApp(_ bundleID: String) -> Bool {
        heavyListBundleIDs.contains(bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    public static func effectiveMaxNodes(
        requested: Int,
        bundleID: String,
        isFirstReadAfterLaunch: Bool
    ) -> Int {
        let clamped = min(2_000, max(1, requested))
        if isHeavyListApp(bundleID) || isFirstReadAfterLaunch {
            return min(clamped, lightweightMaxNodes)
        }
        return clamped
    }

    public static func settleBudgetMs(for action: PhoneAction) -> Int {
        switch action {
        case .type, .clear, .dismissKeyboard:
            return 250
        case .tap, .tapPoint, .tapAlert, .longPress, .longPressPoint, .pressButton:
            return 450
        case .swipe, .swipePoint:
            return 600
        case .launch, .home, .lockScreen, .unlockScreen:
            return 900
        }
    }

    /// Skips `/wda/settle` when the previous AX tree read on the same app already consumed
    /// >=75% of the settle budget (meaning the tree read itself naturally covers UI settling
    /// and an extra settle probe risks redundant latency or timeouts).
    public static func shouldSkipSettle(lastTreeDurationMs: Double?, settleBudgetMs: Int) -> Bool {
        guard let lastTreeDurationMs, lastTreeDurationMs.isFinite, lastTreeDurationMs > 0 else {
            return false
        }
        return lastTreeDurationMs >= Double(settleBudgetMs) * 0.75
    }
}

/// A client for one locally launched, authenticated runner session.
///
/// The app allowlist is a preflight guard, not an OS sandbox: XCTest can observe and control other
/// apps. The owner must keep the runner token private and terminate the launcher at run end.
public actor PhoneRunnerClient {
    private let http: RunnerHTTP
    private var allowedBundleIDs: Set<String>
    private var allowHome: Bool
    private var systemNavigationAllowed = false
    private var stopped = false
    private var outcomeUnknown = false
    private var operationInFlight = false
    private var measurement: OperationMeasurement?
    private var snapshot: Snapshot?
    // The action receipt is final even if the read-only half fails or expires.
    private var actionFrame: (app: ActiveApp, response: RunnerResponse, limit: Int, capturedAt: ContinuousClock.Instant)?
    private var lastTreeDurationMsByBundle: [String: Double] = [:]
    private var justLaunchedBundleID: String?
    private var shouldCollapseIsland: (@MainActor @Sendable (String) -> Bool)?
    private var lastSettledChangedObservation: (id: String, capturedAt: ContinuousClock.Instant)?

    /// The same observation whose references are currently valid. Reading it performs no I/O.
    public var latestObservation: PhoneObservation? { snapshot?.observation }
    public private(set) var latestOperationDiagnostics: PhoneOperationDiagnostics?
    public func lastTreeDurationMs(for bundleID: String) -> Double? {
        lastTreeDurationMsByBundle[bundleID.lowercased()]
    }

    public init(token: String, allowedBundleIDs: Set<String>, port: UInt16 = 8100,
                allowHome: Bool = false, sessionConfiguration: URLSessionConfiguration? = nil) throws {
        guard RunnerSigning.validToken(token), port > 0,
              !allowedBundleIDs.isEmpty, allowedBundleIDs.allSatisfy({ !$0.isEmpty }) else {
            throw PhoneControlProblem(.invalidConfiguration, "A valid launch token and nonempty app scope are required.")
        }
        self.allowedBundleIDs = allowedBundleIDs
        self.allowHome = allowHome
        http = RunnerHTTP(token: token, port: port, configuration: sessionConfiguration)
    }

    public nonisolated static func newSessionToken() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { RunnerSigning.hex($0) }
    }

    /// Stops accepting new work. It cannot retract a gesture already dispatched to XCTest.
    /// The run owner separately stops the on-device launcher to release its test session.
    public func stop() {
        stopped = true
        actionFrame = nil
        islandTask?.cancel()
        islandPending = false
        shouldCollapseIsland = nil
        snapshot = nil
        justLaunchedBundleID = nil
        lastSettledChangedObservation = nil
    }

    /// The run owner opts in at startup. Check its live state after settling, before either
    /// capture lane starts, so the screenshot and tree describe the same screen.
    public func prepareIslandCollapse(log: @escaping @Sendable (String) -> Void = { _ in },
                                      when eligible: @escaping @MainActor @Sendable (String) -> Bool) {
        islandLog = log
        shouldCollapseIsland = eligible
    }

    private var islandLog: @Sendable (String) -> Void = { _ in }
    private var islandPending = false
    private var islandTask: Task<Void, Never>?

    public func requestIslandCollapse() {
        guard islandTask == nil, shouldCollapseIsland != nil, !outcomeUnknown else { return }
        if operationInFlight { islandPending = true; return }
        islandTask = Task {
            defer { islandTask = nil }
            do {
                try checkCanContinue()
                let app = try await activeApp()
                try checkScope(app)
                try await collapseIslandIfNeeded(over: app)
            } catch { islandLog("probe_unavailable error=\(Self.problem(error).kind.rawValue)") }
        }
    }

    private func collapseIslandIfNeeded(over app: ActiveApp) async throws {
        guard let shouldCollapseIsland, !outcomeUnknown, await shouldCollapseIsland(app.bundleID) else { return }
        try checkCanContinue()
        islandPending = false
        let start = ProcessInfo.processInfo.systemUptime
        func elapsed() -> Int { Int((ProcessInfo.processInfo.systemUptime - start) * 1000) }
        do {
            let result = try await http.request(method: "POST", path: "/amber/collapse-island",
                body: .object(["pid": .number(Double(app.pid))]), timeoutInterval: 2)
            let reasons = ["collapsed", "not_present", "not_owned", "unsafe_target", "probe_unavailable",
                           "snapshot_failed", "throttled", "gesture_failed", "still_expanded"]
            let reason = result.header("X-IPU-Island-Reason").flatMap { reasons.contains($0) ? $0 : nil }
                ?? (result.value == .bool(true) ? "collapsed" : "legacy_false")
            let ms = Double(result.header("X-IPU-Island-Ms") ?? "") ?? -1
            islandLog("http=\(result.response.statusCode) ms=\(elapsed()) axMs=\(ms) result=\(reason)")
        } catch {
            let error = Self.problem(error)
            islandLog("http=\(error.statusCode ?? 0) ms=\(elapsed()) error=\(error.kind.rawValue)")
        }
        try checkCanContinue()
    }

    /// Revokes this client's work and asks its authenticated runner to end testServe.
    /// The owner still releases the native launcher, including when shutdown fails.
    public func shutdownRunner() async throws {
        stop()
        let response = try await http.request(method: "POST", path: "/shutdown", timeoutInterval: 2)
        guard response.value["shutdown"] == .bool(true) else {
            throw PhoneControlProblem(.malformedResponse, "Runner did not confirm shutdown.")
        }
    }

    /// Extends this live run after its owner verified an installed application's exact ID.
    public func allowApplication(_ bundleID: String) throws {
        try checkCanContinue()
        guard !outcomeUnknown else {
            throw PhoneControlProblem(.previousOutcomeUnknown, "A previous action has an unknown outcome. End this run before changing its scope.")
        }
        guard !operationInFlight else {
            throw PhoneControlProblem(.busy, "Another observation or action is still running.")
        }
        guard !bundleID.isEmpty else {
            throw PhoneControlProblem(.invalidConfiguration, "An application bundle ID is required.")
        }
        allowedBundleIDs.insert(bundleID)
    }

    /// Extends only this live run to Home and SpringBoard, after its owner requests system navigation.
    public func allowSystemNavigation() throws {
        try allowApplication("com.apple.springboard")
        allowHome = true
        systemNavigationAllowed = true
    }

    /// Reads the device's lock state without attempting to wake or unlock it.
    public func screenLockState() async throws -> Bool {
        try await beginOperation(.observe)
        defer { finishOperation() }
        return try await readScreenLockState()
    }

    public func status() async throws -> PhoneRunnerStatus {
        let response = try await http.request(path: "/status")
        let value = response.value
        guard let ready = value["ready"]?.bool,
              let sessionID = value["sessionId"]?.string,
              let required = value["auth"]?["required"]?.bool,
              let scheme = value["auth"]?["scheme"]?.string else {
            throw PhoneControlProblem(.malformedResponse, "Runner status lacks readiness, session, or authentication details.")
        }
        guard required, scheme == "IPU-HMAC-SHA256" else {
            throw PhoneControlProblem(.runner, "This runner does not declare the required request authentication.")
        }
        return PhoneRunnerStatus(ready: ready, busy: value["busy"]?.bool ?? false,
                                 sessionID: sessionID, message: value["message"]?.string ?? "",
                                 requiresAuthentication: required, authenticationScheme: scheme)
    }

    /// Waits for the current screen to settle on the device. The previous observation is consumed;
    /// call observe() afterwards before using any element reference or trusting the new screen.
    public func waitForStability() async throws -> PhoneScreenStability {
        try await beginOperation(.observe, consumingFrame: true)
        defer { finishOperation() }
        snapshot = nil
        let frame = actionFrame
        actionFrame = nil

        let before = try await activeApp()
        try checkScope(before)
        try checkCanContinue()
        // /amber/act already sampled consecutive frames. Keep its tree for the
        // following observe(), which independently checks freshness and process.
        if let frame, frame.app == before,
           Self.milliseconds(since: frame.capturedAt) <= PhoneControlPerformancePolicy.settleTreeReuseWindowMs,
           let measurements = frame.response.value["stability"],
           let budget = measurements["budget_ms"]?.integer, (50...900).contains(budget),
           let sample = try? parseScreenStability(measurements, budgetMs: budget), sample.isSettled {
            actionFrame = frame
            return sample
        }
        let response = try await request(stage: .settle, path: "/wda/settle", query: [
            "budget_ms": "2000", "quiet_ms": "150",
        ])
        try checkCanContinue()
        let after = try await activeApp()
        try checkSameApp(before, after)
        try checkCanContinue()

        let stability = try parseScreenStability(response.value, budgetMs: 2_000)
        guard stability.blank != nil else {
            throw PhoneControlProblem(.malformedResponse, "Runner settle response lacks a captured screen's blank flag.")
        }
        return stability
    }

    /// One GET-only sample after activation. It must neither publish a partial tree nor
    /// schedule an island gesture on the app we are leaving.
    public func checkReturnForeground(bundleID: String, deadline: ContinuousClock.Instant,
                                      permit: @MainActor @Sendable () -> Bool) async throws -> String {
        guard !outcomeUnknown else { throw PhoneControlProblem(.previousOutcomeUnknown, "Unknown action result.") }
        try await beginOperation(.observe)
        defer { finishOperation() }
        snapshot = nil
        lastSettledChangedObservation = nil
        func remaining() async throws -> TimeInterval {
            guard await permit() else { throw CancellationError() }
            try checkCanContinue()
            let interval = ContinuousClock.now.duration(to: deadline).components
            let seconds = Double(interval.seconds) + Double(interval.attoseconds) / 1e18
            guard seconds > 0 else { throw URLError(.timedOut) }
            return seconds
        }

        let before = try await activeApp(timeoutInterval: remaining())
        guard before.bundleID == bundleID else { return before.bundleID }
        try checkScope(before)
        let source = try await request(stage: .source, path: "/source",
            query: ["format": "json", "max_nodes": "1"], timeoutInterval: remaining())
        guard let pid = source.header("X-IPU-Pid").flatMap(Int.init), pid > 0 else {
            throw PhoneControlProblem(.malformedResponse, "Missing or invalid source PID.")
        }
        guard pid == before.pid else {
            throw PhoneControlProblem(.appChanged, "The source tree does not belong to the checked foreground process.")
        }
        _ = try SourceNode(source.value)
        let after = try await activeApp(timeoutInterval: remaining())
        try checkSameApp(before, after)
        _ = try await remaining()
        return after.bundleID
    }

    /// For a completeness-dependent check only, bypassLightweightLimit requests up to 1,000
    /// nodes once. Callers must still check the runner's truncation flag.
    public func observe(maxNodes: Int = 500, includeScreenSize: Bool = false,
                        settleBudgetMs: Int? = nil, bypassLightweightLimit: Bool = false,
                        adaptiveSettle: Bool = false) async throws -> PhoneObservation {
        try await beginOperation(.observe, consumingFrame: true)
        defer { finishOperation() }
        let frame = actionFrame
        actionFrame = nil
        if let settleBudgetMs, !(50...15_000).contains(settleBudgetMs) {
            snapshot = nil
            throw PhoneControlProblem(.invalidConfiguration, "Screen-stability budget must be between 50 and 15000 milliseconds.")
        }

        let reusable = lastSettledChangedObservation
        let cached = snapshot
        snapshot = nil
        lastSettledChangedObservation = nil

        let before = try await activeApp()
        try checkScope(before)
        try checkCanContinue()

        if !bypassLightweightLimit, let frame, frame.app == before,
           frame.limit == PhoneControlPerformancePolicy.effectiveMaxNodes(
               requested: maxNodes, bundleID: before.bundleID, isFirstReadAfterLaunch: false),
           Self.milliseconds(since: frame.capturedAt) <= PhoneControlPerformancePolicy.settleTreeReuseWindowMs,
           let tree = frame.response.value["tree"], let size = Self.windowSize(frame.response),
           let measurements = frame.response.value["stability"],
           let budget = measurements["budget_ms"]?.integer, (50...900).contains(budget),
           let stability = try? parseScreenStability(measurements, budgetMs: budget),
           budget >= (settleBudgetMs ?? 0) || (adaptiveSettle && stability.isSettled),
           let observation = try? buildObservation(
               from: RunnerResponse(value: tree, response: frame.response.response),
               app: before, bounds: includeScreenSize ? size.bounds : nil,
               stability: stability, sourceMaxNodes: frame.limit) {
            return observation
        }

        // A settled tree can serve one immediate follow-up on the same foreground process.
        if !bypassLightweightLimit, settleBudgetMs == nil,
           let reusable, let cached, cached.app == before, cached.id == reusable.id,
           (!includeScreenSize || cached.observation.screenBounds != nil),
           cached.sourceMaxNodes == PhoneControlPerformancePolicy.effectiveMaxNodes(
               requested: maxNodes, bundleID: before.bundleID, isFirstReadAfterLaunch: false
           ),
           Self.milliseconds(since: reusable.capturedAt) <= PhoneControlPerformancePolicy.settleTreeReuseWindowMs {
            snapshot = cached
            return cached.observation
        }

        let normalizedBundle = before.bundleID.lowercased()
        let isFirstReadAfterLaunch = (justLaunchedBundleID?.lowercased() == normalizedBundle)
        if isFirstReadAfterLaunch { justLaunchedBundleID = nil }

        let stability: PhoneScreenStability?
        if let settleBudgetMs {
            if PhoneControlPerformancePolicy.shouldSkipSettle(
                lastTreeDurationMs: lastTreeDurationMsByBundle[normalizedBundle],
                settleBudgetMs: settleBudgetMs
            ) {
                stability = nil
            } else {
                stability = try await settleScreen(budgetMs: settleBudgetMs, adaptive: adaptiveSettle)
                try checkCanContinue()
            }
        } else {
            stability = nil
        }

        try await collapseIslandIfNeeded(over: before)
        let effectiveMaxNodes = bypassLightweightLimit ? min(1_000, max(1, maxNodes)) :
            PhoneControlPerformancePolicy.effectiveMaxNodes(
                requested: maxNodes, bundleID: before.bundleID, isFirstReadAfterLaunch: isFirstReadAfterLaunch)
        let (response, resolvedMaxNodes) = try await fetchSourceWithAdaptiveFallback(
            maxNodes: effectiveMaxNodes,
            bundleID: before.bundleID, allowLightweightRetry: !bypassLightweightLimit
        )
        guard let sourcePID = response.header("X-IPU-Pid").flatMap(Int.init), sourcePID == before.pid else {
            throw PhoneControlProblem(.appChanged, "The source tree does not belong to the checked foreground process.")
        }
        if bypassLightweightLimit, !["0", "1"].contains(response.header("X-IPU-Truncated")) {
            throw PhoneControlProblem(.malformedResponse, "The runner did not report whether the source tree was truncated.")
        }
        try checkCanContinue()
        let bounds: PhoneElementRect?
        if includeScreenSize {
            if let size = Self.windowSize(response) {
                bounds = size.bounds
            } else {
                bounds = try await screenSize().bounds
            }
        } else {
            bounds = nil
        }
        let after = try await activeApp()
        try checkSameApp(before, after)
        try checkCanContinue()
        let observation = try buildObservation(
            from: response,
            app: before,
            bounds: bounds,
            stability: stability,
            sourceMaxNodes: resolvedMaxNodes
        )
        if let stability, stability.stable, stability.blank != true, stability.changedPixels > 0 {
            lastSettledChangedObservation = (observation.observationID, .now)
        }
        return observation
    }

    /// Observes the AX tree and captures a screenshot concurrently (taking advantage of the runner's
    /// separate `captureQueue` and HTTP/1.1 Keep-Alive connection pool), eliminating sequential wait.
    public func observeWithScreenshot(
        maxNodes: Int = 500,
        settleBudgetMs: Int? = nil
    ) async throws -> (observation: PhoneObservation, screenshot: PhoneScreenshot) {
        try await beginOperation(.observe)
        defer { finishOperation() }
        snapshot = nil
        lastSettledChangedObservation = nil
        if let settleBudgetMs, !(50...15_000).contains(settleBudgetMs) {
            throw PhoneControlProblem(.invalidConfiguration, "Screen-stability budget must be between 50 and 15000 milliseconds.")
        }

        let before = try await activeApp()
        try checkScope(before)
        try checkCanContinue()

        let normalizedBundle = before.bundleID.lowercased()
        let isFirstReadAfterLaunch = (justLaunchedBundleID?.lowercased() == normalizedBundle)
        if isFirstReadAfterLaunch { justLaunchedBundleID = nil }

        let stability: PhoneScreenStability?
        if let settleBudgetMs {
            if PhoneControlPerformancePolicy.shouldSkipSettle(
                lastTreeDurationMs: lastTreeDurationMsByBundle[normalizedBundle],
                settleBudgetMs: settleBudgetMs
            ) {
                stability = nil
            } else {
                stability = try await settleScreen(budgetMs: settleBudgetMs)
                try checkCanContinue()
            }
        } else {
            stability = nil
        }

        try await collapseIslandIfNeeded(over: before)
        let effectiveMaxNodes = PhoneControlPerformancePolicy.effectiveMaxNodes(
            requested: maxNodes,
            bundleID: before.bundleID,
            isFirstReadAfterLaunch: isFirstReadAfterLaunch
        )

        let sizeBefore = try await screenSize()
        // Dispatch `/source` (runner main lane) and `/screenshot` + `/window/size` (capture lane) concurrently.
        async let sourceFetch = fetchSourceWithAdaptiveFallback(
            maxNodes: effectiveMaxNodes,
            bundleID: before.bundleID
        )
        async let screenshotFetch = screenshotPNG()
        let ((response, resolvedMaxNodes), pngData) = try await (sourceFetch, screenshotFetch)
        let size = try await screenSize()
        guard sizeBefore == size else {
            throw PhoneControlProblem(.staleObservation, "The screen orientation or dimensions changed during capture. Observe again.")
        }

        guard let sourcePID = response.header("X-IPU-Pid").flatMap(Int.init), sourcePID == before.pid else {
            throw PhoneControlProblem(.appChanged, "The source tree does not belong to the checked foreground process.")
        }
        try checkCanContinue()
        let after = try await activeApp()
        try checkSameApp(before, after)
        try checkCanContinue()
        try size.checkPNGDimensions(pngData)

        let bounds = PhoneElementRect(x: 0, y: 0, width: size.width, height: size.height)
        let observation = try buildObservation(
            from: response,
            app: before,
            bounds: bounds,
            stability: stability,
            sourceMaxNodes: resolvedMaxNodes,
            screenshotSize: size
        )
        let shot = PhoneScreenshot(
            data: pngData,
            observationID: observation.observationID,
            width: size.width,
            height: size.height
        )
        return (observation, shot)
    }

    private func fetchSourceWithAdaptiveFallback(
        maxNodes: Int,
        bundleID: String,
        allowLightweightRetry: Bool = true
    ) async throws -> (response: RunnerResponse, resolvedMaxNodes: Int) {
        let normalizedBundle = bundleID.lowercased()
        let started = ContinuousClock.now
        let isFullTree = maxNodes > PhoneControlPerformancePolicy.lightweightMaxNodes
        let timeout: TimeInterval? = isFullTree ? PhoneControlPerformancePolicy.fullTreeHardTimeoutSeconds : nil
        do {
            let response = try await request(
                stage: .source,
                path: "/source",
                query: ["format": "json", "max_nodes": String(maxNodes)],
                timeoutInterval: timeout
            )
            let elapsedMs = max(Self.milliseconds(since: started), Self.runnerMilliseconds(response) ?? 0)
            lastTreeDurationMsByBundle[normalizedBundle] = elapsedMs
            return (response, maxNodes)
        } catch let error as URLError where allowLightweightRetry && isFullTree && error.code == .timedOut {
            // Hard 2.0s timeout reached on full tree -> fall back to lightweight 300-node tree immediately.
            lastTreeDurationMsByBundle[normalizedBundle] = PhoneControlPerformancePolicy.fullTreeHardTimeoutSeconds * 1_000
            let fallbackNodes = PhoneControlPerformancePolicy.lightweightMaxNodes
            let fallbackStart = ContinuousClock.now
            let fallbackResponse = try await request(
                stage: .source,
                path: "/source",
                query: ["format": "json", "max_nodes": String(fallbackNodes)]
            )
            let fallbackElapsedMs = max(Self.milliseconds(since: fallbackStart), Self.runnerMilliseconds(fallbackResponse) ?? 0)
            lastTreeDurationMsByBundle[normalizedBundle] = max(
                PhoneControlPerformancePolicy.fullTreeHardTimeoutSeconds * 1_000,
                fallbackElapsedMs
            )
            return (fallbackResponse, fallbackNodes)
        }
    }

    private func buildObservation(
        from response: RunnerResponse,
        app before: ActiveApp,
        bounds: PhoneElementRect?,
        stability: PhoneScreenStability?,
        sourceMaxNodes: Int,
        screenshotSize: ScreenSize? = nil
    ) throws -> PhoneObservation {
        let tree = try SourceNode(response.value)
        let id = UUID().uuidString.lowercased()
        var nodes: [PhoneObservationNode] = []
        var sourceNodes: [SourceNode] = []
        var references: [String: SourceNode] = [:]
        func flatten(_ node: SourceNode, depth: Int) {
            let ref = depth > 0 && node.rect.width > 0 && node.rect.height > 0 && !node.covered
                ? "\(id):\(nodes.count)" : nil
            if let ref { references[ref] = node }
            sourceNodes.append(node)
            nodes.append(PhoneObservationNode(
                ref: ref, depth: depth, type: node.type, identifier: node.identifier,
                label: node.label, value: node.isSecure ? nil : node.value,
                rect: node.rect, enabled: node.enabled, focused: node.focused, covered: node.covered
            ))
            for child in node.children { flatten(child, depth: depth + 1) }
        }
        flatten(tree, depth: 0)
        var diagnostics = currentDiagnostics()
        if let mode = response.header("X-IPU-AX-Attributes"), ["keypaths", "mapped", "reduced", "xcui"].contains(mode) {
            diagnostics?.attributeMode = mode
            var counts = ["client_nodes": nodes.count]
            for (key, header) in [
                "runner_nodes": "Node-Count", "accepted_depth": "Depth", "extension_calls": "Extension-Calls",
                "requested_depth": "AX-Requested-Depth", "max_depth_reached": "AX-Reached-Depth",
                "root_children": "AX-Root-Children", "child_errors": "AX-Child-Errors", "windows": "AX-Windows",
                "nonarray_children": "AX-Nonarray-Children", "missing_children": "AX-Missing-Children",
                "boundary_leaves": "AX-Boundary-Leaves"
            ] {
                if let value = response.header("X-IPU-" + header).flatMap(Int.init), value >= 0 { counts[key] = value }
            }
            diagnostics?.treeCounts = counts
        }
        let alerts = observedAlerts(in: nodes, sources: sourceNodes, app: before)
        let observation = PhoneObservation(observationID: id, bundleID: before.bundleID, processID: before.pid,
                                           backend: response.header("X-IPU-Backend") ?? "unknown",
                                           truncated: response.header("X-IPU-Truncated") == "1", nodes: nodes,
                                           screenBounds: bounds, screenStability: stability,
                                           diagnostics: diagnostics, alerts: alerts,
                                           alertActionsSupported: response.header("X-IPU-Alert-Guard") == "context-v1")
        snapshot = Snapshot(id: id, app: before, references: references, tree: tree,
                            sourceMaxNodes: sourceMaxNodes, observation: observation,
                            supportsMergedAct: response.header("X-IPU-Amber-Act") == "1",
                            guardedGestures: response.header("X-IPU-Visual-Guard") == "1",
                            optionalDismiss: response.header("X-IPU-Optional-Dismiss") == "1",
                            screenshotSize: screenshotSize)
        return observation
    }

    /// Standalone, read-only compatibility API. Use screenshotObservation() for visual actions.
    /// Screenshots are never requested by observe() or act().
    public func screenshot() async throws -> Data {
        try await beginOperation(.screenshot)
        defer { finishOperation() }
        var observed = snapshot
        snapshot = nil
        let before = try await activeApp()
        try checkScope(before)
        let data = try await screenshotPNG()
        let after = try await activeApp()
        try checkSameApp(before, after)
        try checkCanContinue()
        if observed?.app == before {
            observed?.screenshotSize = nil
            snapshot = observed
        }
        return data
    }

    /// Attaches a screenshot and its full-screen geometry to the latest tree observation.
    /// Taking another screenshot invalidates the old evidence, including when capture fails.
    public func screenshotObservation(forDecision: Bool = false) async throws -> PhoneScreenshot {
        try await beginOperation(.screenshot)
        defer { finishOperation() }
        let observed = snapshot
        snapshot = nil
        guard var observed else {
            throw PhoneControlProblem(.staleObservation, "Observe the foreground application before taking an actionable screenshot.")
        }
        let before = try await activeApp()
        try checkSameApp(observed.app, before)
        let sizeBefore = try await screenSize()
        let bounds = PhoneElementRect(x: 0, y: 0, width: sizeBefore.width, height: sizeBefore.height)
        if let observedBounds = observed.observation.screenBounds, observedBounds != bounds {
            throw PhoneControlProblem(.staleObservation, "The screen dimensions changed after the tree observation. Observe again before capturing a screenshot.")
        }
        let data = try await screenshotPNG()
        let sizeAfter = try await screenSize()
        try checkSameApp(before, try await activeApp())
        try checkCanContinue()
        guard sizeBefore == sizeAfter else {
            throw PhoneControlProblem(.staleObservation, "The screen orientation or dimensions changed during capture. Observe again.")
        }
        try sizeBefore.checkPNGDimensions(data)
        if forDecision {
            try await verifyVisualCoverage(observed)
            try checkSameApp(before, try await activeApp())
        }
        observed.screenshotSize = sizeBefore
        let tree = observed.observation
        observed.observation = PhoneObservation(
            observationID: tree.observationID, bundleID: tree.bundleID, processID: tree.processID,
            backend: tree.backend, truncated: tree.truncated, nodes: tree.nodes,
            screenBounds: bounds, screenStability: tree.screenStability, diagnostics: tree.diagnostics,
            alerts: tree.alerts, alertActionsSupported: tree.alertActionsSupported
        )
        snapshot = observed
        return PhoneScreenshot(data: data, observationID: observed.id, width: sizeBefore.width, height: sizeBefore.height)
    }

    private static let hideKeyboardKeys = JSONValue.array(
        ["Hide keyboard", "Dismiss Keyboard", "收起键盘", "隐藏键盘"].map(JSONValue.string)
    )

    /// Dispatches the action once, with fresh lookup and scope checks. Optional keyboard
    /// dismissal after typing requires a new permit. Page anchors must still match uniquely.
    public func act(_ action: PhoneAction, pageAnchorRef: String? = nil,
                    pageAnchorRegion: PhoneElementRect? = nil,
                    requireUnchangedObservation: Bool = false,
                    approvedObservationID: String? = nil,
                    dismissKeyboardAfterTyping: Bool = false,
                    permit: (@MainActor @Sendable () -> Bool)? = nil) async -> PhoneActionResult {
        do {
            try await beginOperation(.action)
        } catch {
            return .unsent(Self.problem(error))
        }
        defer { finishOperation() }
        let observed = snapshot
        snapshot = nil
        lastSettledChangedObservation = nil
        var dispatched = false
        do {
            guard !outcomeUnknown else {
                throw PhoneControlProblem(.previousOutcomeUnknown, "A previous action has an unknown outcome. End this run and reconcile before starting another.")
            }
            let path: String
            var body: [String: JSONValue] = [:]
            var resolvedAction = action
            var dismissAfterType = false
            if case .tap(let ref) = action, observed?.isAlertButton(ref) == true {
                resolvedAction = .tapAlert(ref: ref)
            }
            if pageAnchorRef != nil {
                switch resolvedAction {
                case .tap, .type, .clear, .swipe: break
                default:
                    throw PhoneControlProblem(.invalidAction, "A page anchor is supported only for element actions.")
                }
            }
            if pageAnchorRegion != nil, pageAnchorRef == nil {
                throw PhoneControlProblem(.invalidAction, "A page anchor region requires a page anchor reference.")
            }
            if let pageAnchorRegion {
                guard [pageAnchorRegion.x, pageAnchorRegion.y, pageAnchorRegion.width, pageAnchorRegion.height]
                    .allSatisfy({ $0.isFinite }), pageAnchorRegion.width > 0, pageAnchorRegion.height > 0 else {
                    throw PhoneControlProblem(.invalidAction, "A page anchor region must have finite positive dimensions.")
                }
            }
            if requireUnchangedObservation {
                switch resolvedAction {
                case .tap, .type, .clear, .swipe: break
                default:
                    throw PhoneControlProblem(.invalidAction, "Unchanged-observation checking is supported only for element actions.")
                }
            }
            switch resolvedAction {
            case .launch(let bundleID):
                guard allowedBundleIDs.contains(bundleID) else {
                    throw PhoneControlProblem(.appOutOfScope, "The requested application is outside this run's scope.")
                }
                path = "/wda/apps/activate"
                body["bundleId"] = .string(bundleID)
            case .home:
                guard allowHome else {
                    throw PhoneControlProblem(.appOutOfScope, "This run does not allow the Home action.")
                }
                if !systemNavigationAllowed { try checkScope(try await activeApp()) }
                path = "/wda/homescreen"
            case .pressButton(let button):
                try checkSystemNavigation()
                path = "/wda/pressButton"
                body["name"] = .string(button.rawValue)
            case .lockScreen:
                try checkSystemNavigation()
                path = "/wda/lock"
            case .unlockScreen:
                try checkSystemNavigation()
                // activeApp can stall on a locked device. The lock-state endpoint has a
                // dedicated runner path that does not wait for foreground accessibility.
                guard try await readScreenLockState() else { return .completed }
                path = "/wda/unlock"
            case .dismissKeyboard:
                try checkScope(try await activeApp())
                path = "/wda/keyboard/dismiss"
                body["keyNames"] = Self.hideKeyboardKeys
            case .tapAlert(let ref):
                guard let observed, let node = observed.references[ref],
                      let alert = observed.observation.alerts.first(where: { $0.buttons.contains { $0.ref == ref } }),
                      let button = alert.buttons.first(where: { $0.ref == ref }) else {
                    throw PhoneControlProblem(.staleObservation, "Alert actions require a button reference inside the latest observed alert.")
                }
                guard observed.observation.alertActionsSupported else {
                    throw PhoneControlProblem(.unsupportedNode, "This runner does not support alert-context guards. Update the runner before using alert actions.")
                }
                guard node.enabled else {
                    throw PhoneControlProblem(.unsupportedNode, "The observed alert button is disabled.")
                }
                guard alert.buttons.filter({ $0.name == button.name }).count == 1 else {
                    throw PhoneControlProblem(.ambiguousElement, "The observed alert has multiple buttons with the same name. No action was sent.")
                }
                try checkSameApp(observed.app, try await activeApp())
                path = "/alert/accept"
                body = ["name": .string(button.name), "exact_name": .bool(true),
                        "expected_text": .string(alert.text), "expected_pid": .number(Double(alert.processID)),
                        "expected_buttons": .array(alert.buttons.map { .string($0.name) })]
            case .tapPoint(let observationID, let x, let y), .longPressPoint(let observationID, let x, let y, _):
                if case .longPressPoint(_, _, _, let durationMs) = resolvedAction { try checkLongPressDuration(durationMs) }
                guard x.isFinite, y.isFinite, (0..<1).contains(x), (0..<1).contains(y) else {
                    throw PhoneControlProblem(.invalidAction, "Visual tap coordinates must be finite and normalized to [0, 1).")
                }
                let size = try await verifiedScreenshotSize(observed: observed, observationID: observationID)
                if case .longPressPoint(_, _, _, let durationMs) = resolvedAction {
                    path = "/actions"
                    body = ["actions": .array([.object([
                        "type": .string("pointer"), "id": .string("amber-long-press"),
                        "parameters": .object(["pointerType": .string("touch")]),
                        "actions": .array([
                            .object(["type": .string("pointerMove"), "duration": .number(0),
                                     "x": .number(x * size.width), "y": .number(y * size.height)]),
                            .object(["type": .string("pointerDown"), "button": .number(0)]),
                            .object(["type": .string("pause"), "duration": .number(Double(durationMs))]),
                            .object(["type": .string("pointerUp"), "button": .number(0)]),
                        ]),
                    ])])]
                } else {
                    path = "/tap"
                    body = ["x": .number(x * size.width), "y": .number(y * size.height)]
                }
            case .swipePoint(let observationID, let startX, let startY, let endX, let endY):
                guard [startX, startY, endX, endY].allSatisfy({ $0.isFinite && (0..<1).contains($0) }),
                      startX != endX || startY != endY else {
                    throw PhoneControlProblem(.invalidAction, "Visual swipe endpoints must be distinct, finite and normalized to [0, 1).")
                }
                let size = try await verifiedScreenshotSize(observed: observed, observationID: observationID)
                path = "/swipe"
                body = ["x1": .number(startX * size.width), "y1": .number(startY * size.height),
                        "x2": .number(endX * size.width), "y2": .number(endY * size.height),
                        "duration_ms": .number(300)]
            case .tap(let ref), .longPress(let ref, _), .type(let ref, _), .clear(let ref), .swipe(let ref, _):
                if case .longPress(_, let durationMs) = resolvedAction { try checkLongPressDuration(durationMs) }
                guard let observed, let node = observed.references[ref] else {
                    throw PhoneControlProblem(.staleObservation, "This reference is not part of the latest observation. Observe again.")
                }
                let pageAnchor = pageAnchorRef.flatMap { observed.references[$0] }
                if pageAnchorRef != nil, pageAnchor == nil {
                    throw PhoneControlProblem(.staleObservation, "This page anchor is not part of the latest observation. Observe again.")
                }
                guard node.enabled else {
                    throw PhoneControlProblem(.unsupportedNode, "The observed element is disabled.")
                }
                switch resolvedAction {
                case .longPress:
                    guard !observed.isAlertButton(ref) else {
                        throw PhoneControlProblem(.unsupportedNode, "Long press is not supported for alert buttons. Tap the observed alert button instead.")
                    }
                case .type(_, let text):
                    dismissAfterType = dismissKeyboardAfterTyping && (observed.optionalDismiss || observed.supportsMergedAct) && node.type != "XCUIElementTypeSearchField"
                        && !text.hasSuffix("\n") && !text.hasSuffix("\r")
                        && !text.hasSuffix("\u{E006}") && !text.hasSuffix("\u{E007}")
                    let inputTypes: Set<String> = ["XCUIElementTypeTextField", "XCUIElementTypeSecureTextField",
                                                   "XCUIElementTypeTextView", "XCUIElementTypeSearchField"]
                    guard inputTypes.contains(node.type) else {
                        throw PhoneControlProblem(.unsupportedNode, "Typing requires an observed text input.")
                    }
                case .clear:
                    let inputTypes: Set<String> = ["XCUIElementTypeTextField", "XCUIElementTypeTextView",
                                                   "XCUIElementTypeSearchField"]
                    guard inputTypes.contains(node.type) else {
                        throw PhoneControlProblem(.unsupportedNode, "Clearing requires an observed nonsecure text input.")
                    }
                default: break
                }
                if observed.supportsMergedAct, approvedObservationID == nil, !requireUnchangedObservation, !node.isSecure {
                    let limit = PhoneControlPerformancePolicy.effectiveMaxNodes(
                        requested: 1_000, bundleID: observed.app.bundleID, isFirstReadAfterLaunch: false)
                    path = "/amber/act"
                    body = [
                        "pid": .number(Double(observed.app.pid)), "bundleId": .string(observed.app.bundleID),
                        "target": .string(node.predicate),
                        "x": .number(node.rect.x + node.rect.width / 2),
                        "y": .number(node.rect.y + node.rect.height / 2),
                        "max_nodes": .number(Double(limit)),
                        "budget_ms": .number(Double(PhoneControlPerformancePolicy.settleBudgetMs(for: action)))
                    ]
                    if let pageAnchor { body["anchor"] = .string(pageAnchor.pageAnchorPredicate(region: pageAnchorRegion)) }
                    switch resolvedAction {
                    case .tap: body["action"] = .string("click")
                    case .type(_, let text):
                        body["action"] = .string("type")
                        body["text"] = .string(text)
                    case .clear: body["action"] = .string("clear")
                    case .longPress(_, let durationMs):
                        body["action"] = .string("touchAndHold")
                        body["duration"] = .number(Double(durationMs) / 1_000)
                    case .swipe(_, let direction):
                        body["action"] = .string("swipe")
                        body["direction"] = .string(direction.rawValue)
                    default: preconditionFailure("Only element actions enter merged lookup")
                    }
                    break
                }
                let elementID = try await lookup(node, observed: observed, pageAnchor: pageAnchor,
                    pageAnchorRegion: pageAnchorRegion, requireUnchangedObservation: requireUnchangedObservation)
                switch resolvedAction {
                case .tap: path = "/element/\(elementID)/click"
                case .longPress(_, let durationMs):
                    path = "/wda/element/\(elementID)/touchAndHold"
                    body["duration"] = .number(Double(durationMs) / 1_000)
                case .type(_, let text):
                    path = "/element/\(elementID)/value"
                    body["text"] = .string(text)
                case .clear: path = "/element/\(elementID)/clear"
                case .swipe(_, let direction):
                    path = "/wda/element/\(elementID)/swipe"
                    body["direction"] = .string(direction.rawValue)
                default: preconditionFailure("Only element actions enter element lookup")
                }
            }
            try checkCanContinue()
            if ["/tap", "/actions", "/swipe"].contains(path), let observed {
                body["amber_visual_pid"] = .number(Double(observed.app.pid))
            }
            if let approvedObservationID {
                guard let observed, observed.id == approvedObservationID else {
                    throw PhoneControlProblem(.staleObservation, "Approved screen has expired.")
                }
                try await verifyUnchangedObservation(observed, includingGeometry: true)
                try checkSameApp(observed.app, try await activeApp())
            }
            if let permit, !(await permit()) {
                throw PhoneControlProblem(.stopped, "自动操作已暂停或停止，请重新观察。")
            }
            try checkCanContinue()
            dispatched = true
            let response = try await request(stage: .action, method: "POST", path: path, body: .object(body))
            if path == "/amber/act", let observed, let limit = body["max_nodes"]?.integer {
                guard response.header("X-IPU-Act-Completed") == "1" else {
                    throw PhoneControlProblem(.malformedResponse, "Missing action receipt. Do not retry.")
                }
                if !stopped, response.header("X-IPU-Pid") == String(observed.app.pid),
                   ["0", "1"].contains(response.header("X-IPU-Truncated")), response.value["tree"] != nil {
                    actionFrame = (observed.app, response, limit, .now)
                }
            }
            if dismissAfterType, let observed, !Task.isCancelled, !stopped,
               path != "/amber/act" || response.header("X-IPU-Keyboard") == "1",
               (try? await activeApp()) == observed.app {
                let permitted = await permit?() ?? true
                if permitted, !Task.isCancelled, !stopped {
                    actionFrame = nil
                    // Never press Return/Search/Send as a side effect of dismissing the keyboard.
                    do {
                        _ = try await request(stage: .action, method: "POST", path: "/wda/keyboard/dismiss",
                            body: .object(["keyNames": Self.hideKeyboardKeys, "optional": .bool(true)]))
                    } catch {
                        // Preserve the acknowledged typing receipt. A lost dismissal receipt
                        // still bars later actions in this run, as on the standalone route.
                        let problem = Self.problem(error)
                        if !problem.wasDroppedBeforeExecution, problem.statusCode != 401 { outcomeUnknown = true }
                    }
                }
            }
            if case .longPressPoint = resolvedAction, response.header("X-IPU-Gesture") == "xcui-coordinate" {
                // Older runners may downgrade a failed two-point hold path to a tap.
                throw PhoneControlProblem(.runner, "The runner fell back to a tap instead of a long press. Observe and reconcile before starting another run.")
            }
            if case .launch(let bundleID) = resolvedAction {
                justLaunchedBundleID = bundleID
            }
            return .completed
        } catch {
            let problem = Self.problem(error)
            // Error codes such as stale element or invalid argument can follow a scroll/focus side
            // effect inside the runner. Only explicit pre-dispatch refusals establish no execution.
            if !dispatched || problem.wasDroppedBeforeExecution || problem.statusCode == 401 {
                return .unsent(problem)
            }
            outcomeUnknown = true
            return .unknown(problem)
        }
    }

    private func lookup(_ node: SourceNode, observed: Snapshot, pageAnchor: SourceNode?,
                        pageAnchorRegion: PhoneElementRect?, requireUnchangedObservation: Bool) async throws -> String {
        let current = try await activeApp()
        try checkSameApp(observed.app, current)
        try checkCanContinue()
        let found = try await request(stage: .elementLookup, method: "POST", path: "/elements", body: .object([
            "using": .string("predicate string"), "value": .string(node.predicate),
        ]))
        try checkCanContinue()
        guard let matches = found.value.array else {
            throw PhoneControlProblem(.malformedResponse, "Element lookup did not return an array.")
        }
        guard !matches.isEmpty else {
            throw PhoneControlProblem(.elementNotFound, "The observed element changed or disappeared. Observe again.")
        }
        guard matches.count == 1 else {
            throw PhoneControlProblem(.ambiguousElement, "Fresh lookup matched multiple elements. No action was sent.")
        }
        guard let elementID = matches[0]["element-6066-11e4-a52e-4f735466cecf"]?.string
            ?? matches[0]["ELEMENT"]?.string,
              !elementID.isEmpty,
              elementID.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || $0 == 45 || $0 == 95 }) else {
            throw PhoneControlProblem(.malformedResponse, "Element lookup returned an invalid reference.")
        }
        if let pageAnchor {
            try checkCanContinue()
            let anchorFound = try await request(stage: .elementLookup, method: "POST", path: "/elements", body: .object([
                "using": .string("predicate string"),
                "value": .string(pageAnchor.pageAnchorPredicate(region: pageAnchorRegion)),
            ]))
            try checkCanContinue()
            guard let matches = anchorFound.value.array else {
                throw PhoneControlProblem(.malformedResponse, "Page anchor lookup did not return an array.")
            }
            guard matches.count == 1 else {
                throw PhoneControlProblem(.staleObservation, "The page anchor changed or is ambiguous. Observe again.")
            }
        }
        if requireUnchangedObservation {
            try await verifyUnchangedObservation(observed)
        }
        try checkSameApp(observed.app, try await activeApp())
        return elementID
    }

    private func verifyUnchangedObservation(_ observed: Snapshot?, includingGeometry: Bool = false) async throws {
        guard let observed else {
            throw PhoneControlProblem(.staleObservation, "Observe the foreground application before checking the screen state.")
        }
        guard !observed.observation.truncated else {
            throw PhoneControlProblem(.staleObservation, "The decision observation was truncated. Observe the full tree again.")
        }
        try checkCanContinue()
        let response = try await request(stage: .source, path: "/source", query: [
            "format": "json", "max_nodes": String(observed.sourceMaxNodes),
        ])
        try checkCanContinue()
        guard response.header("X-IPU-Pid") == String(observed.app.pid),
              response.header("X-IPU-Backend") == observed.observation.backend,
              response.header("X-IPU-Truncated") == "0" else {
            throw PhoneControlProblem(.staleObservation, "The screen provenance changed before the action. Observe again.")
        }
        let tree = try SourceNode(response.value)
        guard observed.tree.semanticallyEquals(tree, includingGeometry: includingGeometry) else {
            throw PhoneControlProblem(.staleObservation, "The screen changed before the action. Observe again.")
        }
    }

    /// Retain the runner's complete alert description for every observed button. Its execution
    /// guard then refuses a truncated, changed, or different currently presented alert.
    private func observedAlerts(in nodes: [PhoneObservationNode], sources: [SourceNode],
                                app: ActiveApp) -> [PhoneObservedAlert] {
        nodes.enumerated().compactMap { index, alertNode in
            guard alertNode.type == "XCUIElementTypeAlert" else { return nil }
            let source = sources[index]
            var buttons: [PhoneObservedAlertButton] = []
            var buttonDepth: Int?
            for (sourceIndex, node) in nodes.enumerated().dropFirst(index + 1) {
                if node.depth <= alertNode.depth { break }
                if let buttonDepth, node.depth > buttonDepth { continue }
                buttonDepth = nil
                if node.type == "XCUIElementTypeButton" {
                    buttonDepth = node.depth
                    if let name = sources[sourceIndex].alertLabel {
                        buttons.append(PhoneObservedAlertButton(ref: node.ref, name: name))
                    }
                }
            }
            return PhoneObservedAlert(ref: alertNode.ref, text: source.alertText,
                                      processID: app.pid, buttons: buttons)
        }
    }

    private func checkLongPressDuration(_ durationMs: Int) throws {
        guard (300...3_000).contains(durationMs) else {
            throw PhoneControlProblem(.invalidAction, "Long-press duration must be between 300 and 3000 milliseconds.")
        }
    }

    private func checkSystemNavigation() throws {
        guard systemNavigationAllowed else {
            throw PhoneControlProblem(.appOutOfScope, "This run does not allow device-wide system actions.")
        }
    }

    private func readScreenLockState() async throws -> Bool {
        let response = try await request(stage: .lockState, path: "/wda/locked")
        try checkCanContinue()
        guard let locked = response.value.bool else {
            throw PhoneControlProblem(.malformedResponse, "Runner lock-state response must contain a Boolean value.")
        }
        return locked
    }

    private func verifiedScreenshotSize(observed: Snapshot?, observationID: String) async throws -> ScreenSize {
        guard let observed, observed.id == observationID, let size = observed.screenshotSize else {
            throw PhoneControlProblem(.staleObservation, "Visual actions require the screenshot attached to the latest observation. Observe with a screenshot again.")
        }
        try checkSameApp(observed.app, try await activeApp())
        let currentSize = try await screenSize()
        try checkCanContinue()
        guard size == currentSize else {
            throw PhoneControlProblem(.staleObservation, "The screen orientation or dimensions changed after the screenshot. Observe again.")
        }
        if !observed.guardedGestures { try await verifyVisualCoverage(observed) }
        try checkSameApp(observed.app, try await activeApp())
        return size
    }

    // A screenshot can include SpringBoard or a secure field outside the original lightweight tree.
    // Legacy runners without dispatch-time hit testing must also prove coverage before a gesture.
    private func verifyVisualCoverage(_ observed: Snapshot) async throws {
        let response = try await request(stage: .source, path: "/source", query: [
            "format": "json", "max_nodes": String(max(1_000, observed.sourceMaxNodes)), "alert_scan": "1"
        ])
        try checkCanContinue()
        guard response.header("X-IPU-Pid") == String(observed.app.pid),
              response.header("X-IPU-Truncated") == "0", response.header("X-IPU-Alert") == "0",
              try !SourceNode(response.value).containsSensitiveUI else {
            throw PhoneControlProblem(.unsupportedNode, "无法排除安全输入、系统弹窗或界面截断，已停止视觉操作。")
        }
    }

    private func beginOperation(_ operation: PhoneOperationDiagnostics.Operation, consumingFrame: Bool = false) async throws {
        while let islandTask { await islandTask.value }
        // A refused start must not expose the previous operation's timings as its own.
        if !operationInFlight { latestOperationDiagnostics = nil }
        try checkCanContinue()
        guard !operationInFlight else {
            throw PhoneControlProblem(.busy, "Another observation or action is still running.")
        }
        operationInFlight = true
        if !consumingFrame { actionFrame = nil }
        measurement = OperationMeasurement(operation: operation)
    }

    private func finishOperation() {
        latestOperationDiagnostics = currentDiagnostics()
        measurement = nil
        operationInFlight = false
        if islandPending {
            islandPending = false
            requestIslandCollapse()
        }
    }

    private func currentDiagnostics() -> PhoneOperationDiagnostics? {
        guard let measurement else { return nil }
        return PhoneOperationDiagnostics(operation: measurement.operation,
                                         durationMs: Self.milliseconds(since: measurement.started),
                                         requests: measurement.requests)
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1_000_000_000_000_000
    }

    private func request(stage: PhoneRunnerRequestTiming.Stage, method: String = "GET", path: String,
                         query: [String: String] = [:], body: JSONValue? = nil,
                         timeoutInterval: TimeInterval? = nil) async throws -> RunnerResponse {
        let started = ContinuousClock.now
        var response: RunnerResponse?
        defer {
            measurement?.requests.append(PhoneRunnerRequestTiming(
                stage: stage, durationMs: Self.milliseconds(since: started),
                runnerMs: response.flatMap(Self.runnerMilliseconds),
                queuedMs: response?.header("X-IPU-Queued-Ms").flatMap(Self.validMilliseconds),
                runnerPhasesMs: response.flatMap(Self.runnerPhases)
            ))
        }
        let received = try await http.request(method: method, path: path, query: query, body: body,
                                             timeoutInterval: timeoutInterval)
        response = received
        return received
    }

    private static func validMilliseconds(_ string: String) -> Double? {
        guard let value = Double(string), value.isFinite, value >= 0 else { return nil }
        return value
    }

    /// Runner phase headers worth reporting; the totals and queue wait are reported separately.
    static func runnerPhases(_ response: RunnerResponse) -> [String: Double]? {
        runnerPhases(headers: response.response.allHeaderFields)
    }

    static func runnerPhases(headers: [AnyHashable: Any]) -> [String: Double]? {
        var phases: [String: Double] = [:]
        for (key, value) in headers {
            guard let name = key as? String, let text = value as? String else { continue }
            let lower = name.lowercased()
            guard lower.hasPrefix("x-ipu-"), lower.hasSuffix("-ms"),
                  !["x-ipu-ms", "x-ipu-queued-ms", "x-ipu-alert-ms"].contains(lower),
                  !lower.hasPrefix("x-ipu-synth-"),
                  let ms = validMilliseconds(text), ms >= 20 else { continue }
            phases[String(name.dropFirst(6).dropLast(3))] = (ms * 10).rounded() / 10
        }
        return phases.isEmpty ? nil : phases
    }

    private static func runnerMilliseconds(_ response: RunnerResponse) -> Double? {
        if let value = response.header("X-IPU-Ms").flatMap(validMilliseconds) { return value }
        for metric in (response.header("Server-Timing") ?? "").split(separator: ",") {
            let parameters = metric.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parameters.first == "runner" else { continue }
            for parameter in parameters.dropFirst() where parameter.hasPrefix("dur=") {
                if let value = validMilliseconds(String(parameter.dropFirst(4))) { return value }
            }
        }
        return nil
    }

    private func settleScreen(budgetMs: Int, adaptive: Bool = false) async throws -> PhoneScreenStability {
        // The runner restarts the quiet window on every change. Shorten that
        // window for goal reads without reducing the animation timeout.
        var query = ["budget_ms": String(budgetMs)]
        if adaptive { query["quiet_ms"] = "90" }
        let response = try await request(stage: .settle, path: "/wda/settle",
                                         query: query,
                                         timeoutInterval: Double(budgetMs) / 1_000 + 2)
        return try parseScreenStability(response.value, budgetMs: budgetMs)
    }

    private func parseScreenStability(_ value: JSONValue, budgetMs: Int) throws -> PhoneScreenStability {
        guard let stable = value["stable"]?.bool,
              let waitedMs = value["waited_ms"]?.number, waitedMs.isFinite, waitedMs >= 0,
              let frames = value["frames"]?.number, frames.isFinite, frames >= 0, frames.rounded() == frames,
              let changed = value["changed_px"]?.number, changed.isFinite, changed >= -1, changed.rounded() == changed,
              let captureMs = value["capture_ms"]?.number, captureMs.isFinite, captureMs >= 0,
              let actualBudget = value["budget_ms"]?.number, actualBudget == Double(budgetMs),
              frames < Double(Int.max), changed < Double(Int.max),
              frames == 0 || value["blank"]?.bool != nil else {
            throw PhoneControlProblem(.malformedResponse, "Runner did not return valid screen-stability measurements.")
        }
        return PhoneScreenStability(stable: stable, blank: value["blank"]?.bool, waitedMs: waitedMs,
                                    frames: Int(frames), changedPixels: Int(changed), captureMs: captureMs,
                                    budgetMs: budgetMs)
    }

    private func checkCanContinue() throws {
        guard !stopped else { throw PhoneControlProblem(.stopped, "This phone-control session has stopped.") }
        try Task.checkCancellation()
    }

    private func activeApp(timeoutInterval: TimeInterval? = nil) async throws -> ActiveApp {
        let response = try await request(stage: .activeApp, path: "/wda/activeAppInfo", timeoutInterval: timeoutInterval)
        guard let bundleID = response.value["bundleId"]?.string, !bundleID.isEmpty,
              let pid = response.value["pid"]?.number, pid > 0, pid <= Double(Int32.max) else {
            throw PhoneControlProblem(.malformedResponse, "Runner did not identify the foreground application.")
        }
        let app = ActiveApp(bundleID: bundleID, pid: Int(pid))
        if let snapshot, snapshot.app != app { self.snapshot = nil }
        return app
    }

    private static func windowSize(_ response: RunnerResponse) -> ScreenSize? {
        guard let fields = response.header("X-IPU-Window-Size")?.split(separator: "x"), fields.count == 2,
              let width = Double(fields[0]), width.isFinite, width > 0,
              let height = Double(fields[1]), height.isFinite, height > 0 else { return nil }
        return ScreenSize(width: width, height: height)
    }

    private func screenSize() async throws -> ScreenSize {
        let response = try await request(stage: .screenSize, path: "/window/size")
        guard let width = response.value["width"]?.number, width.isFinite, width > 0,
              let height = response.value["height"]?.number, height.isFinite, height > 0 else {
            throw PhoneControlProblem(.malformedResponse, "Runner did not return valid full-screen dimensions.")
        }
        return ScreenSize(width: width, height: height)
    }

    private func screenshotPNG() async throws -> Data {
        let response = try await request(stage: .screenshot, path: "/screenshot")
        guard let encoded = response.value.string, let data = Data(base64Encoded: encoded),
              data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
            throw PhoneControlProblem(.malformedResponse, "Runner screenshot is not a base64 PNG.")
        }
        return data
    }

    private func checkScope(_ app: ActiveApp) throws {
        guard allowedBundleIDs.contains(app.bundleID) else {
            throw PhoneControlProblem(.appOutOfScope, "The foreground application is outside this run's scope.")
        }
    }

    private func checkSameApp(_ before: ActiveApp, _ after: ActiveApp) throws {
        guard before == after else {
            snapshot = nil
            throw PhoneControlProblem(.appChanged, "The foreground application or process changed. Observe again.")
        }
        try checkScope(after)
    }

    private static func problem(_ error: Error) -> PhoneControlProblem {
        if let error = error as? PhoneControlProblem { return error }
        if error is CancellationError || (error as? URLError)?.code == .cancelled {
            return PhoneControlProblem(.cancelled, "The request was cancelled.")
        }
        return PhoneControlProblem(.transport, error.localizedDescription)
    }
}

private struct OperationMeasurement {
    let operation: PhoneOperationDiagnostics.Operation
    let started = ContinuousClock.now
    var requests: [PhoneRunnerRequestTiming] = []
}

private struct ActiveApp: Sendable, Equatable {
    let bundleID: String
    let pid: Int
}

private struct Snapshot: Sendable {
    let id: String
    let app: ActiveApp
    let references: [String: SourceNode]
    let tree: SourceNode
    let sourceMaxNodes: Int
    var observation: PhoneObservation
    let supportsMergedAct: Bool
    let guardedGestures: Bool
    let optionalDismiss: Bool
    var screenshotSize: ScreenSize?

    func isAlertButton(_ ref: String) -> Bool {
        var alertDepth: Int?
        for node in observation.nodes {
            if let depth = alertDepth, node.depth <= depth { alertDepth = nil }
            if node.type == "XCUIElementTypeAlert", alertDepth == nil { alertDepth = node.depth }
            if node.ref == ref { return node.type == "XCUIElementTypeButton" && alertDepth != nil }
        }
        return false
    }
}

private struct ScreenSize: Sendable, Equatable {
    let width: Double
    let height: Double

    var bounds: PhoneElementRect { PhoneElementRect(x: 0, y: 0, width: width, height: height) }

    func checkPNGDimensions(_ data: Data) throws {
        // IHDR stores pixel dimensions; the coordinate route expects oriented screen points.
        // Checking their aspect ratio prevents applying portrait evidence to landscape geometry.
        guard data.count >= 33, data[8..<16].elementsEqual([0, 0, 0, 13, 73, 72, 68, 82]) else {
            throw PhoneControlProblem(.malformedResponse, "Runner screenshot lacks its PNG image dimensions.")
        }
        let pixelWidth = data[16..<20].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let pixelHeight = data[20..<24].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard pixelWidth > 0, pixelHeight > 0,
              abs(Double(pixelWidth) - Double(pixelHeight) * width / height) <= 1 else {
            throw PhoneControlProblem(.malformedResponse, "Screenshot pixels do not match the full-screen orientation and aspect ratio.")
        }
    }
}

private struct SourceNode: Sendable {
    let type: String
    let identifier: String?
    let label: String?
    let name: String?
    let value: String?
    let rect: PhoneElementRect
    let enabled: Bool
    let focused: Bool
    let covered: Bool
    let children: [SourceNode]
    var isSecure: Bool { type == "XCUIElementTypeSecureTextField" }
    var containsSensitiveUI: Bool {
        isSecure || type == "XCUIElementTypeAlert" || children.contains(where: \.containsSensitiveUI)
    }

    init(_ json: JSONValue) throws {
        guard let type = json["type"]?.string,
              let x = json["rect"]?["x"]?.number, let y = json["rect"]?["y"]?.number,
              let width = json["rect"]?["width"]?.number, let height = json["rect"]?["height"]?.number,
              [x, y, width, height].allSatisfy(\.isFinite) else {
            throw PhoneControlProblem(.malformedResponse, "Source tree contains a node without its type or frame.")
        }
        self.type = type
        identifier = json["rawIdentifier"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        label = json["label"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        name = json["name"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        value = json["value"]?.string
        rect = PhoneElementRect(x: x, y: y, width: width, height: height)
        enabled = json["isEnabled"]?.bool ?? true
        focused = json["isFocused"]?.bool ?? false
        covered = json["isCovered"]?.bool ?? false
        children = try (json["children"]?.array ?? []).map(SourceNode.init)
    }

    var alertLabel: String? { label ?? name ?? value.flatMap { $0.isEmpty ? nil : $0 } }

    var alertText: String {
        var text: [String] = []
        func walk(_ node: SourceNode) {
            if node.type == "XCUIElementTypeButton" { return }
            if node.type == "XCUIElementTypeStaticText" || node.type == "XCUIElementTypeTextView",
               let label = node.alertLabel, !text.contains(label) {
                text.append(label)
            }
            for child in node.children { walk(child) }
        }
        for child in children { walk(child) }
        return text.isEmpty ? alertLabel ?? "" : text.joined(separator: "\n")
    }

    var predicate: String {
        makePredicate(forPageAnchor: false)
    }

    var pageAnchorPredicate: String {
        pageAnchorPredicate(region: nil)
    }

    func pageAnchorPredicate(region: PhoneElementRect? = nil) -> String {
        makePredicate(forPageAnchor: true, region: region)
    }

    private func makePredicate(forPageAnchor: Bool, region: PhoneElementRect? = nil) -> String {
        var terms = ["type == \(Self.literal(type))"]
        terms.append(forPageAnchor ? "visible == true" : "enabled == true")
        if let identifier { terms.append("rawIdentifier == \(Self.literal(identifier))") }
        else if let label { terms.append("label == \(Self.literal(label))") }
        // A reference is to this observed appearance, not whichever row later reuses its label.
        if let label, identifier != nil { terms.append("label == \(Self.literal(label))") }
        if let value, !isSecure { terms.append("value == \(Self.literal(value))") }
        if !forPageAnchor {
            terms.append(contentsOf: ["rect.x == \(rect.x)", "rect.y == \(rect.y)",
                                      "rect.width == \(rect.width)", "rect.height == \(rect.height)"])
        }
        if forPageAnchor, let region {
            terms.append(contentsOf: [
                "rect.x + rect.width / 2.0 >= \(region.x)",
                "rect.x + rect.width / 2.0 <= \(region.x + region.width)",
                "rect.y + rect.height / 2.0 >= \(region.y)",
                "rect.y + rect.height / 2.0 <= \(region.y + region.height)",
            ])
        }
        return terms.joined(separator: " AND ")
    }

    func semanticallyEquals(_ other: SourceNode, includingGeometry: Bool = false) -> Bool {
        if includingGeometry && (rect != other.rect || covered != other.covered) { return false }
        let leftValue = isSecure ? nil : value
        let rightValue = other.isSecure ? nil : other.value
        return type == other.type && identifier == other.identifier && label == other.label
            && leftValue == rightValue && enabled == other.enabled
            && children.count == other.children.count
            && zip(children, other.children).allSatisfy { $0.semanticallyEquals($1, includingGeometry: includingGeometry) }
    }

    private static func literal(_ value: String) -> String {
        // NSPredicate rejects a raw line feed inside a quoted string literal.
        "'" + value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "\\n") + "'"
    }
}

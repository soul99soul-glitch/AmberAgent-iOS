import AppKit
import ApplicationServices
import Carbon

extension ContinuousClock.Instant {
    var elapsedMs: Int {
        let parts = duration(to: .now).components
        return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
    }
}

// Registered before dispatch. The callback and disposal both run on the main loop.
@MainActor private final class MacUISettle {
    private var observer: AXObserver?
    private var lastEvent: ContinuousClock.Instant?

    init(pid: pid_t?) {
        guard let pid, AXIsProcessTrusted() else { return }
        var value: AXObserver?
        guard AXObserverCreate(pid, { _, _, _, context in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<MacUISettle>.fromOpaque(context).takeUnretainedValue().lastEvent = .now
            }
        }, &value) == .success, let value else { return }
        observer = value
        let app = AXUIElementCreateApplication(pid)
        for event in [kAXValueChangedNotification, kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification,
                      kAXSelectedChildrenChangedNotification, kAXWindowCreatedNotification, kAXLayoutChangedNotification] {
            AXObserverAddNotification(value, app, event as CFString, Unmanaged.passUnretained(self).toOpaque())
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(value), .commonModes)
    }

    func close() {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil
    }

    func wait(service: DesktopMacUIService, previous: MacUIFrame?) async throws {
        let start = ContinuousClock.now
        var pixels: [UInt8]?
        while start.elapsedMs < 1500 {
            try service.checkStep()
            if let lastEvent {
                if start.elapsedMs >= 120 && lastEvent.elapsedMs >= 120 { return }
            } else if let previous, previous.display == nil, previous.maskCoverage == "complete",
                      CGPreflightScreenCaptureAccess(), let current = try? await service.thumbnail(previous) {
                if let pixels, zip(current, pixels).reduce(0, { $0 + abs(Int($1.0) - Int($1.1)) }) < current.count * 2,
                   start.elapsedMs >= 120, self.lastEvent == nil { return }
                pixels = current
            } else if start.elapsedMs >= 120 { return }
            try await Task.sleep(for: .milliseconds(min(60, max(1, 1500 - start.elapsedMs))))
        }
    }
}

struct MacUILiveOutput: Sendable {
    let id: String
    let envelope: String
    let lines: String
    let image: String?
}

extension DesktopMacUIService {
    fileprivate func thumbnail(_ previous: MacUIFrame) async throws -> [UInt8] {
        let (image, _) = try await capture(previous, maxEdge: 80)
        var bytes = [UInt8](repeating: 0, count: 48 * 32)
        try bytes.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(data: buffer.baseAddress, width: 48, height: 32, bitsPerComponent: 8,
                                      bytesPerRow: 48, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            else { throw MacUIError.capture_failed }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 48, height: 32))
        }
        return bytes
    }

    func receipt(_ status: String, error: MacUIError? = nil, fresh: Bool = true, verified: Bool = false) throws -> String {
        var fields: [String: Any] = ["ok":error == nil, "status":status, "via":lastVia,
            "verification":verified ? "verified" : "unverified", "effect":lastVia.isEmpty ? "none" : "dispatched",
            "fresh_observation_available":fresh && frame != nil]
        fields["code"] = error?.rawValue
        if fresh { fields["snapshot_id"] = frame?.id }
        var counters = try DesktopMacUITools.object(String(decoding: JSONEncoder().encode(metrics), as: UTF8.self))
        counters["run_share"] = metrics.runShare
        counters["decision_step_share"] = metrics.decisionStepShare
        counters["decision_acceptance"] = Double(metrics.decisionAppliedSteps) / Double(max(1, metrics.decisionRequests))
        fields["metrics"] = counters
        lastReceipt = try DesktopMacUITools.json(fields)
        return lastReceipt
    }

    func liveOutput() throws -> MacUILiveOutput? {
        guard var frame, let receipt = try? DesktopMacUITools.object(lastReceipt),
              receipt["snapshot_id"] as? String == frame.id else { return nil }
        frame.includeWindows = lastDeliveredWindows != frame.windows
        let nodes = frame.tree.rows.map(\.node)
        frame.changed = frame.tree.rows.enumerated().compactMap { index, row in
            lastDeliveredWindow == frame.window?.id && lastDeliveredNodes.indices.contains(index) && lastDeliveredNodes[index] == row.node ? nil : row.ref
        }
        let (text, image) = try frame.output(front: frame.windows.first(where: { $0.pid == frame.frontPID })?.bundle, warnings: frame.warnings)
        var envelope = try DesktopMacUITools.object(text)
        envelope.merge(receipt) { _, new in new }
        lastDeliveredWindow = frame.window?.id
        lastDeliveredWindows = frame.windows
        lastDeliveredNodes = nodes
        return try MacUILiveOutput(id: frame.id, envelope: DesktopMacUITools.json(envelope), lines: frame.lines, image: image)
    }

    func performStep(_ prepared: DesktopMacUITools.Prepared, approved: Bool, automatic: Bool, decisionGeneration: Int? = nil) async throws {
        let previous = frame
        let observer = MacUISettle(pid: previous?.window?.pid)
        defer { observer.close() }
        if automatic {
            writeAllowed = { [weak self] in
                guard let self, canPerform(prepared.level) else { return false }
                if case .window(let plan) = prepared, plan.finalCommit && !canPerform(.l3) { return false }
                return decisionGeneration == nil || decision?.generation == decisionGeneration
            }
        }
        defer { writeAllowed = nil }
        try checkStep()
        let start = ContinuousClock.now
        lastVia = try await act(prepared, approved: approved)
        metrics.actMs += start.elapsedMs
        metrics.totalSteps += 1
        writeAllowed = nil
        let settle = ContinuousClock.now
        try await observer.wait(service: self, previous: previous)
        metrics.settleMs += settle.elapsedMs
        try checkStep()
        // An already dispatched action must never become a retryable error on observation failure.
        switch prepared {
        case .window(let plan):
            let scope = try DesktopMacUITools.Observation(DesktopMacUITools.json(["window_id": plan.window.id]))
            try await snapshot(scope, allowEmpty: true, expectedWindow: plan.window)
        case .launch(_, let bundle):
            try await snapshot(.init("{}"), allowEmpty: true, launchedBundle: bundle)
        }
    }
}

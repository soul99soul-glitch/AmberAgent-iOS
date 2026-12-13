import AppKit
import Dispatch
import Foundation

@MainActor
protocol DesktopWidgetWebClient: AnyObject {
    var isActive: Bool { get }
    var isVisible: Bool { get }
    var canSnapshot: Bool { get }
    func mount()
    func captureSnapshot(_ completion: @escaping @MainActor (NSImage?) -> Void)
    func suspend(with image: NSImage)
}

/// Process-wide macOS WebView pool shared across all open windows (§3.2).
/// Enforces the exact same budget, LRU, 2-second offscreen grace, protected-state,
/// in-flight snapshot reservation, and memory-pressure eviction rules as `IOSWidgetPreviewPool`.
@MainActor
final class DesktopWidgetWebPool {
    static let shared = DesktopWidgetWebPool(installMemoryPressureMonitor: true)
    static let maxLiveWebViews = 4
    static let defaultOffscreenGraceNanoseconds: UInt64 = 2_000_000_000

    private let offscreenGraceNanoseconds: UInt64

    // Oldest interaction first. A snapshot in flight still occupies its slot.
    private var residents: [any DesktopWidgetWebClient] = []
    private var waiting: [any DesktopWidgetWebClient] = []
    private var pressureTargets: Set<ObjectIdentifier> = []
    private var failedSnapshots: Set<ObjectIdentifier> = []
    private var offscreenGraceTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var capturing: (any DesktopWidgetWebClient)?
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    var residentCount: Int { residents.count }
    var waitingCount: Int { waiting.count }

    init(
        offscreenGraceNanoseconds: UInt64 = DesktopWidgetWebPool.defaultOffscreenGraceNanoseconds,
        installMemoryPressureMonitor: Bool = false
    ) {
        self.offscreenGraceNanoseconds = offscreenGraceNanoseconds
        if installMemoryPressureMonitor {
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
            source.setEventHandler { [weak self] in
                Task { @MainActor in
                    self?.handleMemoryPressure()
                }
            }
            source.resume()
            self.memoryPressureSource = source
        }
    }

    func request(_ client: any DesktopWidgetWebClient) {
        let id = ObjectIdentifier(client)
        cancelOffscreenGrace(for: id)
        pressureTargets.remove(id)
        failedSnapshots.removeAll()
        if let index = residents.firstIndex(where: { $0 === client }) {
            residents.append(residents.remove(at: index))
        } else if !waiting.contains(where: { $0 === client }) {
            waiting.append(client)
        }
        reconcile()
    }

    func remove(_ client: any DesktopWidgetWebClient) {
        let id = ObjectIdentifier(client)
        cancelOffscreenGrace(for: id)
        residents.removeAll { $0 === client }
        waiting.removeAll { $0 === client }
        pressureTargets.remove(id)
        failedSnapshots.remove(id)
        if capturing === client { capturing = nil }
        reconcile()
    }

    func handleMemoryPressure() {
        failedSnapshots.removeAll()
        pressureTargets = Set(residents.filter { !$0.isActive }.map(ObjectIdentifier.init))
        // Keep queued demand for views currently visible to the user.
        waiting.removeAll { !$0.isActive && !$0.isVisible }
        reconcile()
    }

    func didRender(_ client: any DesktopWidgetWebClient) {
        failedSnapshots.remove(ObjectIdentifier(client))
        reconcile()
    }

    func reconcile() {
        while residents.count < Self.maxLiveWebViews, let next = nextRequest {
            waiting.removeAll { $0 === next }
            residents.append(next)
            next.mount()
        }
        syncOffscreenGraceTimers()
        guard capturing == nil, let victim = nextVictim else { return }
        capturing = victim
        victim.captureSnapshot { [weak self, weak victim] image in
            guard let self, let victim, capturing === victim else { return }
            capturing = nil
            // Re-verify priority after async exportState + takeSnapshot; focus/visibility may have changed.
            if nextVictim === victim {
                let id = ObjectIdentifier(victim)
                if let image {
                    victim.suspend(with: image)
                    residents.removeAll { $0 === victim }
                    pressureTargets.remove(id)
                    cancelOffscreenGrace(for: id)
                } else {
                    failedSnapshots.insert(id)
                    cancelOffscreenGrace(for: id)
                }
            }
            reconcile()
        }
    }

    private func syncOffscreenGraceTimers() {
        let activeResidentIDs = Set(residents.map(ObjectIdentifier.init))
        for id in Array(offscreenGraceTasks.keys) where !activeResidentIDs.contains(id) {
            cancelOffscreenGrace(for: id)
        }
        for client in residents {
            let id = ObjectIdentifier(client)
            let eligibleForOffscreenFreeze = !client.isActive
                && !client.isVisible
                && client.canSnapshot
                && !pressureTargets.contains(id)
                && !failedSnapshots.contains(id)
            if !eligibleForOffscreenFreeze {
                cancelOffscreenGrace(for: id)
                continue
            }
            guard offscreenGraceTasks[id] == nil else { continue }
            let delay = offscreenGraceNanoseconds
            offscreenGraceTasks[id] = Task { @MainActor [weak self, weak client] in
                do {
                    try await Task.sleep(nanoseconds: delay)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self, let client else { return }
                let cid = ObjectIdentifier(client)
                self.offscreenGraceTasks.removeValue(forKey: cid)
                guard self.residents.contains(where: { $0 === client }),
                      !client.isActive,
                      !client.isVisible,
                      client.canSnapshot,
                      !self.failedSnapshots.contains(cid) else { return }
                self.pressureTargets.insert(cid)
                self.reconcile()
            }
        }
    }

    private func cancelOffscreenGrace(for id: ObjectIdentifier) {
        offscreenGraceTasks.removeValue(forKey: id)?.cancel()
    }

    private var nextRequest: (any DesktopWidgetWebClient)? {
        waiting.first(where: \.isActive) ?? waiting.first(where: \.isVisible) ?? waiting.first
    }

    private var nextVictim: (any DesktopWidgetWebClient)? {
        guard !pressureTargets.isEmpty || !waiting.isEmpty else { return nil }
        let candidates = residents.filter {
            !$0.isActive && $0.canSnapshot && !failedSnapshots.contains(ObjectIdentifier($0))
        }
        if let pressure = candidates.first(where: { pressureTargets.contains(ObjectIdentifier($0)) }) {
            return pressure
        }
        guard let nextRequest else { return nil }
        if nextRequest.isActive || nextRequest.isVisible { return candidates.first }
        return candidates.first { !$0.isVisible }
    }
}

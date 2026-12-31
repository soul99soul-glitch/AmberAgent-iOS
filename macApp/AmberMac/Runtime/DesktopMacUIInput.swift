import AppKit
import Carbon

/// One lease per action, one persistent handoff latch per run. No AppKit or AX calls under the lock.
final class DesktopMacUIInput: @unchecked Sendable {
    enum Phase { case idle, armed, executing, yielded }
    private static let lock = NSLock()
    private nonisolated(unsafe) static weak var writer: DesktopMacUIInput?
    private var phase = Phase.idle
    private var token: Int64 = 0
    private var failure: MacUIError?
    private var pressed: [(Int, () -> Void)] = []
    private var moves: [(Double, CGFloat, CGFloat)] = []
    private var loop: CFRunLoop?
    private var continuous = false
    func keepMonitor(_ value: Bool) {
        Self.lock.withLock {
            continuous = value
            if !value, phase == .idle { stopMonitor() }
        }
    }

    private var sent = false
    var yielded: Bool { Self.lock.withLock { failure == .user_yielded } }
    var partial: Bool { Self.lock.withLock { sent } }

    func arm() throws -> Int64 {
        try Self.lock.withLock {
            if let failure { throw failure }
            guard Self.writer == nil else { throw MacUIError.busy }
            Self.writer = self
            phase = .armed
            token = .random(in: 1 ... .max)
            sent = false
            if !continuous { moves.removeAll() }
            return token
        }
    }

    func begin(_ id: Int64) throws {
        try Self.lock.withLock {
            if let failure { throw failure }
            guard token == id, phase == .armed else { throw MacUIError.cancelled }
            phase = .executing
        }
    }

    func check() throws {
        try Self.lock.withLock {
            if let failure { throw failure }
            if Task.isCancelled { throw MacUIError.cancelled }
        }
    }

    func commit(_ id: Int64, down: Int? = nil, release: (() -> Void)? = nil,
                up: Int? = nil, _ send: () -> Void) throws {
        try Self.lock.withLock {
            if let failure { throw failure }
            guard phase == .executing, token == id, !Task.isCancelled else { throw MacUIError.cancelled }
            if let down, let release { pressed.append((down, release)) }
            if let up {
                guard let index = pressed.lastIndex(where: { $0.0 == up }) else { throw MacUIError.cancelled }
                pressed.remove(at: index)
            }
            sent = true
            send()
        }
    }

    private func releaseAll() {
        for entry in pressed.reversed() { entry.1() }
        pressed.removeAll()
        if !continuous || failure != nil { stopMonitor() }
    }

    private func stopMonitor() {
        if let loop { CFRunLoopStop(loop); self.loop = nil }
    }

    private func interrupt(_ reason: MacUIError) {
        guard failure == nil else { return }
        failure = reason
        phase = .yielded
        releaseAll()
    }

    func cancel(_ reason: MacUIError) {
        Self.lock.withLock { interrupt(reason) }
    }

    // Only the active lease can report partial delivery. Errors before arm() have no side effects.
    struct DispatchFailure: Error {
        let reason: MacUIError
        let partial: Bool
        var predicate: MacUITargetFailure?
    }

    @MainActor func dispatch(_ operation: () async throws -> String) async throws -> String {
        do {
            return try await withTaskCancellationHandler(operation: operation, onCancel: { self.cancel(.cancelled) })
        } catch {
            if !partial, !yielded, error is MacUILocationFailure { throw error }
            let reason = yielded ? MacUIError.user_yielded :
                (error as? MacUIError ?? (Task.isCancelled ? .cancelled : .target_changed))
            throw DispatchFailure(reason: reason, partial: partial, predicate: error as? MacUITargetFailure)
        }
    }

    func finish(_ id: Int64) {
        Self.lock.withLock {
            guard token == id, Self.writer === self else { return }
            releaseAll()
            token = 0
            Self.writer = nil
            if failure == nil { phase = .idle }
        }
    }

    func observe(_ id: Int64, tag: Int64, pid: Int64, escape: Bool, dx: CGFloat, dy: CGFloat, time: Double, source: CFRunLoop? = nil) {
        Self.lock.withLock {
            if let source {
                guard source === loop else { return }
            } else if id != token { return }
            // Live taps are authenticated by their source above. Between leases the
            // continuous monitor still owns takeover, including launch verification.
            guard phase == .executing || continuous else { return }
            if tag != 0 && pid == Int64(getpid()) && (tag == token || continuous) { return }
            if escape { interrupt(.user_yielded); return }
            moves.removeAll { time - $0.0 > 0.150 }
            moves.append((time, dx, dy))
            var x: CGFloat = 0, y: CGFloat = 0
            for move in moves { x += move.1; y += move.2 }
            if hypot(x,y) >= 48 { interrupt(.user_yielded) }
        }
    }

    private final class Monitor: @unchecked Sendable {
        let input: DesktopMacUIInput
        let loop: CFRunLoop
        init(_ input: DesktopMacUIInput, _ loop: CFRunLoop) { self.input = input; self.loop = loop }
        func handle(_ type: CGEventType, event: CGEvent) {
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                DesktopMacUIInput.lock.withLock {
                    if input.loop === loop { input.interrupt(.monitor_unavailable) }
                }
                return
            }
            let key = type == .keyDown
            if key && event.getIntegerValueField(.keyboardEventKeycode) != 53 { return }
            input.observe(0, tag: event.getIntegerValueField(.eventSourceUserData),
                          pid: event.getIntegerValueField(.eventSourceUnixProcessID), escape: key,
                          dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY),
                          time: Double(event.timestamp) / 1e9, source: loop)
        }
    }

    func installMonitor(_ id: Int64) async throws {
        guard CGPreflightListenEventAccess() else { throw MacUIError.monitor_unavailable }
        if Self.lock.withLock({ continuous && loop != nil }) { try begin(id); return }
        let ready: Bool = await withCheckedContinuation { continuation in
            Thread.detachNewThread { [self] in
                let context = Monitor(self, CFRunLoopGetCurrent()!)
                let pointer = Unmanaged.passUnretained(context).toOpaque()
                var taps = [CFMachPort]()
                defer {
                    for tap in taps { CFMachPortInvalidate(tap) }
                    withExtendedLifetime(context) {}
                }
                let groups: [[CGEventType]] = [[.keyDown],[.mouseMoved,.leftMouseDragged,.rightMouseDragged,.otherMouseDragged]]
                let current = CFRunLoopGetCurrent()!
                for group in groups {
                    let mask = group.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
                    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                        options: .listenOnly, eventsOfInterest: mask, callback: { _, type, event, data in
                            if let data { Unmanaged<Monitor>.fromOpaque(data).takeUnretainedValue().handle(type, event: event) }
                            return Unmanaged.passUnretained(event)
                        }, userInfo: pointer),
                        let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { continuation.resume(returning: false); return }
                    taps.append(tap)
                    CFRunLoopAddSource(current, source, .commonModes)
                    CGEvent.tapEnable(tap: tap, enable: true)
                    guard CGEvent.tapIsEnabled(tap: tap) else { continuation.resume(returning: false); return }
                }
                let active = Self.lock.withLock {
                    guard phase == .armed, token == id else { return false }
                    loop = current
                    return true
                }
                continuation.resume(returning: active)
                if active {
                    while Self.lock.withLock({ loop === current && failure == nil }) {
                        CFRunLoopRunInMode(.defaultMode, 0.25, false)
                    }
                }
            }
        }
        try check()
        guard ready else { throw MacUIError.monitor_unavailable }
        try begin(id)
    }

    private static func post(_ event: CGEvent, tag: Int64) {
        event.setIntegerValueField(.eventSourceUserData, value: tag)
        event.post(tap: .cghidEventTap)
    }

    func mouse(_ id: Int64, at point: CGPoint, right: Bool, count: Int64, down: Bool) throws {
        let button: CGMouseButton = right ? .right : .left
        let type: CGEventType = right ? (down ? .rightMouseDown : .rightMouseUp) : (down ? .leftMouseDown : .leftMouseUp)
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        else { throw MacUIError.post_denied }
        event.setIntegerValueField(.mouseEventClickState, value: count)
        if down {
            guard !CGEventSource.buttonState(.combinedSessionState, button: button),
                  let up = CGEvent(mouseEventSource: nil, mouseType: right ? .rightMouseUp : .leftMouseUp,
                                   mouseCursorPosition: point, mouseButton: button) else { throw MacUIError.busy }
            try commit(id, down: -1, release: {
                up.location = CGEvent(source: nil)?.location ?? point
                Self.post(up, tag: id)
            }) { Self.post(event, tag: id) }
        } else {
            try commit(id, up: -1) { Self.post(event, tag: id) }
        }
    }

    func drag(_ id: Int64, point: CGPoint) throws {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged,
            mouseCursorPosition: point, mouseButton: .left) else { throw MacUIError.post_denied }
        try commit(id) { Self.post(event, tag: id) }
    }

    func scroll(_ id: Int64, at point: CGPoint, dx: Int32, dy: Int32) throws {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                  wheel1: -dy, wheel2: -dx, wheel3: 0) else { throw MacUIError.post_denied }
        event.location = point
        try commit(id) { Self.post(event, tag: id) }
    }

    static let namedKeys: [String: CGKeyCode] = [
        "return":36,"tab":48,"space":49,"delete":51,"left":123,"right":124,"down":125,"up":126,
        "escape":53,"home":115,"end":119,"pageup":116,"pagedown":121,
        "f1":122,"f2":120,"f3":99,"f4":118,"f5":96,"f6":97,"f7":98,"f8":100,"f9":101,"f10":109,"f11":103,"f12":111
    ]

    @MainActor static func keyCode(_ key: String) throws -> CGKeyCode {
        if let code = namedKeys[key] { return code }
        let source = TISCopyCurrentKeyboardLayoutInputSource().takeRetainedValue()
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { throw MacUIError.unsupported_action }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue()
        defer { withExtendedLifetime(source) {} }
        let layout = UnsafeRawPointer(CFDataGetBytePtr(data)!).assumingMemoryBound(to: UCKeyboardLayout.self)
        for code in 0..<128 {
            var dead: UInt32 = 0, length = 0
            var chars = [UniChar](repeating: 0, count: 8)
            if UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                              UInt32(kUCKeyTranslateNoDeadKeysMask),
                              &dead, chars.count, &length, &chars) == noErr,
               String(decoding: chars.prefix(length), as: UTF16.self) == key { return CGKeyCode(code) }
        }
        throw MacUIError.unsupported_action
    }

    func key(_ id: Int64, code: CGKeyCode, flags: CGEventFlags, text: [UInt16] = []) throws {
        guard !CGEventSource.keyState(.combinedSessionState, key: code),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else { throw MacUIError.busy }
        down.flags = flags
        up.flags = flags
        if !text.isEmpty { down.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text) }
        try commit(id, down: Int(code), release: { Self.post(up, tag: id) }) { Self.post(down, tag: id) }
        try commit(id, up: Int(code)) { Self.post(up, tag: id) }
    }
}

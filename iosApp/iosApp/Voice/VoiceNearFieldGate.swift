import AVFoundation
import Foundation
import OSLog

enum CompanionNearFieldMode: String, Codable, CaseIterable, Sendable {
    case off, agcOff, nearFieldGate
    #if os(iOS)
    case voiceLock
    #endif

    var usesGate: Bool { self != .off && self != .agcOff }

    var title: String {
        switch self {
        case .off: "关闭"
        case .agcOff: "仅关自动增益"
        case .nearFieldGate: "近场门控"
        #if os(iOS)
        case .voiceLock: "主人声纹"
        #endif
        }
    }
}

/// One instance per input node, used only on the engine's owning executor.
struct VoiceGainPolicy {
    private var original: Bool?

    mutating func target(mode: CompanionNearFieldMode, processing: Bool, current: Bool) -> Bool? {
        guard processing else { return nil }
        if mode == .off {
            defer { original = nil }
            return original
        }
        if original == nil { original = current }
        return false
    }

    mutating func apply(_ mode: CompanionNearFieldMode, to node: AVAudioInputNode) {
        guard mode != .off || original != nil, node.isVoiceProcessingEnabled else { return }
        let before = node.isVoiceProcessingAGCEnabled
        guard let desired = target(mode: mode, processing: true, current: before) else { return }
        if before != desired { node.isVoiceProcessingAGCEnabled = desired }
        let actual = node.isVoiceProcessingAGCEnabled
        Logger(subsystem: "app.amber", category: "Voice").debug("VP on, AGC \(before) -> \(actual), mode \(mode.rawValue)")
    }
}

/// A fixed delay keeps the sample clock continuous. Opening the gate unmasks the
/// preceding 100 ms without replaying any samples or lengthening a packet.
struct VoiceNearFieldGate: Sendable {
    private var delay = [Float]()
    private var cursor = 0
    private var remaining = 0
    private var noise: Float = 0.003

    mutating func reset() { self = Self() }

    mutating func filter(_ samples: inout [Float], sampleRate: Double) {
        guard sampleRate > 0, !samples.isEmpty else { return }
        let preRoll = max(1, Int(sampleRate * 0.1))
        if delay.count != preRoll {
            reset()
            delay = Array(repeating: 0, count: preRoll)
        }
        // Split long hardware buffers, keeping the last window comparable in size.
        let windows = max(1, Int((Double(samples.count) / (0.02 * sampleRate)).rounded()))
        for index in 0..<windows {
            let start = index * samples.count / windows
            let end = (index + 1) * samples.count / windows
            var energy: Float = 0
            var crossings = 0
            var previous = samples[start]
            for i in start..<end {
                let value = samples[i]
                energy += value * value
                if (previous < 0) != (value < 0) { crossings += 1 }
                previous = value
            }
            let count = Float(end - start)
            let rms = sqrt(energy / count)
            let zcr = Float(crossings) / count * Float(sampleRate / 16_000)
            let threshold = max(0.018, 3 * noise)
            if rms >= threshold && (0.008...0.40).contains(zcr) {
                remaining = end - start + preRoll + Int(sampleRate * 0.42)
            } else if remaining == 0 && rms < 0.012 {
                // Approx. four seconds to follow quiet background, never loud bursts.
                noise += (rms - noise) * count / Float(4 * sampleRate)
            }
            for i in start..<end {
                let input = samples[i]
                samples[i] = remaining > 0 ? delay[cursor] : 0
                delay[cursor] = input
                if remaining > 0 { remaining -= 1 }
                cursor += 1
                if cursor == preRoll { cursor = 0 }
            }
        }
    }

    /// Only normal push-to-talk release drains speech. Muting and cancellation discard it.
    mutating func finish() -> [Float] {
        defer { reset() }
        let count = min(delay.count, remaining)
        return (0..<count).map { delay[(cursor + $0) % delay.count] }
    }

    mutating func filterPCM16k(_ data: Data) -> Data {
        var samples = data.withUnsafeBytes { bytes in
            bytes.bindMemory(to: Int16.self).map { Float($0) / 32768 }
        }
        filter(&samples, sampleRate: 16_000)
        return samples.map { Int16(clamping: Int($0 * 32768)) }.withUnsafeBytes { Data($0) }
    }
}

/// All resampling, enrollment, inference and gating happen on the same serial queue.
struct VoiceCaptureFilter {
    var gate = VoiceNearFieldGate()
    #if os(iOS)
    private(set) var denoiser: VoiceLockDenoiser?
    #endif

    mutating func reset(mode: CompanionNearFieldMode) throws {
        gate.reset()
        #if os(iOS)
        if mode == .voiceLock {
            if let denoiser { denoiser.reset() }
            else { denoiser = try VoiceLockDenoiser() }
        } else {
            denoiser = nil
        }
        #endif
    }

    mutating func filterPCM16k(_ data: Data) -> Data {
        #if os(iOS)
        if let denoiser {
            var output = denoiser.run(data)
            gate.filter(&output, sampleRate: 16_000)
            return output.map { Int16(clamping: Int($0 * 32768)) }.withUnsafeBytes { Data($0) }
        }
        #endif
        return gate.filterPCM16k(data)
    }

    mutating func finish() -> [Float] {
        #if os(iOS)
        if let denoiser {
            var output = denoiser.finish()
            gate.filter(&output, sampleRate: 16_000)
            return output + gate.finish()
        }
        #endif
        return gate.finish()
    }
}

/// The lock protects admission only. The serial queue owns the delay line.
/// Bound both queued input and completed buffers awaiting delivery on main.
final class VoiceCaptureStream: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.amber.voice.capture", qos: .userInitiated)
    private let lock = NSLock()
    private var epoch = 0
    private var tap = 0
    private var muted = false
    private var mode: CompanionNearFieldMode = .off
    private var pending = 0
    private var filter = VoiceCaptureFilter()

    @discardableResult
    func reset(muted: Bool? = nil, mode: CompanionNearFieldMode? = nil, replacingTap: Bool = false) -> Int {
        lock.withLock {
            epoch &+= 1
            if replacingTap { tap &+= 1 }
            if let muted { self.muted = muted }
            if let mode { self.mode = mode }
            let requested = self.mode
            let ticket = epoch
            queue.async {
                guard !requested.usesGate || self.lock.withLock({ ticket == self.epoch }) else { return }
                do {
                    try self.filter.reset(mode: requested)
                } catch {
                    #if os(iOS)
                    // The empty denoiser slot still uses the near-field gate. Never run auto-lock.
                    DispatchQueue.main.async {
                        guard self.lock.withLock({ ticket == self.epoch }) else { return }
                        NotificationCenter.default.post(name: VoiceLockDenoiser.unavailable, object: nil)
                    }
                    #endif
                }
            }
            return tap
        }
    }

    func ticket(for tap: Int) -> Int? {
        lock.withLock { !muted && self.tap == tap ? epoch : nil }
    }

    /// Stop admitting new tap data before draining the accepted press in FIFO order.
    func finishPress(_ completion: @escaping @MainActor @Sendable ([Float]) -> Void) {
        let ticket = lock.withLock {
            muted = true
            return epoch
        }
        queue.async {
            let tail = self.lock.withLock({ ticket == self.epoch }) ? self.filter.finish() : []
            DispatchQueue.main.async {
                completion(self.lock.withLock({ ticket == self.epoch }) ? tail : [])
            }
        }
    }

    func submit(_ ticket: Int, process: @escaping @Sendable (inout VoiceCaptureFilter, Bool) -> (@MainActor @Sendable () -> Void)?) {
        // Enqueue before unlocking so finishPress cannot overtake a frame we admitted.
        lock.lock()
        defer { lock.unlock() }
        guard !muted, ticket == epoch, pending < 12 else { return }
        pending += 1
        let enabled = mode.usesGate
        queue.async {
            guard self.lock.withLock({ ticket == self.epoch }),
                  let deliver = process(&self.filter, enabled) else {
                self.lock.withLock { self.pending -= 1 }
                return
            }
            DispatchQueue.main.async {
                let current = self.lock.withLock {
                    self.pending -= 1
                    return ticket == self.epoch
                }
                if current { deliver() }
            }
        }
    }
}

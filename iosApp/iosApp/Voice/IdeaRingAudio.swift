import AVFoundation

// One instance per press. Feed ordered 220-byte payloads, without the 10-byte BLE header.
struct IdeaRingADPCM {
    private static let steps = [7,8,9,10,11,12,13,14,16,17,19,21,23,25,28,31,34,37,41,45,50,55,60,66,73,80,88,97,107,118,130,143,157,173,190,209,230,253,279,307,337,371,408,449,494,544,598,658,724,796,876,963,1060,1166,1282,1411,1552,1707,1878,2066,2272,2499,2749,3024,3327,3660,4026,4428,4871,5358,5894,6484,7132,7845,8630,9493,10442,11487,12635,13899,15289,16818,18500,20350,22385,24623,27086,29794,32767]
    private static let changes = [-1, -1, -1, -1, 2, 4, 6, 8]
    private var predictor = 0
    private var index = 0

    mutating func decode(_ payload: ArraySlice<UInt8>) -> [Int16]? {
        guard payload.count == 220 else { return nil }
        var pcm: [Int16] = []
        pcm.reserveCapacity(440)
        for byte in payload {
            pcm.append(sample(Int(byte >> 4)))
            pcm.append(sample(Int(byte & 15)))
        }
        return pcm
    }

    private mutating func sample(_ code: Int) -> Int16 {
        let step = Self.steps[index]
        var difference = step >> 3
        if code & 1 != 0 { difference += step >> 2 }
        if code & 2 != 0 { difference += step >> 1 }
        if code & 4 != 0 { difference += step }
        predictor = max(-32768, min(32767, predictor + (code < 8 ? difference : -difference)))
        index = max(0, min(88, index + Self.changes[code & 7]))
        return Int16(predictor)
    }
}

enum IdeaRingFrame: Equatable {
    case start, release, cancel, idle, malformed
    case audio(UInt32, [UInt8])

    init(_ data: Data) {
        let bytes = [UInt8](data)
        switch bytes {
        case [0, 9, 0x61, 0, 0]: self = .start
        case [0, 9, 0x61, 0, 5]: self = .cancel
        case [0, 9, 0x71, 4]: self = .release
        default:
            guard bytes.starts(with: [0, 9, 0x71]) else { self = .idle; return }
            guard bytes.count >= 4, bytes[3] == 8 else { self = .idle; return }
            guard bytes.count == 230, bytes[4] == 220, bytes[5] == 0 else {
                self = .malformed
                return
            }
            let sequence = data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 6, as: UInt32.self)) }
            self = .audio(sequence, Array(bytes.dropFirst(10)))
        }
    }
}

/// Hold a few packets for reordering, then skip holes without discarding the rest of the press.
final class IdeaRingTake {
    static let tailDelay = 0.5
    static let silenceLimit: TimeInterval = 6
    private let started: TimeInterval
    private var lastAudio: TimeInterval?
    private var release: TimeInterval?
    private var pending: [UInt32: [UInt8]] = [:]
    private var next: UInt32?
    private var decoder = IdeaRingADPCM()
    private var closed = false

    init(now: TimeInterval) { started = now }

    var deadline: TimeInterval {
        if let release { return release + Self.tailDelay }
        return min(started + 60, (lastAudio ?? started) + Self.silenceLimit)
    }

    var hasAudio: Bool { next != nil }
    var released: Bool { release != nil }

    func accept(_ frame: IdeaRingFrame, now: TimeInterval) -> [Int16]? {
        guard !closed, now < deadline else { return nil }
        switch frame {
        case .release:
            guard hasAudio else { closed = true; return nil }
            if release == nil { release = now }
        case let .audio(seq, bytes):
            guard bytes.count == 220, pending[seq] == nil else { return [] }
            // Unsigned distance keeps rollover in order and rejects already played packets.
            if let next, seq &- next >= 0x8000_0000 { return [] }
            if next == nil { next = seq }
            lastAudio = now
            pending[seq] = bytes
            return drain(flush: false)
        case .idle, .malformed: break
        case .start, .cancel:
            closed = true
            return nil
        }
        return []
    }

    private func drain(flush: Bool) -> [Int16] {
        var samples: [Int16] = []
        while let expected = next, !pending.isEmpty {
            var seq = expected
            if pending[expected] == nil {
                guard flush || pending.count >= 4,
                      let closest = pending.keys.min(by: { ($0 &- expected) < ($1 &- expected) }) else { break }
                seq = closest
            }
            guard let payload = pending.removeValue(forKey: seq), let pcm = decoder.decode(payload[...]) else { break }
            samples.append(contentsOf: pcm)
            next = seq &+ 1
        }
        return samples
    }

    /// Return any tail PCM exactly once, including on silence or unexpected link loss.
    func seal(now: TimeInterval, interrupted: Bool = false) -> [Int16]? {
        guard !closed, interrupted || now >= deadline else { return nil }
        closed = true
        return hasAudio ? drain(flush: true) : nil
    }
}

/// Reuse the converter across packet boundaries and drain its final buffered samples once.
final class IdeaRingResampler {
    private let converter: AVAudioConverter

    init?(pcm16: Bool = false) {
        guard let source = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 8000, channels: 1, interleaved: false),
              let target = AVAudioFormat(commonFormat: pcm16 ? .pcmFormatInt16 : .pcmFormatFloat32,
                                           sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target) else { return nil }
        self.converter = converter
    }

    func feed(_ samples: [Int16], append: (AVAudioPCMBuffer) -> Void) -> Bool {
        guard let input = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = input.int16ChannelData?[0] else { return false }
        input.frameLength = input.frameCapacity
        channel.update(from: samples, count: samples.count)
        return convert(input, append: append)
    }

    func finish(append: (AVAudioPCMBuffer) -> Void) -> Bool { convert(nil, append: append) }

    private func convert(_ input: AVAudioPCMBuffer?, append: (AVAudioPCMBuffer) -> Void) -> Bool {
        var consumed = false
        while true {
            guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                    frameCapacity: (input?.frameLength ?? 0) * 2 + 256) else { return false }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                guard let input else { state.pointee = .endOfStream; return nil }
                guard !consumed else { state.pointee = .noDataNow; return nil }
                consumed = true
                state.pointee = .haveData
                return input
            }
            guard error == nil, status != .error else { return false }
            if output.frameLength > 0 { append(output) }
            if status == .endOfStream { return input == nil }
            if status == .inputRanDry { return input != nil && consumed }
            guard output.frameLength > 0 else { return false }
        }
    }
}

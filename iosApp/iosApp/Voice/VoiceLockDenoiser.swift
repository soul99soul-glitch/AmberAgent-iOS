#if os(iOS)
import AVFoundation
import SherpaOnnxC

/// Owned exclusively by the capture queue. No instance is usable before PCM enrollment succeeds.
final class VoiceLockDenoiser {
    private let handle: OpaquePointer
    private var pending = [Float]()
    private var converter = GeminiTranscribePCM16kChunker()
    static let block = 640
    static let unavailable = Notification.Name("AmberVoiceLockUnavailable")

    convenience init(files: VoiceLockFiles = .local) throws {
        let sample = try VoiceLockFiles.readSample(files.sample)
        for model in VoiceLockFiles.models {
            try VoiceLockFiles.verify(files.directory.appending(path: model.name), model: model)
        }
        try self.init(directory: files.directory, sample: sample)
    }

    init(directory: URL, sample: [Float]) throws {
        try VoiceLockFiles.validate(sample)
        let enroll = directory.appending(path: VoiceLockFiles.models[0].name)
        let chunk = directory.appending(path: VoiceLockFiles.models[1].name)
        let created = enroll.path.withCString { enrollment in
            chunk.path.withCString { streaming in
                "cpu".withCString { provider in
                    var config = SherpaOnnxOnlineSpeechDenoiserConfig()
                    config.model.voxlock = SherpaOnnxOfflineSpeechDenoiserVoxLockModelConfig()
                    config.model.voxlock.enroll_model = enrollment
                    config.model.voxlock.chunk_model = streaming
                    config.model.provider = provider
                    config.model.num_threads = 1
                    return SherpaOnnxCreateOnlineSpeechDenoiser(&config)
                }
            }
        }
        guard let created else { throw VoiceLockError("无法加载声纹模型。") }
        guard SherpaOnnxOnlineSpeechDenoiserSetVoiceSample(created, sample, Int32(sample.count), 16_000) == 0 else {
            SherpaOnnxDestroyOnlineSpeechDenoiser(created)
            throw VoiceLockError("声纹注册失败，请重录样音。")
        }
        handle = created
    }

    deinit { SherpaOnnxDestroyOnlineSpeechDenoiser(handle) }

    func reset() {
        pending.removeAll(keepingCapacity: true)
        converter.reset()
        // v2.0.4 keeps the explicitly enrolled voice across Reset and Flush.
        SherpaOnnxOnlineSpeechDenoiserReset(handle)
    }

    func run(_ buffer: AVAudioPCMBuffer) -> [Float] { run(converter.convertToPCM16k(buffer)) }

    func run(_ pcm: Data) -> [Float] {
        pcm.withUnsafeBytes { bytes in
            pending.append(contentsOf: bytes.bindMemory(to: Int16.self).lazy.map { Float($0) / 32768 })
        }
        var output = [Float]()
        while pending.count >= Self.block {
            output += copy(SherpaOnnxOnlineSpeechDenoiserRun(handle, pending, Int32(Self.block), 16_000))
            pending.removeFirst(Self.block)
        }
        return output
    }

    func finish() -> [Float] {
        // For a whole utterance <= 256 samples sherpa Flush returns the input unchanged.
        // Complete the last inference block with zeros, then remove only that extra duration.
        let padding = pending.isEmpty ? 0 : Self.block - pending.count
        var tail = [Float]()
        if padding > 0 {
            pending += [Float](repeating: 0, count: padding)
            tail = copy(SherpaOnnxOnlineSpeechDenoiserRun(handle, pending, Int32(Self.block), 16_000))
        }
        pending.removeAll(keepingCapacity: true)
        converter.reset()
        tail += copy(SherpaOnnxOnlineSpeechDenoiserFlush(handle))
        return Array(tail.dropLast(padding))
    }

    private func copy(_ audio: UnsafePointer<SherpaOnnxDenoisedAudio>?) -> [Float] {
        guard let audio else { return [] }
        defer { SherpaOnnxDestroyDenoisedAudio(audio) }
        let chunk = audio.pointee
        guard chunk.sample_rate == 16_000, chunk.n > 0, let samples = chunk.samples else { return [] }
        return Array(UnsafeBufferPointer(start: samples, count: Int(chunk.n)))
    }
}
#endif

#if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
@preconcurrency import AVFoundation
import CTinyASR

/// Only one packed recognizer at a time. There is no suspension between loading and freeing the C handles.
actor TinyASREngine {
    static let shared = TinyASREngine()
    // Use a dedicated executor so native work is serial and Swift cancellation still reaches each PCM read.
    private nonisolated let queue = DispatchSerialQueue(label: "app.amber.offline-asr", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private static let threadCount: UInt32 = {
        var count: UInt32 = 0
        var size = MemoryLayout.size(ofValue: count)
        guard sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0, count > 0 else { return 2 }
        return count
    }()

    struct Transcript: Encodable, Sendable {
        struct Segment: Encodable {
            let start, end: Double
            let text: String
        }
        let language: String
        let segments: [Segment]
        var text: String { segments.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    func transcribe(_ url: URL, language: String = "auto", start: Double = 0, end: Double? = nil,
                    models: TinyASRModels = .shared) async throws -> Transcript {
        let installed = await models.installed()
        guard !installed.isEmpty, language == "auto" || installed.contains(language) else { throw TinyASRError.missing }
        try Task.checkCancellation()
        guard url.isFileURL, start.isFinite, start >= 0, end.map({ $0.isFinite && $0 > start }) ?? true else {
            throw TinyASRError("请检查文件和时间范围。")
        }
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw TinyASRError("未找到音轨。") }
        let range = try await track.load(.timeRange)
        let lower = max(start, range.start.seconds)
        let upper = min(range.end.seconds, end ?? range.end.seconds)
        guard lower.isFinite, upper.isFinite, upper > lower else { throw TinyASRError("时间范围超出音轨。") }
        try Task.checkCancellation()
        return try Self.recognize(asset, track, lower: lower, upper: upper, language: language, installed: installed, root: models.directory)
    }

    private static func recognize(_ asset: AVAsset, _ track: AVAssetTrack, lower: Double, upper: Double,
                                  language: String, installed: [String], root: URL) throws -> Transcript {
        var selected = language
        if selected == "auto" {
            selected = try Self.detect(asset, track, from: lower, until: upper, languages: installed, root: root)
        }
        guard let pack = TinyASRModels.packs[selected], tinyasr_version() == 10,
              let model = tinyasr_load_file(root.appending(path: pack.name).path,
                                            root.appending(path: "silero_vad.onnx").path, nil, 0)
        else { throw TinyASRError("无法加载离线模型，请重装语言包。") }
        defer { tinyasr_free(model) }
        tinyasr_set_threads(model, threadCount)
        _ = tinyasr_set_para_file(model, root.appending(path: "tinypar.tpar").path, nil, 0)
        guard let file = tinyasr_file_new(model, selected, 4, nil, 0) else { throw TinyASRError("无法启动离线转写。") }
        defer { tinyasr_file_free(file) }

        var segments: [Transcript.Segment] = []
        struct Word: Decodable {
            let text: String
            let start, end: Double
            let join: Bool?
        }
        func drain() throws {
            while let json = tinyasr_file_next(file) {
                try Task.checkCancellation()
                let words = try JSONDecoder().decode([Word].self, from: Data(bytes: json, count: strlen(json)))
                guard let first = words.first, let last = words.last else { continue }
                var text = ""
                for word in words {
                    if word.join != true && (!text.isEmpty || !segments.isEmpty) { text += " " }
                    text += word.text
                }
                segments.append(.init(start: min(upper, lower + first.start), end: min(upper, lower + last.end), text: text))
            }
        }
        // Retain ASR/VAD context across reader windows, even when a sentence crosses minute five.
        try readWindows(asset, track, from: lower, until: upper) { pcm in
            tinyasr_file_push(file, pcm, pcm.count)
            try drain()
        }
        try Task.checkCancellation()
        tinyasr_file_finish(file)
        try drain()
        guard !segments.isEmpty else { throw TinyASRError("未识别到语音。") }
        return Transcript(language: selected, segments: segments)
    }

    static func detect(_ asset: AVAsset, _ track: AVAssetTrack, from: Double, until: Double,
                               languages: [String], root: URL) throws -> String {
        if languages.count == 1 { return languages[0] }
        let data = try Data(contentsOf: root.appending(path: "tinylid.bin"), options: .mappedIfSafe)
        let vad = try Data(contentsOf: root.appending(path: "silero_vad.onnx"), options: .mappedIfSafe)
        let invalid = TinyASRError("无法识别语言，请指定 zh 或 en。")
        guard let lid = data.withUnsafeBytes({ tinylid_load($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }) else { throw invalid }
        defer { tinylid_free(lid) }
        guard vad.withUnsafeBytes({ tinylid_set_vad(lid, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }) == 0 else { throw invalid }
        var position = from
        while position < until {
            let next = min(position + 30, until)
            var sample: [Float] = []
            try read(asset, track, from: position, until: next) { sample.append(contentsOf: $0) }
            position = next
            guard !sample.isEmpty else { continue }
            var code = [CChar](repeating: 0, count: 32)
            let status = tinylid_detect(lid, sample, sample.count, languages.joined(separator: ","), &code, 32, nil)
            guard status >= 0 else { throw invalid }
            if status == 1 { return code.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } }
        }
        throw TinyASRError("未识别到语音。")
    }

    static func readWindows(_ asset: AVAsset, _ track: AVAssetTrack, from: Double, until: Double,
                            consume: ([Float]) throws -> Void) throws {
        var position = from
        while position < until {
            let next = min(position + 300, until)
            try read(asset, track, from: position, until: next, consume: consume)
            position = next
        }
    }

    static func samples(from sample: CMSampleBuffer) throws -> [Float]? {
        guard CMSampleBufferGetNumSamples(sample) > 0 else { return nil }
        let failure = TinyASRError("无法解码音轨。")
        guard let block = CMSampleBufferGetDataBuffer(sample) else { throw failure }
        let size = CMBlockBufferGetDataLength(block)
        guard size > 0 else { return nil }
        guard size.isMultiple(of: MemoryLayout<Float>.stride) else { throw failure }
        var pcm = [Float](repeating: 0, count: size / MemoryLayout<Float>.stride)
        let status = pcm.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: $0.baseAddress!)
        }
        guard status == noErr else { throw failure }
        return pcm
    }

    private static func read(_ asset: AVAsset, _ track: AVAssetTrack, from: Double, until: Double,
                     consume: ([Float]) throws -> Void) throws {
        try Task.checkCancellation()
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 16000),
                                       end: CMTime(seconds: until, preferredTimescale: 16000))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        output.alwaysCopiesSampleData = false
        let failure = TinyASRError("无法解码音轨。")
        guard reader.canAdd(output) else { throw failure }
        reader.add(output)
        guard reader.startReading() else { throw failure }
        defer { if reader.status == .reading { reader.cancelReading() } }
        while try autoreleasepool(invoking: { () throws -> Bool in
            try Task.checkCancellation()
            guard let sample = output.copyNextSampleBuffer() else { return false }
            if let pcm = try samples(from: sample) { try consume(pcm) }
            return true
        }) {}
        guard reader.status == .completed else { throw failure }
    }
}
#endif

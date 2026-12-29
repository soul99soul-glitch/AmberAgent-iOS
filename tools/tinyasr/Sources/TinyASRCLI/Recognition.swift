// SPDX-License-Identifier: GPL-3.0-or-later
@preconcurrency import AVFoundation
import CTinyASR
import Foundation

struct Segment: Codable {
    var start: Double
    var end: Double
    var text: String
    let language: Language

    var timestamped: String {
        let second = Int(start)
        return String(format: "[%02d:%02d] ", second / 60, second % 60) + text
    }
}

private struct Word: Decodable {
    let text: String
    let start: Double
    let end: Double
    let join: Bool?
}

extension Models {
    private func path(_ model: Model) -> String { folder.appendingPathComponent(model.name).path }

    private func detect(_ samples: [Float], candidates: [Language]) throws -> Language? {
        let data = try Data(contentsOf: URL(fileURLWithPath: path(.lid)))
        guard let lid = data.withUnsafeBytes({ tinylid_load($0.bindMemory(to: UInt8.self).baseAddress, $0.count) })
        else { throw Failure("无法加载 TinyLID") }
        defer { tinylid_free(lid) }
        let vad = try Data(contentsOf: URL(fileURLWithPath: path(.vad)))
        guard vad.withUnsafeBytes({ tinylid_set_vad(lid, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }) == 0
        else { throw Failure("无法加载 VAD") }
        var code = [CChar](repeating: 0, count: 32)
        let result = tinylid_detect(lid, samples, samples.count, candidates.map(\.rawValue).joined(separator: ","),
                                    &code, code.count, nil)
        if result == 0 { return nil }
        guard result == 1, let language = Language(rawValue: String(decoding: code.prefix { $0 != 0 }.map(UInt8.init), as: UTF8.self)),
              candidates.contains(language) else { throw Failure("语言识别失败") }
        return language
    }

    // One file decoder per five minutes bounds upstream history, including during long silences.
    private func recognize(_ samples: [Float], at offset: Double, language: Language,
                           paragraphs: Bool) throws -> [Segment] {
        guard let model = tinyasr_load_file(path(language.model), path(.vad), nil, 0) else {
            throw Failure("无法加载 \(language.rawValue) 模型")
        }
        defer { tinyasr_free(model) }
        if paragraphs && tinyasr_set_para_file(model, path(.paragraph), nil, 0) != 1 {
            throw Failure("无法加载 TinyPar")
        }
        tinyasr_set_threads(model, 4)
        guard let file = tinyasr_file_new(model, language.rawValue, 4, nil, 0) else { throw Failure("识别器初始化失败") }
        defer { tinyasr_file_free(file) }
        var lines = [Segment]()
        var newLine = true
        func drain() throws {
            while let piece = tinyasr_file_next(file) {
                let words = try JSONDecoder().decode([Word].self, from: Data(bytes: piece, count: strlen(piece)))
                for word in words {
                    if word.text.isEmpty { continue }
                    if word.text.first?.isNewline == true { newLine = true; continue }
                    let start = offset + word.start
                    if let last = lines.last, !newLine, start - last.start < 6, start - last.end < 1.5 {
                        lines[lines.count - 1].text += (word.join == true ? "" : " ") + word.text
                        lines[lines.count - 1].end = offset + word.end
                    } else {
                        lines.append(Segment(start: start, end: offset + word.end, text: word.text, language: language))
                        newLine = false
                    }
                }
            }
        }
        try samples.withUnsafeBufferPointer { buffer in
            for index in stride(from: 0, to: buffer.count, by: 16000) {
                try Task.checkCancellation()
                tinyasr_file_push(file, buffer.baseAddress! + index, min(16000, buffer.count - index))
                try drain()
            }
        }
        tinyasr_file_finish(file)
        try drain()
        return lines
    }

    static func pcmData(_ sample: CMSampleBuffer) throws -> CMBlockBuffer? {
        // Core Media can emit marker buffers without any audio samples.
        guard sample.numSamples > 0 else { return nil }
        guard let data = sample.dataBuffer else { throw Failure("缺少音频数据") }
        return data
    }

    func transcribe(_ url: URL, language: Language?, paragraphs: Bool) async throws -> [Segment] {
        let available = ready()
        guard !available.isEmpty, language.map(available.contains) ?? true else {
            throw Failure("请先运行 tinyasr download \(language?.rawValue ?? "zh")")
        }
        let useParagraphs = paragraphs && Model.paragraph.installed(in: folder)
        let asset = AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw Failure("找不到音轨") }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false
        ])
        guard reader.canAdd(output) else { throw Failure("不支持该音轨") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure("音轨解码失败") }
        defer { reader.cancelReading() }
        let limit = 300 * 16000
        var chunk = [Float]()
        chunk.reserveCapacity(limit)
        var total = 0
        var lines = [Segment]()
        func flush() throws {
            if let lang = try language ?? detect(chunk, candidates: available) {
                lines += try recognize(chunk, at: Double(total) / 16000, language: lang, paragraphs: useParagraphs)
            }
            total += chunk.count
            chunk.removeAll(keepingCapacity: true)
        }
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let data = try Self.pcmData(sample) else { continue }
            var offset = 0
            let size = CMBlockBufferGetDataLength(data)
            guard size % 4 == 0 else { throw Failure("无效 PCM") }
            while offset < size {
                let count = min((size - offset) / 4, limit - chunk.count)
                let oldCount = chunk.count
                chunk.append(contentsOf: repeatElement(0, count: count))
                let status = chunk.withUnsafeMutableBufferPointer {
                    CMBlockBufferCopyDataBytes(data, atOffset: offset, dataLength: count * 4, destination: $0.baseAddress! + oldCount)
                }
                guard status == noErr else { throw Failure("音频读取失败") }
                offset += count * 4
                if chunk.count == limit { try flush() }
            }
        }
        guard reader.status == .completed else { throw reader.error ?? Failure("音轨解码失败") }
        if !chunk.isEmpty { try flush() }
        guard total > 0 else { throw Failure("空音轨") }
        return lines
    }
}

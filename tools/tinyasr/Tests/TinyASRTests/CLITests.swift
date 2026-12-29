// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import Foundation
import Testing
@testable import TinyASRCLI

@Test func argumentBoundariesAndTimestamps() throws {
    let options = try Options(["--format", "timestamp", "--lang", "en", "--no-para", "two words.wav"])
    #expect(options.language == .en && options.format == .timestamp && !options.paragraphs)
    #expect(options.file.lastPathComponent == "two words.wav")
    #expect(try Options(["--lang", "auto", "file.m4a"]).language == nil)
    for args in [["--lang", "bad", "a"], ["--format"], ["https://example.org/a.mp4"], ["a", "b"]] {
        #expect(throws: Failure.self) { try Options(args) }
    }
    #expect(Segment(start: 3601.5, end: 3602, text: "Hi", language: .en).timestamped == "[60:01] Hi")
}

@Test func missingModelsNeverInstallDuringRecognition() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let models = Models(folder: directory)
    #expect(models.ready().isEmpty)
    await #expect(throws: Failure.self) {
        try await models.transcribe(directory.appendingPathComponent("audio.wav"), language: nil, paragraphs: true)
    }
    #expect(!FileManager.default.fileExists(atPath: directory.path))
}

@Test func badArchiveCannotOverwriteOrLeavePartialModel() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let current = directory.appendingPathComponent(Model.vad.name)
    try Data("previous".utf8).write(to: current)
    #expect(throws: Failure.self) { try Model.vad.install(current, in: directory) }
    #expect(try Data(contentsOf: current) == Data("previous".utf8))
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [Model.vad.name])
}

@Test func emptyMarkerDoesNotInterruptAudioReading() throws {
    var marker: CMSampleBuffer?
    let status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: nil,
        formatDescription: nil, sampleCount: 0, sampleTimingEntryCount: 0, sampleTimingArray: nil,
        sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &marker)
    try #require(status == noErr)
    let sample = try #require(marker)
    #expect(try Models.pcmData(sample) == nil)
}

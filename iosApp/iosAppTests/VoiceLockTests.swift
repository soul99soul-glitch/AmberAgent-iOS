import AVFoundation
import XCTest
@testable import iosApp

@MainActor
final class VoiceLockTests: XCTestCase {
    static func fixture() -> VoiceLockFiles {
        VoiceLockFiles(root: URL.temporaryDirectory.appending(path: UUID().uuidString),
                       assets: VoiceLockFiles.models.map {
            .init(name: $0.name, bytes: 3, sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        })
    }

    static func install(_ files: VoiceLockFiles, corruptLast: Bool = false) async throws {
        try await files.install(progress: { _ in }) { model, _ in
            let temp = files.root.appending(path: UUID().uuidString)
            let corrupt = corruptLast && model.name == VoiceLockFiles.models.last?.name
            try Data((corrupt ? "abd" : "abc").utf8).write(to: temp)
            return temp
        }
    }

    static func writeSample(_ files: VoiceLockFiles) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 80_000))
        pcm.frameLength = pcm.frameCapacity
        let data = try XCTUnwrap(pcm.floatChannelData?[0])
        for i in 0..<80_000 { data[i] = sin(Float(i) * 0.12) * 0.1 }
        let wav = try AVAudioFile(forWriting: files.sample, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
        ])
        try wav.write(from: pcm)
    }

    func testPairPublishedOnlyAfterBothHashesAndFailedReplacementPreservesPrevious() async throws {
        let files = Self.fixture()
        defer { try? FileManager.default.removeItem(at: files.root) }
        do {
            try await Self.install(files, corruptLast: true)
            XCTFail("same-size corruption accepted")
        } catch is VoiceLockError {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: files.root.path).isEmpty)
        try await Self.install(files)
        do {
            try await Self.install(files, corruptLast: true)
            XCTFail("invalid replacement")
        } catch is VoiceLockError {}
        let installed = await files.status()
        XCTAssertTrue(installed.model)
        let first = files.directory.appending(path: VoiceLockFiles.models[0].name)
        try Data([1]).write(to: first)
        let short = await files.status()
        XCTAssertFalse(short.model)
        try await Self.install(files)
        let repaired = await files.status()
        XCTAssertTrue(repaired.model)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: files.root.path), ["sherpa-v2-int8"])
    }

    func testCancellationCleansStage() async throws {
        let files = Self.fixture()
        defer { try? FileManager.default.removeItem(at: files.root) }
        do {
            try await files.install(progress: { _ in }) { _, _ in throw CancellationError() }
            XCTFail("unexpected success")
        } catch is CancellationError {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: files.root.path).isEmpty)
    }

    func testSilentShortAndImpulsiveSamplesCannotStartAutomaticEnrollment() throws {
        let missing = URL.temporaryDirectory.appending(path: UUID().uuidString)
        for clip in [[Float](repeating: 0.2, count: 47_999), [Float](repeating: 0, count: 80_000),
                     [1] + [Float](repeating: 0, count: 79_999)] {
            XCTAssertThrowsError(try VoiceLockFiles.validate(clip))
            XCTAssertThrowsError(try VoiceLockDenoiser(directory: missing, sample: clip))
        }
        XCTAssertNoThrow(try VoiceLockFiles.validate([Float](repeating: 0.1, count: 48_000)))
    }

    func testRemovingEitherResourceDowngradesOnlyVoiceLock() async throws {
        let files = Self.fixture()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: files.root)
        }
        let settings = IOSSharedSettingsStore(userDefaults: defaults)
        let activity = VoiceLockSettings(files: files)
        try await Self.install(files)
        for item in [VoiceLockFiles.Resource.sample, .model] {
            try Self.writeSample(files)
            XCTAssertEqual(try VoiceLockFiles.readSample(files.sample).count, 80_000)
            settings.voiceSettings.companionNearFieldMode = .voiceLock
            await activity.start(.remove(item), settings: settings)?.value
            XCTAssertNil(activity.failure)
            XCTAssertEqual(settings.voiceSettings.companionNearFieldMode, .nearFieldGate)
            XCTAssertEqual(activity.status?.model, item == .sample)
            XCTAssertEqual(activity.status?.sample, item == .model)
        }
        settings.voiceSettings.companionNearFieldMode = .off
        await activity.start(.remove(.sample), settings: settings)?.value
        XCTAssertEqual(settings.voiceSettings.companionNearFieldMode, .off)
    }

    func testCaptureDropsOverflowAndNeverPassesRawPCM() async throws {
        let capture = VoiceCaptureStream()
        let tap = capture.reset(mode: .voiceLock, replacingTap: true)
        let ticket = try XCTUnwrap(capture.ticket(for: tap))
        let drained = expectation(description: "FIFO drained")
        let frames = expectation(description: "Only admitted frames delivered")
        frames.expectedFulfillmentCount = 12
        let raw = [Int16](repeating: 8_000, count: 640).withUnsafeBytes { Data($0) }
        // Main actor cannot deliver pending callbacks until after this submission loop.
        for index in 0..<25 {
            capture.submit(ticket) { filter, enabled in
                XCTAssertTrue(enabled)
                let filtered = filter.filterPCM16k(raw)
                return {
                    frames.fulfill()
                    XCTAssertLessThan(index, 12)
                    XCTAssertNotEqual(filtered, raw)
                }
            }
        }
        capture.finishPress { _ in drained.fulfill() }
        await fulfillment(of: [frames, drained], timeout: 5, enforceOrder: true)
    }

    func testNativeV2EnrollmentResetAndTailWithPrototype() async throws {
        let root = URL(fileURLWithPath: "/tmp/amber-voxlock-proto")
        guard FileManager.default.isReadableFile(atPath: root.appending(path: "ref5.wav").path) else {
            throw XCTSkip("Optional local VoxLock prototype fixtures unavailable")
        }
        try await Task.detached {
            let assets = root.appending(path: "sherpa-v2")
            for model in VoiceLockFiles.models {
                try VoiceLockFiles.verify(assets.appending(path: model.name), model: model)
            }
            let reference = try VoiceLockFiles.readSample(root.appending(path: "ref5.wav"))
            let input = try AVAudioFile(forReading: root.appending(path: "mix.wav"))
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(input.length)))
            try input.read(into: pcm)
            let channel = try XCTUnwrap(pcm.floatChannelData?[0])
            let data = (0..<Int(pcm.frameLength)).map { Int16(clamping: Int(channel[$0] * 32768)) }.withUnsafeBytes { Data($0) }
            var stream: VoiceLockDenoiser? = try VoiceLockDenoiser(directory: assets, sample: reference)
            weak let released = stream
            let first = stream!.run(data.prefix(1280))
            XCTAssertEqual(first.count, 256)
            stream!.reset()
            XCTAssertTrue(stream!.run(data.prefix(600)).isEmpty)
            XCTAssertEqual(stream!.run(data.subdata(in: 600..<1280)), first)
            var output = first
            for offset in stride(from: 1280, to: data.count, by: 1280) {
                output += stream!.run(data.subdata(in: offset..<min(offset + 1280, data.count)))
            }
            let tail = stream!.finish()
            XCTAssertEqual(tail.count, 384)
            output += tail
            XCTAssertEqual(output.count, 224_000)
            XCTAssertTrue(output.allSatisfy(\.isFinite))
            XCTAssertTrue(output.contains { abs($0) > 0.01 })
            XCTAssertEqual(stream!.run(data.prefix(1280)).count + stream!.run(data.subdata(in: 1280..<1510)).count
                           + stream!.finish().count, 755)
            let short = [Int16](repeating: 8192, count: 160).withUnsafeBytes { Data($0) }
            XCTAssertTrue(stream!.run(short).isEmpty)
            let isolated = stream!.finish()
            XCTAssertEqual(isolated.count, 160)
            XCTAssertNotEqual(isolated, [Float](repeating: 0.25, count: 160))
            stream = nil
            XCTAssertNil(released)
        }.value
    }
}

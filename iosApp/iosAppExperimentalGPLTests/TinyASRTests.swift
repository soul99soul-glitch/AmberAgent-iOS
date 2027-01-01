#if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
import XCTest
@preconcurrency import Shared
@preconcurrency import AVFoundation
@testable import iosAppExperimentalGPL

@MainActor
final class TinyASRTests: XCTestCase {
    func testWatchVideoCloudFirstAndOfflineFallback() async throws {
        var calls = [String]()
        func resolve(cloud: Bool, wav: Data?, installed: Bool, fail: Bool = false) async throws -> String {
            let result = try await VideoASR.transcribe(mode: .onlineFirst) { source in
                guard source == .whisper, cloud, wav != nil else { return nil }
                calls.append("cloud")
                if fail { throw URLError(.timedOut) }
                return " cloud "
            } offline: {
                guard installed else { return nil }
                calls.append("offline")
                return "local"
            }
            guard let result else { throw TinyASRError(VideoASR.unavailable(.onlineFirst)) }
            return result.text
        }
        let success = try await resolve(cloud: true, wav: Data([1]), installed: true)
        XCTAssertEqual(success, "cloud")
        XCTAssertEqual(calls, ["cloud"])
        let fallback = try await resolve(cloud: true, wav: Data([1]), installed: true, fail: true)
        XCTAssertEqual(fallback, "local")
        _ = try await resolve(cloud: true, wav: nil, installed: true)
        _ = try await resolve(cloud: false, wav: nil, installed: true)
        do {
            _ = try await resolve(cloud: false, wav: nil, installed: false)
            XCTFail("No implicit model installation")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("在线转写") && error.localizedDescription.contains("TinyASR"))
        }
        XCTAssertEqual(calls, ["cloud", "cloud", "offline", "offline", "offline"])
    }

    func testWatchVideoLongFileStreamsSelectedRangeAcrossFiveMinutes() async throws {
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
        buffer.frameLength = 16000
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            for index in 0..<303 {
                buffer.floatChannelData?[0].update(repeating: index == 301 ? 0.75 : 0, count: 16000)
                try file.write(from: buffer)
            }
        }
        let imported = try await ChatMediaAttachmentImporter.importFromFileURL(url)
        defer { try? FileManager.default.removeItem(at: imported.fileURL) }
        XCTAssertGreaterThan(imported.fileSizeBytes, ChatViewModel.maxLocalInlineMediaBytes)
        XCTAssertEqual(imported.inlineBytes, 0)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults),
            sharedSettings: IOSSharedSettingsStore(userDefaults: defaults), autoGenerateResponses: false)
        vm.addPendingMedia(imported)
        XCTAssertEqual(vm.pendingMedia.count, 1)
        if case .blocked = vm.attachmentValidationState(isRemoteTarget: true) {} else { XCTFail("Remote relay must stay capped") }
        let model = Model(modelId: "audio", displayName: "audio", id: KotlinUuid.companion.random(),
            type: .chat, customHeaders: [], customBodies: [], inputModalities: [.text, .audio],
            outputModalities: [.text], abilities: [.tool], tools: [], contextWindowTokens: nil, providerOverwrite: nil)
        XCTAssertNil(ChatViewModel.validateVideoAudioCapabilities(media: [imported], model: model, provider: nil, allowVideoTool: true))
        XCTAssertNotNil(ChatViewModel.validateVideoAudioCapabilities(media: [imported], model: model, provider: nil))
        let message = vm.makeUserMessage(prompt: "转写", images: [], media: [imported])
        let outbound = try await OutboundMedia.prepare([message], model: model, provider: nil)
        XCTAssertTrue(outbound[0].parts.allSatisfy { $0 is UIMessagePart.Text })
        let attachment = try XCTUnwrap(IOSWatchVideo.attachments([message]).first)
        let media = try await OutboundMedia.inspectVideo(source: attachment.clip.url, mime: "audio/wav",
            start: nil, end: nil, frames: false, audio: true)
        XCTAssertNil(media.wav)
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        // A single installed language must resolve without loading LID or touching a model directory.
        XCTAssertEqual(try TinyASREngine.detect(asset, track, from: 1, until: 302, languages: ["zh"], root: url), "zh")
        var samples = 0, loud = 0
        try TinyASREngine.readWindows(asset, track, from: 1, until: 302) { pcm in
            samples += pcm.count
            loud += pcm.count(where: { $0 > 0.5 })
        }
        XCTAssertEqual(samples, 301 * 16000)
        XCTAssertEqual(loud, 16000)
    }

    func testEmptySampleMarkerIsSkipped() throws {
        var marker: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: nil,
            formatDescription: nil, sampleCount: 0, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &marker)
        XCTAssertEqual(status, noErr)
        XCTAssertNil(try TinyASREngine.samples(from: XCTUnwrap(marker)))
    }

    func testModifiedGzipHeaderRejectedEvenWithIdenticalPayload() throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = TinyASRModels.File(name: "test", gzipSize: 23,
            gzipDigest: "a2d96298062e688d500a061e895e306f47ee3d421a7a066c4c7dde6d6ca0fbee",
            size: 3, digest: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let gzip = dir.appending(path: "test.gz")
        var bytes = try XCTUnwrap(Data(base64Encoded: "H4sIAAAAAAAC/0tMSgYAwkEkNQMAAAA="))
        try bytes.write(to: gzip)
        try TinyASRModels.unpack(gzip, file: file, into: dir)
        bytes[4] ^= 1 // gzip modification time changes, compressed payload and CRC stay intact
        try bytes.write(to: gzip)
        XCTAssertThrowsError(try TinyASRModels.unpack(gzip, file: file, into: dir))
        XCTAssertEqual(try Data(contentsOf: dir.appending(path: file.name)), Data("abc".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appending(path: "test.part").path))
    }

    func testMissingModelsNoDownloadAndInvalidArchiveDoesNotReplaceFile() async throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let models = TinyASRModels(directory: dir)
        let list = try await TinyASRCommand.run(Data("/workspace\0models\0".utf8), workspace: dir, models: models)
        XCTAssertTrue(list.contains("zh 未安装"))
        do {
            _ = try await TinyASREngine.shared.transcribe(dir.appending(path: "a.wav"), models: models)
            XCTFail("No model")
        } catch { XCTAssertEqual(error.localizedDescription, TinyASRError.missing.message) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = TinyASRModels.common[0]
        let original = dir.appending(path: file.name)
        try Data([1, 2, 3]).write(to: original)
        XCTAssertThrowsError(try TinyASRModels.unpack(original, file: file, into: dir))
        XCTAssertEqual(try Data(contentsOf: original), Data([1, 2, 3]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [file.name])
    }

    func testIshWorkspaceAndTokenIsolation() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let dir = root.appending(path: "workspace")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let inside = dir.appending(path: "a b.m4a")
        let outside = root.appending(path: "secret")
        try Data().write(to: inside)
        try Data().write(to: outside)
        try FileManager.default.createSymbolicLink(at: dir.appending(path: "link"), withDestinationURL: outside)
        XCTAssertEqual(try TinyASRCommand.resolve("a b.m4a", cwd: "/workspace", workspace: dir).path, inside.resolvingSymlinksInPath().path)
        for path in ["../secret", "/workspace2/a", "/workspace/link", "/etc/passwd"] {
            XCTAssertThrowsError(try TinyASRCommand.resolve(path, cwd: "/workspace", workspace: dir))
        }
        let bridge = try IOSIshToolBridge(tools: nil, workspace: dir)
        defer { bridge.close() }
        let env = try await bridge.start()
        let token = try XCTUnwrap(env["AMBER_TOOL_TOKEN"])
        let call = "\ttinyasr\t" + Data("/workspace\0models\0".utf8).base64EncodedString()
        let wrong = await bridge.reply("wrong" + call)
        let ok = await bridge.reply(token + call)
        bridge.close()
        let revoked = await bridge.reply(token + call)
        XCTAssertTrue(wrong.hasPrefix("1 "))
        XCTAssertTrue(ok.hasPrefix("0 zh "))
        XCTAssertTrue(revoked.hasPrefix("1 "))
    }

    func testGuestWrapperThroughAgentAndPTY() async throws {
        let result = await IOSEmbeddedIshRuntime.shared.run(command: "command -v tinyasr && tinyasr models", timeoutSeconds: 15)
        XCTAssertEqual(result.exitCode, 0, result.stderr + (result.error ?? ""))
        XCTAssertTrue(result.stdout.contains("/tmp/.amber."), result.stdout)
        XCTAssertTrue(result.stdout.contains("zh "), result.stdout)
        let terminal = IOSInteractiveIshTerminalModel()
        defer { terminal.stop() }
        terminal.start()
        for _ in 0..<100 where !terminal.state.acceptsInput { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(terminal.state.acceptsInput, "\(terminal.state)")
        terminal.sendText("tinyasr models\n")
        for _ in 0..<100 where !terminal.screenText.contains("zh ") { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(terminal.screenText.contains("zh "), terminal.screenText)
    }
}
#endif

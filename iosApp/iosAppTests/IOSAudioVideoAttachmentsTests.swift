@preconcurrency import AVFoundation
import CoreTransferable
import UniformTypeIdentifiers
import XCTest
@testable import iosApp
@preconcurrency import Shared

@MainActor
final class IOSAudioVideoAttachmentsTests: XCTestCase {

    func testPhotoPickerPrefersImagesEvenWithMovieTrack() {
        XCTAssertFalse(ChatView.isPickedVideo([.heic, .livePhoto, .quickTimeMovie]))
        XCTAssertFalse(ChatView.isPickedVideo([.movie, .livePhoto]))
        XCTAssertFalse(ChatView.isPickedVideo([.video, .jpeg]))
        XCTAssertFalse(ChatView.isPickedVideo([.data]))
    }

    func testPhotoPickerAcceptsPureVideoRepresentations() {
        let supported = ChatPickedMovieTransferable.importedContentTypes()
        for type in [UTType.mpeg4Movie, .quickTimeMovie, .video, .movie] {
            XCTAssertTrue(ChatView.isPickedVideo([type]), type.identifier)
            XCTAssertTrue(supported.contains(type), type.identifier)
        }
    }

    func testPickedVideoErrorHidesTransferType() {
        let systemError = NSError(domain: "CoreTransferable", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "无法导入 ChatPickedMovieTransferable。"
        ])
        XCTAssertEqual(ChatView.pickedVideoErrorMessage(systemError), "无法导入所选视频，请重试或换一个视频。")
    }

    func testPickedMoviePreservesSizeErrorThroughFileTransfer() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        try Data().write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let limit = ChatViewModel.maxLocalInlineMediaBytes
        let file = try FileHandle(forWritingTo: source)
        try file.truncate(atOffset: UInt64(limit + 1))
        try file.close()

        let picked = try await ChatPickedMovieTransferable(importing: source, contentType: .mpeg4Movie)
        XCTAssertThrowsError(try picked.tempFile.get()) { error in
            let oversize = ChatMediaAttachmentImporter.ImportError.oversize(bytes: limit + 1, limitBytes: limit)
            XCTAssertEqual(ChatView.pickedVideoErrorMessage(error), oversize.localizedDescription)
        }
    }

    private func makeModel(id: String, modalities: [Modality]) -> Model {
        Model(
            modelId: id,
            displayName: id,
            id: KotlinUuid.companion.random(),
            type: .chat,
            customHeaders: [],
            customBodies: [],
            inputModalities: modalities,
            outputModalities: [.text],
            abilities: [.tool],
            tools: [],
            contextWindowTokens: nil,
            maxOutputTokens: nil,
            metadataLabel: nil,
            supportedReasoningLevels: nil,
            providerOverwrite: nil,
            abilitiesExplicit: false
        )
    }

    private func sampleMedia(
        kind: ChatViewModel.PendingChatMedia.Kind,
        mime: String,
        fileName: String,
        size: Int64 = 1024 * 1024,
        duration: Double? = 10.0
    ) -> ChatViewModel.PendingChatMedia {
        ChatViewModel.PendingChatMedia(
            kind: kind,
            fileURL: URL(fileURLWithPath: "/tmp/\(fileName)"),
            mimeType: mime,
            fileName: fileName,
            fileSizeBytes: size,
            durationSeconds: duration,
            thumbnailURL: nil,
            previewData: nil
        )
    }

    func testGeminiPayloadBuilderEncodesVideoAndAudioFromFileAndThrowsOnMissing() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let videoURL = tmpDir.appendingPathComponent("demo.mp4")
        let audioURL = tmpDir.appendingPathComponent("voice.m4a")
        try Data("fake-mp4-bytes".utf8).write(to: videoURL)
        try Data("fake-m4a-bytes".utf8).write(to: audioURL)

        let msg = UIMessage(
            id: KotlinUuid.companion.random(),
            role: .user,
            parts: [
                UIMessagePart.Text(text: "看视频听音频", metadata: nil),
                MessageKt.mediaVideoPart(
                    url: videoURL.absoluteString,
                    mime: "video/mp4",
                    fileName: "demo.mp4",
                    fileSizeBytes: KotlinLong(value: 14),
                    durationSeconds: KotlinDouble(value: 5.0),
                    thumbnailPath: nil
                ),
                UIMessagePart.Audio(url: audioURL.absoluteString, fileName: "voice.m4a", mime: "audio/mp4", metadata: nil),
            ],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )

        let contents = try IOSGeminiPayloadBuilder.makeContentsThrowing([msg])
        let parts = try XCTUnwrap(contents.first?["parts"] as? [[String: Any]])
        XCTAssertEqual(parts.count, 3)

        let videoInline = try XCTUnwrap(parts[1]["inlineData"] as? [String: Any])
        XCTAssertEqual(videoInline["mimeType"] as? String, "video/mp4")
        XCTAssertEqual(videoInline["data"] as? String, Data("fake-mp4-bytes".utf8).base64EncodedString())

        let audioInline = try XCTUnwrap(parts[2]["inlineData"] as? [String: Any])
        XCTAssertEqual(audioInline["mimeType"] as? String, "audio/mp4")
        XCTAssertEqual(audioInline["data"] as? String, Data("fake-m4a-bytes".utf8).base64EncodedString())

        // Missing file must throw explicitly (never silently drop!)
        let missingMsg = UIMessage(
            id: KotlinUuid.companion.random(),
            role: .user,
            parts: [UIMessagePart.Video(url: "file:///nonexistent-\(UUID().uuidString).mp4", mime: "video/mp4", metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        XCTAssertThrowsError(try IOSGeminiPayloadBuilder.makeContentsThrowing([missingMsg]))
    }

    func testDualLayerCapabilityAndProtocolGate() {
        let video = sampleMedia(kind: .video, mime: "video/mp4", fileName: "clip.mp4")
        let m4a = sampleMedia(kind: .audio, mime: "audio/mp4", fileName: "voice.m4a")
        let mp3 = sampleMedia(kind: .audio, mime: "audio/mpeg", fileName: "voice.mp3")

        let textOnly = makeModel(id: "gemini-2.5-pro", modalities: [.text, .image])
        let fullMultimodal = makeModel(id: "gemini-2.5-pro", modalities: [.text, .image, .video, .audio])
        let emptyBalance = BalanceOption(enabled: false, apiPath: "", resultPath: "")

        let geminiProvider = ProviderSetting.Google(
            id: KotlinUuid.companion.random(),
            enabled: true,
            name: "Gemini",
            models: [],
            balanceOption: emptyBalance,
            builtIn: false,
            descriptionText: "",
            shortDescriptionText: "",
            apiKey: "k",
            baseUrl: "https://generativelanguage.googleapis.com/v1beta",
            vertexAI: false,
            useServiceAccount: false,
            privateKey: "",
            serviceAccountEmail: "",
            location: "",
            projectId: "",
            authMode: .apiKey
        )
        let claudeProvider = ProviderSetting.Claude(
            id: KotlinUuid.companion.random(),
            enabled: true,
            name: "Claude",
            models: [],
            balanceOption: emptyBalance,
            builtIn: false,
            descriptionText: "",
            shortDescriptionText: "",
            apiKey: "k",
            baseUrl: "https://api.anthropic.com/v1",
            promptCaching: true
        )
        let officialOpenAI = ProviderSetting.OpenAI(
            id: KotlinUuid.companion.random(),
            enabled: true,
            name: "OpenAI",
            models: [],
            balanceOption: emptyBalance,
            builtIn: false,
            descriptionText: "",
            shortDescriptionText: "",
            apiKey: "k",
            baseUrl: "https://api.openai.com/v1",
            chatCompletionsPath: "/chat/completions",
            useResponseApi: false,
            authMode: .apiKey,
            brand: .openai
        )
        let responsesOpenAI = ProviderSetting.OpenAI(
            id: KotlinUuid.companion.random(),
            enabled: true,
            name: "OpenAI Responses",
            models: [],
            balanceOption: emptyBalance,
            builtIn: false,
            descriptionText: "",
            shortDescriptionText: "",
            apiKey: "k",
            baseUrl: "https://api.openai.com/v1",
            chatCompletionsPath: "/chat/completions",
            useResponseApi: true,
            authMode: .apiKey,
            brand: .openai
        )
        let openRouter = ProviderSetting.OpenAI(
            id: KotlinUuid.companion.random(),
            enabled: true,
            name: "OpenRouter",
            models: [],
            balanceOption: emptyBalance,
            builtIn: false,
            descriptionText: "",
            shortDescriptionText: "",
            apiKey: "k",
            baseUrl: "https://openrouter.ai/api/v1",
            chatCompletionsPath: "/chat/completions",
            useResponseApi: false,
            authMode: .apiKey,
            brand: .generic
        )

        // Layer A: model missing VIDEO/AUDIO
        XCTAssertTrue(ChatViewModel.validateVideoAudioCapabilities(media: [video], model: textOnly, provider: geminiProvider)?.contains("视频输入能力") == true)
        XCTAssertTrue(ChatViewModel.validateVideoAudioCapabilities(media: [mp3], model: textOnly, provider: geminiProvider)?.contains("音频输入能力") == true)

        XCTAssertNil(ChatViewModel.validateVideoAudioCapabilities(media: [video], model: textOnly, provider: claudeProvider, allowVideoTool: true))
        XCTAssertNotNil(ChatViewModel.validateVideoAudioCapabilities(media: [video, mp3], model: textOnly, provider: geminiProvider, allowVideoTool: true))
        // Layer B: protocol checks
        XCTAssertNil(ChatViewModel.validateVideoAudioCapabilities(media: [video, m4a], model: fullMultimodal, provider: geminiProvider))
        XCTAssertTrue(ChatViewModel.validateVideoAudioCapabilities(media: [mp3], model: fullMultimodal, provider: claudeProvider)?.contains("Claude") == true)
        XCTAssertNil(ChatViewModel.validateVideoAudioCapabilities(media: [video, m4a], model: fullMultimodal, provider: responsesOpenAI))
        let siwc = login(.chatgptSiwc)
        XCTAssertNil(ChatViewModel.validateVideoAudioCapabilities(media: [video], model: fullMultimodal, provider: siwc))
        for attachments in [[mp3], [video, m4a]] {
            XCTAssertEqual(ChatViewModel.validateVideoAudioCapabilities(media: attachments, model: fullMultimodal,
                                                                        provider: siwc), OutboundMedia.unsupportedAudio)
        }
        XCTAssertNil(ChatViewModel.validateVideoAudioCapabilities(media: [video], model: fullMultimodal, provider: login(.codexOauth)))
        XCTAssertNotNil(ChatViewModel.validateVideoAudioCapabilities(media: [video], model: textOnly, provider: login(.chatgptSiwc)))
        XCTAssertTrue(ChatViewModel.validateVideoAudioCapabilities(media: [video], model: fullMultimodal, provider: officialOpenAI)?.contains("OpenAI 官方接口暂不支持直接发送视频") == true)
        XCTAssertNil(ChatViewModel.validateVideoAudioCapabilities(media: [m4a], model: fullMultimodal, provider: officialOpenAI))
        XCTAssertNil(ChatViewModel.validateVideoAudioCapabilities(media: [mp3], model: fullMultimodal, provider: officialOpenAI))
        XCTAssertNil(ChatViewModel.validateVideoAudioCapabilities(media: [video, m4a], model: fullMultimodal, provider: openRouter))
    }

    private func login(_ mode: OpenAIAuthMode) -> ProviderSetting.OpenAI {
        ProviderSetting.OpenAI(
            id: KotlinUuid.companion.random(), enabled: true, name: "OpenAI", models: [],
            balanceOption: BalanceOption(enabled: false, apiPath: "", resultPath: ""), builtIn: false,
            descriptionText: "", shortDescriptionText: "", apiKey: "test", baseUrl: "https://api.openai.com/v1",
            chatCompletionsPath: "/chat/completions", useResponseApi: false, authMode: mode, brand: .openai
        )
    }

    private func user(_ part: UIMessagePart) -> UIMessage {
        UIMessage(id: KotlinUuid.companion.random(), role: .user, parts: [part], annotations: [],
                  createdAt: chatNowLocalDateTime(), finishedAt: nil, modelId: nil, usage: nil, translation: nil)
    }

    func testCloudVoiceReusesAudioWithoutTTS() async throws {
        let key = UUID().uuidString
        let source = URL.temporaryDirectory.appending(path: key + ".m4a")
        let cache = URL.cachesDirectory.appending(path: "Attachments/Voice").appending(path: VoiceMessageTool.cacheName(key))
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: cache)
        }
        try makeM4A(source)
        let saved = try await VoiceMessageTool.read(cache, text: "晚安", saving: Data(contentsOf: source))
        XCTAssertTrue((1...2).contains(saved.seconds))
        let cached = try await VoiceMessageTool.resolve("晚安", store: nil, eventID: key)
        XCTAssertEqual(cached, saved)
    }

    private func makeM4A(_ url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2
        ])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 44_100))
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<2 {
            let samples = try XCTUnwrap(buffer.floatChannelData?[channel])
            for index in 0..<44_100 { samples[index] = sin(Float(index) * 0.06) * 0.2 }
        }
        try file.write(from: buffer)
    }

    private func assertWAV(_ part: UIMessagePart?) throws {
        let audio = try XCTUnwrap(part as? UIMessagePart.Audio)
        XCTAssertTrue(audio.url.hasPrefix("data:audio/wav;base64,"))
        let data = try XCTUnwrap(Data(base64Encoded: String(audio.url.split(separator: ",")[1])))
        XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(Array(data[20..<28]), [1, 0, 1, 0, 128, 62, 0, 0]) // PCM, mono, 16 kHz
        XCTAssertEqual(Array(data[34..<36]), [16, 0])
        XCTAssertTrue((30_000...36_000).contains(data.count))
        XCTAssertTrue(data.dropFirst(44).contains { $0 != 0 })
    }

    func testM4ATranscodeAndHistoryAreRequestOnly() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try makeM4A(url)
        let original = user(UIMessagePart.Audio(url: url.absoluteString, fileName: "test.m4a", mime: "audio/mp4", metadata: nil))
        let history = user(UIMessagePart.Video(url: "data:video/mp4;base64,AAAA", mime: "video/mp4", metadata: nil))
        let prepared = try await ChatViewModel.prepareOutboundMediaAttachments(
            [history, .companion.user(prompt: "下一轮"), original],
            model: makeModel(id: "gpt-6.3-astra", modalities: [.text, .audio, .video]), provider: login(.apiKey)
        )
        XCTAssertTrue((prepared.first?.parts.first as? UIMessagePart.Text)?.text.contains("早期视频") == true)
        try assertWAV(prepared.last?.parts.first)
        XCTAssertEqual((original.parts.first as? UIMessagePart.Audio)?.url, url.absoluteString)
        XCTAssertTrue(history.parts.first is UIMessagePart.Video)
    }

    func testSIWCRejectsAudioWithoutLeakingProviderErrorsOrTemporaryNames() async throws {
        let raw = #"HTTP 400: {"error":{"code":"subscription_sharing_unsupported_capability","param":"input"}}"#
        XCTAssertEqual(ChatViewModel.userFacingGenerationError(raw), OutboundMedia.unsupportedInput)
        let original = user(UIMessagePart.Audio(url: "data:audio/wav;base64,UklGRg==",
                                                fileName: "录音.wav", mime: "audio/wav", metadata: nil))
        let model = makeModel(id: "gpt-6.3-astra", modalities: [.text, .audio])
        let history = try await ChatViewModel.prepareOutboundMediaAttachments(
            [original, .companion.user(prompt: "继续")], model: model, provider: login(.chatgptSiwc)
        )
        XCTAssertTrue((history[0].parts.first as? UIMessagePart.Text)?.text.contains("录音.wav") == true)
        XCTAssertTrue(original.parts.first is UIMessagePart.Audio)
        let name = "amber-picked-\(UUID()).mov"
        let video = MessageKt.mediaVideoPart(url: "file:///video.mov", mime: "video/quicktime", fileName: name,
                                             fileSizeBytes: nil, durationSeconds: nil, thumbnailPath: nil)
        XCTAssertEqual(ChatVideoDescriptor(part: video, id: "old").title, "相册视频.mov")
        XCTAssertEqual(video.displayFileName(), name)
        XCTAssertEqual(OutboundMedia.videoName("amber-picked-旅途.mov"), "amber-picked-旅途.mov")
    }

    func testLoginVideoFramesAndAudioTrack() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let silent = dir.appendingPathComponent("silent.mp4")
        let sound = dir.appendingPathComponent("sound.m4a")
        let video = dir.appendingPathComponent("amber-picked-\(UUID()).mp4")
        try makeM4A(sound)
        let writer = try AVAssetWriter(outputURL: silent, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 96
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for index in 0..<6 {
            var pixel: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 160, 96, kCVPixelFormatType_32BGRA, nil, &pixel), kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixel)
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(index * 40), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            while !input.isReadyForMoreMediaData && writer.status == .writing {
                try await Task.sleep(for: .milliseconds(5))
            }
            if let error = writer.error { throw error }
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: 6)))
        }
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1))
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        let mix = AVMutableComposition()
        let range = CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1))
        for (type, url) in [(AVMediaType.video, silent), (.audio, sound)] {
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: type)
            let target = try XCTUnwrap(mix.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid))
            try target.insertTimeRange(range, of: XCTUnwrap(tracks.first), at: .zero)
        }
        let export = try XCTUnwrap(AVAssetExportSession(asset: mix, presetName: AVAssetExportPresetPassthrough))
        try await export.export(to: video, as: .mp4)
        let imported = try await ChatMediaAttachmentImporter.importFromFileURL(video, explicitKind: .video)
        defer {
            try? FileManager.default.removeItem(at: imported.fileURL)
            if let thumbnail = imported.thumbnailURL { try? FileManager.default.removeItem(at: thumbnail) }
        }
        XCTAssertEqual(imported.fileName, "相册视频.mp4")
        let source = user(UIMessagePart.Video(url: video.absoluteString, mime: "video/mp4", metadata: nil))
        let clips = IOSWatchVideo.attachments([source])
        XCTAssertEqual(clips.first?.id, source.id.toHexDashString() + ":0")
        let inspection = try await OutboundMedia.inspectVideo(source: video.absoluteString, mime: "video/mp4",
            start: 0, end: 1, frames: true, audio: true)
        XCTAssertEqual(inspection.samples.count, 6)
        XCTAssertEqual(inspection.wav?.prefix(4), Data("RIFF".utf8))
        let model = makeModel(id: "gpt-6.3-astra", modalities: [.text, .image, .video, .audio])
        let prepared = try await ChatViewModel.prepareOutboundMediaAttachments([source], model: model, provider: login(.chatgptSiwc))
        let parts = try XCTUnwrap(prepared.first?.parts)
        let frames = parts.compactMap { ($0 as? UIMessagePart.Image)?.url }
        XCTAssertEqual(frames.count, 6)
        XCTAssertTrue(frames.allSatisfy { $0.hasPrefix("data:image/jpeg;base64,/9j/") })
        XCTAssertGreaterThan(Set(frames).count, 1)
        XCTAssertEqual(parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.filter { $0.hasSuffix(" 秒") }.count, 6)
        XCTAssertTrue(parts.allSatisfy { $0 is UIMessagePart.Text || $0 is UIMessagePart.Image })
        // The provider projection has frames only. Background tools must resolve the original ID.
        let suite = "watch-background-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = IOSSearchTestCredentialStore()
        let settings = IOSSharedSettingsStore(userDefaults: defaults, loadCredential: credentials.load,
            storeCredential: credentials.store, deleteCredential: credentials.delete)
        let runtime = ChatToolRuntime(settingsStore: SettingsStore(userDefaults: defaults), sharedSettings: settings,
            localToolExecutor: nil, searchTransport: IOSForegroundNoopSearchTransport(),
            mcpManager: IOSMcpManager(sharedSettings: settings, configStore: .shared))
        let tools = runtime.backgroundToolExecutors(providerSetting: login(.chatgptSiwc),
            params: IOSChatForegroundFixtures.makeParams(toolNames: [], tools: [IOSWatchVideo.declaration]),
            runId: suite, messages: [source], mediaSnapshot: IOSChatBackgroundMessagesSnapshot(prepared))
        struct VideoExecutor: @unchecked Sendable {
            let tool: any IOSToolExecutor
            nonisolated func run(_ input: String) async -> IOSAgentToolOutcome {
                await tool.execute(name: IOSWatchVideo.name, arguments: input, isUserInitiated: false)
            }
        }
        let executor = VideoExecutor(tool: try XCTUnwrap(tools[IOSWatchVideo.name]))
        let id = try XCTUnwrap(clips.first?.id)
        let result = await executor.run(#"{"attachment_id":"\#(id)"}"#)
        guard case .filled(let json) = result else { return XCTFail("未返回附件分析结果") }
        let report = try JSONDecoder().decode(IOSWatchVideo.Report.self, from: Data(json.utf8))
        XCTAssertTrue(report.evidence.contains("metadata"))
        XCTAssertNotNil(report.duration_seconds)
        XCTAssertTrue(report.limitations.contains("尚未配置云端语音转写。"))
        XCTAssertTrue(runtime.videoCalls.isEmpty)
        let header = try XCTUnwrap((parts.first as? UIMessagePart.Text)?.text)
        XCTAssertTrue(header.contains("相册视频.mp4") && header.contains("不含声音"))
        let codex = try await ChatViewModel.prepareOutboundMediaAttachments([source], model: model, provider: login(.codexOauth))
        try assertWAV(codex[0].parts.last)
        XCTAssertTrue(source.parts.first is UIMessagePart.Video)
        let data = "data:video/mp4;base64," + (try Data(contentsOf: silent)).base64EncodedString()
        let silentSource = user(UIMessagePart.Video(url: data, mime: "video/mp4", metadata: nil))
        let silentResult = try await ChatViewModel.prepareOutboundMediaAttachments([silentSource], model: model, provider: login(.codexOauth))
        XCTAssertTrue((silentResult[0].parts.first as? UIMessagePart.Text)?.text.contains("仅画面关键帧") == true)
        XCTAssertFalse(silentResult[0].parts.contains { $0 is UIMessagePart.Audio })
    }

    func testMediaBudgetDowngradesOlderTurnsAndUsesDurationTokenFormula() {
        let v1 = MessageKt.mediaVideoPart(
            url: "data:video/mp4;base64," + String(repeating: "A", count: 100_000),
            mime: "video/mp4",
            fileName: "old.mp4",
            fileSizeBytes: nil,
            durationSeconds: KotlinDouble(value: 10.0),
            thumbnailPath: nil
        )
        let m1 = UIMessage(id: KotlinUuid.companion.random(), role: .user, parts: [v1], annotations: [], createdAt: chatNowLocalDateTime(), finishedAt: nil, modelId: nil, usage: nil, translation: nil)
        // Duration 10s * 260 = 2600 tokens (never ~25,000 from base64 length)
        let tokens = IOSContextCompactionCoordinator.estimatedTokensForRequest([m1])
        XCTAssertEqual(tokens, 2601) // 2600 + role.name("USER", 4 chars / 4 = 1)

        let m2 = UIMessage.companion.user(prompt: "turn 2")
        let m3 = UIMessage.companion.user(prompt: "turn 3")
        let budgeted = IOSMediaAttachmentRequestBudget.apply([m1, m2, m3])
        XCTAssertFalse(budgeted[0].parts.contains { $0 is UIMessagePart.Video })
        XCTAssertTrue((budgeted[0].parts.first as? UIMessagePart.Text)?.text.contains("早期视频附件: old.mp4, 0:10") == true)
        // Original message untouched
        XCTAssertTrue(m1.parts.first is UIMessagePart.Video)
    }

    func testMissingLocalFileDescriptorsDegradeGracefully() {
        let missingPath = "file:///tmp/does-not-exist-\(UUID().uuidString).mp3"
        let audioPart = UIMessagePart.Audio(url: missingPath, fileName: "gone.mp3", mime: "audio/mpeg", metadata: nil)
        let audioDesc = ChatAudioDescriptor(part: audioPart, id: "a1")
        XCTAssertNil(audioDesc.playbackURL)

        let videoPart = UIMessagePart.Video(url: "amber-missing-blob://video", mime: "video/mp4", metadata: nil)
        let videoDesc = ChatVideoDescriptor(part: videoPart, id: "v1")
        XCTAssertNil(videoDesc.playbackURL)
    }
}

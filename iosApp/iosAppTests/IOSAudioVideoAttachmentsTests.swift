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
            providerOverwrite: nil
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

        // Layer B: protocol checks
        XCTAssertNil(ChatViewModel.validateVideoAudioCapabilities(media: [video, m4a], model: fullMultimodal, provider: geminiProvider))
        XCTAssertTrue(ChatViewModel.validateVideoAudioCapabilities(media: [mp3], model: fullMultimodal, provider: claudeProvider)?.contains("Claude") == true)
        XCTAssertTrue(ChatViewModel.validateVideoAudioCapabilities(media: [mp3], model: fullMultimodal, provider: responsesOpenAI)?.contains("Responses") == true)
        XCTAssertTrue(ChatViewModel.validateVideoAudioCapabilities(media: [video], model: fullMultimodal, provider: officialOpenAI)?.contains("OpenAI 官方接口暂不支持直接发送视频") == true)
        XCTAssertTrue(ChatViewModel.validateVideoAudioCapabilities(media: [m4a], model: fullMultimodal, provider: officialOpenAI)?.contains("MP3 / WAV") == true)
        XCTAssertNil(ChatViewModel.validateVideoAudioCapabilities(media: [mp3], model: fullMultimodal, provider: officialOpenAI))
        XCTAssertNil(ChatViewModel.validateVideoAudioCapabilities(media: [video, m4a], model: fullMultimodal, provider: openRouter))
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

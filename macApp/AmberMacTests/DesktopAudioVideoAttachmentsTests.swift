import Foundation
import Testing
@testable import AmberMac

@MainActor
struct DesktopAudioVideoAttachmentsTests {
    @Test func inlineMediaNeverUsesPayloadAsDisplayTitle() {
        #expect(DesktopVideoMedia(url: "data:video/mp4;base64,c2VjcmV0").displayTitle == "视频")
        #expect(DesktopAudioMedia(url: "data:audio/mpeg;base64,c2VjcmV0").displayTitle == "音频")
        #expect(DesktopAudioMedia(url: "file:///voice.m4a").displayTitle == "voice.m4a")
    }

    private func mediaDoc(kind: DesktopImportedDocument.Kind, name: String, mime: String, bytes: Int = 1024 * 1024, duration: Double? = 12.0) -> DesktopImportedDocument {
        DesktopImportedDocument(
            id: UUID(),
            name: name,
            sourceURL: URL(fileURLWithPath: "/tmp/\(name)"),
            kind: kind,
            byteCount: bytes,
            text: "",
            image: nil,
            pageCount: nil,
            note: nil,
            mimeType: mime,
            preservedFileURL: URL(fileURLWithPath: "/tmp/\(name)"),
            durationSeconds: duration,
            thumbnailURL: nil,
            mediaThumbnailData: nil
        )
    }

    @Test func modelConfigurationDecodesLegacySupportsVisionAndSupportsFourModalities() throws {
        let legacyJSON = #"{"modelID":"custom-model","supportsVision":true}"#
        let legacy = try JSONDecoder().decode(DesktopModelConfiguration.self, from: Data(legacyJSON.utf8))
        #expect(legacy.supportsImageInput)
        #expect(!legacy.supportsVideoInput)
        #expect(!legacy.supportsAudioInput)

        let explicit = DesktopModelConfiguration(
            modelID: "gemini-2.5-pro",
            supportsVision: true,
            inputModalities: [.text, .image, .video, .audio]
        )
        let data = try JSONEncoder().encode(explicit)
        let decoded = try JSONDecoder().decode(DesktopModelConfiguration.self, from: data)
        #expect(decoded.effectiveInputModalities == Set([.text, .image, .video, .audio]))
        #expect(decoded.supportsVideoInput)
        #expect(decoded.supportsAudioInput)
    }

    @Test func auxiliaryRoutingEnforcesDualLayerModalityProtocolAndSizeGates() throws {
        let video = DesktopMessageAttachment(mediaDoc(kind: .video, name: "clip.mp4", mime: "video/mp4"))
        let m4a = DesktopMessageAttachment(mediaDoc(kind: .audio, name: "voice.m4a", mime: "audio/mp4"))
        let mp3 = DesktopMessageAttachment(mediaDoc(kind: .audio, name: "voice.mp3", mime: "audio/mpeg"))
        let oversized = DesktopMessageAttachment(mediaDoc(kind: .video, name: "huge.mp4", mime: "video/mp4", bytes: 16 * 1024 * 1024))

        let textImageOnlyModel = DesktopModelConfiguration(modelID: "gemini-2.5-pro", supportsVision: true, inputModalities: [.text, .image])
        let fullModel = DesktopModelConfiguration(modelID: "gemini-2.5-pro", supportsVision: true, inputModalities: [.text, .image, .video, .audio])

        let geminiTextOnly = DesktopProviderConfiguration(name: "Gemini", kind: .gemini, baseURL: "https://generativelanguage.googleapis.com/v1beta", models: [textImageOnlyModel])
        let geminiFull = DesktopProviderConfiguration(name: "Gemini", kind: .gemini, baseURL: "https://generativelanguage.googleapis.com/v1beta", models: [fullModel])
        let claudeFull = DesktopProviderConfiguration(name: "Claude", kind: .claude, baseURL: "https://api.anthropic.com/v1", models: [fullModel])
        let responsesFull = DesktopProviderConfiguration(name: "Responses", kind: .responses, baseURL: "https://api.openai.com/v1", models: [fullModel])
        let officialOpenAI = DesktopProviderConfiguration(name: "OpenAI", kind: .openAI, baseURL: "https://api.openai.com/v1", models: [fullModel])
        let openRouter = DesktopProviderConfiguration(name: "OpenRouter", kind: .openAI, baseURL: "https://openrouter.ai/api/v1", models: [fullModel])

        // Layer A: model missing VIDEO/AUDIO
        #expect(throws: DesktopRuntimeError.self) {
            try DesktopAuxiliaryRouting.validateMediaCapabilities(media: [video], provider: geminiTextOnly)
        }
        #expect(throws: DesktopRuntimeError.self) {
            try DesktopAuxiliaryRouting.validateMediaCapabilities(media: [mp3], provider: geminiTextOnly)
        }

        // Layer B: protocol checks
        try DesktopAuxiliaryRouting.validateMediaCapabilities(media: [video, m4a], provider: geminiFull)
        try DesktopAuxiliaryRouting.validateMediaCapabilities(media: [mp3], provider: officialOpenAI)
        try DesktopAuxiliaryRouting.validateMediaCapabilities(media: [video, m4a], provider: openRouter)

        #expect(throws: DesktopRuntimeError.self) {
            try DesktopAuxiliaryRouting.validateMediaCapabilities(media: [mp3], provider: claudeFull)
        }
        #expect(throws: DesktopRuntimeError.self) {
            try DesktopAuxiliaryRouting.validateMediaCapabilities(media: [mp3], provider: responsesFull)
        }
        #expect(throws: DesktopRuntimeError.self) {
            try DesktopAuxiliaryRouting.validateMediaCapabilities(media: [video], provider: officialOpenAI)
        }
        #expect(throws: DesktopRuntimeError.self) {
            try DesktopAuxiliaryRouting.validateMediaCapabilities(media: [m4a], provider: officialOpenAI)
        }

        // Size limit check (15 MB)
        let settings = DesktopSettings(
            defaults: UserDefaults(suiteName: "amber.av-test." + UUID().uuidString)!,
            credentials: DesktopMemoryCredentials()
        )
        try settings.saveProvider(geminiFull, apiKey: "k")
        #expect(throws: DesktopRuntimeError.self) {
            _ = try DesktopAuxiliaryRouting.chatConfiguration(settings: settings, hasImages: false, pendingMedia: [oversized])
        }
    }

    @Test func contextBudgetUsesDurationAndFileSizeFormulasForVideoAndAudio() {
        let videoMsg = DesktopMessage(
            role: .user,
            text: "",
            videos: [DesktopVideoMedia(url: "file:///clip.mp4", title: "clip.mp4", mimeType: "video/mp4", fileSizeBytes: 5_000_000, durationSeconds: 20.0)]
        )
        // 20 * 260 = 5200 tokens
        #expect(DesktopContextBudget.messageTokens(videoMsg) == 5_200)

        let audioMsg = DesktopMessage(
            role: .user,
            text: "",
            audios: [DesktopAudioMedia(url: "file:///memo.m4a", fileName: "memo.m4a", mimeType: "audio/mp4", fileSizeBytes: 200_000, durationSeconds: 30.0)]
        )
        // 30 * 32 = 960 tokens
        #expect(DesktopContextBudget.messageTokens(audioMsg) == 960)

        let fallbackVideo = DesktopMessage(
            role: .user,
            text: "",
            videos: [DesktopVideoMedia(url: "file:///unknown.mp4")]
        )
        #expect(DesktopContextBudget.messageTokens(fallbackVideo) == 2_400)
    }

    @Test func attachmentAndResolverKeepFileFirstAndTolerateMissingFiles() {
        let doc = mediaDoc(kind: .video, name: "demo.mp4", mime: "video/mp4", bytes: 2_000_000, duration: 15.0)
        let attachment = DesktopMessageAttachment(doc)
        #expect(attachment.kind == .video)
        #expect(attachment.dataURL == nil)
        #expect(attachment.localPath == "/tmp/demo.mp4")
        #expect(attachment.durationSeconds == 15.0)

        #expect(DesktopMediaURLResolver.resolve("file:///nonexistent-\(UUID().uuidString).mp4", defaultExtension: "mp4") == nil)
        #expect(DesktopMediaURLResolver.resolve("amber-missing-blob://audio", defaultExtension: "mp3") == nil)
    }
}

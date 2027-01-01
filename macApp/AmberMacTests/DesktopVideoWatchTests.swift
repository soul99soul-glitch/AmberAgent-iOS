@preconcurrency import AVFoundation
import Foundation
import ImageIO
import Testing
@preconcurrency import Shared
@testable import AmberMac

struct DesktopVideoWatchTests {
    typealias Service = DesktopVideoWatchService

    @MainActor @Test func videoRequiresExplicitTranscriptionService() throws {
        let suite = "watch-asr-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = DesktopMemoryVoiceSecretStore()
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials(), voiceSecrets: secrets)
        let chat = DesktopProviderConfiguration(name: "Chat", kind: .openAI, baseURL: "https://chat.invalid/v1",
            models: [.init(modelID: "text-only")])
        try settings.saveProvider(chat, apiKey: "chat-test")
        #expect(settings.resolvedCloudAsrConfiguration().baseUrl == chat.baseURL)
        #expect(settings.resolvedCloudAsrConfiguration().apiKey != nil)
        #expect(Service.configured(settings).online(.whisper) == nil)

        settings.voiceSettings.cloudAsrLinkedProviderId = chat.id.uuidString
        #expect(Service.configured(settings).online(.whisper) != nil)
        settings.voiceSettings.cloudAsrLinkedProviderId = nil
        try #require(settings.setCloudAsrApiKey("asr-test"))
        #expect(Service.configured(settings).online(.whisper) != nil)
        // A stale reference (e.g. a locked keychain) must not fall back to chat either.
        secrets.delete(key: try #require(settings.voiceSettings.cloudAsrApiKeyRef))
        #expect(Service.configured(settings).online(.whisper) == nil)
    }

    @MainActor @Test func mediaASRTriesOnlyEligibleSourcesAndStopsOnSuccess() async throws {
        var calls = [VideoASR.Source]()
        func run(_ mode: MediaASRMode, success: VideoASR.Source?) async throws -> VideoASR.Source? {
            calls.removeAll()
            let result = try await VideoASR.transcribe(mode: mode) { source in
                calls.append(source)
                if source == success { return "  识别结果  " }
                if source == .whisper { return nil } // no configuration
                if source == .dashscope { throw URLError(.timedOut) }
                return " "
            } offline: {
                calls.append(.tinyasr)
                return success == .tinyasr ? "识别结果" : nil
            }
            #expect(result?.text == (success == nil ? nil : "识别结果"))
            return result?.source
        }
        #expect(try await run(.onlineFirst, success: .gemini) == .gemini)
        #expect(calls == [.whisper, .dashscope, .gemini])
        #expect(try await run(.onlineFirst, success: .tinyasr) == .tinyasr)
        #expect(calls == [.whisper, .dashscope, .gemini, .tinyasr])
        #expect(try await run(.localFirst, success: .tinyasr) == .tinyasr)
        #expect(calls == [.tinyasr])
        #expect(try await run(.localFirst, success: .dashscope) == .dashscope)
        #expect(calls == [.tinyasr, .whisper, .dashscope])
        #expect(try await run(.localOnly, success: nil) == nil)
        #expect(calls == [.tinyasr])
        #expect(try await run(.localOnly, success: .tinyasr) == .tinyasr)
        #expect(calls == [.tinyasr])
        for mode in MediaASRMode.allCases {
            #expect(VideoASR.unavailable(mode).contains("在线转写") && VideoASR.unavailable(mode).contains("TinyASR"))
        }
    }

    @MainActor @Test func localOnlyDoesNotReadVoiceSecrets() throws {
        struct NoSecrets: DesktopVoiceSecretStore {
            func load(key: String) -> String? { Issue.record("unexpected credential read"); return nil }
            func store(key: String, value: String) -> Bool { false }
            func delete(key: String) -> Bool { false }
        }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials(), voiceSecrets: NoSecrets())
        settings.voiceSettings.cloudAsrApiKeyRef = "test"
        settings.voiceSettings.mediaAsrMode = .localOnly
        let service = Service.configured(settings)
        #expect(service.mode == .localOnly)
        #expect(service.online(.whisper) == nil)
        #expect(service.online(.dashscope) == nil)
        #expect(service.online(.gemini) == nil)
    }

    @MainActor @Test func fileASRReusesRealtimeRegionAndParsesTimedSentences() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials(),
                                       voiceSecrets: DesktopMemoryVoiceSecretStore())
        #expect(settings.voiceSettings.mediaAsrMode == .onlineFirst)
        #expect(VideoASR.client(.dashscope, settings: settings) == nil)
        #expect(VideoASR.client(.gemini, settings: settings) == nil)
        try settings.saveDashScopeRealtime(apiKey: "fixture-key")
        settings.voiceSettings.dashScopeVoice.workspaceID = "testspace"
        settings.voiceSettings.dashScopeVoice.region = .singapore
        let dash = try #require(VideoASR.client(.dashscope, settings: settings))
        let request = try dash.request(Data(repeating: 0, count: 150 * 32000 + 44))
        #expect(request.url?.host == "testspace.ap-southeast-1.maas.aliyuncs.com")
        #expect(request.url?.path == "/api/v1/services/aigc/multimodal-generation/generation")
        #expect(request.value(forHTTPHeaderField: "X-DashScope-WorkSpace") == "testspace")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key")
        let body = try #require(request.httpBody)
        #expect(body.count < 10_000_000)
        let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(payload["model"] as? String == "qwen-audio-4-asr")
        let data = Data(#"{"sentences":[{"begin_time":1050,"text":"甲"},{"begin_time":9000,"text":"乙"}]}"#.utf8)
        let text = try dash.transcript(data, offset: 150)
        #expect(text == "[02:31] 甲\n[02:39] 乙")
        #expect(Service.offsetTranscript(text, by: 60) == "[03:31] 甲\n[03:39] 乙")
        #expect(throws: (any Error).self) { try dash.transcript(Data(#"{"text":"fixture-key"}"#.utf8), offset: 0) }
        try settings.saveGeminiLiveConfiguration(apiKey: "gemini-fixture")
        let gemini = try #require(VideoASR.client(.gemini, settings: settings))
        #expect(gemini.url.path == "/v1beta/models/gemini-3.6-flash:generateContent")
        #expect(gemini.url.query == nil)
        let response = Data(#"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"thought":true,"text":"ignore"},{"text":"回答"}]}}]}"#.utf8)
        #expect(try gemini.transcript(response, offset: 150) == "[02:30] 回答")
    }

    @Test func remoteCredentialsAreRejectedWithoutBlockingOrdinarySubtitles() async throws {
        var service = Service()
        service.binaries = .init(downloader: nil, ffmpeg: nil, ffprobe: nil)
        let ordinary = "[00:01] 浏览器如何保存 cookie？ Chocolate chip cookies."
        let args: Service.Arguments = ["url": .string("https://youtu.be/example"), "prefetched_subtitles": .string(ordinary)]
        let clean = await service.watch(args, remote: true)
        #expect(clean.ok && clean.transcript_excerpt == ordinary)
        _ = try clean.encoded()
        for marker in ["SESSDATA=x", "bili_jct=x", "DedeUserID=1", "Cookie: a=b", "Set-Cookie: id=x",
                       "authorization:\tBearer value", "Authorization: Basic value", "access_token=x", "80% sig%253Dx", "session_id=x",
                       "session-id=x", "sessionid=x", "xsec_token=x", "auth-key=x", "xsec%252Dtoken%253Dx"] {
            for field in ["prefetched_subtitles", "prefetched_title"] {
                var unsafe = args
                unsafe[field] = .string("[00:02] \(marker)")
                let result = await service.watch(unsafe, remote: true)
                #expect(!result.ok && !result.limitations.isEmpty)
                #expect(!String(decoding: try result.encoded(), as: UTF8.self).contains(marker))
            }
            var report = clean
            report.highlights = [.init(time: "00:03", text: marker)]
            #expect(throws: Service.Failure.self) { try report.encoded() }
        }
        var report = clean
        report.visual_notes = "Authorization: Bearer value"
        #expect(throws: Service.Failure.self) { try report.encoded() }
    }

    @MainActor @Test func genericVideoCallDoesNotStartOrUpdateOrchestration() async throws {
        let suite = "watch-relay-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let store = DesktopCloudSelfStore(settings: settings, searchSettings: DesktopSearchSettings(defaults: defaults),
                                          defaults: defaults)
        let owner = UUID().uuidString
        var writes = 0
        store.activeOrchestrationCardInserter = { _, _ in writes += 1; return true }
        let reply = await store.executeRelayAgentTool(name: "device_call",
            argumentsJSON: #"{"deviceId":"other","tool":" video.watch ","orchestrationId":"v"}"#, conversationId: owner)
        #expect(reply.contains("watch_video"))
        #expect(writes == 0 && store.activeOrchestrationsByConversation[owner] == nil)
        #expect(store.recentCallReceipts.isEmpty)
    }

    @Test func sectionDownloadAllowsPortraitAndHigherResolutionOnlyStreams() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("watch-section-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let echo = URL(fileURLWithPath: "/bin/echo")
        let job = Service.Job(url: try #require(URL(string: "https://example.invalid/video")), folder: folder,
                              binaries: .init(downloader: echo, ffmpeg: echo, ffprobe: nil))
        // Echo captures the actual argv without fetching media or producing an output video.
        await #expect(throws: Service.Failure.self) { try await job.contactSheet(start: 10, end: 70) }
        let argv = try String(contentsOf: folder.appendingPathComponent("stdout"), encoding: .utf8)
        #expect(argv.contains("-f bv[height<=480]/b[height<=480]/wv/w --download-sections *10-70 --max-filesize 25M"))
    }

    @MainActor @Test func capabilitiesConsentAndRPC() async throws {
        let suite = "watch-video-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let consent = DesktopDeviceToolConsentStore(defaults: defaults)
        let executor = DesktopDeviceToolExecutor(consentStore: consent)
        let call = DesktopDeviceCallItem(callId: "v", tool: "video.watch",
            args: ["url": .string("https://b23.tv/example"), "prefetched_subtitles": .string("[00:01] 视频正文")],
            deadlineAt: Int64(Date().timeIntervalSince1970 * 1000) + 180_000)
        #expect(!executor.announcedTools().contains(call.tool))
        #expect(await executor.execute(call).status == "denied")
        consent.macRunTask = true
        let payload = executor.buildCapabilitiesPayload(appVersion: "test")
        #expect(payload.tools.contains(call.tool))
        #expect(payload.consent["macRunTask"] == true)
        #expect(payload.toolSpecs?.contains(where: { $0.name == call.tool }) == true)
        let response = await executor.execute(call)
        #expect(response.status == "ok")
        let result = try #require(response.result.objectValue)
        #expect(result["executor"] == .string("mac_remote"))
        #expect(result["source"] == .string("bilibili"))
        #expect(result["evidence"] == .array([.string("subtitles")]))
        #expect(result["ok"] == .bool(true))
        consent.macRunTask = false
        #expect(await executor.execute(call).status == "denied")
    }

    @MainActor @Test func distinctTimeoutAndRegistry() {
        #expect(DesktopDeviceToolExecutor.executionBudget(tool: "video.watch", remaining: 180) == 150)
        #expect(DesktopDeviceToolExecutor.executionBudget(tool: "video.watch", remaining: 31) == 31)
        #expect(DesktopDeviceToolExecutor.executionBudget(tool: "device_status", remaining: 180) == 14)
        #expect(DesktopToolRegistry.declarations.contains { $0.name == "watch_video" })
        let tool = DesktopToolCall(id: "v", name: "watch_video", status: .running)
        #expect(DesktopHumanStatusPhrase.livePhrase(for: tool) == Service.subtitleStatus)
    }

    @Test func compactCaptions() {
        let vtt = "WEBVTT\r\n\r\n00:00:02.430 --> 00:00:04.200 align:start\r\n<c>第一句</c>\r\n\r\n00:04.200 --> 00:06.300\r\n第一句\r\n第二句"
        #expect(Service.parseSubtitles(Data(vtt.utf8)) == "[00:02] 第一句\n[00:04] 第二句")
        let srt = "1\n01:01:02,250 --> 01:01:04,000\n文字\n"
        #expect(Service.parseSubtitles(Data(srt.utf8)) == "[61:02] 文字")
        let json = #"{"events":[{"tStartMs":125030,"segs":[{"utf8":"很"},{"utf8":"好"}]},{"tStartMs":126000,"segs":[{"utf8":"很好"}]}]}"#
        #expect(Service.parseSubtitles(Data(json.utf8)) == "[02:05] 很好")
        #expect(Service.parseSubtitles(Data("<html>登录</html>".utf8)).isEmpty)
    }

    @Test func chineseBeforeEnglish() async throws {
        let data = #"{"subtitles":{"en":[{"ext":"vtt","data":"00:01.000 --> 00:02.000\nHello"}]},"automatic_captions":{"ai-zh":[{"ext":"srt","data":"00:01.000 --> 00:02.000\n你好"}]}}"#
        let metadata = try JSONDecoder().decode(Service.Metadata.self, from: Data(data.utf8))
        let folder = FileManager.default.temporaryDirectory
        let job = Service.Job(url: folder, folder: folder, binaries: .init())
        #expect(await job.subtitles(metadata) == "[00:01] 你好")
    }

    @Test func escapedUTF8Budget() throws {
        var report = Service.Report(source: "youtube", executor: "mac_remote")
        report.transcript_excerpt = String(repeating: "你好！🙂\n/\"\\\t", count: 15_000)
        report.highlights = Array(repeating: .init(time: "01:02", text: String(repeating: "段", count: 300)), count: 60)
        report.visual_notes = String(repeating: "细节", count: 3000)
        let data = try report.encoded()
        #expect(data.count <= 48 * 1024)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let text = try #require(object["transcript_excerpt"] as? String)
        #expect(!text.isEmpty && !text.contains("�"))
        #expect((object["limitations"] as? [String])?.isEmpty == false)
    }

    @Test func prefetchSkipsNetworkAndNoEvidenceFails() async {
        var service = Service()
        service.binaries = .init(downloader: nil, ffmpeg: nil, ffprobe: nil)
        var args: Service.Arguments = ["url": .string("https://youtu.be/abc"), "prefetched_title": .string("只有标题")]
        let failed = await service.watch(args, remote: true)
        #expect(!failed.ok && failed.transcript_excerpt.isEmpty && !failed.limitations.isEmpty)
        args["prefetched_subtitles"] = .string("[00:01] 你好")
        let fast = await service.watch(args, remote: true)
        #expect(fast.ok && fast.limitations.isEmpty)
        #expect(!Service.wantsFrames(args))
        #expect(Service.wantsFrames(["focus_end_sec": .int(40)]))
        #expect(Service.wantsFrames(["include_frames": .bool(true)]))
        args["question"] = .string("PPT 上有什么代码？")
        #expect(Service.wantsFrames(args))
        let partial = await service.watch(args, remote: true)
        #expect(partial.ok && !partial.limitations.isEmpty && partial.visual_notes.isEmpty)
        args["url"] = .string("file:///tmp/file.mov")
        #expect(await !service.watch(args, remote: true).ok)
        args["url"] = .string("http://127.0.0.1/video")
        #expect(await !service.watch(args, remote: true).ok)
    }

    @MainActor @Test func attachmentReachesAgentWithoutSendingLocalPath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("watch-agent-\(UUID())")
        let suite = "watch-agent-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials, voiceSecrets: DesktopMemoryVoiceSecretStore())
        let tasks = DesktopAgentTasks(defaults: defaults)
        await tasks.waitUntilLoaded()
        let owner = UUID()
        let id = try await tasks.begin(conversationID: owner, title: "视频", cancel: {})
        let text = DesktopKMPProvider()
        let files = DesktopWorkspaceFiles(directory: root.appendingPathComponent("files"),
                                          locationsFile: root.appendingPathComponent("locations.json"))
        let provider = DesktopAgentProvider(text: text, tasks: tasks, files: files,
            knowledge: DesktopKnowledgeStore(directory: root.appendingPathComponent("knowledge")),
            mcp: DesktopMCPManager(store: DesktopMCPStore(defaults: defaults, credentials: credentials)),
            collaborations: DesktopCollaborations(settings: settings, provider: text, directory: root.appendingPathComponent("collab")),
            searchSettings: DesktopSearchSettings(defaults: defaults))
        let executor = try provider.standaloneExecutor(id: id, context: DesktopRunContext(conversationID: owner, toolsEnabled: true))
        executor.exposure.exposeToolNames(names: ["watch_video"])
        let file = root.appendingPathComponent("test.mov")
        try Data([0]).write(to: file)
        let message = try text.userMessage(id: UUID(), text: "看一下", attachments: [
            .init(name: "test.mov", mimeType: "video/quicktime", kind: .video, localPath: file.path)])
        let model = DesktopModelConfiguration(modelID: "text-only", inputModalities: [.text], supportsToolCall: true)
        try settings.saveProvider(.init(name: "Chat", kind: .openAI, baseURL: "https://chat.invalid/v1", models: [model]),
                                  apiKey: "chat-test")
        settings.selectModel(model.id)
        tasks.toolsEnabled = true
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([]),
                                         provider: provider, files: files, agentTasks: tasks)
        let history = message.mediaForValidation
        #expect(history.first?.localPath == file.path)
        #expect(try workspace.requestConfiguration(submission: history).0.modelID == model.modelID)
        let remote = DesktopMessage(role: .user, text: "链接", videos: [.init(url: "https://example.invalid/video.mp4")])
        #expect(remote.mediaForValidation.first?.localPath == nil)
        #expect(throws: DesktopRuntimeError.self) { try workspace.requestConfiguration(submission: remote.mediaForValidation) }
        let largeAudio = DesktopMessageAttachment(name: "large", kind: .audio, byteCount: 16 * 1024 * 1024)
        let sizeError = #expect(throws: DesktopRuntimeError.self) {
            try workspace.requestConfiguration(submission: history + [largeAudio])
        }
        #expect(sizeError?.localizedDescription.contains("15 MB") == true)
        tasks.toolsEnabled = false
        #expect(throws: DesktopRuntimeError.self) { try workspace.requestConfiguration(submission: history) }
        tasks.toolsEnabled = true
        let bridge = DesktopProviderBridge.shared
        let input = try bridge.agentRequestHistory(messages: bridge.messages(json: DesktopJSON.encode([message])))
        let projected = DesktopAgentProvider.projectWatchAttachments(input, executor: executor, direct: false)
        let attachment = try #require(executor.videoAttachments.keys.first)
        #expect(projected.first?.toText().contains(attachment) == true)
        #expect(projected.first?.toText().contains(file.path) == false)
        #expect(input.first?.parts.contains { $0 is UIMessagePart.Video } == true)
        let invocation = try bridge.toolInvocation(callId: "watch-test", name: "watch_video",
            arguments: try DesktopJSON.encode(["attachment_id": attachment]))
        let tool = try #require(invocation.parts.compactMap { $0 as? UIMessagePart.Tool }.first)
        let outcome = await executor.execute(tool: tool, isUserInitiated: true)
        guard case .filled(let output) = outcome else {
            Issue.record("Agent did not return a video report")
            return
        }
        let object = try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        #expect(object["ok"] as? Bool == false)
        #expect(object["executor"] as? String == "mac_local")
        #expect(DesktopVideoWatchProgress.shared.phrases["watch-test"] == nil)
        await tasks.finish(id, status: .completed)
    }

    @Test func longRecordingIsSplitIntoBoundedWAVsWithAbsoluteOffsets() async throws {
        let file = URL.temporaryDirectory.appending(path: "\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
        buffer.frameLength = 16000
        buffer.floatChannelData?[0].update(repeating: 0, count: 16000)
        do {
            let writer = try AVAudioFile(forWriting: file, settings: format.settings)
            for _ in 0..<301 { try writer.write(from: buffer) }
        }
        let text = try await OutboundMedia.transcribeWindows(file) { wav, offset in
            #expect(wav.prefix(4) == Data("RIFF".utf8))
            #expect(wav.count == 44 + (offset == 300 ? 1 : 150) * 32000)
            return String(offset)
        }
        #expect(text == "0\n150\n300")
    }

    @Test func nativeAudioFallback() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
        buffer.frameLength = 16000
        buffer.floatChannelData?[0].initialize(repeating: 0, count: 16000)
        try AVAudioFile(forWriting: file, settings: format.settings).write(from: buffer)
        var service = Service()
        service.binaries = .init(downloader: nil, ffmpeg: nil, ffprobe: nil)
        let missing = await service.watch([:], remote: false, localFile: file)
        #expect(!missing.ok && missing.limitations.contains { $0.contains("转写") })
        #expect(missing.limitations.contains { $0.contains("TinyASR") })
        // A cloud configuration must not even probe a broken local installation.
        service.tinyASR = DesktopTinyASR(executable: file.deletingLastPathComponent().appendingPathComponent("missing-cli"),
                                         modelDirectory: file.deletingLastPathComponent())
        actor Probe {
            var url: URL?
            func record(_ value: URL) { url = value }
        }
        let probe = Probe()
        service.online = { _ in { audio in
            await probe.record(audio)
            #expect(audio.pathExtension == "m4a")
            let data = try Data(contentsOf: audio)
            #expect(!data.isEmpty)
            return "转写测试"
        } }
        let report = await service.watch([:], remote: false, localFile: file)
        #expect(report.ok && report.transcript_excerpt == "转写测试")
        #expect(report.asr_source == .whisper && report.wire.asr_source == .whisper)
        #expect(report.evidence.contains("asr") && !report.evidence.contains("frames"))
        let exported = try #require(await probe.url)
        #expect(!FileManager.default.fileExists(atPath: exported.deletingLastPathComponent().path))
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func nativeFrameGridWithoutCredentials() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: file) }
        let writer = try AVAssetWriter(outputURL: file, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 90])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var pixel: CVPixelBuffer?
        CVPixelBufferCreate(nil, 160, 90, kCVPixelFormatType_32BGRA, nil, &pixel)
        let frame = try #require(pixel)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        for i in 0..<12 {
            while !input.isReadyForMoreMediaData {
                try #require(writer.status == .writing && ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(adaptor.append(frame, withPresentationTime: CMTime(value: Int64(i), timescale: 6)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        try #require(writer.status == .completed)
        var service = Service()
        service.binaries = .init(downloader: nil, ffmpeg: nil, ffprobe: nil)
        service.describe = { data, _ in
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(image.width == 1440 && image.height == 810)
            return "抽帧测试"
        }
        let report = await service.watch(["focus_start_sec": .int(1)], remote: false, localFile: file)
        #expect(report.ok && report.visual_notes == "抽帧测试")
        #expect(report.evidence.contains("frames") && !report.evidence.contains("asr"))
        #expect(try !String(decoding: report.encoded(), as: UTF8.self).contains("base64"))
    }
}

extension DesktopVideoWatchTests {
    @Test func progressiveReportAndBoundOrigin() async throws {
        var service = Service()
        service.binaries = .init(downloader: nil, ffmpeg: nil, ffprobe: nil)
        let captions = "[00:01] 开场\n" + String(repeating: "[00:30] 中文🙂\"\\\n", count: 800) +
            "[02:05] 通关口令是红色\n[03:00] 结束"
        var args: Service.Arguments = ["url": .string("https://example.org/v?p=2#chap"),
            "question": .string("通关口令是什么"), "prefetched_subtitles": .string(captions)]
        let unowned = await service.watch(args, remote: true)
        #expect(unowned.source_ref == nil)
        let first = await service.watch(args, remote: true, requesterDeviceId: "phone", conversationId: "home")
        let data = try first.encoded()
        #expect(data.count <= 10_240)
        let body = try JSONDecoder().decode(VideoReading.Report.self, from: data)
        #expect(body.excerpt?.contains("红色") == true)
        #expect(body.outline?.isEmpty == false)
        let ref = try #require(VideoReading.validRef(body.source_ref))
        args["source_ref"] = .string(ref)
        args["focus_start_sec"] = .int(120)
        args["focus_end_sec"] = .int(180)
        let read = await service.watch(args, remote: true, requesterDeviceId: "phone", conversationId: "home")
        #expect(read.transcript_excerpt == "[02:05] 通关口令是红色")
        #expect(read.source_ref == ref)
        #expect(try read.encoded().count <= 49_152)
        for (device, conversation) in [("other", "home"), ("phone", "other")] {
            let other = await service.watch(args, remote: true, requesterDeviceId: device, conversationId: conversation)
            #expect(other.source_ref != ref)
        }
        args["url"] = .string("https://example.org/v?p=2#another")
        let otherPart = await service.watch(args, remote: true, requesterDeviceId: "phone", conversationId: "home")
        #expect(otherPart.ok && otherPart.source_ref != nil && otherPart.source_ref != ref)
        args["url"] = .string("https://example.org/v#%2573ig=x")
        #expect(await !service.watch(args, remote: true).ok)
        args["url"] = .string("https://example.org/v?p=2#chap")
        args["requesterDeviceId"] = .string("phone")
        #expect(await !service.watch(args, remote: true).ok)
        #expect(VideoReading.Focus.parse("chapter:2", start: nil, end: nil).resolved([
            .init(anchor: "time:0-80", text: "一"), .init(anchor: "time:80-120", text: "二")
        ], duration: 120) == .time(80, 120))
        #expect(VideoReading.Focus.parse("time:1-3", start: 1, end: nil) == .invalid)
    }

    @Test func shortReportKeepsTwelveAnchorsAndExplicitFrameOptOut() throws {
        let anchors = (1...14).map { VideoReading.Anchor(anchor: "chapter:\($0)", text: "标题") }
        let report = VideoReading.Report(ok: true, source: "web", executor: "mac_local",
            visual_notes: String(repeating: "a", count: 1000), outline: anchors, excerpt: "正文")
        let result = try JSONDecoder().decode(VideoReading.Report.self, from: report.encoded(focused: false))
        #expect(result.outline == Array(anchors.prefix(12)))
        #expect(result.visual_notes == report.visual_notes)
        #expect(!result.limitations.isEmpty)
        #expect(!Service.wantsFrames(["include_frames": .bool(false), "focus": .string("time:3-8"), "question": .string("画面")]))
        #expect(!VideoReading.sensitive("design=ok Cookie 教程"))
    }

    @Test func cacheExpiryAndLeastRecentlyUsed() async throws {
        let cache = VideoReadingCache()
        let scope = VideoReading.Scope(device: "phone", conversation: "home", source: ["watch_video", "a"])
        let item = VideoReading.Report(ok: true, source: "web", executor: "mac_remote", transcript_excerpt: "材料")
        let now = ContinuousClock.now
        var refs = [String]()
        for _ in 0..<32 { refs.append(try #require(await cache.put(item, scope: scope, now: now))) }
        #expect(await cache.get(refs[0], scope: scope, now: now) != nil)
        _ = await cache.put(item, scope: scope, now: now)
        #expect(await cache.get(refs[1], scope: scope, now: now) == nil)
        #expect(await cache.get(refs[0], scope: scope, now: now + .seconds(1799)) != nil)
        #expect(await cache.get(refs[0], scope: scope, now: now + .seconds(1800)) == nil)
    }

    @Test func focusedAudioIsCutBeforeTranscriptionAndCleaned() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000))
        buffer.frameLength = 48000
        let samples = try #require(buffer.floatChannelData?[0])
        for i in 0..<48000 { samples[i] = (16000..<32000).contains(i) ? 0 : 0.5 }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        var service = Service()
        service.binaries = .init(downloader: nil, ffmpeg: nil, ffprobe: nil)
        service.online = { _ in { file in
            let track = try AVAudioFile(forReading: file)
            #expect(abs(Double(track.length) / track.processingFormat.sampleRate - 1) < 0.15)
            let pcm = try #require(AVAudioPCMBuffer(pcmFormat: track.processingFormat, frameCapacity: 16000))
            try track.read(into: pcm)
            #expect(abs(pcm.floatChannelData![0][8000]) < 0.01)
            return "[00:00] 区间内"
        } }
        let result = await service.watch(["focus": .string("time:1-2")], remote: false, localFile: url)
        #expect(result.transcript_excerpt == "[00:01] 区间内")
        #expect(!result.evidence.contains("frames"))
        #expect(Service.mediaLimit == 25 * 1024 * 1024)
    }

    @Test func remoteAudioOnlyRequestsSectionAndRejectsOversize() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("watch-section-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let echo = URL(fileURLWithPath: "/bin/echo")
        let job = Service.Job(url: URL(string: "https://example.invalid/audio")!, folder: folder,
                              binaries: .init(downloader: echo, ffmpeg: echo, ffprobe: nil))
        let file = folder.appendingPathComponent("audio.m4a")
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(Service.mediaLimit))
        let accepted = try await job.audio(range: 120..<180)
        let values = try accepted.resourceValues(forKeys: [.fileSizeKey])
        #expect(values.fileSize == Service.mediaLimit)
        #expect(accepted.resolvingSymlinksInPath().path == file.resolvingSymlinksInPath().path)
        let argv = try String(contentsOf: folder.appendingPathComponent("stdout"), encoding: .utf8)
        #expect(argv.contains("--download-sections *120-180 --max-filesize 25M"))
        try handle.truncate(atOffset: UInt64(Service.mediaLimit + 1))
        await #expect(throws: Service.Failure.self) { try await job.audio(range: 120..<180) }
    }
}

extension DesktopVideoWatchTests {
    @Test func remoteTimeAnchorReusesScopedTranscript() async throws {
        var service = Service()
        service.binaries = .init(downloader: nil, ffmpeg: nil, ffprobe: nil)
        var args: Service.Arguments = ["url": .string("https://example.org/video"),
            "prefetched_subtitles": .string("[00:02] 开始\n[05:01] 目标段\n[06:00] 结束")]
        let owner = UUID().uuidString
        let first = await service.watch(args, remote: true, requesterDeviceId: "phone", conversationId: owner)
        let ref = try #require(first.source_ref)
        args["source_ref"] = .string(ref)
        args["focus"] = .string("time:300-320")
        args["include_frames"] = .bool(false)
        let second = await service.watch(args, remote: true, requesterDeviceId: "phone", conversationId: owner)
        #expect(second.ok && second.focused && second.source_ref == ref)
        #expect(second.transcript_excerpt == "[05:01] 目标段")
        #expect(Service.offsetTranscript("[00:01] 目标段", by: 300) == second.transcript_excerpt)
    }

    @Test func tinyASRDoesNotAcceptRemoteInput() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cli = DesktopTinyASR(executable: dir.appendingPathComponent("missing"), modelDirectory: dir)
        let address = try #require(URL(string: "https://example.org/download"))
        await #expect(throws: Service.Failure.self) { try await cli.transcribe(address) }
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }
}

extension DesktopVideoWatchTests {
    @MainActor @Test func tinyASRRetainsOneCancellableDownloadAcrossPageChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cli = DesktopTinyASR(executable: root.appendingPathComponent("tinyasr"), modelDirectory: root)
        let first = DesktopTinyASRDownloads.shared
        first.start(.zh, using: cli)
        let operation = try #require(first.operation)
        let reopened = DesktopTinyASRDownloads.shared
        reopened.start(.en, using: cli)
        #expect(reopened.downloading == .zh && reopened.operation == operation)
        reopened.operation?.cancel()
        await operation.value
        #expect(operation.isCancelled)
        #expect(first.downloading == nil && first.operation == nil && first.error == nil)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}

import AVFoundation
import XCTest
@preconcurrency import Shared
@testable import iosApp

/// Generation-parameter + system-prompt parity tests (Android GenerationHandler
/// parity). Verifies makeTextGenerationParams reads real Assistant/Model
/// values instead of hardcoding temperature=0.7/topP=nil/maxTokens=nil, and
/// that the assistant system prompt is injected into the upload context.
@MainActor
final class ChatViewModelGenerationParamsTests: XCTestCase {
    func testChatAbilityEditorAndRequestRoundTrip() throws {
        let defaults = isolatedDefaults()
        let settings = IOSSharedSettingsStore(userDefaults: defaults)
        let provider = settings.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Fixture", apiKey: "fixture", baseUrl: "https://example.invalid/v1",
            modelName: "Custom", modelId: "unlisted-chat"))
        let model = try XCTUnwrap(provider.models.first)
        settings.setCurrentChatModelId(model.id.description())
        settings.setCurrentAssistantChatModelId(model.id.description())
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: isolatedDefaults()),
                               sharedSettings: settings, autoGenerateResponses: false)
        XCTAssertFalse(vm.textGenerationParamsForTesting().tools.isEmpty)
        XCTAssertTrue(model.abilities.isEmpty)
        var draft = ProviderModelDraft()
        draft.modelId = "kimi-3.2-flash"
        XCTAssertEqual(draft.selectedAbilities, [.tool, .reasoning])
        draft.modelId = "qwen-mt"
        XCTAssertTrue(draft.selectedAbilities.isEmpty)
        draft.modelId = model.modelId
        XCTAssertEqual(draft.selectedAbilities, [.tool, .reasoning])
        XCTAssertEqual(settings.currentAssistantReasoningLevels(), [.off, .auto_, .low, .medium, .high, .xhigh])
        draft.toggleAbility(.reasoning)
        XCTAssertEqual(draft.selectedAbilities, [.tool])
        draft.toggleAbility(.tool)
        draft.toggleAbility(.reasoning)
        func save() throws {
            _ = try XCTUnwrap(settings.upsertProviderChatModel(providerId: provider.id.description(),
                modelUuid: model.id.description(), modelId: draft.modelId, displayName: "Custom",
                contextWindowTokens: nil, modelType: .chat, manualAbilities: draft.manualAbilities, headers: []))
        }
        try save()
        let params = vm.textGenerationParamsForTesting()
        XCTAssertEqual(params.model.abilities, [.reasoning])
        XCTAssertTrue(params.tools.isEmpty)
        XCTAssertTrue(params.model.tools.isEmpty)
        XCTAssertTrue(try XCTUnwrap(vm.toolExposureBridgeForTesting()).fullToolDeclarations().isEmpty)
        draft.modelId = "kimi-3.2-flash"
        draft.toggleAbility(.tool)
        draft.toggleAbility(.reasoning)
        try save()
        let restored = IOSSharedSettingsStore(userDefaults: defaults)
        let saved = try XCTUnwrap(restored.snapshot.getCurrentChatModel())
        XCTAssertEqual(saved.id, model.id)
        XCTAssertTrue(saved.abilitiesExplicit)
        XCTAssertTrue(ProviderModelDraft(model: saved).selectedAbilities.isEmpty)
        XCTAssertTrue(TaskModelSlot.options(saved, provider).isEmpty)
        let disabled = vm.textGenerationParamsForTesting()
        XCTAssertTrue(disabled.tools.isEmpty)
        XCTAssertEqual(disabled.reasoningLevel, .off)
        draft.toggleAbility(.tool)
        try save()
        XCTAssertFalse(vm.textGenerationParamsForTesting().tools.isEmpty)
    }

    func testOpenCodeSessionFollowsConversationAcrossTurnsAndBackgroundRestore() async throws {
        let sharedSettings = IOSSharedSettingsStore(userDefaults: isolatedDefaults())
        let provider = sharedSettings.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Go", apiKey: "test", baseUrl: "https://opencode.ai/zen/go/v1",
            modelName: "Test", modelId: "test"
        ))
        let model = try XCTUnwrap(provider.models.first)
        sharedSettings.setCurrentChatModelId(model.id.description())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let conversationA = try XCTUnwrap(store.currentConversation?.id)
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: isolatedDefaults()),
            sharedSettings: sharedSettings,
            localToolExecutor: localToolExecutor(),
            autoGenerateResponses: false
        )
        viewModel.conversationStore = store
        viewModel.messages = [.companion.user(prompt: "first turn")]
        let first = viewModel.textGenerationParamsForTesting()
        XCTAssertEqual(first.customHeaders.first { $0.name == "x-opencode-session" }?.value,
                       conversationA.toHexDashString())
        viewModel.messages = [.companion.user(prompt: "compacted later turn")]
        XCTAssertEqual(viewModel.textGenerationParamsForTesting().customHeaders.map(\.value),
                       first.customHeaders.map(\.value))

        let strippedParams = TextGenerationParams(
            model: model, temperature: nil, topP: nil, maxTokens: nil, tools: [],
            reasoningLevel: .off, customHeaders: [], customBody: []
        )
        let restored = try XCTUnwrap(IOSChatBackgroundGenerationCoordinator.rehydratedParamsForTesting(
            persistedParams: strippedParams, providerSetting: provider,
            assistantHeaders: [], assistantBodies: [], conversationId: conversationA.toHexDashString()
        ))
        XCTAssertEqual(restored.customHeaders.first { $0.name == "x-opencode-session" }?.value,
                       conversationA.toHexDashString())

        await store.newConversation()
        let conversationB = try XCTUnwrap(store.currentConversation?.id)
        XCTAssertNotEqual(conversationA, conversationB)
        XCTAssertEqual(viewModel.textGenerationParamsForTesting().customHeaders.first {
            $0.name == "x-opencode-session"
        }?.value, conversationB.toHexDashString())
    }

    func testMimoV26ModelDefaultsSurvivePersistenceAndEnableImages() throws {
        let defaults = isolatedDefaults()
        let store = IOSSharedSettingsStore(userDefaults: defaults)
        let provider = store.addProvider(IosSettingsMutations.shared.buildBlankOpenAIProvider(
            name: "MiMo", apiKey: "mimo-capability-test", baseUrl: "https://api.xiaomimimo.com/v1"
        ))
        let modelIds = ["mimo-v2.6-pro", "mimo-v2.6-flash", "mimo-v2.6-pro-ultraspeed"]
        _ = store.mergeProviderChatModels(
            providerId: provider.id.description(),
            models: modelIds.map { (modelId: $0, displayName: $0) }
        )
        let reloaded = IOSSharedSettingsStore(userDefaults: defaults)
        let savedProvider = try XCTUnwrap(reloaded.snapshot.providers.first { $0.id == provider.id })
        for model in savedProvider.models {
            XCTAssertEqual(model.inputModalities.map(\.name), ["TEXT", "IMAGE", "AUDIO", "VIDEO"])
            XCTAssertEqual(model.abilities.map(\.name), ["TOOL", "REASONING"])
            XCTAssertNil(model.contextWindowTokens, "使用注册表默认窗口，不写入伪装成手动覆盖的值")
            XCTAssertEqual(ChatContextSnapshot.resolvedContextWindowTokens(modelWindow: nil, modelId: model.modelId), 1_000_000)
            XCTAssertEqual(ChatContextSnapshot.resolvedContextWindowTokens(modelWindow: 128_000, modelId: model.modelId), 128_000)
            reloaded.setCurrentChatModelId(model.id.description())
            reloaded.setCurrentAssistantChatModelId(model.id.description())
            let viewModel = ChatViewModel(
                settingsStore: SettingsStore(userDefaults: isolatedDefaults()),
                sharedSettings: reloaded, autoGenerateResponses: false
            )
            viewModel.addPendingImage(dataUrl: "data:image/png;base64,AAAA", previewData: Data())
            XCTAssertEqual(viewModel.imageAttachmentState, .ready, model.modelId)
        }
        XCTAssertEqual(savedProvider.models.count, modelIds.count)
    }

    private func automaticChatModel() throws -> (IOSSharedSettingsStore, ChatViewModel) {
        let settings = IOSSharedSettingsStore(userDefaults: isolatedDefaults())
        let provider = settings.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Fixture", apiKey: "", baseUrl: "https://example.invalid/v1",
            modelName: "Claude", modelId: "claude-sonnet-4-6"
        ))
        let model = try XCTUnwrap(provider.models.first)
        settings.setCurrentAssistantChatModelId(model.id.toHexDashString())
        settings.updateCurrentAssistantReasoningLevel(.auto_)
        XCTAssertEqual(settings.snapshot.getCurrentAssistant().reasoningLevel, .auto_)
        let viewModel = ChatViewModel(settingsStore: SettingsStore(userDefaults: isolatedDefaults()),
            sharedSettings: settings, localToolExecutor: localToolExecutor(), autoGenerateResponses: false)
        return (settings, viewModel)
    }

    func testVoiceModelFollowsChatAndSupportsEveryAdvertisedLevelAndFallback() throws {
        let settings = makeDeepSeekFlashSettings(defaults: isolatedDefaults())
        let chatModel = try XCTUnwrap(settings.snapshot.getCurrentChatModel())
        let owner = try XCTUnwrap(ChatProviderConfiguration.provider(for: chatModel, providers: settings.snapshot.providers))
        _ = settings.updateProviderApiKey(providerId: owner.id.description(), apiKey: "test")
        settings.updateCurrentAssistantReasoningLevel(.high)
        let voice = settings.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Voice", apiKey: "test", baseUrl: "https://example.invalid/v1",
            modelName: "Voice", modelId: "gpt-5.4"
        ))
        let id = try XCTUnwrap(voice.models.first).id.description()
        let key = TaskModelSlot.voice.key
        let previous = settings.defaults.string(forKey: key)
        defer { settings.defaults.set(previous, forKey: key) }
        settings.defaults.removeObject(forKey: key)
        XCTAssertEqual(VoiceChatTarget.resolve(in: settings.snapshot, selectedID: "")?.model.id, chatModel.id)
        let target = try XCTUnwrap(VoiceChatTarget.resolve(in: settings.snapshot, selectedID: id))
        XCTAssertEqual(target.model.id.description(), id)
        let chat = ChatViewModel(settingsStore: SettingsStore(userDefaults: isolatedDefaults()),
                                 sharedSettings: settings, autoGenerateResponses: false)
        XCTAssertEqual(chat.makeTextGenerationParams(voiceTarget: target).reasoningLevel, .high)
        let options = TaskModelSlot.options(target.model, target.provider)
        XCTAssertTrue(options.contains(.xhigh))
        for option in options {
            settings.defaults.set(option.rawValue, forKey: key)
            XCTAssertEqual(chat.makeTextGenerationParams(voiceTarget: target).reasoningLevel, option.reasoningLevel)
        }
        XCTAssertEqual(TaskModelSlot.voice.choice("xhigh", options: [.low, .high]), TaskModelSlot.follow)
        XCTAssertEqual(TaskModelSlot.compression.choice("off", options: [.auto, .low, .high]), "low")
        _ = settings.updateProviderBasics(providerId: voice.id.description(), name: "Voice", enabled: false)
        XCTAssertEqual(VoiceChatTarget.resolve(in: settings.snapshot, selectedID: id)?.model.id, chatModel.id)
        _ = settings.updateProviderBasics(providerId: voice.id.description(), name: "Voice", enabled: true)
        _ = settings.removeProviderChatModel(providerId: voice.id.description(), modelUuid: id)
        XCTAssertEqual(VoiceChatTarget.resolve(in: settings.snapshot, selectedID: id)?.model.id, chatModel.id)
    }

    func testOnlyAutomaticReasoningFollowsTheAnchoredQuestion() throws {
        let (settings, chat) = try automaticChatModel()
        let short = UIMessage.companion.user(prompt: "你好呀！")
        let complex = UIMessage.companion.user(prompt: "分析日志，排查崩溃并制定修复计划")
        let original = settings.snapshot
        chat.messages = [short, complex]
        XCTAssertEqual(chat.textGenerationParamsForTesting().reasoningLevel, .high)
        let earlier = chat.makeTextGenerationParams(reasoningAnchor: short.id.toHexDashString())
        XCTAssertEqual(earlier.reasoningLevel, .low)
        chat.messages = ChatRuntimeContextBuilder.foldingDynamicEnvelope(into: [short], sections: [complex.toText()])
        XCTAssertEqual(chat.textGenerationParamsForTesting().reasoningLevel, .low)
        XCTAssertTrue(settings.snapshot === original)
        XCTAssertEqual(settings.snapshot.getCurrentAssistant().reasoningLevel, .auto_)

        for level in [ReasoningLevel.high, .medium, .low, .off] {
            settings.updateCurrentAssistantReasoningLevel(level)
            for question in [short, complex] {
                chat.messages = [question]
                XCTAssertEqual(chat.textGenerationParamsForTesting().reasoningLevel, level)
            }
        }
        XCTAssertNil(ChatTurnGuidance.automaticLevel(for: "继续", supported: ["low", "high"], name: { $0 }))
        XCTAssertNil(ChatTurnGuidance.automaticLevel(for: "你好", supported: ["high"], name: { $0 }))
        XCTAssertEqual(ChatTurnGuidance.automaticLevel(for: "收到", supported: ["off", "auto"], name: { $0 }), "off")
    }

    func testVoiceSendAndReplayThroughLiveToolCatalog() async throws {
        let (settings, chat) = try automaticChatModel()
        let readout = RingReadout.shared
        defer { readout.newPress(); AgentMediaPlayback.shared.stop() }
        readout.withVoiceReply { chat.appendUserMessage(text: "发一条语音", images: []) }
        let user = try XCTUnwrap(chat.messages.last)
        let params = chat.textGenerationParamsForTesting()
        let names = [VoiceMessageTool.name, MediaPlaybackTool.name]
        XCTAssertTrue(Set(names).isSubset(of: Set(params.tools.map(\.name))))
        let restored = IOSChatBackgroundGenerationCoordinator.rehydratedVisibleTools(
            names: names, legacyTools: [], additionalDeclarations: [])
        XCTAssertEqual(restored.map(\.name), names)
        let snapshot = IOSChatBackgroundMessagesSnapshot([user])
        let executors = chat.makeBackgroundToolRuntimeForTesting().backgroundToolExecutors(
            providerSetting: try XCTUnwrap(settings.snapshot.providers.first { $0.name == "Fixture" }),
            params: params, runId: "voice-reply", mediaSnapshot: snapshot)
        struct Invocation: @unchecked Sendable {
            let executor: any IOSToolExecutor
            nonisolated func run(_ name: String, _ input: String) async -> IOSAgentToolOutcome {
                await executor.execute(name: name, arguments: input, isUserInitiated: false)
            }
        }
        let send = Invocation(executor: try XCTUnwrap(executors[VoiceMessageTool.name]))
        let output = await send.run(VoiceMessageTool.name, #"{"text":"测试一条新语音，应该自动播放。"}"#)
        guard case .filledParts(let parts) = output, let audio = parts.first as? UIMessagePart.Audio,
              let clip = VoiceClip(audio) else { return XCTFail("Missing playable voice tool result") }
        defer { try? FileManager.default.removeItem(at: clip.url) }
        XCTAssertTrue(readout.isAnnouncing)
        readout.stop()
        let reply = IOSChatForegroundFixtures.assistantMessage(parts: parts)
        readout.completed([user, reply], baseline: [user])
        XCTAssertFalse(readout.isAnnouncing, "Do not replay at turn completion")
        let other = IOSChatForegroundFixtures.assistantMessage(parts: [
            UIMessagePart.Text(text: "[音乐](https://example.invalid/other.mp3)", metadata: nil)
        ])
        snapshot.replace(with: [user, reply, other])
        let replay = Invocation(executor: try XCTUnwrap(executors[MediaPlaybackTool.name]))
        let result = await replay.run(MediaPlaybackTool.name, #"{"action":"play","media_type":"voice"}"#)
        guard case .filled(let json) = result else { return XCTFail("Missing replay status") }
        XCTAssertFalse(json.contains("rejected"))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["media_type"] as? String, "voice")
        XCTAssertEqual(AgentMediaPlayback.shared.source?.url, clip.url.resolvingSymlinksInPath())
        let player = try XCTUnwrap(AgentMediaPlayback.shared.player)
        for _ in 0..<100 where player.currentTime().seconds <= 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertGreaterThan(player.currentTime().seconds, 0)
    }

    func testMediaToolAndRingHintReachOnlyTheMatchedTurn() async throws {
        let (settings, chat) = try automaticChatModel()
        let user = UIMessage.companion.user(prompt: "听播客")
        chat.messages = [user]
        let params = chat.textGenerationParamsForTesting()
        XCTAssertEqual(params.tools.filter { $0.name == "media_playback" }.count, 1)
        let snapshot = IOSChatBackgroundMessagesSnapshot([user])
        let executors = chat.makeBackgroundToolRuntimeForTesting().backgroundToolExecutors(
            providerSetting: try XCTUnwrap(settings.snapshot.providers.first { $0.name == "Fixture" }),
            params: params, runId: "ring-test", mediaSnapshot: snapshot)
        let executor = try XCTUnwrap(executors["media_playback"])
        struct StatusInvocation: @unchecked Sendable {
            let executor: any IOSToolExecutor
            nonisolated func run(_ input: String = #"{"action":"status"}"#) async -> IOSAgentToolOutcome {
                await executor.execute(name: "media_playback", arguments: input, isUserInitiated: false)
            }
        }
        let result = await StatusInvocation(executor: executor).run()
        guard case .filled(let json) = result else { return XCTFail("Missing media status") }
        XCTAssertNotNil((try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["status"])
        snapshot.replace(with: [user, IOSChatForegroundFixtures.assistantMessage(parts: [
            UIMessagePart.Text(text: "[音频](https://example.org/sample.mp3)", metadata: nil)
        ])])
        let ring = IdeaRingDictation()
        ring.linkReady = { true }
        ring.attach(.init(owner: UUID(), read: { .init(conversation: "chat", text: "") }, apply: { _, _ in }))
        ring.receive(.start)
        let play = await StatusInvocation(executor: executor).run(#"{"action":"play"}"#)
        ring.cancel()
        guard case .filled(let response) = play else { return XCTFail("Missing media response") }
        XCTAssertTrue(response.contains("audio_busy"))
        let readout = RingReadout.shared
        readout.newPress()
        defer { readout.newPress() }
        let turn = try XCTUnwrap(readout.turn(background: true))
        let hint = try XCTUnwrap(turn.hint)
        let envelope = amberMailboxMessage(envelopeId: "envelope", authorThreadId: "/root/child", type: "FINAL_ANSWER", payload: "ok")
        RingReadout.$submission.withValue(turn) { readout.trackLocal(user) }
        func upload() -> String {
            chat.messagesByInjectingRuntimeContext([user, envelope], recordRuleHits: true).map { $0.toText() }.joined()
        }
        let prompt = upload()
        XCTAssertTrue(prompt.contains(hint))
        XCTAssertTrue(prompt.contains(MediaPlaybackTool.name))
        XCTAssertEqual(chat.messages.first?.toText(), "听播客")
        readout.newPress()
        XCTAssertFalse(upload().contains(hint))
    }

    func testMainPromptChoosesOnlineDevicesAndMaintainsExistingToolsInPlace() throws {
        let (_, chat) = try automaticChatModel()
        let user = UIMessage.companion.user(prompt: "今天也记了一笔")
        chat.messages = [user]
        _ = chat.textGenerationParamsForTesting()
        let gateway = MacGatewayStore(defaults: isolatedDefaults())
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "fp", token: "fixture",
                                      transport: { _, _ in throw MacGatewayError.unreachable })
        gateway.configureForTesting(connection: .init(gatewayId: "g", name: "cloud", addrs: ["example.invalid"],
                                                       port: 443, fingerprint: "fp", deviceId: "self"), client: client)
        gateway.pairedDevicesCapabilities = [
            .init(deviceId: "desk", deviceName: "untrusted name", platform: "macos", protocol: "device-tool/1",
                  appVersion: "", tools: ["mac_run_task"], consent: [:], live: true, updatedAtMs: 1)
        ]
        func prompt(_ version: PromptRendererVersion = .v2) -> [UIMessage] {
            chat.messagesByInjectingRuntimeContext([user], recordRuleHits: true, gateway: gateway, rendererVersion: version)
        }
        let legacy = prompt(.v1).filter { $0.role == .system }.map { $0.toText() }.joined()
        XCTAssertTrue(legacy.contains("原地更新") && legacy.contains("耗时联网调研") && legacy.contains("本地文件"))
        let upload = prompt()
        let system = upload.filter { $0.role == .system }.map { $0.toText() }.joined()
        let all = upload.map { $0.toText() }.joined()
        XCTAssertTrue(system.contains("自主调度") && system.contains("私密本机数据不上云"))
        XCTAssertTrue(system.contains("原地更新") && system.contains("不重复新建"))
        XCTAssertTrue(all.contains("手机操控") && all.contains("本地文件") && all.contains("耗时联网调研"))
        XCTAssertTrue(all.contains("device_call") && all.contains("delegate_to") && all.contains("send_to_device"))
        XCTAssertFalse(all.contains("untrusted name"))
        gateway.pairedDevicesCapabilities[0].live = false
        gateway.pairedDevicesCapabilities[0].pushReachable = true
        let offline = prompt()
        XCTAssertFalse(offline.map { $0.toText() }.joined().contains(ChatTurnGuidance.desktop))
        XCTAssertEqual(offline.filter { $0.role == .system }.map { $0.toText() }.joined(), system)
        gateway.peerDirectReadyDeviceIds = ["desk"]
        gateway.isReachable = false
        XCTAssertTrue(prompt().map { $0.toText() }.joined().contains(ChatTurnGuidance.desktop))
        let direct = try XCTUnwrap(gateway.chatDestinations)
        XCTAssertTrue(direct.contains("device_call") && direct.contains("仅可直连"))
        XCTAssertFalse(direct.contains("send_to_device") || direct.contains("delegate_to"))
        gateway.peerDirectReadyDeviceIds = []
        XCTAssertNil(gateway.chatDestinations)
        gateway.isReachable = true
        gateway.pairedDevicesCapabilities[0].live = true
        _ = chat.makeTextGenerationParams(excludedToolNames: ChatRoundtripReplyContext.excludedToolNames)
        XCTAssertFalse(prompt().map { $0.toText() }.joined().contains("自主调度"))
        XCTAssertEqual(chat.messages.map { $0.toText() }, [user.toText()])
    }

    func testDeepSeekFlashAliasLowReasoningPersistsAndReachesGenerationParams() throws {
        let defaults = isolatedDefaults()
        let sharedSettings = makeDeepSeekFlashSettings(defaults: defaults)
        XCTAssertEqual(sharedSettings.currentAssistantReasoningLevels(), [.off, .low, .high, .max])

        sharedSettings.updateCurrentAssistantReasoningLevel(.low)
        XCTAssertEqual(sharedSettings.currentAssistantReasoningLevel(), .low)
        XCTAssertEqual(sharedSettings.snapshot.getCurrentAssistant().reasoningLevel, .low)

        let reloaded = IOSSharedSettingsStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.snapshot.getCurrentChatModel()?.modelId, "deepseek-flash")
        XCTAssertEqual(reloaded.currentAssistantReasoningLevels(), [.off, .low, .high, .max])
        XCTAssertEqual(reloaded.currentAssistantReasoningLevel(), .low)
        XCTAssertEqual(reloaded.snapshot.getCurrentAssistant().reasoningLevel, .low)
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: isolatedDefaults()),
            sharedSettings: reloaded,
            autoGenerateResponses: false
        )
        let params = viewModel.textGenerationParamsForTesting()
        XCTAssertEqual(params.model.modelId, "deepseek-flash")
        XCTAssertTrue(params.model.abilities.contains(.reasoning))
        XCTAssertEqual(params.reasoningLevel, .low)
    }

    func testDeepSeekFlashAliasAutoAndHighKeepFamilyDefaultAtGenerationBoundary() {
        let defaults = isolatedDefaults()
        let sharedSettings = makeDeepSeekFlashSettings(defaults: defaults)
        for selected in [ReasoningLevel.auto_, .high] {
            sharedSettings.updateCurrentAssistantReasoningLevel(selected)
            // DeepSeek's effort list resolves AUTO to its established HIGH default.
            XCTAssertEqual(sharedSettings.currentAssistantReasoningLevel(), .high, selected.name)
            let reloaded = IOSSharedSettingsStore(userDefaults: defaults)
            XCTAssertEqual(reloaded.currentAssistantReasoningLevel(), .high, selected.name)
            let viewModel = ChatViewModel(
                settingsStore: SettingsStore(userDefaults: isolatedDefaults()),
                sharedSettings: reloaded,
                autoGenerateResponses: false
            )
            let params = viewModel.textGenerationParamsForTesting()
            XCTAssertEqual(params.model.modelId, "deepseek-flash")
            XCTAssertEqual(params.reasoningLevel, .high, selected.name)
        }
    }

    func testDeepSeekFlashAliasStoredEmptyAbilitiesResolveReasoningWithoutRewritingModel() throws {
        let defaults = isolatedDefaults()
        let sharedSettings = makeDeepSeekFlashSettings(defaults: defaults, abilities: [])
        let model = try XCTUnwrap(sharedSettings.snapshot.getCurrentChatModel())
        XCTAssertTrue(model.abilities.isEmpty)
        let inferred = ModelRegistry.shared.MODEL_ABILITIES.getData(modelId: model.modelId) as? [ModelAbility] ?? []
        XCTAssertTrue(inferred.contains(.reasoning), "The saved phone model's empty abilities must resolve through the real registry")

        // Restore the device's existing AUTO configuration without routing it
        // through the selection setter, which deliberately coerces AUTO to HIGH.
        let encoded = IosSettingsJsonBridge.shared.encode(settings: sharedSettings.snapshot)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any])
        var assistants = try XCTUnwrap(fields["assistants"] as? [[String: Any]])
        let activeId = sharedSettings.snapshot.getCurrentAssistant().id.description()
        let index = try XCTUnwrap(assistants.firstIndex { $0["id"] as? String == activeId })
        assistants[index]["reasoningLevel"] = "auto"
        assistants[index]["rememberedReasoningLevelsByModelId"] = [model.id.description(): "auto"]
        fields["assistants"] = assistants
        let storedAuto = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        XCTAssertTrue(sharedSettings.restoreSnapshot(try IosSettingsJsonBridge.shared.decode(json: storedAuto)))

        let restored = IOSSharedSettingsStore(userDefaults: defaults)
        XCTAssertTrue(try XCTUnwrap(restored.snapshot.getCurrentChatModel()).abilities.isEmpty)
        XCTAssertEqual(restored.snapshot.getCurrentAssistant().reasoningLevel, .auto_)
        XCTAssertEqual(restored.currentAssistantReasoningLevels(), [.off, .low, .high, .max])
        XCTAssertEqual(restored.currentAssistantReasoningLevel(), .high)
        let restoredViewModel = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: isolatedDefaults()),
            sharedSettings: restored,
            autoGenerateResponses: false
        )
        let restoredParams = restoredViewModel.textGenerationParamsForTesting()
        XCTAssertEqual(restoredParams.reasoningLevel, .high)
        XCTAssertTrue(restoredParams.model.abilities.contains(.reasoning), "The provider reads generation-model abilities before writing thinking fields")
        XCTAssertTrue(try XCTUnwrap(restored.snapshot.getCurrentChatModel()).abilities.isEmpty)
        XCTAssertEqual(restored.snapshot.getCurrentAssistant().reasoningLevel, .auto_, "Resolving runtime defaults must preserve the saved AUTO choice")

        restoredViewModel.messages = [.companion.user(prompt: "晚安")]
        XCTAssertEqual(restoredViewModel.textGenerationParamsForTesting().reasoningLevel, .low)
        // A per-model manual choice can predate the assistant's global AUTO setting.
        assistants[index]["rememberedReasoningLevelsByModelId"] = [model.id.description(): "max"]
        fields["assistants"] = assistants
        let savedMax = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        XCTAssertTrue(restored.restoreSnapshot(try IosSettingsJsonBridge.shared.decode(json: savedMax)))
        XCTAssertEqual(restored.currentAssistantReasoningLevel(), .max)
        XCTAssertEqual(restoredViewModel.textGenerationParamsForTesting().reasoningLevel, .max)

        restored.updateCurrentAssistantReasoningLevel(.low)
        let lowReloaded = IOSSharedSettingsStore(userDefaults: defaults)
        XCTAssertEqual(lowReloaded.currentAssistantReasoningLevel(), .low)
        XCTAssertTrue(try XCTUnwrap(lowReloaded.snapshot.getCurrentChatModel()).abilities.isEmpty)
        let lowViewModel = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: isolatedDefaults()),
            sharedSettings: lowReloaded,
            autoGenerateResponses: false
        )
        let lowParams = lowViewModel.textGenerationParamsForTesting()
        XCTAssertEqual(lowParams.reasoningLevel, .low)
        XCTAssertTrue(lowParams.model.abilities.contains(.reasoning))
    }

    private func makeDeepSeekFlashSettings(
        defaults: UserDefaults, abilities: [ModelAbility] = [.reasoning]
    ) -> IOSSharedSettingsStore {
        let sharedSettings = IOSSharedSettingsStore(userDefaults: defaults)
        let model = Model(
            modelId: "deepseek-flash", displayName: "DeepSeek Flash",
            id: KotlinUuid.companion.random(), type: .chat,
            customHeaders: [], customBodies: [],
            inputModalities: [.text], outputModalities: [.text],
            abilities: abilities, tools: Set<BuiltInTools>(),
            contextWindowTokens: nil, providerOverwrite: nil
        )
        let provider = ProviderSetting.OpenAI(
            id: KotlinUuid.companion.random(), enabled: true, name: "DeepSeek",
            models: [model], balanceOption: BalanceOption(enabled: false, apiPath: "", resultPath: ""),
            builtIn: false, descriptionText: nil, shortDescriptionText: nil,
            apiKey: "", baseUrl: "https://api.deepseek.com/v1", chatCompletionsPath: "/chat/completions",
            useResponseApi: false, authMode: .apiKey, brand: .deepseek
        )
        _ = sharedSettings.addProvider(provider)
        sharedSettings.setCurrentChatModelId(model.id.description())
        sharedSettings.setCurrentAssistantChatModelId(model.id.description())
        return sharedSettings
    }

    private func isolatedDefaults() -> UserDefaults {
        let suite = "ChatViewModelGenerationParamsTests-\(UUID().uuidString)"
        return UserDefaults(suiteName: suite)!
    }

    private func localToolExecutor(
        permissionStore: IOSPermissionStore? = nil
    ) -> IOSLocalToolExecutor {
        IOSLocalToolExecutor(
            permissionStore: permissionStore ?? IOSPermissionStore(userDefaults: isolatedDefaults()),
            documentStore: DocumentAccessStore(),
            workspaceStore: IOSWorkspaceStore(
                baseDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            )
        )
    }

    private func exposureViewModel(permissionStore: IOSPermissionStore? = nil) -> ChatViewModel {
        ChatViewModel(
            settingsStore: SettingsStore(),
            sharedSettings: IOSSharedSettingsStore(userDefaults: isolatedDefaults()),
            localToolExecutor: localToolExecutor(permissionStore: permissionStore),
            autoGenerateResponses: false
        )
    }

    private func executedToolMessage(_ name: String, output: String) -> UIMessage {
        let base = UIMessage.companion.assistant(prompt: "")
        return UIMessage(
            id: base.id, role: .assistant,
            parts: [UIMessagePart.Tool(
                toolCallId: UUID().uuidString, toolName: name, input: "{}",
                output: [UIMessagePart.Text(text: output, metadata: nil)],
                approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil
            )],
            annotations: [], createdAt: base.createdAt, finishedAt: nil,
            modelId: nil, usage: nil, translation: nil
        )
    }

    func testDiscoveredToolSurvivesFiveUserTurnsAndExpiresOnSixth() throws {
        let viewModel = exposureViewModel()
        viewModel.messages = [.companion.user(prompt: "浏览网页")]
        _ = viewModel.textGenerationParamsForTesting()
        let bridge = try XCTUnwrap(viewModel.toolExposureBridgeForTesting())
        let search = bridge.executeToolSearch(argumentsJson: #"{"query":"wm_click","limit":1}"#)
        viewModel.messages.append(executedToolMessage("tool_search", output: search))

        for turn in 1...5 {
            viewModel.messages.append(.companion.user(prompt: "第 \(turn) 轮"))
            XCTAssertTrue(viewModel.currentToolDeclarationNames().contains("wm_click"), "turn \(turn)")
            viewModel.messages.append(.companion.assistant(prompt: "完成"))
        }
        XCTAssertTrue(viewModel.currentToolDeclarationNames().contains("wm_click"), "rebuilding the same turn must not age tools")
        viewModel.messages.append(.companion.user(prompt: "第 6 轮"))
        XCTAssertFalse(viewModel.currentToolDeclarationNames().contains("wm_click"))
    }

    func testActualToolUseRenewsFiveTurnsAndBrowserCore() {
        let viewModel = exposureViewModel()
        viewModel.messages = [.companion.user(prompt: "点击网页")]
        viewModel.messages.append(executedToolMessage("wm_click", output: #"{"ok":true}"#))
        for _ in 1...5 {
            viewModel.messages.append(.companion.user(prompt: "继续"))
        }
        XCTAssertTrue(viewModel.currentToolDeclarationNames().contains("wm_click"))
        viewModel.messages.append(executedToolMessage("wm_click", output: #"{"ok":true}"#))
        for _ in 1...5 {
            viewModel.messages.append(.companion.user(prompt: "继续"))
        }
        let renewed = Set(viewModel.currentToolDeclarationNames())
        XCTAssertTrue(renewed.isSuperset(of: ["wm_click", "wm_tab_list", "wm_open", "wm_observe", "wm_wait"]))
        viewModel.messages.append(.companion.user(prompt: "换话题"))
        XCTAssertFalse(viewModel.currentToolDeclarationNames().contains("wm_click"))
    }

    func testRestoredToolsStayInCurrentConversationAndRespectDisabledCapability() throws {
        let permissions = IOSPermissionStore(userDefaults: isolatedDefaults())
        let viewModel = exposureViewModel(permissionStore: permissions)
        let history = [
            UIMessage.companion.user(prompt: "运行命令"),
            executedToolMessage("ish_handoff", output: #"{"ok":true}"#),
            UIMessage.companion.user(prompt: "继续")
        ]
        viewModel.messages = history
        XCTAssertTrue(viewModel.currentToolDeclarationNames().contains("ish_handoff"))
        viewModel.messages = [.companion.user(prompt: "新会话")]
        XCTAssertFalse(viewModel.currentToolDeclarationNames().contains("ish_handoff"))
        viewModel.messages = history
        let capability = try XCTUnwrap(IOSCapabilityRegistry.capabilities.first {
            $0.id == "ios.external.ish_handoff"
        })
        permissions.setPolicy(.disabled, for: capability)
        XCTAssertFalse(viewModel.currentToolDeclarationNames().contains("ish_handoff"))
    }

    /// The default seeded Amber Assistant carries a non-empty systemPrompt.
    /// The upload context must include it as a leading system message so the
    /// model receives the assistant's persona/instructions (Android parity).
    func testAssistantSystemPromptIsInjectedIntoUploadContext() {
        let sharedSettings = IOSSharedSettingsStore(userDefaults: isolatedDefaults())
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            sharedSettings: sharedSettings,
            autoGenerateResponses: false
        )
        viewModel.inputText = "hello"
        viewModel.sendMessage()

        let uploadMessages = viewModel.preparedUploadMessagesForTesting(viewModel.messages)
        let assistantSystemPrompt = sharedSettings.snapshot.getCurrentAssistant().systemPrompt
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // The first upload message must be the assistant system prompt (it is
        // injected before memory/MCP/mini-app/user).
        XCTAssertFalse(assistantSystemPrompt.isEmpty, "default assistant should have a system prompt")
        let first = uploadMessages.first
        XCTAssertEqual(first?.role, MessageRole.system)
        XCTAssertTrue((first?.toText() ?? "").contains(String(assistantSystemPrompt.prefix(40))))
    }

    func testChatMediaGuidanceReachesEachUploadWithoutChangingHistoryOrAssistantPrompt() throws {
        let sharedSettings = IOSSharedSettingsStore(userDefaults: isolatedDefaults())
        let originalPrompt = sharedSettings.snapshot.getCurrentAssistant().systemPrompt
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: isolatedDefaults()),
            sharedSettings: sharedSettings,
            localToolExecutor: localToolExecutor(),
            autoGenerateResponses: false
        )
        let user = UIMessage.companion.user(prompt: "搜索几张宋太祖赵匡胤的图片")
        let searchResult = executedToolMessage("web_search", output: #"{"image_url":"https://example.test/portrait.jpg","source_url":"https://example.test/portrait"}"#)
        viewModel.messages = [user, searchResult]

        for history in [[user], [user, searchResult]] {
            let upload = viewModel.preparedUploadMessagesForTesting(history)
            let mediaSections = upload.filter {
                $0.role == MessageRole.system && $0.toText().contains("【聊天图片与视频展示】")
            }
            let guidance = try XCTUnwrap(mediaSections.first).toText()
            XCTAssertEqual(mediaSections.count, 1)
            XCTAssertTrue(guidance.contains("![图片说明](图片直链)"))
            XCTAssertTrue(guidance.contains("[来源](页面URL)"))
            XCTAssertTrue(guidance.contains("不要猜测或编造图片直链"))
            XCTAssertTrue(guidance.contains("无需 allowRemoteImages"))
            XCTAssertTrue(guidance.contains("Commons 的 File: 页面"))
            XCTAssertTrue(guidance.contains("用户明确只要链接"))
            XCTAssertTrue(upload.contains { $0.id == user.id })
            if history.count == 2 {
                XCTAssertTrue(upload.contains { $0.id == searchResult.id })
            }
        }

        XCTAssertEqual(sharedSettings.snapshot.getCurrentAssistant().systemPrompt, originalPrompt)
        XCTAssertEqual(viewModel.messages.map(\.id), [user.id, searchResult.id])
        XCTAssertFalse(viewModel.messages.contains { $0.toText().contains("【聊天图片与视频展示】") })
    }

    func testMediaGuidanceFollowsLatestUserRequestWithoutSearchTools() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let builder = ChatRuntimeContextBuilder(
            sharedSettings: IOSSharedSettingsStore(userDefaults: isolatedDefaults()),
            mcpTools: [], miniAppRepository: IOSMiniAppRepository(baseDirectory: directory),
            miniAppRuntimeEnabled: false, promptRendererVersion: .v2
        )
        for request in ["YouTube 可以放在这里吗？", "https://youtu.be/Test_123-45", "播放 https://example.org/clip.mp3"] {
            let user = UIMessage.companion.user(prompt: request)
            let upload = builder.injectingRuntimeContext(into: [user])
            XCTAssertTrue(upload.contains { $0.role == .system && $0.toText().contains("YouTube 视频") })
            let casual = [user, UIMessage.companion.assistant(prompt: "好"), UIMessage.companion.user(prompt: "早上好")]
            XCTAssertFalse(builder.injectingRuntimeContext(into: casual).contains {
                $0.role == .system && $0.toText().contains("【聊天图片与视频展示】")
            })
        }
    }

    func testChatMediaGuidanceSurvivesSystemMessageCoalescingWithMiniAppsDisabled() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let builder = ChatRuntimeContextBuilder(
            sharedSettings: IOSSharedSettingsStore(userDefaults: isolatedDefaults()),
            mcpTools: [],
            miniAppRepository: IOSMiniAppRepository(baseDirectory: directory),
            miniAppRuntimeEnabled: false
        )
        let user = UIMessage.companion.user(prompt: "展示搜索到的图片")
        let upload = builder.injectingRuntimeContext(into: [user])
        let systemMessages = upload.filter { $0.role == MessageRole.system }
        XCTAssertEqual(systemMessages.count, 1)
        let text = try XCTUnwrap(systemMessages.first).toText()
        XCTAssertEqual(text.components(separatedBy: "【聊天图片与视频展示】").count - 1, 1)
        XCTAssertTrue(text.contains("原生支持远程 Markdown 图片"))
        XCTAssertTrue(text.contains("其他视频网页链接只作普通链接"))
        XCTAssertTrue(text.contains("YouTube 视频"))
        XCTAssertTrue(text.contains("独立音频直链"))
        XCTAssertTrue(text.contains("无需重复贴链接或生成 show-widget"))
        XCTAssertEqual(upload.last?.id, user.id)
    }

    /// System prompt must be upload-only — never persisted into the visible
    /// chat history (it would pollute the message list).
    func testSystemPromptInjectionDoesNotPersistToChatHistory() {
        let sharedSettings = IOSSharedSettingsStore(userDefaults: isolatedDefaults())
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            sharedSettings: sharedSettings,
            localToolExecutor: localToolExecutor(),
            autoGenerateResponses: false
        )
        viewModel.inputText = "hello"
        viewModel.sendMessage()

        // Persisted messages must contain only the user message — no system
        // message from the injection.
        XCTAssertFalse(viewModel.messages.contains { $0.role == MessageRole.system })
        XCTAssertEqual(viewModel.messages.count, 1)
        XCTAssertEqual(viewModel.messages.first?.role, MessageRole.user)
    }

    func testSoulIsInjectedOnceInForegroundAndChildAssemblers() {
        let sharedSettings = IOSSharedSettingsStore(userDefaults: isolatedDefaults())
        sharedSettings.setAgentSoulMarkdown("SOUL_CANARY_UNIQUE")
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            sharedSettings: sharedSettings,
            autoGenerateResponses: false
        )
        for version in [PromptRendererVersion.v1, .v2] {
            let upload = viewModel.messagesByInjectingRuntimeContext(
                [UIMessage.companion.user(prompt: "hello")], rendererVersion: version
            )
            let soulTexts = upload
                .filter { $0.role == MessageRole.system }
                .map { $0.toText() }
                .filter { $0.contains("SOUL_CANARY_UNIQUE") }
            XCTAssertEqual(soulTexts.count, 1)
            guard let soul = soulTexts.first else { continue }
            if version == .v1 {
                XCTAssertTrue(soul.contains("<agents_md>"))
                XCTAssertTrue(soul.contains("</agents_md>"))
            } else {
                XCTAssertTrue(soul.contains("<agent-soul is_default=\"false\""))
                XCTAssertTrue(soul.contains("</agent-soul>"))
                XCTAssertFalse(soul.contains("<agents_md>"))
            }
        }
        XCTAssertFalse(viewModel.messages.contains { $0.toText().contains("SOUL_CANARY_UNIQUE") })

        let child = IOSThreadOrchestrationToolService.childUploadMessages(
            targetMessages: [UIMessage.companion.user(prompt: "child")],
            soulMarkdown: "SOUL_CANARY_UNIQUE",
            nickname: "勇者"
        )
        XCTAssertEqual(
            child.filter { $0.toText().contains("SOUL_CANARY_UNIQUE") }.count,
            0
        )
        XCTAssertTrue(child.contains {
            let text = $0.toText()
            return text.contains("【像素小分队独立身份与统领层级】")
                && text.contains("勇者")
                && text.contains(IOSSubAgentPixelPersonaCatalog.flavor(for: "勇者"))
        })
        XCTAssertTrue(child.contains { $0.toText().contains("child agent thread") })
    }

    /// makeTextGenerationParams must succeed and produce a non-empty tool list
    /// (the tool declarations are independent of the params fix, but this guards
    /// against the real-params refactor throwing on snapshot access).
    func testMakeTextGenerationParamsProducesValidParams() {
        let sharedSettings = IOSSharedSettingsStore(userDefaults: isolatedDefaults())
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            sharedSettings: sharedSettings,
            autoGenerateResponses: false
        )
        let params = viewModel.textGenerationParamsForTesting()
        // The default assistant has temperature == null, so the resolved
        // temperature must be nil (NOT the old hardcoded 0.7).
        XCTAssertNil(params.temperature, "temperature should come from Assistant (null by default), not hardcoded 0.7")
        XCTAssertNil(params.topP)
        XCTAssertNotNil(params.model)
        XCTAssertFalse(params.tools.isEmpty, "tool declarations must be populated")
    }

    func testRuntimeGenerationPreservesCustomImageModalityAndUploadsImage() async throws {
        let defaults = isolatedDefaults()
        let sharedSettings = IOSSharedSettingsStore(userDefaults: defaults)
        let model = Model(
            modelId: "amber-custom-vision-unknown-\(UUID().uuidString)",
            displayName: "Custom Vision",
            id: KotlinUuid.companion.random(),
            type: ModelType.chat,
            customHeaders: [],
            customBodies: [],
            inputModalities: [.text, .image],
            outputModalities: [.text],
            abilities: [],
            tools: Set<BuiltInTools>(),
            contextWindowTokens: nil,
            providerOverwrite: nil
        )
        let provider = ProviderSetting.OpenAI(
            id: KotlinUuid.companion.random(),
            enabled: true,
            name: "Custom Vision Provider",
            models: [model],
            balanceOption: BalanceOption(enabled: false, apiPath: "", resultPath: ""),
            builtIn: false,
            descriptionText: nil,
            shortDescriptionText: nil,
            apiKey: "test-key",
            baseUrl: "https://example.test/v1",
            chatCompletionsPath: "/chat/completions",
            useResponseApi: false,
            authMode: OpenAIAuthMode.apiKey,
            brand: OpenAIBrand.generic
        )
        _ = sharedSettings.addProvider(provider)
        sharedSettings.setCurrentChatModelId(model.id.description())
        sharedSettings.setCurrentAssistantChatModelId(model.id.description())

        let registryModalities = ModelRegistry.shared.MODEL_INPUT_MODALITIES
            .getData(modelId: model.modelId) as? [Modality] ?? []
        XCTAssertFalse(registryModalities.contains(.image), "fixture must be unknown to the model registry")

        let recordingProvider = RuntimeImageRecordingProvider()
        let auxiliaryProvider = RuntimeImageRecordingProvider()
        let databaseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChatViewModelGenerationParamsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: databaseDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: databaseDirectory) }
        let database = IosDatabaseFactory.shared.createDatabase(
            atFilePath: databaseDirectory.appendingPathComponent("agent-runtime.sqlite").path
        )
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: defaults),
            sharedSettings: sharedSettings,
            autoGenerateResponses: true,
            auxiliaryTextProvider: auxiliaryProvider,
            agentRuntimeDao: database.agentRuntimeDao()
        )
        viewModel.kernelTextProviderOverrideForTesting = recordingProvider
        let dataUrl = "data:image/jpeg;base64,AAAA"
        viewModel.addPendingImage(dataUrl: dataUrl, previewData: Data("thumb".utf8))
        viewModel.inputText = "请描述这张图片"

        XCTAssertTrue(viewModel.sendMessage())
        let uploadDeadline = Date().addingTimeInterval(5)
        while recordingProvider.lastUpload == nil, Date() < uploadDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let upload = try XCTUnwrap(recordingProvider.lastUpload)
        XCTAssertTrue(upload.contains { message in
            message.parts.contains { part in
                (part as? UIMessagePart.Image)?.url == dataUrl
            }
        }, "the real ChatKernelRunHost upload must retain the image part")

        let terminalDeadline = Date().addingTimeInterval(5)
        while viewModel.isLoading, Date() < terminalDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(viewModel.isLoading, "the real ChatKernelRunHost run must reach a terminal state")
    }

    func testAuxiliaryGenerationParamsPreserveProviderMergedModelOverrides() {
        let json = Kotlinx_serialization_jsonJson.companion
        let model = Model(
            modelId: "aux-model",
            displayName: "Aux Model",
            id: KotlinUuid.companion.random(),
            type: ModelType.chat,
            customHeaders: [CustomHeader(name: "X-Aux", value: "enabled")],
            customBodies: [
                CustomBody(
                    key: "service_tier",
                    value: json.parseToJsonElement(string: "\"priority\"")
                )
            ],
            inputModalities: [],
            outputModalities: [],
            abilities: [],
            tools: Set<BuiltInTools>(),
            contextWindowTokens: nil,
            providerOverwrite: nil
        )

        let params = ChatViewModel.auxiliaryTextGenerationParamsForTesting(
            model: model,
            assistantHeaders: ChatProviderConfiguration.requestHeaders(
                for: IosSettingsMutations.shared.buildOpenAIProvider(
                    name: "Aux", apiKey: "test", baseUrl: "https://example.test/v1",
                    modelName: "Aux", modelId: "aux-model"
                ),
                assistant: [CustomHeader(name: "X-Assistant", value: "assistant")],
                model: model.customHeaders
            ),
            assistantBodies: [
                CustomBody(
                    key: "assistant_flag",
                    value: json.parseToJsonElement(string: "true")
                )
            ]
        )

        XCTAssertEqual(params.customHeaders.map(\.name), ["X-Assistant", "X-Aux"])
        XCTAssertEqual(params.customHeaders.map(\.value), ["assistant", "enabled"])
        XCTAssertEqual(params.customBody.map(\.key), ["assistant_flag", "service_tier"])
        XCTAssertEqual(params.customBody.map { $0.value.description }, ["true", "\"priority\""])
    }

    /// The visible resident declarations and full catalog must stay aligned
    /// after the params refactor. P0-a: the default config declares >40 tools,
    /// so the new orchestration tools are discoverable in the full catalog and
    /// exposed through tool_search instead of being first-round declarations.
    func testToolDeclarationsStillIncludeCoreTools() {
        let sharedSettings = IOSSharedSettingsStore(userDefaults: isolatedDefaults())
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            sharedSettings: sharedSettings,
            localToolExecutor: localToolExecutor(),
            autoGenerateResponses: false
        )
        let names = Set(viewModel.currentToolDeclarationNames())
        XCTAssertTrue(names.contains("model_council_run"))
        XCTAssertTrue(names.contains("ask_user"))
        // P0-a: the discovery tool itself is always resident.
        XCTAssertTrue(names.contains("tool_search"))
        // Workspace read AND write tools are always declared; the approval gate
        // and the injected workspace policy prompt (not keyword detection) stop
        // unsanctioned writes.
        XCTAssertTrue(names.contains("workspace_file_list"))
        XCTAssertTrue(names.contains("workspace_file_search"))
        XCTAssertTrue(names.contains("workspace_file_write"))
        XCTAssertTrue(names.contains("workspace_file_edit"))
        XCTAssertTrue(names.contains("workspace_file_move"))
        XCTAssertTrue(names.contains("workspace_artifact_delete"))
        // P0-a: iSH execution/handoff and the WebMount catalog are deferred in
        // the default (>40 tools) config — the model reaches them by calling
        // tool_search with a concrete query, not on the first round.
        XCTAssertFalse(names.contains("ish_handoff"))
        XCTAssertTrue(names.isDisjoint(with: IOSEmbeddedIshToolCatalog.supportedToolNames))
        XCTAssertTrue(names.isDisjoint(with: IOSWebMountToolCatalog.supportedToolNames))

        let fullNames = Set(viewModel.toolExposureBridgeForTesting()?.fullToolDeclarations().map(\.name) ?? [])
        XCTAssertTrue(fullNames.contains("spawn_agent"), "orchestration uses spawn_agent in the full catalog")
        XCTAssertTrue(fullNames.contains("session_search"), "session tools belong to the full catalog")
        XCTAssertFalse(fullNames.contains("subagent_dispatch"), "the retired dispatch tool must not be reintroduced")
    }

    /// P0-a: iSH tools are no longer first-round declarations in the default
    /// heavy config — they are discovered via tool_search (which returns them
    /// as expanded_tools for the next step).
    func testIshToolsDeferredBehindToolSearchForPlainIshRequest() {
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            sharedSettings: IOSSharedSettingsStore(userDefaults: isolatedDefaults()),
            localToolExecutor: localToolExecutor(),
            autoGenerateResponses: false
        )
        viewModel.inputText = "用内置 iSH 执行 uname -a，并返回 stdout stderr exit code"
        viewModel.sendMessage()

        let names = Set(viewModel.currentToolDeclarationNames())
        XCTAssertTrue(names.contains("tool_search"))
        XCTAssertFalse(names.contains("ish_handoff"))
        XCTAssertTrue(names.isDisjoint(with: IOSEmbeddedIshToolCatalog.supportedToolNames))

        let bridge = viewModel.toolExposureBridgeForTesting()
        let payload = bridge?.executeToolSearch(argumentsJson: #"{"query":"ish_handoff","limit":1}"#) ?? ""
        XCTAssertTrue(payload.contains("ish_handoff"))
    }

    func testWeatherToolIsDiscoverableThroughProductionExposureBridge() {
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            sharedSettings: IOSSharedSettingsStore(userDefaults: isolatedDefaults()),
            localToolExecutor: localToolExecutor(),
            autoGenerateResponses: false
        )
        _ = viewModel.textGenerationParamsForTesting()

        let bridge = viewModel.toolExposureBridgeForTesting()
        XCTAssertTrue(bridge?.fullToolDeclarations().map(\.name).contains("weather_read") == true)
        let payload = bridge?.executeToolSearch(
            argumentsJson: #"{"query":"weather_read","limit":1}"#
        ) ?? ""
        XCTAssertTrue(payload.contains("weather_read"), payload)
    }

    func testExternalIshHandoffDiscoverableViaToolSearch() {
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            sharedSettings: IOSSharedSettingsStore(userDefaults: isolatedDefaults()),
            localToolExecutor: localToolExecutor(),
            autoGenerateResponses: false
        )
        viewModel.inputText = "交接到外部 iSH App，复制脚本到剪贴板，我手动粘贴执行"
        viewModel.sendMessage()

        let names = Set(viewModel.currentToolDeclarationNames())
        XCTAssertTrue(names.contains("tool_search"))
        XCTAssertFalse(names.contains("ish_handoff"))

        let bridge = viewModel.toolExposureBridgeForTesting()
        let payload = bridge?.executeToolSearch(argumentsJson: #"{"query":"ish_handoff","limit":1}"#) ?? ""
        XCTAssertTrue(payload.contains("ish_handoff"))
    }

    /// Workspace write tools are always declared regardless of the latest user
    /// message wording — including a message with no write keyword at all. The
    /// approval gate and the injected workspace policy prompt (not keyword
    /// detection) are what stop unsanctioned writes.
    func testWorkspaceWriteToolsAlwaysDeclaredEvenWithoutWriteRequest() {
        let sharedSettings = IOSSharedSettingsStore(userDefaults: isolatedDefaults())
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            sharedSettings: sharedSettings,
            localToolExecutor: localToolExecutor(),
            autoGenerateResponses: false
        )

        viewModel.inputText = "试试 Markdown，写几个格式示例"
        viewModel.sendMessage()

        let markdownDemoNames = Set(viewModel.currentToolDeclarationNames())
        XCTAssertEqual(
            markdownDemoNames.intersection(IOSWorkspaceToolCatalog.supportedToolNames),
            IOSWorkspaceToolCatalog.supportedToolNames
        )

        let explicitWriteViewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            sharedSettings: sharedSettings,
            localToolExecutor: localToolExecutor(),
            autoGenerateResponses: false
        )
        explicitWriteViewModel.inputText = "把上面的 Markdown 保存到 Workspace 文件 /workspace/notes/demo.md"
        explicitWriteViewModel.sendMessage()

        let explicitWriteNames = Set(explicitWriteViewModel.currentToolDeclarationNames())
        XCTAssertEqual(
            explicitWriteNames.intersection(IOSWorkspaceToolCatalog.supportedToolNames),
            IOSWorkspaceToolCatalog.supportedToolNames
        )
    }

    func testDisabledAdvancedCapabilityIsNotDeclaredToModel() throws {
        let permissionStore = IOSPermissionStore(userDefaults: isolatedDefaults())
        let subAgent = try XCTUnwrap(
            IOSCapabilityRegistry.capabilities.first { $0.id == "ios.agent.subagent_dispatch" }
        )
        let council = try XCTUnwrap(
            IOSCapabilityRegistry.capabilities.first { $0.id == "ios.agent.model_council_run" }
        )
        let ish = try XCTUnwrap(
            IOSCapabilityRegistry.capabilities.first { $0.id == "ios.external.ish_handoff" }
        )
        let embeddedIsh = try XCTUnwrap(
            IOSCapabilityRegistry.capabilities.first { $0.id == "ios.embedded.ish_runtime" }
        )
        permissionStore.setPolicy(.disabled, for: subAgent)
        permissionStore.setPolicy(.disabled, for: council)
        permissionStore.setPolicy(.disabled, for: ish)
        permissionStore.setPolicy(.disabled, for: embeddedIsh)
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            sharedSettings: IOSSharedSettingsStore(userDefaults: isolatedDefaults()),
            localToolExecutor: localToolExecutor(permissionStore: permissionStore),
            autoGenerateResponses: false
        )
        let names = Set(viewModel.currentToolDeclarationNames())

        XCTAssertFalse(names.contains("subagent_dispatch"))
        XCTAssertFalse(names.contains("model_council_run"))
        XCTAssertFalse(names.contains("ish_handoff"))
        XCTAssertFalse(names.contains("ios_ish_execute"))
    }

    func testIshPermissionChangesRefreshTheNextRequestCatalogWithoutRecreatingChat() throws {
        let defaults = isolatedDefaults()
        let permissionStore = IOSPermissionStore(userDefaults: defaults, taskStore: nil)
        let capabilityIds = ["ios.external.ish_handoff"]
            + (IOSEmbeddedIshToolCatalog.supportedToolNames.isEmpty ? [] : ["ios.embedded.ish_runtime"])
        let capabilities = try capabilityIds.map { id in
            try XCTUnwrap(IOSCapabilityRegistry.capabilities.first { $0.id == id })
        }
        capabilities.forEach { permissionStore.setPolicy(.disabled, for: $0) }
        let viewModel = exposureViewModel(permissionStore: permissionStore)
        let toolNames = Set(capabilities.flatMap(\.modelToolNames))

        func fullCatalog() -> Set<String> {
            _ = viewModel.currentToolDeclarationNames()
            return Set(viewModel.toolExposureBridgeForTesting()?.fullToolDeclarations().map(\.name) ?? [])
        }

        XCTAssertTrue(fullCatalog().isDisjoint(with: toolNames))

        capabilities.forEach { permissionStore.setPolicy(.askEveryTime, for: $0) }
        XCTAssertEqual(fullCatalog().intersection(toolNames), toolNames)
        let reloaded = IOSPermissionStore(userDefaults: defaults, taskStore: nil)
        for capability in capabilities {
            XCTAssertEqual(reloaded.policy(for: capability), .askEveryTime)
        }

        capabilities.forEach { permissionStore.setPolicy(.disabled, for: $0) }
        XCTAssertTrue(fullCatalog().isDisjoint(with: toolNames))
    }

    func testChatMaxToolResumeCountDefaultsTo128AndPersistsSupportedOptions() {
        let defaults = isolatedDefaults()
        let store = SettingsStore(userDefaults: defaults)

        XCTAssertEqual(store.chatMaxToolResumeCount, 128)

        for option in [128, 256, 512, 1024, 2048, 4096, 8192] {
            store.chatMaxToolResumeCount = option
            XCTAssertEqual(SettingsStore(userDefaults: defaults).chatMaxToolResumeCount, option)
            XCTAssertEqual(defaults.integer(forKey: IOSExecutionPreferenceKeys.chatMaxToolResumeCount), option)
        }

        for value in [Int.min, 9, 127] {
            store.chatMaxToolResumeCount = value
            XCTAssertEqual(SettingsStore(userDefaults: defaults).chatMaxToolResumeCount, 128)
        }

        for value in [8193, Int.max] {
            store.chatMaxToolResumeCount = value
            XCTAssertEqual(SettingsStore(userDefaults: defaults).chatMaxToolResumeCount, 8192)
        }
    }

    func testChatMaxToolResumeCountMapsStoredLegacyValuesToSupportedOptions() {
        let defaults = isolatedDefaults()
        let store = SettingsStore(userDefaults: defaults)

        for (stored, expected) in [(24, 128), (48, 128), (64, 128), (96, 128), (128, 128), (256, 256), (384, 512)] {
            defaults.set(stored, forKey: IOSExecutionPreferenceKeys.chatMaxToolResumeCount)
            XCTAssertEqual(store.chatMaxToolResumeCount, expected, "Stored value: \(stored)")
            XCTAssertEqual(SettingsStore.clampChatMaxToolResumeCount(stored), expected)
        }
    }

    // MARK: - P3-a: exec 工具开关（默认关，开时进 deferred 池）

    func testExecSwitchDefaultsToOffAndPersists() {
        let defaults = isolatedDefaults()
        let store = SettingsStore(userDefaults: defaults)
        XCTAssertFalse(store.execJavaScriptEnabled, "exec 开关默认关")

        store.execJavaScriptEnabled = true
        XCTAssertTrue(SettingsStore(userDefaults: defaults).execJavaScriptEnabled, "开关必须持久化")
    }

    func testExecZeroTraceInFullCatalogWhenSwitchOff() {
        let defaults = isolatedDefaults()
        let settingsStore = SettingsStore(userDefaults: defaults)
        settingsStore.execJavaScriptEnabled = false
        let viewModel = ChatViewModel(
            settingsStore: settingsStore,
            sharedSettings: IOSSharedSettingsStore(userDefaults: isolatedDefaults()),
            localToolExecutor: localToolExecutor(),
            autoGenerateResponses: false
        )
        let names = Set(viewModel.currentToolDeclarationNames())
        XCTAssertFalse(names.contains("exec"), "开关关时首轮声明不得含 exec")

        // 零痕迹也覆盖桥输入全目录——tool_search 也搜不到 exec。
        let bridge = viewModel.toolExposureBridgeForTesting()
        let fullNames = bridge?.fullToolDeclarations().map(\.name) ?? []
        XCTAssertFalse(fullNames.contains("exec"), "开关关时全目录也不得含 exec")
    }

    func testExecEntersDeferredPoolWhenSwitchOn() {
        let defaults = isolatedDefaults()
        let settingsStore = SettingsStore(userDefaults: defaults)
        settingsStore.execJavaScriptEnabled = true
        let viewModel = ChatViewModel(
            settingsStore: settingsStore,
            sharedSettings: IOSSharedSettingsStore(userDefaults: isolatedDefaults()),
            localToolExecutor: localToolExecutor(),
            autoGenerateResponses: false
        )
        let names = Set(viewModel.currentToolDeclarationNames())
        XCTAssertFalse(names.contains("exec"), "exec 非常驻：首轮声明不含（deferred 池）")

        let bridge = viewModel.toolExposureBridgeForTesting()
        let fullNames = bridge?.fullToolDeclarations().map(\.name) ?? []
        XCTAssertTrue(fullNames.contains("exec"), "开关开时 exec 必须进桥输入全目录")

        // tool_search 精确命中后，exec 进入下轮声明。
        let payload = bridge?.executeToolSearch(argumentsJson: #"{"query":"exec","limit":1}"#) ?? ""
        XCTAssertTrue(payload.contains("exec"), "tool_search 必须能命中 exec")
        let visible = bridge?.visibleTools().map(\.name) ?? []
        XCTAssertTrue(visible.contains("exec"), "命中后 exec 必须出现在下轮可见声明")
    }

    func testLocalToolDeclarationsMatchCatalogAndCapabilityRegistry() {
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            sharedSettings: IOSSharedSettingsStore(userDefaults: isolatedDefaults()),
            localToolExecutor: localToolExecutor(),
            autoGenerateResponses: false
        )
        let paramsNames = Set(viewModel.currentToolDeclarationNames())
        let executableNames = IOSCapabilityRegistry.executableToolNames
        let workspaceNames = IOSWorkspaceToolCatalog.supportedToolNames
        let ishNames = IOSIshToolCatalog.supportedToolNames
        let embeddedIshNames = IOSEmbeddedIshToolCatalog.supportedToolNames
        let webMountNames = IOSWebMountToolCatalog.supportedToolNames

        // Workspace tools are resident and always declared; iSH + WebMount are
        // deferred behind tool_search in the default (>40 tools) config.
        XCTAssertEqual(paramsNames.intersection(workspaceNames), workspaceNames)
        XCTAssertTrue(paramsNames.isDisjoint(with: ishNames))
        XCTAssertTrue(paramsNames.isDisjoint(with: embeddedIshNames))
        XCTAssertTrue(paramsNames.isDisjoint(with: webMountNames))
        XCTAssertEqual(executableNames.intersection(workspaceNames), workspaceNames)
        XCTAssertEqual(executableNames.intersection(ishNames), ishNames)
        XCTAssertEqual(executableNames.intersection(embeddedIshNames), embeddedIshNames)
        XCTAssertEqual(executableNames.intersection(webMountNames), webMountNames)

        // tool_search is the discovery path for the deferred catalogs.
        XCTAssertTrue(paramsNames.contains("tool_search"))
        let bridge = viewModel.toolExposureBridgeForTesting()
        let payload = bridge?.executeToolSearch(argumentsJson: #"{"query":"wm_tab_list","limit":1}"#) ?? ""
        XCTAssertTrue(payload.contains("wm_tab_list"))
        XCTAssertTrue(bridge?.visibleTools().map(\.name).contains("wm_tab_list") ?? false)

        viewModel.inputText = "创建 Workspace 文件 /workspace/check.md"
        viewModel.sendMessage()
        let explicitWriteNames = Set(viewModel.currentToolDeclarationNames())
        XCTAssertEqual(explicitWriteNames.intersection(workspaceNames), workspaceNames)

        let skillViewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            sharedSettings: IOSSharedSettingsStore(userDefaults: isolatedDefaults()),
            localToolExecutor: localToolExecutor(),
            autoGenerateResponses: false
        )
        skillViewModel.inputText = "生成一份技能说明"
        skillViewModel.sendMessage()
        let skillWriteNames = Set(skillViewModel.currentToolDeclarationNames())
        XCTAssertEqual(skillWriteNames.intersection(workspaceNames), workspaceNames)
    }
}

private final class RuntimeImageRecordingProvider: IOSAgentTextProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var uploads: [[UIMessage]] = []

    var lastUpload: [UIMessage]? {
        lock.withLock { uploads.last }
    }

    func generateText(
        providerSetting: ProviderSetting,
        messages: [UIMessage],
        params: TextGenerationParams
    ) async throws -> MessageChunk {
        lock.withLock { uploads.append(messages) }
        return MessageChunk(
            id: "custom-vision-upload-test",
            model: params.model.modelId,
            choices: [UIMessageChoice(
                index: 0,
                delta: nil,
                message: UIMessage.companion.assistant(prompt: "收到图片"),
                finishReason: "stop"
            )],
            usage: nil
        )
    }
}

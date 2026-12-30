import Darwin
import Foundation
import XCTest
@preconcurrency import Shared
@testable import AmberMac

@MainActor
final class DesktopThinkingLevelTests: XCTestCase {
    private final class CapturingProvider: DesktopTextProvider {
        var configurations: [DesktopProviderConfiguration] = []
        var requests: [[DesktopMessage]] = []

        func start(
            configuration: DesktopProviderConfiguration,
            apiKey: String,
            messages: [DesktopMessage],
            responseID: UUID
        ) throws -> DesktopGeneration {
            configurations.append(configuration)
            requests.append(messages)
            return DesktopGeneration()
        }
    }

    func testVoiceSelectionAndAuxiliaryThinkingStayLocalToTheirRequests() throws {
        let suite = "amber.auxiliary.voice.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        let chat = DesktopModelConfiguration(modelID: "o3", reasoning: .high, supportsVision: false)
        let fast = DesktopModelConfiguration(modelID: "fast", reasoning: .low, supportsVision: true,
                                             supportedReasoningLevels: [.low, .high, .xhigh, .max])
        let plain = DesktopModelConfiguration(modelID: "plain", supportedReasoningLevels: [])
        var config = DesktopProviderConfiguration(name: "Local", kind: .openAI, baseURL: "http://localhost:1234/v1",
            models: [chat, fast, plain], selectedModelID: chat.id)
        try settings.saveProvider(config, apiKey: "")
        settings.selectModel(chat.id)
        XCTAssertEqual(settings.configuration(for: .voice)?.selectedModelID, chat.id)
        XCTAssertNil(settings.auxiliaryLevel(for: .voice))
        XCTAssertEqual(settings.configuration(for: .compaction)?.selectedModel?.reasoning, .off)
        for task in [DesktopAuxiliaryModelTask.title, .suggestions, .recap, .imageGeneration, .vision] {
            XCTAssertTrue(settings.thinkingLevels(for: task).isEmpty)
        }
        settings.setAuxiliaryModel(plain.id, for: .voice)
        XCTAssertTrue(settings.thinkingLevels(for: .voice).isEmpty)
        for task in [DesktopAuxiliaryModelTask.voice, .compaction, .vision] {
            settings.setAuxiliaryModel(fast.id, for: task)
            XCTAssertEqual(settings.thinkingLevels(for: task), [.low, .high, .xhigh, .max])
            XCTAssertEqual(settings.configuration(for: task)?.selectedModel?.reasoning, task == .voice ? .high : .low)
        }
        settings.setAuxiliaryLevel(.xhigh, for: .voice)
        settings.setAuxiliaryLevel(.max, for: .vision)
        settings.setAuxiliaryLevel(nil, for: .compaction)
        let reopened = DesktopSettings(defaults: defaults, credentials: credentials)
        let conversation = DesktopConversation()
        let provider = CapturingProvider()
        let workspace = DesktopWorkspace(settings: reopened, storage: DesktopMemoryConversationStorage([conversation]),
                                         provider: provider, initialConversations: [conversation])
        XCTAssertEqual(try workspace.requestConfiguration(.compaction).0.selectedModel?.reasoning, .high)
        XCTAssertEqual(try DesktopAuxiliaryRouting.chatConfiguration(settings: reopened, hasImages: true)?.selectedModel?.reasoning, .max)
        XCTAssertNotNil(workspace.sendVoiceCallMessage("你好", in: conversation.id, voiceCallID: "call"))
        XCTAssertEqual(provider.configurations.last?.selectedModelID, fast.id)
        XCTAssertEqual(provider.configurations.last?.selectedModel?.reasoning, .xhigh)
        XCTAssertEqual(try workspace.requestConfiguration().0.selectedModelID, chat.id)
        XCTAssertEqual(reopened.selectedModelReasoning, .high)
        XCTAssertEqual(reopened.configuration(forModelID: fast.id)?.selectedModel?.reasoning, .low)
        workspace.stop()
        config.models[1].enabled = false
        try reopened.saveProvider(config, apiKey: "")
        XCTAssertEqual(try workspace.requestConfiguration(.voice).0.selectedModelID, chat.id)
    }

    func testAuxiliaryEffortReachesProviderBody() async throws {
        let capture = try LoopbackRequestCaptureServer()
        defer { capture.stop() }
        let suite = "amber.auxiliary.wire.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let chat = DesktopModelConfiguration(modelID: "chat", supportsVision: false)
        let fast = DesktopModelConfiguration(modelID: "o3", supportsVision: true)
        let config = DesktopProviderConfiguration(name: "Local", kind: .openAI, baseURL: capture.baseURL + "/v1",
            models: [chat, fast], selectedModelID: chat.id)
        try settings.saveProvider(config, apiKey: "fixture")
        settings.selectModel(chat.id)
        let provider = DesktopKMPProvider()
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([]),
                                         provider: provider, initialConversations: [])
        for task in [DesktopAuxiliaryModelTask.voice, .compaction, .vision] {
            settings.setAuxiliaryModel(fast.id, for: task)
            settings.setAuxiliaryLevel(.high, for: task)
            let request = try workspace.requestConfiguration(task)
            let run = try provider.start(configuration: request.0, apiKey: request.1,
                messages: [.init(role: .user, text: "test")], responseID: UUID())
            _ = try await collectUntilComplete(run)
            let body = try XCTUnwrap(capture.recordedBodies.last)
            XCTAssertEqual(body["model"] as? String, "o3")
            XCTAssertEqual(body["reasoning_effort"] as? String, "high")
        }
    }

    func testAutomaticEffortUsesOnlyTheCurrentQuestionAndPreservesFixedLevels() throws {
        let suite = "amber.thinking.turn.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        var model = DesktopModelConfiguration(modelID: "claude-sonnet-4-6")
        model.reasoning = .auto
        let provider = CapturingProvider()
        let config = DesktopProviderConfiguration(name: "Claude", kind: .claude,
            baseURL: "https://example.invalid", models: [model], selectedModelID: model.id)
        try settings.saveProvider(config, apiKey: "fixture")
        let owner = DesktopConversation(messages: [DesktopMessage(role: .user, text: "排查代码崩溃")])
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([owner]),
            provider: provider, initialConversations: [owner])
        let quick = "早上好呀！"
        let deep = "分析同步故障，定位原因并给出修复方案"
        func effort(_ text: String) throws -> DesktopReasoningLevel? {
            try workspace.requestConfiguration(chatText: text).0.selectedModel?.reasoning
        }
        XCTAssertEqual(try effort(quick), .low)
        XCTAssertEqual(try effort(deep), .high)
        XCTAssertEqual(try effort("继续"), .auto)
        XCTAssertEqual(try effort("帮我写一个备份脚本"), .high)
        XCTAssertEqual(try effort("你好，帮我调试一下"), .high)
        XCTAssertEqual(try effort(String(repeating: "一个项目的完整需求", count: 40)), .high)
        XCTAssertEqual(try workspace.requestConfiguration().0.selectedModel?.reasoning, .auto)
        for fixed in [DesktopReasoningLevel.high, .medium, .low, .off] {
            workspace.setThinkingLevel(fixed)
            XCTAssertEqual(try effort(quick), fixed)
            XCTAssertEqual(try effort(deep), fixed)
        }
        workspace.setThinkingLevel(.auto)
        workspace.draft = quick
        workspace.send()
        XCTAssertEqual(provider.configurations.last?.selectedModel?.reasoning, .low)
        XCTAssertEqual(settings.selectedProvider?.selectedModel?.reasoning, .auto)
        XCTAssertEqual(workspace.selectedThinkingLevel, .auto)
    }

    func testSupportedLevelsMatchProviderCapabilitiesAndHideUnsupportedModels() {
        XCTAssertEqual(
            DesktopThinkingPolicy.supportedLevels(modelID: "o3", kind: .openAI),
            [.off, .low, .medium, .high, .xhigh, .max]
        )
        XCTAssertEqual(
            DesktopThinkingPolicy.supportedLevels(modelID: "gpt-5.4", kind: .responses),
            [.off, .low, .medium, .high, .xhigh, .max]
        )
        XCTAssertEqual(
            DesktopThinkingPolicy.supportedLevels(modelID: "gpt-6.2-sol", kind: .responses),
            [.low, .medium, .high, .xhigh, .max]
        )
        for id in ["kimi-k3", "k3.1-pro", "kimi-k3.1-pro"] {
            XCTAssertEqual(DesktopThinkingPolicy.supportedLevels(modelID: id, kind: .openAI, providerName: "Kimi"),
                           [.low, .high, .max], id)
        }
        for id in ["kimi-3.2-flash", "moonshot/kimi-3.2-flash", "kimi-k3.2-flash", "k3.2-flash", "moonshot/k3.2-flash",
                   "k3-2-flash", "kimi-k3-2-flash", "k3.2-flash-preview", "moonshot/k3.2-flash:free"] {
            XCTAssertEqual(DesktopThinkingPolicy.supportedLevels(modelID: id, kind: .openAI, providerName: "Kimi"),
                           [.low, .high, .max], id)
            let model = DesktopModelConfiguration(modelID: id)
            XCTAssertEqual(model.effectiveInputModalities, [.text, .image, .video], id)
            XCTAssertEqual(model.effectiveContextWindowTokens, 1_048_576, id)
        }
        XCTAssertEqual(DesktopThinkingPolicy.supportedLevels(modelID: "kimi-30", kind: .openAI), [.off, .auto])
        XCTAssertEqual(DesktopThinkingPolicy.supportedLevels(modelID: "kimi-k30", kind: .openAI), [.off, .auto])
        XCTAssertEqual(
            DesktopThinkingPolicy.supportedLevels(modelID: "grok-4.7", kind: .openAI, baseURL: "https://api.x.ai/v1"),
            [.low, .medium, .high, .xhigh]
        )
        XCTAssertEqual(
            DesktopThinkingPolicy.supportedLevels(modelID: "claude-sonnet-4-5-20250929", kind: .claude),
            [.off, .auto, .low, .medium, .high, .max]
        )
        XCTAssertEqual(
            DesktopThinkingPolicy.supportedLevels(modelID: "claude-sonnet-4-6", kind: .claude),
            [.off, .auto, .low, .medium, .high]
        )
        XCTAssertEqual(
            DesktopThinkingPolicy.supportedLevels(modelID: "claude-opus-4-7", kind: .claude),
            [.off, .auto, .low, .medium, .high, .xhigh, .max]
        )
        XCTAssertEqual(
            DesktopThinkingPolicy.supportedLevels(modelID: "deepseek-chat", kind: .openAI, providerName: "DeepSeek"),
            [.off, .auto]
        )
        XCTAssertEqual(
            DesktopThinkingPolicy.supportedLevels(modelID: "deepseek-v4", kind: .openAI, providerName: "DeepSeek"),
            [.off, .low, .high, .max]
        )
        XCTAssertEqual(
            DesktopThinkingPolicy.supportedLevels(modelID: "gemini-2.5-pro", kind: .gemini),
            [.off, .auto, .low, .medium, .high]
        )

        // Unsupported models must return empty so the composer hides the thinking icon.
        XCTAssertTrue(DesktopThinkingPolicy.supportedLevels(modelID: "gpt-4o", kind: .openAI).isEmpty)
        XCTAssertTrue(DesktopThinkingPolicy.supportedLevels(modelID: "gpt-4o-mini", kind: .openAI).isEmpty)
        XCTAssertTrue(DesktopThinkingPolicy.supportedLevels(modelID: "gpt-4.1", kind: .openAI).isEmpty)
        XCTAssertTrue(DesktopThinkingPolicy.supportedLevels(modelID: "gpt-5-chat", kind: .openAI).isEmpty)
        XCTAssertTrue(DesktopThinkingPolicy.supportedLevels(modelID: "claude-3-haiku-20240307", kind: .claude).isEmpty)
        XCTAssertTrue(DesktopThinkingPolicy.supportedLevels(modelID: "claude-3-5-sonnet-20241022", kind: .claude).isEmpty)
        XCTAssertTrue(DesktopThinkingPolicy.supportedLevels(modelID: "gemini-2.0-flash", kind: .gemini).isEmpty)
    }

    func testKimiFlashDefaultsToHighAcrossChatAndAutomation() throws {
        let suite = "amber.kimi-flash.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let config = DesktopProviderConfiguration(name: "Local", kind: .openAI,
            baseURL: "http://localhost:1234/v1", modelID: "k3.2-flash")
        try settings.saveProvider(config, apiKey: "")
        settings.selectModel(config.models[0].id)
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(),
                                         provider: CapturingProvider(), initialConversations: [])
        XCTAssertEqual(settings.selectedModelSupportedReasoningLevels, [.low, .high, .max])
        XCTAssertEqual(settings.selectedModelReasoning, .high)
        let request = try XCTUnwrap(workspace.requestConfiguration().0.selectedModel)
        XCTAssertEqual(request.reasoning, .high)
        XCTAssertEqual(request.contextWindowTokens, 1_048_576)
        XCTAssertEqual(request.inputModalities, [.text, .image, .video])
        settings.setSelectedModelReasoning(.low)
        settings.setAuxiliaryLevel(.xhigh, for: .automation)
        XCTAssertEqual(settings.auxiliaryLevel(for: .automation), .max)
        XCTAssertEqual(try workspace.requestConfiguration(.automation).0.selectedModel?.reasoning, .max)
        settings.setAuxiliaryLevel(.medium, for: .automation)
        XCTAssertEqual(settings.auxiliaryLevel(for: .automation), .high)
        XCTAssertEqual(try workspace.requestConfiguration(.automation).0.selectedModel?.reasoning, .high)
        settings.setAuxiliaryLevel(.off, for: .automation)
        XCTAssertEqual(settings.auxiliaryLevel(for: .automation), .low)
        XCTAssertEqual(try workspace.requestConfiguration(.automation).0.selectedModel?.reasoning, .low)
        XCTAssertEqual(settings.selectedModelReasoning, .low)
        settings.setSelectedModelReasoning(.max)
        XCTAssertEqual(try workspace.requestConfiguration().0.selectedModel?.reasoning, .max)
        var legacy = config.models[0]
        legacy.supportedReasoningLevels = [.low, .medium, .high, .xhigh, .max]
        XCTAssertEqual(DesktopThinkingPolicy.editorLevels(for: legacy, kind: .openAI), [.low, .high, .max])
        legacy.supportedReasoningLevels = []
        XCTAssertEqual(DesktopThinkingPolicy.supportedLevels(for: legacy, provider: config), [])
        for id in ["kimi-30", "kimi-k30", "k3.2-flashback", "k3.20-flash", "kimi-k3.1-pro"] {
            XCTAssertFalse(DesktopThinkingPolicy.isKimi32Flash(id))
        }
    }

    func testMandatoryThinkingDefaultsAndUnsupportedAutoUseModelEffort() throws {
        let suite = "amber.defaults.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(),
                                         provider: CapturingProvider(), initialConversations: [])
        let cases: [(DesktopReasoningLevel, [String])] = [
            (.high, ["gemini-4-neon", "gemini-4-hydrogen", "step-5-preview", "claude-fable-5-2",
                     "claude-mythos-5.2", "grok-4.7", "k3.2-flash:free"]),
            (.medium, ["gemini-4-carbon", "gemini-4-argon", "claude-opus-5-6", "claude-sonnet-5.6",
                       "gpt-6.2-sol", "gpt-6.3-astra"]),
            (.max, ["glm-5.4", "MiniMax-M4-Highspeed", "kimi-k3", "moonshot/k3.1-pro"])
        ]
        for (expected, ids) in cases {
            for id in ids {
                var config = DesktopProviderConfiguration(name: "Local", kind: .openAI, baseURL: "http://localhost:1234/v1", modelID: id)
                let supported = DesktopThinkingPolicy.supportedLevels(for: config.selectedModel, provider: config)
                XCTAssertEqual(try workspace.validatedRequest(config).0.selectedModel?.reasoning, expected, id)
                XCTAssertEqual(DesktopThinkingPolicy.coercedLevel(.off, supported: supported, modelID: id, auxiliary: true), .low, id)
                config.models[0].reasoning = .auto
                XCTAssertEqual(try workspace.validatedRequest(config, chatText: "你好").0.selectedModel?.reasoning, expected, id)
            }
        }
        for id in ["qwen4-max", "claude-haiku-5-5", "gpt-6.1-terra"] {
            let levels = DesktopThinkingPolicy.supportedLevels(modelID: id, kind: .openAI)
            XCTAssertEqual(DesktopThinkingPolicy.coercedLevel(.off, supported: levels, modelID: id), .off)
        }
    }

    func testManualModelCapabilitiesAndArkRouting() {
        for id in ["doubao-seed-2-1", "doubao-seed-2.1-pro", "seed-2-1-turbo"] {
            XCTAssertEqual(DesktopThinkingPolicy.supportedLevels(modelID: id, kind: .openAI), [.off, .auto], id)
        }
        XCTAssertEqual(DesktopThinkingPolicy.supportedLevels(modelID: "ep-123", kind: .openAI,
            baseURL: "https://ark.cn-beijing.volces.com/api/v3"), [.off, .auto])
        XCTAssertEqual(DesktopThinkingPolicy.supportedLevels(modelID: "deepseek/deepseek-flash", kind: .openAI),
                       [.off, .low, .high, .max])
        for id in ["mimo-v2.6", "xiaomi/mimo-v2-6-pro", "doubao-seed-2.1", "seed-2-1-pro"] {
            var model = DesktopModelConfiguration(modelID: id)
            XCTAssertEqual(model.effectiveInputModalities, [.text, .image, .audio, .video], id)
            model.applyMediaDefaults()
            XCTAssertEqual(Set(model.inputModalities ?? []), [.text, .image, .audio, .video], id)
        }
        for id in ["doubao-seed-2.1-turbo", "qwen4-max", "qwen-4", "kimi-k3", "moonshot/k3.1-pro",
                   "deepseek-v4.1", "deepseek/deepseek-flash"] {
            var model = DesktopModelConfiguration(modelID: id)
            XCTAssertEqual(model.effectiveInputModalities, [.text, .image], id)
            model.applyMediaDefaults()
            XCTAssertEqual(model.inputModalities, [.text, .image], id)
        }
        for id in ["kimi-30", "deepseek-v4", "deepseek-flash-lite", "mimo-v2.60", "seed-2.10"] {
            XCTAssertEqual(DesktopModelConfiguration(modelID: id).effectiveInputModalities, [.text], id)
        }
    }

    func testFrontierLevelsAndUnknownChatFallback() {
        let five: [DesktopReasoningLevel] = [.low, .medium, .high, .xhigh, .max]
        let generic: [DesktopReasoningLevel] = [.off, .auto, .low, .medium, .high, .xhigh]
        let cases: [([String], DesktopProviderKind, [DesktopReasoningLevel])] = [
            (["next-chat", "qwen4-plus", "qwen-4-thinking"], .openAI, generic),
            (["next-chat"], .claude, generic), (["next-chat"], .gemini, generic),
            (["gemini-4-neon", "models/gemini-4-hydrogen"], .gemini, [.low, .medium, .high, .xhigh]),
            (["gemini-4-carbon", "gemini-4-argon", "gemini-4"], .openAI, [.low, .medium, .high]),
            (["claude-opus-5-6", "claude-opus-5.6", "claude-sonnet-5-6", "claude-sonnet-5.6",
              "claude-fable-5-2", "claude-mythos-5-2"], .claude, five),
            (["claude-opus-5-5"], .claude, [.auto] + five),
            (["claude-haiku-5-5", "claude-haiku-5.5"], .claude, [.off] + five),
            (["claude-sonnet-5-5"], .claude, [.off, .auto] + five),
            (["gpt-6.1-terra"], .responses, [.off] + five),
            (["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6.2-sol"], .responses, five),
            (["glm-5.4", "glm-5-4"], .openAI, [.low, .high, .max]),
            (["qwen4-max", "qwen-4-max"], .openAI, [.off, .low, .high, .xhigh]),
            (["MiniMax-M4", "MiniMax-M4-Highspeed", "step-5", "step-5-preview"], .openAI, five),
            (["gemini-3.1-flash-lite-image"], .gemini, [.off, .auto, .high]),
            (["gpt-5.3", "gpt-5-3", "gemini-1.5-pro", "nano-banana", "gemini-4-neon-image", "other-image",
              "kimi-k2.7-code", "minimax-m2", "qwen-mt-plus", "qwen3-coder", "qwen4-coder", "text-embedding-3-small"], .openAI, [])
        ]
        for (ids, kind, expected) in cases {
            for id in ids {
                XCTAssertEqual(DesktopThinkingPolicy.supportedLevels(modelID: id, kind: kind), expected, id)
                XCTAssertEqual(DesktopThinkingPolicy.editorLevels(for: .init(modelID: id), kind: kind), expected, id)
            }
        }
        XCTAssertEqual(DesktopThinkingPolicy.supportedLevels(modelID: "new-chat", kind: .openAI, baseURL: "https://grok.com"), [])
        for levels: [DesktopReasoningLevel] in [[], [.medium, .max]] {
            let explicit = DesktopModelConfiguration(modelID: "new-chat", supportedReasoningLevels: levels)
            XCTAssertEqual(DesktopThinkingPolicy.supportedLevels(for: explicit, provider: nil), levels)
        }
    }

    func testFrontierModalitiesAndGLMContextRespectOverrides() {
        for id in ["glm-5.4", "zhipu/glm-5-4", "MiniMax-M4-Highspeed", "step-5-preview"] {
            var model = DesktopModelConfiguration(modelID: id)
            XCTAssertEqual(model.effectiveInputModalities, [.text, .image, .video], id)
            XCTAssertEqual(model.effectiveContextWindowTokens, id.contains("glm") ? 1_048_576 : 1_000_000, id)
            model.inputModalities = [.text]
            model.applyMediaDefaults()
            XCTAssertEqual(model.effectiveInputModalities, [.text], id)
        }
        for id in ["gemini-2.5-pro", "qwen3-vl", "unknown"] {
            var previous = DesktopModelConfiguration(modelID: id)
            previous.applyMediaDefaults()
            XCTAssertNil(previous.inputModalities)
            XCTAssertNil(previous.contextWindowTokens)
        }
        var glm = DesktopModelConfiguration(modelID: "glm-5.4", maxOutputTokens: 1024)
        XCTAssertEqual(DesktopContextBudget.promptBudget(for: glm), 1_048_576 - 1024)
        glm.contextWindowTokens = 128_000
        XCTAssertEqual(DesktopContextBudget.promptBudget(for: glm), 128_000 - 1024)
    }

    func testPerModelPersistencePreservesDefaultAndCoercesAcrossModelSwitches() throws {
        let suite = "amber.thinking.persistence.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        let o3 = DesktopModelConfiguration(modelID: "o3", name: "o3")
        let gpt4o = DesktopModelConfiguration(modelID: "gpt-4o", name: "GPT-4o")
        let config = DesktopProviderConfiguration(
            name: "OpenAI",
            kind: .openAI,
            baseURL: "https://api.openai.com/v1",
            models: [o3, gpt4o],
            selectedModelID: o3.id
        )
        try settings.saveProvider(config, apiKey: "sk-test")

        let provider = CapturingProvider()
        let conversation = DesktopConversation(title: "思考等级")
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conversation]),
            provider: provider,
            initialConversations: [conversation]
        )

        // Default behavior stays .off until the user selects a thinking level.
        XCTAssertTrue(workspace.isThinkingLevelAvailable)
        XCTAssertEqual(workspace.selectedThinkingLevel, .off)

        workspace.setThinkingLevel(.high)
        XCTAssertEqual(workspace.selectedThinkingLevel, .high)

        // Relaunching settings from the same UserDefaults keeps the per-model choice.
        let relaunched = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertEqual(relaunched.selectedModelReasoning, .high)

        // Switching to gpt-4o hides the thinking selector and sends .off.
        settings.selectModel(gpt4o.id)
        XCTAssertFalse(workspace.isThinkingLevelAvailable)
        XCTAssertEqual(workspace.selectedThinkingLevel, .off)

        // Switching back to o3 restores .high and passes it into the provider request configuration.
        settings.selectModel(o3.id)
        XCTAssertTrue(workspace.isThinkingLevelAvailable)
        XCTAssertEqual(workspace.selectedThinkingLevel, .high)

        workspace.draft = "测试推理参数"
        workspace.send()
        XCTAssertEqual(provider.configurations.last?.selectedModel?.reasoning, .high)
    }

    func testBoostAndThinkingLevelCoexistWithoutOverwritingEachOther() throws {
        let suite = "amber.thinking.boost.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        var config = try XCTUnwrap(settings.selectedProvider)
        config.name = "DeepSeek"
        config.baseURL = "https://api.deepseek.com/v1"
        config.modelID = "deepseek-v4"
        try settings.saveProvider(config, apiKey: "sk-deepseek")

        let provider = CapturingProvider()
        let conversation = DesktopConversation(title: "DeepSeek Boost + Thinking")
        let boost = DesktopDeepSeekBoostStore(defaults: defaults)
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conversation]),
            provider: provider,
            initialConversations: [conversation],
            boost: boost
        )

        XCTAssertTrue(workspace.isBoostAvailable)
        XCTAssertTrue(workspace.isThinkingLevelAvailable)
        XCTAssertEqual(workspace.supportedThinkingLevels, [.off, .low, .high, .max])

        workspace.toggleBoost()
        workspace.setThinkingLevel(.max)
        XCTAssertTrue(workspace.isBoostActive)
        XCTAssertEqual(workspace.selectedThinkingLevel, .max)

        workspace.draft = "请深入分析"
        workspace.send()

        let sentConfig = try XCTUnwrap(provider.configurations.last)
        let sentMessages = try XCTUnwrap(provider.requests.last)
        XCTAssertEqual(sentConfig.selectedModel?.reasoning, .max)
        let system = try XCTUnwrap(sentMessages.first(where: { $0.role == .system })?.text)
        XCTAssertTrue(system.hasPrefix(DesktopSoulPromptV2Catalog.hostCoreDiscipline.trimmingCharacters(in: .newlines)))
        XCTAssertEqual(system.components(separatedBy: "\n\n").last, DesktopDeepSeekBoost.prompt)
        XCTAssertEqual(system.components(separatedBy: DesktopDeepSeekBoost.prompt).count, 2)

        // Turning off /boost only removes the system prompt suffix; the model's thinking level stays .max.
        workspace.toggleBoost()
        XCTAssertFalse(workspace.isBoostActive)
        XCTAssertEqual(workspace.selectedThinkingLevel, .max)
    }

    func testOpenAIAndClaudeRequestBodiesIncludeSelectedThinkingLevelFields() async throws {
        let capture = try LoopbackRequestCaptureServer()
        defer { capture.stop() }

        let kmp = DesktopKMPProvider()

        // 1. OpenAI reasoning model (o3 -> reasoning_effort: "high")
        let openAIModel = DesktopModelConfiguration(modelID: "o3", name: "o3", reasoning: .high)
        let openAIConfig = DesktopProviderConfiguration(
            name: "OpenAI",
            kind: .openAI,
            baseURL: capture.baseURL + "/v1",
            models: [openAIModel],
            selectedModelID: openAIModel.id
        )
        let openAIRun = try kmp.start(
            configuration: openAIConfig,
            apiKey: "sk-test-openai",
            messages: [DesktopMessage(role: .user, text: "Hello OpenAI")],
            responseID: UUID()
        )
        _ = try await collectUntilComplete(openAIRun)
        let openAIBody = try XCTUnwrap(capture.recordedBodies.last)
        XCTAssertEqual(openAIBody["model"] as? String, "o3")
        XCTAssertEqual(openAIBody["reasoning_effort"] as? String, "high")

        // 2. Claude extended thinking model (claude-sonnet-4-5-20250929 -> thinking: {type: "enabled", budget_tokens: 8000})
        let claudeLegacyModel = DesktopModelConfiguration(
            modelID: "claude-sonnet-4-5-20250929",
            name: "Claude Sonnet 4.5",
            reasoning: .high
        )
        let claudeLegacyConfig = DesktopProviderConfiguration(
            name: "Claude",
            kind: .claude,
            baseURL: capture.baseURL + "/v1",
            models: [claudeLegacyModel],
            selectedModelID: claudeLegacyModel.id
        )
        let claudeLegacyRun = try kmp.start(
            configuration: claudeLegacyConfig,
            apiKey: "sk-ant-test",
            messages: [DesktopMessage(role: .user, text: "Hello Claude 4.5")],
            responseID: UUID()
        )
        _ = try await collectUntilComplete(claudeLegacyRun)
        let claudeLegacyBody = try XCTUnwrap(capture.recordedBodies.last)
        let claudeThinking = try XCTUnwrap(claudeLegacyBody["thinking"] as? [String: Any])
        XCTAssertEqual(claudeThinking["type"] as? String, "enabled")
        XCTAssertEqual(claudeThinking["budget_tokens"] as? Int, 8_000)

        // 3. Claude adaptive thinking model (claude-sonnet-4-6 -> thinking.type = "adaptive", output_config.effort = "medium")
        let claudeAdaptiveModel = DesktopModelConfiguration(
            modelID: "claude-sonnet-4-6",
            name: "Claude Sonnet 4.6",
            reasoning: .medium
        )
        let claudeAdaptiveConfig = DesktopProviderConfiguration(
            name: "Claude",
            kind: .claude,
            baseURL: capture.baseURL + "/v1",
            models: [claudeAdaptiveModel],
            selectedModelID: claudeAdaptiveModel.id
        )
        let claudeAdaptiveRun = try kmp.start(
            configuration: claudeAdaptiveConfig,
            apiKey: "sk-ant-test",
            messages: [DesktopMessage(role: .user, text: "Hello Claude 4.6")],
            responseID: UUID()
        )
        _ = try await collectUntilComplete(claudeAdaptiveRun)
        let claudeAdaptiveBody = try XCTUnwrap(capture.recordedBodies.last)
        let adaptiveThinking = try XCTUnwrap(claudeAdaptiveBody["thinking"] as? [String: Any])
        let outputConfig = try XCTUnwrap(claudeAdaptiveBody["output_config"] as? [String: Any])
        XCTAssertEqual(adaptiveThinking["type"] as? String, "adaptive")
        XCTAssertEqual(outputConfig["effort"] as? String, "medium")
    }

    func testMergedFrontierRequestBodies() async throws {
        let server = try LoopbackRequestCaptureServer()
        defer { server.stop() }
        let suite = "amber.frontier.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let provider = DesktopKMPProvider()
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(),
                                         provider: provider, initialConversations: [])
        func body(_ id: String, _ level: DesktopReasoningLevel, _ kind: DesktopProviderKind = .openAI) async throws -> [String: Any] {
            let model = DesktopModelConfiguration(modelID: id, reasoning: level)
            let config = DesktopProviderConfiguration(name: "Local", kind: kind, baseURL: server.baseURL + "/v1",
                                                       models: [model], selectedModelID: model.id)
            let request = try workspace.validatedRequest(config)
            let count = server.recordedBodies.count
            let run = try provider.start(configuration: request.0, apiKey: "fixture",
                                         messages: [.init(role: .user, text: "hello")], responseID: UUID())
            let events = try await collectUntilComplete(run)
            guard case .complete = events.last else { throw DesktopRuntimeError.message("Loopback failed: \(id) \(events)") }
            XCTAssertEqual(server.recordedBodies.count, count + 1, id)
            let payload = try XCTUnwrap(server.recordedBodies.last)
            if kind != .gemini { XCTAssertEqual(payload["model"] as? String, id) }
            return payload
        }

        for (id, level, effort) in [
            ("k3.2-flash", DesktopReasoningLevel.off, "high"), ("k3.2-flash", .low, "low"),
            ("k3.2-flash", .max, "max"), ("MiniMax-M4", .max, "max"), ("step-5", .high, "high")
        ] {
            let payload = try await body(id, level)
            XCTAssertEqual(payload["reasoning_effort"] as? String, effort, id)
            XCTAssertNil(payload["thinking"], id)
        }
        let qwen = try await body("qwen4-max", .xhigh)
        XCTAssertEqual(qwen["reasoning_effort"] as? String, "xhigh")
        XCTAssertEqual(qwen["enable_thinking"] as? Bool, true)
        XCTAssertNil(qwen["thinking_budget"])
        let glm = try await body("glm-5.4", .max)
        XCTAssertEqual(glm["reasoning_effort"] as? String, "max")
        XCTAssertEqual((glm["thinking"] as? [String: Any])?["type"] as? String, "enabled")
        let mimo = try await body("mimo-v2.6", .auto)
        XCTAssertEqual((mimo["thinking"] as? [String: Any])?["type"] as? String, "enabled")
        let gemini = try await body("gemini-4-neon", .xhigh, .gemini)
        let generation = try XCTUnwrap(gemini["generationConfig"] as? [String: Any])
        XCTAssertEqual((generation["thinkingConfig"] as? [String: Any])?["thinkingLevel"] as? String, "xhigh")
        for id in ["claude-opus-5-6", "claude-haiku-5-5"] {
            let payload = try await body(id, .high, .claude)
            XCTAssertEqual((payload["thinking"] as? [String: Any])?["type"] as? String, "adaptive", id)
            XCTAssertEqual((payload["output_config"] as? [String: Any])?["effort"] as? String, "high", id)
        }
        let off = try await body("claude-haiku-5-5", .off, .claude)
        XCTAssertEqual((off["thinking"] as? [String: Any])?["type"] as? String, "disabled")
        XCTAssertNil(off["output_config"])
    }

    func testFollowingChatChangesOnlyEffortOnUnknownModelContinuation() async throws {
        let server = try LoopbackRequestCaptureServer()
        defer { server.stop() }
        let suite = "amber.follow.wire.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let chat = DesktopProviderConfiguration(name: "Local", kind: .openAI, baseURL: server.baseURL + "/v1",
                                                modelID: "unlisted-chat-q4")
        try settings.saveProvider(chat, apiKey: "fixture")
        settings.selectModel(chat.models[0].id)
        settings.setAuxiliaryLevel(.high, for: .automation)
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(),
                                         provider: DesktopKMPProvider(), initialConversations: [])
        let route = try XCTUnwrap(workspace.automationRoute(macUI: nil))
        XCTAssertTrue(route.followsChat)
        let bridge = DesktopProviderBridge.shared
        var model = try XCTUnwrap(chat.selectedModel)
        model.customBody = #"{"local_chat_marker":true}"#
        let tools = try bridge.declarations(json: DesktopAgentProvider.schemaJSON([DesktopMacUITools.runDeclaration(active: false)]))
        let params = try bridge.paramsFromJSON(json: DesktopJSON.encode(model)).replacingTools(tools)
        XCTAssertTrue(params.model.abilities.contains(.tool))
        XCTAssertTrue(params.model.abilities.contains(.reasoning))
        let message = try bridge.toolInvocation(callId: "snap", name: DesktopMacUITools.snapshot, arguments: "{}")
        let batch = IOSAgentToolBatchExecutor(executors: [:], ledger: nil, ledgerRunId: nil)
        let messages = batch.applyToolOutputs([(try XCTUnwrap(message.getTools().first),
            [UIMessagePart.Text(text: "observed", metadata: nil)])], to: [message])
        let engine = IOSAgentToolEngine(provider: DesktopEngineTransport(), executors: [:], automationModel: { _ in route })
        let result = await engine.run(providerSetting: route.provider, messages: messages, params: params)
        XCTAssertNil(result.providerFailureMessage)
        XCTAssertEqual(server.recordedBodies.count, 1)
        let sent = try XCTUnwrap(server.recordedBodies.last)
        XCTAssertEqual(sent["model"] as? String, model.modelID)
        XCTAssertEqual(sent["local_chat_marker"] as? Bool, true)
        XCTAssertEqual(sent["reasoning_effort"] as? String, "high")
        XCTAssertEqual((sent["tools"] as? [Any])?.count, 1)
        XCTAssertEqual(settings.selectedModelReasoning, .off)
    }

    private func collectUntilComplete(_ run: DesktopGeneration) async throws -> [DesktopProviderEvent] {
        var collected: [DesktopProviderEvent] = []
        for _ in 0..<200 {
            let batch = run.drain()
            collected.append(contentsOf: batch)
            if collected.contains(where: {
                if case .complete = $0 { return true }
                if case .failed = $0 { return true }
                if case .cancelled = $0 { return true }
                return false
            }) {
                return collected
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for generation to finish: \(collected)")
        return collected
    }
}

private final class LoopbackRequestCaptureServer: @unchecked Sendable {
    private let listenFD: Int32
    let port: UInt16
    private let lock = NSLock()
    private var stopped = false
    private(set) var recordedBodies: [[String: Any]] = []

    var baseURL: String { "http://127.0.0.1:\(port)" }

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, listen(fd, 16) == 0 else {
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        lock.lock()
        let wasStopped = stopped
        stopped = true
        lock.unlock()
        if !wasStopped {
            shutdown(listenFD, SHUT_RDWR)
            close(listenFD)
        }
    }

    private func acceptLoop() {
        while true {
            var clientAddr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &len)
                }
            }
            if clientFD < 0 { break }
            handleClient(clientFD)
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { close(fd) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        var headerEndIndex: Int?
        var expectedContentLength = 0

        while true {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
            if headerEndIndex == nil, let range = data.range(of: Data("\r\n\r\n".utf8)) {
                headerEndIndex = range.upperBound
                let headerString = String(decoding: data[..<range.lowerBound], as: UTF8.self)
                for line in headerString.components(separatedBy: "\r\n") {
                    if line.lowercased().hasPrefix("content-length:") {
                        let value = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                        expectedContentLength = Int(value) ?? 0
                    }
                }
            }
            if let headerEndIndex, data.count >= headerEndIndex + expectedContentLength {
                break
            }
        }

        guard let headerEndIndex else { return }
        let headerString = String(decoding: data[..<(headerEndIndex - 4)], as: UTF8.self)
        let requestLine = headerString.components(separatedBy: "\r\n").first ?? ""
        let isClaude = requestLine.contains("/messages")
        let bodyData = data.subdata(in: headerEndIndex..<min(data.count, headerEndIndex + expectedContentLength))
        if let json = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any] {
            lock.lock()
            recordedBodies.append(json)
            lock.unlock()
        }

        let ssePayload: String
        if requestLine.contains(":streamGenerateContent") {
            ssePayload = #"data: {"candidates":[{"content":{"role":"model","parts":[{"text":"ok"}]},"finishReason":"STOP"}]}"# + "\n\n"
        } else if isClaude {
            ssePayload = [
                #"event: message_start"#,
                #"data: {"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"claude","content":[],"stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":4,"output_tokens":0}}}"#,
                "",
                #"event: content_block_start"#,
                #"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
                "",
                #"event: content_block_delta"#,
                #"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"ok"}}"#,
                "",
                #"event: content_block_stop"#,
                #"data: {"type":"content_block_stop","index":0}"#,
                "",
                #"event: message_delta"#,
                #"data: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":1}}"#,
                "",
                #"event: message_stop"#,
                #"data: {"type":"message_stop"}"#,
                "",
                ""
            ].joined(separator: "\n")
        } else {
            ssePayload = [
                #"data: {"id":"chatcmpl-1","object":"chat.completion.chunk","created":1,"model":"o3","choices":[{"index":0,"delta":{"role":"assistant","content":"ok"},"finish_reason":"stop"}]}"#,
                "",
                #"data: [DONE]"#,
                "",
                ""
            ].joined(separator: "\n")
        }

        let responseData = Data(("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n" + ssePayload).utf8)
        _ = responseData.withUnsafeBytes { raw in
            write(fd, raw.baseAddress, raw.count)
        }
    }
}

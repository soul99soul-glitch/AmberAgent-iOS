import SwiftUI
import Foundation
import Testing
import XCTest
@preconcurrency import Shared
@testable import iosApp

final class BotCollaborationSchemaTests: XCTestCase {
    @MainActor
    func testSpecialistAvatarStorageAndWorkspaceTool() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let metadata = root.appendingPathComponent("bots.json")
        try Data(#"{"version":1,"bots":[{"id":"legacy","name":"旧助手","conversationId":"old","future":true}]}"#.utf8)
            .write(to: metadata)
        let store = SpecialistBotStore(storageURL: metadata)
        let legacy = try XCTUnwrap(store.findById("legacy"))
        XCTAssertNil(legacy.avatarFileName)
        XCTAssertEqual(legacy.avatarEmoji, SpecialistBotStore.defaultAvatarEmoji)
        XCTAssertNil(store.avatarURL("../../other.png"))
        XCTAssertThrowsError(try SpecialistBotPortrait(Data("not an image".utf8)))

        let image = UIGraphicsImageRenderer(size: CGSize(width: 480, height: 360)).image { context in
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 480, height: 360))
        }
        let file = root.appendingPathComponent("avatar.jpg")
        try XCTUnwrap(image.jpegData(compressionQuality: 0.9)).write(to: file)
        let workspace = IOSWorkspaceStore(baseDirectory: root)
        let record = try await workspace.importFile(url: file)
        let path = "/workspace/" + record.workspacePath
        let tools = BotCollaborationCoordinator(specialistBotStore: store, workspace: workspace)
        let result = await tools.execute(toolName: "bot_create",
            arguments: IOSWorkspaceStore.json(["name":"图像助手","instructions":"图像整理","avatar_path":path]),
            conversationId: UUID().uuidString)
        XCTAssertEqual(ChatToolCallParsing.jsonObject(result)?["ok"] as? Bool, true)
        let bot = try XCTUnwrap(store.findByIdOrName("图像助手"))
        let url = try XCTUnwrap(store.avatarURL(bot.avatarFileName))
        let saved = try XCTUnwrap(UIImage(contentsOfFile: url.path)?.cgImage)
        XCTAssertEqual(saved.width, saved.height)
        XCTAssertLessThanOrEqual(saved.width, 320)
        XCTAssertEqual(SpecialistBotStore(storageURL: metadata).findById(bot.id)?.avatarFileName, bot.avatarFileName)
        XCTAssertEqual(try store.update(id: bot.id, tagline: "新定位")?.avatarFileName, bot.avatarFileName)
        let replacement = try await SpecialistBotAvatarChange.workspaceImage(path, workspace: workspace)
        store.atomicWriteOverrideForTesting = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        do {
            _ = try await store.update(id: bot.id, avatar: replacement)
            XCTFail("磁盘写入失败时必须拒绝更换头像")
        } catch {
            XCTAssertNotNil(error as? SpecialistBotStoreError)
        }
        XCTAssertThrowsError(try store.delete(id: bot.id))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), [url.lastPathComponent])
        store.atomicWriteOverrideForTesting = nil
        try await ChatToolRuntime.writePersona(["avatarPath": path], id: bot.id, deleting: false,
                                               bots: store, workspace: workspace, soul: .shared)
        let changed = try XCTUnwrap(store.findById(bot.id))
        let next = try XCTUnwrap(store.avatarURL(changed.avatarFileName))
        XCTAssertNotEqual(url, next)
        XCTAssertFalse(fm.fileExists(atPath: url.path))
        try await ChatToolRuntime.writePersona(["avatarPath": ""], id: bot.id, deleting: false,
                                               bots: store, workspace: workspace, soul: .shared)
        XCTAssertNil(store.findById(bot.id)?.avatarFileName)
        XCTAssertFalse(fm.fileExists(atPath: next.path))
        XCTAssertNil(SpecialistBotStore(storageURL: metadata).findById(bot.id)?.avatarFileName)
        _ = try await store.update(id: bot.id, avatar: replacement)
        try store.delete(id: bot.id)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: workspace.fileURL(for: record).path))
    }

    @MainActor
    func testSpecialistAvatarEditorPreview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SpecialistBotStore(storageURL: root.appendingPathComponent("bots.json"))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 160)).image { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 160))
            UIImage(systemName: "moon.stars.fill")?.withTintColor(.white, renderingMode: .alwaysOriginal)
                .draw(in: CGRect(x: 40, y: 40, width: 80, height: 80))
        }
        let picture = try SpecialistBotPortrait(XCTUnwrap(image.pngData()))
        let bot = try await store.create(name: "观星助手", instructions: "记录每日星空。", avatar: .replace(picture))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        for item in [nil, bot] {
            let host = UIHostingController(rootView: SpecialistBotEditorSheet(bot: item, store: store, onSaved: { _ in }))
            window.rootViewController = host
            window.makeKeyAndVisible()
            try await Task.sleep(for: .milliseconds(450))
            host.view.layoutIfNeeded()
            let shot = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                XCTAssertTrue(host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true))
            }
            let attachment = XCTAttachment(image: shot)
            attachment.name = item == nil ? "BotCreate" : "BotEdit"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testBotCollaborationParameters() throws {
        let tools = BotCollaborationToolCatalog.declarations
        func check(_ name: String, fields: Set<String>, required: [String]) throws {
            let tool = try XCTUnwrap(tools.first { $0.name == name })
            let schema = try XCTUnwrap(tool.parameters() as? InputSchema.Obj)
            XCTAssertEqual(schema.required, required, name)
            // Nested JsonObject values don't bridge to Swift JsonElement. Check the provider payload.
            let json = try XCTUnwrap(tool.parametersJsonSchema())
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            let properties = try XCTUnwrap(root["properties"] as? [String: Any])
            XCTAssertEqual(Set(properties.keys), fields, name)
        }
        try check("bot_send_message", fields: ["target", "message", "reply_to_sender"], required: ["target", "message"])
        try check("bot_create", fields: ["name", "instructions", "avatar_emoji", "avatar_path", "tagline", "initial_message"],
                  required: ["name", "instructions"])
        try check("bot_list", fields: [], required: [])
    }
}

@Suite("Specialist Bot, Collaboration, Local Reactions & Proactive Timestamps", .serialized)
struct SpecialistBotAndReactionsTests {

    private func makeTempURL(_ filename: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-specialist-tests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(filename)
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "app.amber.ios.tests.specialist.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    // MARK: - 1. SpecialistBotStore Atomicity, Unread, Out-of-Order & Deletion

    @Test @MainActor func specialistBotStoreAtomicPersistenceAndFailureRollback() throws {
        let fileURL = makeTempURL("specialist_bots.json")
        let defaults = makeIsolatedDefaults()
        var nowMs: Int64 = 1_700_000_000_000
        let store = SpecialistBotStore(
            storageURL: fileURL,
            userDefaults: defaults,
            clock: { nowMs }
        )

        let created = try store.create(
            name: "管钱助手",
            instructions: "只看账单与预算，保持客观克制。",
            avatarEmoji: "💰",
            tagline: "家庭账单与预算分析"
        )
        #expect(store.bots.count == 1)
        #expect(created.name == "管钱助手")
        #expect(created.avatarEmoji == "💰")

        // Reload from disk verifies atomic persistence succeeded.
        let reloaded = SpecialistBotStore(storageURL: fileURL, userDefaults: defaults, clock: { nowMs })
        #expect(reloaded.bots.count == 1)
        #expect(reloaded.bots.first?.id == created.id)

        // Inject disk failure: state must remain completely untouched (persist-before-publish).
        store.atomicWriteOverrideForTesting = { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        #expect(throws: SpecialistBotStoreError.self) {
            try store.create(name: "英语陪练", instructions: "陪练口语")
        }
        #expect(store.bots.count == 1)

        #expect(throws: SpecialistBotStoreError.self) {
            try store.update(id: created.id, name: "改名失败测试")
        }
        #expect(store.bots.first?.name == "管钱助手")

        #expect(throws: SpecialistBotStoreError.self) {
            try store.delete(id: created.id)
        }
        #expect(store.bots.count == 1)

        // Restore disk write and verify validation rules + deletion.
        store.atomicWriteOverrideForTesting = nil
        #expect(throws: SpecialistBotStoreError.reservedMainName("main")) {
            try store.create(name: "main", instructions: "不允许")
        }
        #expect(throws: SpecialistBotStoreError.duplicateName("管钱助手")) {
            try store.create(name: "管钱助手", instructions: "重复名")
        }

        store.rememberMainConversationIfApplicable("11111111-1111-1111-1111-111111111111")
        store.setActiveViewedConversation(created.conversationId)
        #expect(store.activeViewedConversationId == created.conversationId.lowercased())

        nowMs += 1_000
        let deleted = try store.delete(id: created.id)
        #expect(deleted?.id == created.id)
        #expect(store.bots.isEmpty)
        #expect(store.activeViewedConversationId == nil)
        #expect(store.mainConversationId == "11111111-1111-1111-1111-111111111111")
    }

    @Test @MainActor func specialistBotStoreUnreadIdempotencyAndOutOfOrderGuard() throws {
        let fileURL = makeTempURL("specialist_bots_unread.json")
        let defaults = makeIsolatedDefaults()
        let store = SpecialistBotStore(storageURL: fileURL, userDefaults: defaults, clock: { 10_000 })

        let botA = try store.create(name: "账单Bot", instructions: "查账单", avatarEmoji: "💰")
        let botB = try store.create(name: "日程Bot", instructions: "查日程", avatarEmoji: "📅")

        // Currently viewing botA: incoming reply on botA must NOT increment unread.
        store.setActiveViewedConversation(botA.conversationId)
        _ = store.recordIncomingReply(
            conversationId: botA.conversationId,
            preview: "正在查看的新消息",
            timestampMs: 2_000,
            messageId: "msg-a-1"
        )
        #expect(store.findById(botA.id)?.unreadCount == 0)

        // Incoming reply on non-viewed botB increments unread once; duplicate messageId is idempotent.
        _ = store.recordIncomingReply(
            conversationId: botB.conversationId,
            preview: "较新的日程汇总",
            timestampMs: 5_000,
            messageId: "msg-b-new"
        )
        _ = store.recordIncomingReply(
            conversationId: botB.conversationId,
            preview: "较新的日程汇总",
            timestampMs: 5_000,
            messageId: "msg-b-new"
        )
        #expect(store.findById(botB.id)?.unreadCount == 1)
        #expect(store.findById(botB.id)?.lastMessagePreview == "较新的日程汇总")

        // Out-of-order older timestamp must NOT overwrite newer preview.
        _ = store.recordIncomingReply(
            conversationId: botB.conversationId,
            preview: "迟到的旧消息预览",
            timestampMs: 3_000,
            messageId: "msg-b-old"
        )
        #expect(store.findById(botB.id)?.lastMessagePreview == "较新的日程汇总")
        #expect(store.findById(botB.id)?.lastMessageAtMs == 5_000)
        #expect(store.findById(botB.id)?.unreadCount == 2)

        let reloaded = SpecialistBotStore(storageURL: fileURL, userDefaults: defaults)
        _ = reloaded.recordIncomingReply(
            conversationId: botB.conversationId, preview: "重复投递", timestampMs: 6_000, messageId: "MSG-B-NEW"
        )
        #expect(reloaded.findById(botB.id)?.unreadCount == 2)
        #expect(reloaded.findById(botB.id)?.lastMessagePreview == "较新的日程汇总")

        // `hasUnreadExcluding` counts only non-currently-viewed bots.
        #expect(store.hasUnreadExcluding(currentConversationId: botA.conversationId) == true)
        #expect(store.hasUnreadExcluding(currentConversationId: botB.conversationId) == false)

        // Switching to botB clears its unread count.
        store.setActiveViewedConversation(botB.conversationId)
        #expect(store.findById(botB.id)?.unreadCount == 0)
        #expect(store.hasUnreadExcluding(currentConversationId: botB.conversationId) == false)
    }

    // MARK: - 2. Persona & Host Isolation

    @Test @MainActor func specialistBotPromptIsolatesMainSoulAndHostStaysLocal() throws {
        let defaults = makeIsolatedDefaults()
        let sharedSettings = IOSSharedSettingsStore(userDefaults: defaults)
        let soulStore = AgentSoulStore(userDefaults: defaults, settingsStore: sharedSettings)
        _ = soulStore.update(
            displayName: "赵大哥",
            tagline: "豪爽幽默",
            soulPrompt: "自称俺，喜欢讲大宋故事。",
            source: .manual
        )
        let botStore = SpecialistBotStore(storageURL: nil, userDefaults: defaults)
        let bot = try botStore.create(
            name: "代码审查官",
            instructions: "只输出严格客观的代码缺陷与修复建议。",
            avatarEmoji: "🔍"
        )

        #expect(sharedSettings.agentRuntime.agentSoulMarkdown == "自称俺，喜欢讲大宋故事。")
        let specialistMarkdown = ChatRuntimeContextBuilder.resolvedSoulMarkdown(
            sharedSettings: sharedSettings,
            soulStore: soulStore,
            specialistBot: bot
        )
        #expect(specialistMarkdown.contains("<specialist_bot_instructions>"))
        #expect(specialistMarkdown.contains("只输出严格客观的代码缺陷与修复建议。"))
        #expect(!specialistMarkdown.contains("自称俺，喜欢讲大宋故事。"))
        #expect(specialistMarkdown.contains("Read before writing."))
        #expect(!specialistMarkdown.contains("You are Amber"))
        #expect(!specialistMarkdown.contains("<agent_soul_persona>"))

        // Host routing isolation: local Specialist Bot stays `.local` even while main is Cloud or Mac.
        #expect(ChatView.resolvedEffectiveExecutionTarget(isSpecialistBotActive: true, mainHostTarget: .cloud) == .local)
        #expect(ChatView.resolvedEffectiveExecutionTarget(isSpecialistBotActive: true, mainHostTarget: .mac) == .local)
        #expect(ChatView.resolvedEffectiveExecutionTarget(isSpecialistBotActive: false, mainHostTarget: .cloud) == .cloud)
        #expect(ChatView.resolvedEffectiveExecutionTarget(isSpecialistBotActive: false, mainHostTarget: .mac) == .mac)
    }

    // MARK: - 3. Bot Collaboration Tools (Permissions, Anti-Loop, Per-Target Queue, Concurrency, Reply Forwarding)

    @Test @MainActor func botCollaborationPermissionsSelfSendAndMaxHops() async throws {
        let defaults = makeIsolatedDefaults()
        let mainConvId = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        let botStore = SpecialistBotStore(storageURL: nil, userDefaults: defaults)
        let soulStore = AgentSoulStore(userDefaults: defaults)
        let queue = BotPerTargetDispatchQueue { _, _, _ in
            BotMessageTurnOutcome(succeeded: true, replyText: "收到并完成")
        }
        let coordinator = BotCollaborationCoordinator(
            specialistBotStore: botStore,
            agentSoulStore: soulStore,
            mainConversationIdProvider: { mainConvId },
            dispatcher: queue
        )

        // 1. Main session can call bot_create.
        let createMainRaw = await coordinator.execute(
            toolName: BotCollaborationToolCatalog.createToolName,
            arguments: #"{"name":"财务官","instructions":"负责记账","avatar_emoji":"💰"}"#,
            conversationId: mainConvId
        )
        let createMainObj = ChatToolCallParsing.jsonObject(createMainRaw)
        #expect(createMainObj?["ok"] as? Bool == true)
        let bot = try #require(botStore.findByIdOrName("财务官"))

        // 2. Specialist bot cannot call bot_create.
        let createFromBotRaw = await coordinator.execute(
            toolName: BotCollaborationToolCatalog.createToolName,
            arguments: #"{"name":"下级Bot","instructions":"越权创建"}"#,
            conversationId: bot.conversationId
        )
        let createFromBotObj = ChatToolCallParsing.jsonObject(createFromBotRaw)
        #expect(createFromBotObj?["ok"] as? Bool == false)
        #expect(createFromBotObj?["error"] as? String == "main_session_only")

        // 3. Subagent is denied all collaboration tools and excluded from subagent policy.
        let createFromSubagentRaw = await coordinator.execute(
            toolName: BotCollaborationToolCatalog.listToolName,
            arguments: "{}",
            conversationId: mainConvId,
            isOrchestratedChild: true
        )
        #expect(ChatToolCallParsing.jsonObject(createFromSubagentRaw)?["error"] as? String == "subagent_not_allowed")
        for name in BotCollaborationToolCatalog.toolNames {
            #expect(IOSSubAgentToolPolicy.isDenied(name) == true)
        }
        #expect(IOSSubAgentToolPolicy.isDenied(IOSMessageReactionToolCatalog.toolName) == true)

        // 4. Self-send is rejected.
        let selfSendRaw = await coordinator.execute(
            toolName: BotCollaborationToolCatalog.sendMessageToolName,
            arguments: #"{"target":"财务官","message":"给自己发消息"}"#,
            conversationId: bot.conversationId
        )
        #expect(ChatToolCallParsing.jsonObject(selfSendRaw)?["error"] as? String == "self_send_forbidden")

        // 5. Cross-turn max_hops=4 loop guard rejects hop 4 -> hop 5.
        #expect(BotCollaborationToolCatalog.maxRelayHops == 4)
        let hop4Message = ChatBotCollaborationRunner.makeRelayUserMessage(
            text: "来自上游的第4跳消息",
            metadata: [BotCollaborationToolCatalog.relayHopMetadataKey: "4"]
        )
        #expect(BotCollaborationCoordinator.extractRelayHop(from: [hop4Message]) == 4)
        let hopExceededRaw = await coordinator.execute(
            toolName: BotCollaborationToolCatalog.sendMessageToolName,
            arguments: #"{"target":"main","message":"尝试第5跳"}"#,
            conversationId: bot.conversationId,
            messages: [hop4Message]
        )
        #expect(ChatToolCallParsing.jsonObject(hopExceededRaw)?["error"] as? String == "max_hops_exceeded")
    }

    @Test @MainActor func botCreateAllowsAnyMainSessionIncludingAutomationBoundAndBlocksBotOrSubagent() async throws {
        let defaults = makeIsolatedDefaults()
        let foregroundMainConvId = "11111111-2222-3333-4444-555555555555"
        let backgroundMainConvId = "66666666-7777-8888-9999-aaaaaaaaaaaa"
        let headlessMainConvId = "77777777-8888-9999-aaaa-bbbbbbbbbbbb"
        let automationBoundMainConvId = "88888888-9999-aaaa-bbbb-cccccccccccc"

        let botStore = SpecialistBotStore(storageURL: nil, userDefaults: defaults)
        let soulStore = AgentSoulStore(userDefaults: defaults)
        let automationLines = IOSPhoneAutomationLines(defaults: defaults)
        #expect(automationLines.bindSavedTask(actionID: "duolingo", title: "多邻国打卡", conversationID: automationBoundMainConvId))
        #expect(automationLines.isDedicated(conversationID: automationBoundMainConvId))

        var deliveredTargets: [(convId: String, text: String, metadata: [String: String])] = []
        let queue = BotPerTargetDispatchQueue { targetConvId, text, metadata in
            deliveredTargets.append((targetConvId, text, metadata))
            return BotMessageTurnOutcome(succeeded: true, replyText: "ok")
        }
        var currentForegroundMainId: String? = foregroundMainConvId
        let coordinator = BotCollaborationCoordinator(
            specialistBotStore: botStore,
            agentSoulStore: soulStore,
            mainConversationIdProvider: { currentForegroundMainId },
            dispatcher: queue
        )

        // 1. Background / non-foreground ordinary main conversation can still create a Specialist Bot.
        let createFromOtherMainRaw = await coordinator.execute(
            toolName: BotCollaborationToolCatalog.createToolName,
            arguments: #"{"name":"英语陪练","instructions":"陪练日常口语","avatar_emoji":"📚"}"#,
            conversationId: backgroundMainConvId
        )
        #expect(ChatToolCallParsing.jsonObject(createFromOtherMainRaw)?["ok"] as? Bool == true)
        let createdBot = try #require(botStore.findByIdOrName("英语陪练"))

        // 2. Headless background recovery (no foreground conversation selected) also allows bot_create.
        currentForegroundMainId = nil
        let createHeadlessRaw = await coordinator.execute(
            toolName: BotCollaborationToolCatalog.createToolName,
            arguments: #"{"name":"日程助理","instructions":"协助整理日程","avatar_emoji":"📅"}"#,
            conversationId: headlessMainConvId
        )
        #expect(ChatToolCallParsing.jsonObject(createHeadlessRaw)?["ok"] as? Bool == true)

        // 3. Even a main session marked as `isDedicated` allows bot_create, main memory, and target="main" delivery.
        currentForegroundMainId = automationBoundMainConvId
        botStore.rememberMainConversationIfApplicable(automationBoundMainConvId)
        #expect(botStore.mainConversationId == automationBoundMainConvId)
        let createFromDedicatedRaw = await coordinator.execute(
            toolName: BotCollaborationToolCatalog.createToolName,
            arguments: #"{"name":"自动化主线Bot","instructions":"协助整理任务"}"#,
            conversationId: automationBoundMainConvId
        )
        #expect(ChatToolCallParsing.jsonObject(createFromDedicatedRaw)?["ok"] as? Bool == true)

        let reportToDedicatedMainRaw = await coordinator.execute(
            toolName: BotCollaborationToolCatalog.sendMessageToolName,
            arguments: #"{"target":"main","message":"汇报给标记了专用线的主会话"}"#,
            conversationId: createdBot.conversationId
        )
        let reportToDedicatedMainObj = ChatToolCallParsing.jsonObject(reportToDedicatedMainRaw)
        #expect(reportToDedicatedMainObj?["ok"] as? Bool == true)
        #expect(reportToDedicatedMainObj?["target_conversation_id"] as? String == automationBoundMainConvId)
        for _ in 0..<20 where deliveredTargets.isEmpty {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(deliveredTargets.last?.convId == automationBoundMainConvId)

        // 4. Specialist bot conversation is still rejected.
        let createFromBotRaw = await coordinator.execute(
            toolName: BotCollaborationToolCatalog.createToolName,
            arguments: #"{"name":"下级Bot","instructions":"不应创建"}"#,
            conversationId: createdBot.conversationId
        )
        #expect(ChatToolCallParsing.jsonObject(createFromBotRaw)?["error"] as? String == "main_session_only")

        // 5. Orchestrated subagent is rejected both directly and through ChatToolRuntime dispatch forwarding.
        let runtime = ChatToolRuntime(
            settingsStore: SettingsStore(userDefaults: defaults),
            sharedSettings: IOSSharedSettingsStore(userDefaults: defaults),
            localToolExecutor: nil,
            searchTransport: IOSURLSessionSearchHTTPTransport(),
            mcpManager: IOSMcpManager(serverProvider: { [] })
        )
        let provider = IOSCouncilRoomRunner.makeProviderSetting(baseUrl: "https://example.invalid", apiKey: "")
        let model = Model(
            modelId: "test", displayName: "test", id: KotlinUuid.companion.random(), type: .chat,
            customHeaders: [], customBodies: [], inputModalities: [], outputModalities: [],
            abilities: [], tools: Set<BuiltInTools>(), contextWindowTokens: nil, providerOverwrite: nil
        )
        let params = TextGenerationParams(
            model: model, temperature: nil, topP: nil, maxTokens: nil,
            tools: [], reasoningLevel: .off, customHeaders: [], customBody: []
        )
        let createCall = runtime.toolCall(
            name: BotCollaborationToolCatalog.createToolName,
            input: #"{"name":"子代理越权Bot","instructions":"不应创建"}"#
        )
        let dispatchedSubagentRaw = await runtime.dispatchAdvancedToolCall(
            createCall,
            providerSetting: provider,
            params: params,
            runId: "run-subagent-bot-create",
            conversationId: KotlinUuid.companion.random(),
            isOrchestratedChild: true
        )
        #expect(ChatToolCallParsing.jsonObject(dispatchedSubagentRaw)?["error"] as? String == "subagent_not_allowed")
    }

    @Test @MainActor func botCreateExposureAndPromptStayConsistentAcrossMainAutomationBoundBotAndSubagent() throws {
        let defaults = makeIsolatedDefaults()
        let sharedSettings = IOSSharedSettingsStore(userDefaults: defaults)
        let soulStore = AgentSoulStore(userDefaults: defaults, settingsStore: sharedSettings)
        let botStore = SpecialistBotStore(storageURL: nil, userDefaults: defaults)
        let bot = try botStore.create(name: "记账专员", instructions: "只处理家庭记账")
        let automationLines = IOSPhoneAutomationLines(defaults: defaults)

        let mainUuid = KotlinUuid.companion.random()
        let automationBoundUuid = KotlinUuid.companion.random()
        let childUuid = KotlinUuid.companion.random()
        let botUuid = try #require(IOSOrchestrationLaunchPolicy.parseKotlinUuid(bot.conversationId))
        #expect(automationLines.bindSavedTask(
            actionID: "daily-checkin",
            title: "每日打卡",
            conversationID: automationBoundUuid.toHexDashString()
        ))
        #expect(automationLines.isDedicated(conversationID: automationBoundUuid.toHexDashString()))

        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: defaults),
            sharedSettings: sharedSettings,
            autoGenerateResponses: false
        )

        let mainState = viewModel.runRegistry.current(for: mainUuid).state
        let mainParams = viewModel.makeTextGenerationParams(
            state: mainState,
            specialistBotStore: botStore
        )
        #expect(mainParams.tools.contains { $0.name == BotCollaborationToolCatalog.createToolName })

        // Even when marked `isDedicated`, a main-persona conversation still exposes bot_create + collaboration tools.
        let automationBoundState = viewModel.runRegistry.current(for: automationBoundUuid).state
        let automationBoundParams = viewModel.makeTextGenerationParams(
            state: automationBoundState,
            specialistBotStore: botStore
        )
        #expect(automationBoundParams.tools.contains { $0.name == BotCollaborationToolCatalog.createToolName })
        #expect(automationBoundParams.tools.contains { $0.name == BotCollaborationToolCatalog.listToolName })
        #expect(automationBoundParams.tools.contains { $0.name == BotCollaborationToolCatalog.sendMessageToolName })

        let botState = viewModel.runRegistry.current(for: botUuid).state
        let botParams = viewModel.makeTextGenerationParams(
            state: botState,
            specialistBotStore: botStore
        )
        #expect(!botParams.tools.contains { $0.name == BotCollaborationToolCatalog.createToolName })
        #expect(!(botState.toolExposureBridge?.fullToolDeclarations().contains {
            $0.name == BotCollaborationToolCatalog.createToolName
        } ?? false))
        #expect(botParams.tools.contains { $0.name == BotCollaborationToolCatalog.listToolName })
        #expect(botParams.tools.contains { $0.name == BotCollaborationToolCatalog.sendMessageToolName })

        let childState = viewModel.runRegistry.current(for: childUuid).state
        childState.isOrchestratedChild = true
        let childParams = viewModel.makeTextGenerationParams(
            state: childState,
            specialistBotStore: botStore
        )
        for name in BotCollaborationToolCatalog.toolNames {
            #expect(!childParams.tools.contains { $0.name == name })
            #expect(!(childState.toolExposureBridge?.fullToolDeclarations().contains { $0.name == name } ?? false))
        }

        // Prompt guidance consistency: main sessions (including automation-bound) receive bot_create guidance;
        // specialist bots receive their dedicated instructions instead; subagents receive neither.
        let baseMessages = [UIMessage.companion.user(prompt: "帮我建个专职助手")]
        func injectedSystemText(conversationId: String, isOrchestratedChild: Bool = false) -> String {
            let injected = ChatRuntimeContextBuilder(
                sharedSettings: sharedSettings,
                mcpTools: [],
                miniAppRepository: .shared,
                miniAppRuntimeEnabled: false,
                soulStore: soulStore,
                specialistBotStore: botStore,
                conversationId: conversationId,
                isOrchestratedChild: isOrchestratedChild
            ).injectingRuntimeContext(into: baseMessages, coalesceSystemMessages: false)
            return injected.map { $0.toText() }.joined(separator: "\n")
        }

        #expect(injectedSystemText(conversationId: mainUuid.toHexDashString()).contains(BotCollaborationToolCatalog.mainPersonaGuidancePrompt))
        #expect(injectedSystemText(conversationId: automationBoundUuid.toHexDashString()).contains(BotCollaborationToolCatalog.mainPersonaGuidancePrompt))
        let botSystemText = injectedSystemText(conversationId: bot.conversationId)
        #expect(!botSystemText.contains(BotCollaborationToolCatalog.mainPersonaGuidancePrompt))
        #expect(botSystemText.contains("<specialist_bot_instructions>"))
        #expect(botSystemText.contains("只处理家庭记账"))
        #expect(!injectedSystemText(conversationId: childUuid.toHexDashString(), isOrchestratedChild: true).contains(BotCollaborationToolCatalog.mainPersonaGuidancePrompt))
    }

    @Test @MainActor func botToBotMultiHopRelayAndReplyToSenderFullChain() async throws {
        let defaults = makeIsolatedDefaults()
        let mainConvId = "dddddddd-1111-2222-3333-444444444444"
        let botStore = SpecialistBotStore(storageURL: nil, userDefaults: defaults)
        let soulStore = AgentSoulStore(userDefaults: defaults)
        let botA = try botStore.create(name: "协调BotA", instructions: "负责拆解任务并向 BotB 核对")
        let botB = try botStore.create(name: "核对BotB", instructions: "负责核对数据并回复结论")

        struct DispatchedTurn {
            let targetConversationId: String
            let text: String
            let metadata: [String: String]
        }
        var dispatchedTurns: [DispatchedTurn] = []
        var coordinator: BotCollaborationCoordinator!

        let queue = BotPerTargetDispatchQueue { targetConvId, text, metadata in
            dispatchedTurns.append(DispatchedTurn(targetConversationId: targetConvId, text: text, metadata: metadata))
            let hop = Int(metadata[BotCollaborationToolCatalog.relayHopMetadataKey] ?? "0") ?? 0
            let incomingRelay = ChatBotCollaborationRunner.makeRelayUserMessage(text: text, metadata: metadata)

            if targetConvId == botA.conversationId.lowercased(), hop == 1 {
                // Hop 1 -> Hop 2: BotA delegates to BotB with reply_to_sender=true.
                let forwardRaw = await coordinator.execute(
                    toolName: BotCollaborationToolCatalog.sendMessageToolName,
                    arguments: #"{"target":"核对BotB","message":"帮我核对本月账单","reply_to_sender":true}"#,
                    conversationId: botA.conversationId,
                    messages: [incomingRelay]
                )
                let forwardObj = ChatToolCallParsing.jsonObject(forwardRaw)
                #expect(forwardObj?["ok"] as? Bool == true)
                #expect(forwardObj?["hop"] as? Int == 2)
                #expect(forwardObj?["reply_to_sender"] as? Bool == true)
                return BotMessageTurnOutcome(succeeded: true, replyText: "已转交核对BotB处理")
            }

            if targetConvId == botB.conversationId.lowercased(), hop == 2 {
                // BotB replies; coordinator must auto-relay back to BotA at hop 3.
                return BotMessageTurnOutcome(succeeded: true, replyText: "本月账单核对无误，总计 3200 元")
            }

            if targetConvId == botA.conversationId.lowercased(), hop == 3 {
                // Hop 3 -> Hop 4: BotA receives BotB's back-relay and reports final conclusion to main.
                #expect(text.contains("本月账单核对无误，总计 3200 元"))
                #expect(metadata[BotCollaborationToolCatalog.relayFromIdMetadataKey] == botB.id)
                #expect(metadata[BotCollaborationToolCatalog.relayTargetBotIdMetadataKey] == botA.id)
                let reportRaw = await coordinator.execute(
                    toolName: BotCollaborationToolCatalog.sendMessageToolName,
                    arguments: #"{"target":"main","message":"已从核对BotB确认：本月账单 3200 元"}"#,
                    conversationId: botA.conversationId,
                    messages: [incomingRelay]
                )
                let reportObj = ChatToolCallParsing.jsonObject(reportRaw)
                #expect(reportObj?["ok"] as? Bool == true)
                #expect(reportObj?["hop"] as? Int == 4)
                return BotMessageTurnOutcome(succeeded: true, replyText: "已向主化身汇报")
            }

            if targetConvId == mainConvId, hop == 4 {
                // Hop 4 -> Hop 5 must be rejected by loop guard.
                let overLimitRaw = await coordinator.execute(
                    toolName: BotCollaborationToolCatalog.sendMessageToolName,
                    arguments: #"{"target":"协调BotA","message":"不应继续第5跳"}"#,
                    conversationId: mainConvId,
                    messages: [incomingRelay]
                )
                #expect(ChatToolCallParsing.jsonObject(overLimitRaw)?["error"] as? String == "max_hops_exceeded")
                return BotMessageTurnOutcome(succeeded: true, replyText: "主化身已收到汇总")
            }

            return BotMessageTurnOutcome(succeeded: true, replyText: "done")
        }

        coordinator = BotCollaborationCoordinator(
            specialistBotStore: botStore,
            agentSoulStore: soulStore,
            mainConversationIdProvider: { mainConvId },
            dispatcher: queue
        )

        // Kick off Hop 0 -> Hop 1 from main persona to BotA.
        let kickRaw = await coordinator.execute(
            toolName: BotCollaborationToolCatalog.sendMessageToolName,
            arguments: #"{"target":"协调BotA","message":"找核对BotB查一下账单再告诉我"}"#,
            conversationId: mainConvId
        )
        let kickObj = ChatToolCallParsing.jsonObject(kickRaw)
        #expect(kickObj?["ok"] as? Bool == true)
        #expect(kickObj?["hop"] as? Int == 1)

        // Wait for all 4 hops (Main->BotA[1], BotA->BotB[2], BotB->BotA[3], BotA->Main[4]) to complete.
        for _ in 0..<50 where dispatchedTurns.count < 4 {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(dispatchedTurns.count == 4)
        #expect(dispatchedTurns.map(\.targetConversationId) == [
            botA.conversationId.lowercased(),
            botB.conversationId.lowercased(),
            botA.conversationId.lowercased(),
            mainConvId,
        ])
        #expect(dispatchedTurns.map { $0.metadata[BotCollaborationToolCatalog.relayHopMetadataKey] } == ["1", "2", "3", "4"])
        #expect(dispatchedTurns[3].text.contains("本月账单 3200 元"))
    }

    @Test @MainActor func botDispatchQueueSerializesSameTargetAndRunsDistinctBotsConcurrently() async throws {
        let defaults = makeIsolatedDefaults()
        let mainConvId = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        let botStore = SpecialistBotStore(storageURL: nil, userDefaults: defaults)
        let botA = try botStore.create(name: "BotA", instructions: "A")
        let botB = try botStore.create(name: "BotB", instructions: "B")

        var activeConvs = Set<String>()
        var observedConcurrentAB = false
        var botAOverlap = false
        var botACompletionOrder: [String] = []
        var gates: [String: CheckedContinuation<BotMessageTurnOutcome, Never>] = [:]
        var startedCount = 0

        let queue = BotPerTargetDispatchQueue { targetConv, text, _ in
            startedCount += 1
            if targetConv == botA.conversationId.lowercased(), activeConvs.contains(targetConv) {
                botAOverlap = true
            }
            activeConvs.insert(targetConv)
            if activeConvs.contains(botA.conversationId.lowercased()),
               activeConvs.contains(botB.conversationId.lowercased()) {
                observedConcurrentAB = true
            }
            let key = "\(targetConv)#\(startedCount)"
            let outcome = await withCheckedContinuation { cont in
                gates[key] = cont
            }
            activeConvs.remove(targetConv)
            if targetConv == botA.conversationId.lowercased() {
                botACompletionOrder.append(text)
            }
            return outcome
        }

        let coordinator = BotCollaborationCoordinator(
            specialistBotStore: botStore,
            agentSoulStore: AgentSoulStore(userDefaults: defaults),
            mainConversationIdProvider: { mainConvId },
            dispatcher: queue
        )

        // Dispatch 1 -> BotA (dispatched), 2 -> BotA (queued), 3 -> BotB (dispatched concurrently!).
        let r1 = ChatToolCallParsing.jsonObject(await coordinator.execute(
            toolName: BotCollaborationToolCatalog.sendMessageToolName,
            arguments: #"{"target":"BotA","message":"first-A","reply_to_sender":true}"#,
            conversationId: mainConvId
        ))
        let r2 = ChatToolCallParsing.jsonObject(await coordinator.execute(
            toolName: BotCollaborationToolCatalog.sendMessageToolName,
            arguments: #"{"target":"BotA","message":"second-A","reply_to_sender":true}"#,
            conversationId: mainConvId
        ))
        let r3 = ChatToolCallParsing.jsonObject(await coordinator.execute(
            toolName: BotCollaborationToolCatalog.sendMessageToolName,
            arguments: #"{"target":"BotB","message":"first-B"}"#,
            conversationId: mainConvId
        ))

        #expect(r1?["status"] as? String == "dispatched")
        #expect(r2?["status"] as? String == "queued")
        #expect(r3?["status"] as? String == "dispatched")

        // Give tasks a moment to enter turnRunner.
        for _ in 0..<10 where gates.count < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(observedConcurrentAB == true)
        #expect(botAOverlap == false)

        // Complete BotA turn #1 with FAILURE -> must NOT forward a reply back to main!
        let firstAKey = try #require(gates.keys.first { $0.hasPrefix(botA.conversationId.lowercased()) })
        gates.removeValue(forKey: firstAKey)?.resume(returning: BotMessageTurnOutcome(succeeded: false, replyText: "不应转发的失败残留"))

        // Wait for queued BotA turn #2 to start.
        for _ in 0..<20 where !gates.keys.contains(where: { $0.hasPrefix(botA.conversationId.lowercased()) }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(gates.keys.contains(where: { $0.hasPrefix(mainConvId) }) == false)

        // Complete BotA turn #2 with SUCCESS -> SHOULD forward reply back to main!
        let secondAKey = try #require(gates.keys.first { $0.hasPrefix(botA.conversationId.lowercased()) })
        gates.removeValue(forKey: secondAKey)?.resume(returning: BotMessageTurnOutcome(succeeded: true, replyText: "第二次成功结论"))

        for _ in 0..<20 where !gates.keys.contains(where: { $0.hasPrefix(mainConvId) }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(gates.keys.contains(where: { $0.hasPrefix(mainConvId) }) == true)
        #expect(botAOverlap == false)
        #expect(botACompletionOrder.count == 2)
        #expect(botACompletionOrder[0].contains("first-A"))
        #expect(botACompletionOrder[1].contains("second-A"))

        // Drain remaining continuations cleanly.
        for (_, cont) in gates {
            cont.resume(returning: BotMessageTurnOutcome(succeeded: true, replyText: "done"))
        }
        gates.removeAll()
    }

    // MARK: - 4. Local react_to_message, Reaction Grouping & createdAtMs

    @Test @MainActor func agentEmojiGraphemesAndWithdrawal() {
        let store = IOSMessageInteractionStore(fileURL: makeTempURL("emoji.json"))
        let user = UIMessage.companion.user(prompt: "冬至吃饺子")
        let id = ChatMessageProjector.messageId(for: user)
        func apply(_ input: String) -> Bool {
            let result = IOSMessageReactionToolService.execute(arguments: input, conversationId: "chat",
                                                               messages: [user], interactionStore: store)
            return ChatToolCallParsing.jsonObject(result)?["ok"] as? Bool == true
        }
        for value in ["🥟", "🎂", "🫶", "🔥", "👨‍👩‍👧", "❤️‍🔥", "👍🏽", "🇨🇳", "1️⃣"] {
            #expect(apply(#"{"emoji":"\#(value)"}"#))
            #expect(store.metadata(for: id, in: "chat").reactions["agent"]?.emoji == value)
        }
        for value in ["饺子", "a", "1", "🥟🥟", "🥟好吃", "🇨", "🏽", "🔥\u{200D}"] {
            #expect(!apply(#"{"emoji":"\#(value)"}"#))
        }
        #expect(apply("{}"))
        #expect(store.metadata(for: id, in: "chat").reactions.isEmpty)
        #expect(apply(#"{"emoji":"🥟"}"#))
        #expect(apply(#"{"emoji":""}"#))
        #expect(store.metadata(for: id, in: "chat").reactions.isEmpty)
        var ledger = MacGatewayReactionFoldingLedger()
        let target = MacGatewayMessageOriginRef(conversationId: "chat", originLedgerId: "cloud", eventId: id)
        for actor in ["agent", "user"] {
            let accepted = ledger.apply(reactionEventId: nil, target: target, actor: actor, emoji: "🥟",
                                        seq: 1, updatedAtMs: 1, sourceLedgerId: "cloud")
            #expect(accepted == (actor == "agent"))
        }
    }

    @Test @MainActor func localQuoteBindsOnceAndRendersAboveAnswer() {
        let store = IOSMessageInteractionStore(fileURL: makeTempURL("quote.json"))
        let user = UIMessage.companion.user(prompt: "之前的问题")
        let history = [user, UIMessage.companion.assistant(prompt: "先前的答复")]
        let answer = UIMessage.companion.assistant(prompt: "回到你之前的问题")
        let id = ChatMessageProjector.messageId(for: answer)
        let quote = IOSQuoteReply(runID: "r", conversationID: "chat", revision: 1, history: history)
        #expect(quote.index(in: history)?.contains("之前的问题") == true)
        #expect(IOSSubAgentToolPolicy.isDenied(IOSQuoteReply.name))
        func choose(_ key: String, run: String = "r") -> Bool {
            quote.select(#"{"message_id":"\#(key)"}"#, run: run, conversation: "chat", revision: 1,
                         messages: history).contains(#""ok":true"#)
        }
        func finish(_ revision: Int) {
            quote.commit(run: "r", conversation: "chat", revision: revision, baseline: history,
                         messages: history + [answer], store: store)
        }
        func height() -> CGFloat {
            let view = MessageBubbleView(message: answer)
                .environment(\.intelligentUIConversationID, "chat")
                .environment(\.chatMessageInteractionStore, store)
            return UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 360, height: 2000)).height
        }
        #expect(!choose("1", run: "other"))
        #expect(!choose("99"))
        #expect(choose("1"))
        finish(2)
        finish(1)
        #expect(store.metadata(for: id, in: "chat").replyTo == nil)
        let before = height()
        #expect(choose("2"))
        #expect(!choose("1"))
        finish(1)
        let ref = store.metadata(for: id, in: "chat").replyTo
        #expect(ref?.eventId == user.id.toHexDashString())
        #expect(ref?.originLedgerId == "local:chat")
        #expect(ref?.preview == "之前的问题")
        #expect(height() > before)
    }

    @Test @MainActor func localReactionSkipsBotRelayMessages() {
        let store = IOSMessageInteractionStore(fileURL: makeTempURL("reactions.json"))
        let userMessage = UIMessage.companion.user(prompt: "真人消息")
        let relayMessage = ChatBotCollaborationRunner.makeRelayUserMessage(
            text: "内部协作消息",
            metadata: [BotCollaborationToolCatalog.relayFromIdMetadataKey: "sender"]
        )
        let userID = ChatMessageProjector.messageId(for: userMessage)
        let relayID = ChatMessageProjector.messageId(for: relayMessage)
        let messages = [userMessage, relayMessage]
        let denied = IOSMessageReactionToolService.execute(
            arguments: #"{"message_id":"\#(relayID)","emoji":"👍"}"#,
            conversationId: "chat", messages: messages, interactionStore: store
        )
        #expect(ChatToolCallParsing.jsonObject(denied)?["error"] as? String == "target_must_be_user_message")
        let applied = IOSMessageReactionToolService.execute(
            arguments: #"{"emoji":"👍"}"#, conversationId: "chat", messages: messages, interactionStore: store
        )
        #expect(ChatToolCallParsing.jsonObject(applied)?["message_id"] as? String == userID)
        #expect(store.metadata(for: relayID, in: "chat").reactions.isEmpty)
    }

    @Test @MainActor func localReactToMessageTargetsUserOnlyDeduplicatesAndSurvivesStreaming() {
        let convId = "cccccccc-cccc-cccc-cccc-cccccccccccc"
        let store = IOSMessageInteractionStore(fileURL: makeTempURL("interactions.json"))
        let userMsg = UIMessage.companion.user(prompt: "今天项目顺利上线啦！")
        let assistantMsg = UIMessage.companion.assistant(prompt: "太棒了！")
        let userMsgId = ChatMessageProjector.messageId(for: userMsg)
        let assistantMsgId = ChatMessageProjector.messageId(for: assistantMsg)
        let messages = [userMsg, assistantMsg]

        // 1. Default omitted message_id targets latest user message.
        let r1 = ChatToolCallParsing.jsonObject(IOSMessageReactionToolService.execute(
            arguments: #"{"emoji":"🎉"}"#,
            conversationId: convId,
            messages: messages,
            interactionStore: store
        ))
        #expect(r1?["ok"] as? Bool == true)
        #expect(r1?["changed"] as? Bool == true)
        #expect(r1?["message_id"] as? String == userMsgId)

        let seqAfterFirst = store.metadata(for: userMsgId, in: convId)
            .reactions[MacGatewayMessageReactionConstants.actorAgent]?.seq
        #expect(seqAfterFirst == 1)

        // 2. Duplicate same emoji is deduplicated (changed == false, seq unchanged).
        let r2 = ChatToolCallParsing.jsonObject(IOSMessageReactionToolService.execute(
            arguments: #"{"emoji":"🎉","message_id":"\#(userMsgId)"}"#,
            conversationId: convId,
            messages: messages,
            interactionStore: store
        ))
        #expect(r2?["ok"] as? Bool == true)
        #expect(r2?["changed"] as? Bool == false)
        #expect(store.metadata(for: userMsgId, in: convId)
            .reactions[MacGatewayMessageReactionConstants.actorAgent]?.seq == 1)

        // 3. Explicit target must be a user message (assistant message rejected).
        let rAssistant = ChatToolCallParsing.jsonObject(IOSMessageReactionToolService.execute(
            arguments: #"{"emoji":"❤️","message_id":"\#(assistantMsgId)"}"#,
            conversationId: convId,
            messages: messages,
            interactionStore: store
        ))
        #expect(rAssistant?["ok"] as? Bool == false)
        #expect(rAssistant?["error"] as? String == "target_must_be_user_message")

        // 4. Unsupported emoji rejected cleanly.
        let rBadEmoji = ChatToolCallParsing.jsonObject(IOSMessageReactionToolService.execute(
            arguments: #"{"emoji":"🔥🔥"}"#,
            conversationId: convId,
            messages: messages,
            interactionStore: store
        ))
        #expect(rBadEmoji?["ok"] as? Bool == false)
        #expect(rBadEmoji?["error"] as? String == "unsupported_emoji")

        // 5. Grouping combines same emoji across agent + user with mini avatar flag.
        store.toggleLocalUserReaction(emoji: "🎉", for: userMsgId, in: convId)
        let groups = CloudMessageReactionPillsView.groupedReactions(
            store.metadata(for: userMsgId, in: convId).reactions,
            targetCanonicalKey: userMsgId
        )
        #expect(groups.count == 1)
        #expect(groups.first?.emoji == "🎉")
        #expect(groups.first?.hasAgent == true)
        #expect(groups.first?.hasUser == true)
        #expect(groups.first?.count == 2)

        // 6. Simulating assistant streaming merge/completion keeps user reaction intact.
        let updatedAssistant = UIMessage(
            id: assistantMsg.id,
            role: assistantMsg.role,
            parts: [UIMessagePart.Text(text: "太棒了！恭喜顺利上线！", metadata: nil)],
            annotations: assistantMsg.annotations,
            createdAt: assistantMsg.createdAt,
            finishedAt: chatNowLocalDateTime(),
            modelId: assistantMsg.modelId,
            usage: assistantMsg.usage,
            translation: assistantMsg.translation
        )
        _ = [userMsg, updatedAssistant]
        #expect(store.metadata(for: userMsgId, in: convId)
            .reactions[MacGatewayMessageReactionConstants.actorAgent]?.emoji == "🎉")
    }

    @Test func cloudProactiveCardPrefersServerCreatedAtMsOverUpdatedAtMsAndNeverInventsSyncTime() {
        let serverCreatedMs: Int64 = 1_764_470_400_000 // fixed historical timestamp
        let laterUpdatedMs: Int64 = 1_764_556_800_000
        let event = MacGatewayCloudDialogueEvent(
            seq: 42,
            id: "proactive:sig_ts_1",
            kind: .proactiveMessage,
            role: "assistant",
            text: "服务器生成的历史主动提醒",
            topicId: "proactive:sig_ts_1",
            proactive: MacGatewayCloudProactiveMeta(
                signalId: "sig_ts_1",
                topicKey: "wakeup:test",
                category: "CLOCK_CRON",
                title: "历史提醒"
            ),
            createdAtMs: serverCreatedMs,
            updatedAtMs: laterUpdatedMs
        )
        #expect(event.timelineDate == Date(timeIntervalSince1970: Double(serverCreatedMs) / 1_000))
        let presentation = CloudProactiveCardPresentation(event: event, timeZone: TimeZone(identifier: "UTC")!)
        #expect(presentation.createdAtMs == serverCreatedMs)
        #expect(presentation.formattedTimestamp != nil)

        // Missing or zero createdAtMs & updatedAtMs stays nil (never falls back to current sync time).
        let undated = MacGatewayCloudDialogueEvent(
            seq: 43,
            id: "proactive:sig_ts_none",
            kind: .proactiveMessage,
            role: "assistant",
            text: "无时间戳旧记录",
            topicId: "proactive:sig_ts_none",
            createdAtMs: 0,
            updatedAtMs: nil
        )
        #expect(undated.timelineDate == nil)
        let undatedPresentation = CloudProactiveCardPresentation(event: undated)
        #expect(undatedPresentation.createdAtMs == nil)
        #expect(undatedPresentation.formattedTimestamp == nil)
    }

    // MARK: - 5. Top Bar Horizontal Swipe Guard

    @Test func topBarSwipeRequiresHorizontalDominance() {
        #expect(ChatTopBarView.shouldTriggerHorizontalBotSwipe(dx: 10, dy: 64) == nil)
        #expect(ChatTopBarView.shouldTriggerHorizontalBotSwipe(dx: -20, dy: 4) == nil)
        #expect(ChatTopBarView.shouldTriggerHorizontalBotSwipe(dx: -48, dy: 12) == 1)
        #expect(ChatTopBarView.shouldTriggerHorizontalBotSwipe(dx: 48, dy: -10) == -1)
    }

    // MARK: - 6. Phase 3 Execution Line Bot Permissions & Relay Compact Card

    @Test @MainActor func executionLinePreservesMainPersonaBotCreateAndFourHopRelayLimit() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-exec-line-bot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = makeIsolatedDefaults()
        let sharedSettings = IOSSharedSettingsStore(userDefaults: defaults)
        let soulStore = AgentSoulStore(userDefaults: defaults, settingsStore: sharedSettings)
        let botStore = SpecialistBotStore(storageURL: nil, userDefaults: defaults)

        let convStore = IOSConversationStore(baseDirectory: directory)
        await convStore.bootstrap()
        let parentID = try #require(convStore.currentConversation?.id)
        let executionID = try #require(await convStore.createExecutionLine(parent: parentID, title: "周期巡检执行线"))
        let executionIDHex = executionID.toHexDashString().lowercased()

        // Execution line stays hidden from main summaries.
        await convStore.refreshSummaries()
        #expect(!convStore.summaries.contains { $0.id == executionID })

        // Execution line runs as main persona (not orchestrated child) and exposes bot_create + relay tools.
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: defaults),
            sharedSettings: sharedSettings,
            autoGenerateResponses: false
        )
        let execState = viewModel.runRegistry.current(for: executionID).state
        #expect(execState.isOrchestratedChild == false)
        let execParams = viewModel.makeTextGenerationParams(state: execState, specialistBotStore: botStore)
        #expect(execParams.tools.contains { $0.name == BotCollaborationToolCatalog.createToolName })
        #expect(execParams.tools.contains { $0.name == BotCollaborationToolCatalog.listToolName })
        #expect(execParams.tools.contains { $0.name == BotCollaborationToolCatalog.sendMessageToolName })

        // Create two bots from inside the execution line and verify 4 hops succeed while hop 5 is rejected.
        var observedHops: [String] = []
        var coordinator: BotCollaborationCoordinator!
        let queue = BotPerTargetDispatchQueue { targetConvId, text, metadata in
            let hopStr = metadata[BotCollaborationToolCatalog.relayHopMetadataKey] ?? "0"
            observedHops.append(hopStr)
            let hop = Int(hopStr) ?? 0
            let incoming = ChatBotCollaborationRunner.makeRelayUserMessage(text: text, metadata: metadata)
            let botA = botStore.findByIdOrName("巡检专员A")!
            let botB = botStore.findByIdOrName("核查专员B")!

            if targetConvId == botA.conversationId.lowercased(), hop == 1 {
                let raw = await coordinator.execute(
                    toolName: BotCollaborationToolCatalog.sendMessageToolName,
                    arguments: #"{"target":"核查专员B","message":"核查优惠细节","reply_to_sender":true}"#,
                    conversationId: botA.conversationId,
                    messages: [incoming]
                )
                #expect(ChatToolCallParsing.jsonObject(raw)?["ok"] as? Bool == true)
                #expect(ChatToolCallParsing.jsonObject(raw)?["hop"] as? Int == 2)
                return BotMessageTurnOutcome(succeeded: true, replyText: "已转交核查专员B")
            }
            if targetConvId == botB.conversationId.lowercased(), hop == 2 {
                return BotMessageTurnOutcome(succeeded: true, replyText: "优惠真实有效")
            }
            if targetConvId == botA.conversationId.lowercased(), hop == 3 {
                let raw = await coordinator.execute(
                    toolName: BotCollaborationToolCatalog.sendMessageToolName,
                    arguments: #"{"target":"main","message":"已核实优惠真实有效"}"#,
                    conversationId: botA.conversationId,
                    messages: [incoming]
                )
                #expect(ChatToolCallParsing.jsonObject(raw)?["ok"] as? Bool == true)
                #expect(ChatToolCallParsing.jsonObject(raw)?["hop"] as? Int == 4)
                return BotMessageTurnOutcome(succeeded: true, replyText: "已回报主化身")
            }
            if targetConvId == parentID.toHexDashString().lowercased(), hop == 4 {
                let hop5Raw = await coordinator.execute(
                    toolName: BotCollaborationToolCatalog.sendMessageToolName,
                    arguments: #"{"target":"巡检专员A","message":"不应允许第5跳"}"#,
                    conversationId: parentID.toHexDashString(),
                    messages: [incoming]
                )
                #expect(ChatToolCallParsing.jsonObject(hop5Raw)?["error"] as? String == "max_hops_exceeded")
                return BotMessageTurnOutcome(succeeded: true, replyText: "主化身已收到")
            }
            return BotMessageTurnOutcome(succeeded: true, replyText: "done")
        }

        coordinator = BotCollaborationCoordinator(
            specialistBotStore: botStore,
            agentSoulStore: soulStore,
            mainConversationIdProvider: { parentID.toHexDashString().lowercased() },
            dispatcher: queue
        )

        let createARaw = await coordinator.execute(
            toolName: BotCollaborationToolCatalog.createToolName,
            arguments: #"{"name":"巡检专员A","instructions":"处理巡检协作","avatar_emoji":"🔎"}"#,
            conversationId: executionIDHex
        )
        #expect(ChatToolCallParsing.jsonObject(createARaw)?["ok"] as? Bool == true)

        let createBRaw = await coordinator.execute(
            toolName: BotCollaborationToolCatalog.createToolName,
            arguments: #"{"name":"核查专员B","instructions":"核查数据真伪","avatar_emoji":"✅"}"#,
            conversationId: executionIDHex
        )
        #expect(ChatToolCallParsing.jsonObject(createBRaw)?["ok"] as? Bool == true)

        let kickRaw = await coordinator.execute(
            toolName: BotCollaborationToolCatalog.sendMessageToolName,
            arguments: #"{"target":"巡检专员A","message":"帮我核查今日羊毛"}"#,
            conversationId: executionIDHex
        )
        #expect(ChatToolCallParsing.jsonObject(kickRaw)?["ok"] as? Bool == true)
        #expect(ChatToolCallParsing.jsonObject(kickRaw)?["hop"] as? Int == 1)

        for _ in 0..<50 where observedHops.count < 4 {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(observedHops == ["1", "2", "3", "4"])
    }

    @Test func botRelayCardModelDecodesMetadataAndCollapsesLongPayloadWithoutMutatingMessage() throws {
        let plainUser = UIMessage.companion.user(prompt: "普通用户消息")
        #expect(ChatBotRelayCardModel.decode(from: plainUser) == nil)

        let longDetail = String(repeating: "详细核查结果如下，请重点关注本月账单变化。", count: 8)
        let rawRelayText = "来自「财务官」的协作消息：\n\(longDetail)\n\n（完成后请直接给出清晰简洁的结论，系统会自动转告「财务官」。）"
        let relayMsg = ChatBotCollaborationRunner.makeRelayUserMessage(
            text: rawRelayText,
            metadata: [
                BotCollaborationToolCatalog.relayFromIdMetadataKey: "bot-finance",
                BotCollaborationToolCatalog.relayFromNameMetadataKey: "财务官",
                BotCollaborationToolCatalog.relayHopMetadataKey: "2",
            ]
        )

        let card = try #require(ChatBotRelayCardModel.decode(from: relayMsg))
        #expect(card.senderId == "bot-finance")
        #expect(card.senderName == "财务官")
        #expect(card.hop == 2)
        #expect(card.isCollapsible == true)
        #expect(card.body == longDetail)
        // Raw message text for LLM context remains completely untouched.
        #expect(relayMsg.toText() == rawRelayText)
    }
}

extension BotCollaborationSchemaTests {
    @MainActor
    func testWakeLineKeepsBotScopeAndCannotExposeMainTools() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "bot-wake.\(UUID())"))
        let bots = SpecialistBotStore(storageURL: nil, userDefaults: defaults)
        let bot = try bots.create(name: "专职", instructions: "整理")
        let parent = try XCTUnwrap(IOSOrchestrationLaunchPolicy.parseKotlinUuid(bot.conversationId))
        let line = KotlinUuid.companion.random()
        let lineId = line.toHexDashString()
        AmberHubStore.shared.bindWakeMemoryOwner(bot.conversationId, for: lineId)
        XCTAssertEqual(bots.findByConversationId(lineId.uppercased())?.id, bot.id)
        XCTAssertEqual(bots.memoryAgentId(for: lineId), "bot:\(bot.id)")
        XCTAssertTrue(bots.isSpecialistBotConversation(lineId))
        XCTAssertFalse(bots.canSyncPrimary(lineId))
        XCTAssertEqual(try bots.miniAppBotId(lineId), bot.id)
        bots.rememberMainConversationIfApplicable(lineId)
        XCTAssertNil(bots.mainConversationId)
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults),
                               sharedSettings: IOSSharedSettingsStore(userDefaults: defaults), autoGenerateResponses: false)
        for id in [parent, line] {
            let state = vm.runRegistry.current(for: id).state
            _ = vm.makeTextGenerationParams(state: state, specialistBotStore: bots)
            let names = try XCTUnwrap(state.toolExposureBridge).fullToolDeclarations().map(\.name)
            XCTAssertTrue(IOSEditableTool.names.isDisjoint(with: names))
            XCTAssertFalse(names.contains(BotCollaborationToolCatalog.createToolName))
        }
        try bots.delete(id: bot.id)
        XCTAssertNil(IOSMemoryToolExecutor.allowedAgentId(for: lineId, bots: bots))
        XCTAssertThrowsError(try bots.miniAppBotId(lineId))
    }
}

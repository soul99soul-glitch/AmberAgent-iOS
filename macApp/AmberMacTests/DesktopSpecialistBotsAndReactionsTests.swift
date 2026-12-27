import CryptoKit
import Foundation
import XCTest
@testable import AmberMac

@MainActor
final class DesktopSpecialistBotsAndReactionsTests: XCTestCase {
    private func makeTempDirectory(_ name: String = UUID().uuidString) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-mac-bot-tests-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeWorkspace(
        dir: URL,
        initialConversations: [DesktopConversation]? = nil,
        provider: (any DesktopTextProvider)? = nil,
        voiceCall: DesktopVoiceCallSession? = nil,
        loadFromStorage: Bool = false,
        storageOverride: (any DesktopConversationStorage)? = nil
    ) throws -> DesktopWorkspace {
        let suite = "amber.bot.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        var config = settings.selectedProvider!
        config.modelID = "test-model"
        try settings.saveProvider(config, apiKey: "test-key")

        let knowledge = DesktopKnowledgeStore(directory: dir.appendingPathComponent("knowledge", isDirectory: true))
        let soul = DesktopAgentSoulStore(knowledge: knowledge, directory: dir.appendingPathComponent("soul", isDirectory: true))
        let botStore = DesktopSpecialistBotStore(
            storageFile: dir.appendingPathComponent("specialist_bots/specialist_bots.json")
        )
        let initial = initialConversations ?? [DesktopConversation(title: "主对话")]
        let storage = storageOverride ?? DesktopMemoryConversationStorage(initial)
        return DesktopWorkspace(
            settings: settings,
            storage: storage,
            provider: provider ?? BotTestFakeProvider(),
            initialConversations: loadFromStorage ? nil : initial,
            knowledge: knowledge,
            agentSoul: soul,
            specialistBots: botStore,
            voiceCall: voiceCall
        )
    }

    // MARK: - 1. SpecialistBotStore: Atomic Persistence, Validation, Unread & Out-of-Order Guard

    func testCoreDataBotAndNoteLifecycle() async throws {
        let dir = try makeTempDirectory()
        let workspace = try makeWorkspace(dir: dir)
        let first = try workspace.createSpecialistBot(name: "一", rolePrompt: "测试", selectImmediately: false)
        let second = try workspace.createSpecialistBot(name: "二", rolePrompt: "测试", selectImmediately: false)
        func change(_ action: String, _ values: [String: String] = [:]) async throws {
            let result = try await workspace.manageCoreData(domain: "bot", action: action,
                arguments: ["id": second.id, "values": values])
            XCTAssertEqual(result["ok"] as? Bool, true)
        }
        try await change("rename", ["name": "新名字"])
        try await change("pin")
        let model = try XCTUnwrap(workspace.settings.selectedModelID)
        try await change("set_model", ["modelId": model.uuidString])
        XCTAssertEqual(try workspace.requestConfiguration(conversationID: second.conversationID).0.selectedModel?.id, model)
        XCTAssertEqual(workspace.specialistBots.list().first?.id, second.id)
        try await change("archive")
        XCTAssertEqual(workspace.specialistBots.list().map(\.id), [first.id])
        XCTAssertTrue(workspace.specialistBotConversationIDs.contains(second.conversationID))
        XCTAssertNil(workspace.specialistBots.find(idOrName: "新名字"))
        let disk = DesktopSpecialistBotStore(storageFile: dir.appendingPathComponent("specialist_bots/specialist_bots.json"))
        XCTAssertEqual(disk.find(id: second.id)?.modelID, model)
        XCTAssertTrue(disk.find(id: second.id)?.archived == true)
        try await change("unarchive")
        XCTAssertEqual(workspace.specialistBots.list().first?.conversationID, second.conversationID)
        let note = try workspace.agentNotes.add(title: "旧", body: "内容", authorName: "主助手")
        _ = try await workspace.manageCoreData(domain: "note", action: "update",
            arguments: ["id": note.id, "values": ["title": "改后"]])
        _ = try await workspace.manageCoreData(domain: "note", action: "archive", arguments: ["id": note.id])
        XCTAssertTrue(workspace.agentNotes.listActive().isEmpty)
        _ = try await workspace.manageCoreData(domain: "note", action: "unarchive", arguments: ["id": note.id])
        XCTAssertEqual(workspace.agentNotes.listActive().first?.title, "改后")
        XCTAssertEqual(workspace.agentNotes.unreadCount(), 0)
        let retained = try workspace.agentNotes.add(title: "留下", body: "未选中", authorName: "主助手")
        for ids in [[], [note.id, note.id], [note.id, "missing"], (0...50).map { String($0) }] {
            let bad = try await workspace.manageCoreData(domain: "note", action: "clear", arguments: ["ids": ids])
            XCTAssertEqual(bad["ok"] as? Bool, false)
            XCTAssertEqual(workspace.agentNotes.listActive().count, 2)
        }
        let selected = try await workspace.manageCoreData(domain: "note", action: "clear", arguments: ["ids": [note.id]])
        XCTAssertEqual(selected["localCount"] as? Int, 1)
        XCTAssertEqual(workspace.agentNotes.listActive().map(\.id), [retained.id])
        let todo = try workspace.personalTodos.add(title: "复核")
        let command = #"{"domain":"todo","action":"archive","id":"\#(todo.id)"}"#
        let owner = try XCTUnwrap(workspace.resolvedMainConversationID)
        let output = try await workspace.runControlTool("data_manage", input: command, owner: owner)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        XCTAssertEqual(decoded["ok"] as? Bool, true)
        XCTAssertTrue(workspace.personalTodos.list().isEmpty)
        _ = try await workspace.manageCoreData(domain: "todo", action: "unarchive", arguments: ["id": todo.id])
        XCTAssertEqual(workspace.personalTodos.list().first?.id, todo.id)
        await workspace.persistence?.value
    }

    func testSpecialistBotStoreCRUDPersistenceAndValidation() throws {
        let dir = try makeTempDirectory()
        let file = dir.appendingPathComponent("specialist_bots/specialist_bots.json")
        var now: Int64 = 1_000
        let store = DesktopSpecialistBotStore(storageFile: file, clockMs: { now })

        let created = try store.create(
            name: "管钱助手",
            rolePrompt: "负责账单整理与消费分析",
            avatarEmoji: "💰",
            tagline: "精打细算"
        )
        XCTAssertEqual(created.name, "管钱助手")
        XCTAssertEqual(created.avatarEmoji, "💰")
        XCTAssertEqual(created.rolePrompt, "负责账单整理与消费分析")
        XCTAssertEqual(created.createdAtMs, 1_000)

        // Validation guards
        XCTAssertThrowsError(try store.create(name: "  ", rolePrompt: "x"))
        XCTAssertThrowsError(try store.create(name: "main", rolePrompt: "x"))
        XCTAssertThrowsError(try store.create(name: "主化身", rolePrompt: "x"))
        XCTAssertThrowsError(try store.create(name: "管钱助手", rolePrompt: "duplicate"))
        XCTAssertThrowsError(try store.create(name: "日程助手", rolePrompt: "   "))

        // Reload from disk verifies atomic persistence
        let reloaded = DesktopSpecialistBotStore(storageFile: file, clockMs: { now })
        XCTAssertEqual(reloaded.bots.count, 1)
        XCTAssertEqual(reloaded.find(idOrName: "管钱助手")?.id, created.id)

        // Update
        now = 2_000
        let updated = try reloaded.update(id: created.id, name: "账单管家", rolePrompt: "只看月度账单与返现")
        XCTAssertEqual(updated?.name, "账单管家")
        XCTAssertEqual(updated?.updatedAtMs, 2_000)

        // Delete
        let deleted = try reloaded.delete(id: created.id)
        XCTAssertEqual(deleted?.id, created.id)
        XCTAssertTrue(reloaded.bots.isEmpty)
        XCTAssertTrue(DesktopSpecialistBotStore(storageFile: file).bots.isEmpty)
    }

    func testSpecialistBotStoreAtomicFailureDoesNotPublishState() throws {
        let dir = try makeTempDirectory()
        // Create a non-empty directory at the exact target file path so atomic replace/move fails on disk.
        let blockingDir = dir.appendingPathComponent("blocked-target", isDirectory: true)
        try FileManager.default.createDirectory(at: blockingDir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: blockingDir.appendingPathComponent("nested.txt"))

        let store = DesktopSpecialistBotStore(storageFile: blockingDir)
        XCTAssertThrowsError(try store.create(name: "测试Bot", rolePrompt: "职责"))
        XCTAssertTrue(store.bots.isEmpty, "Failed atomic persistence must never publish in-memory state")
    }

    func testUnreadableBotIndexIsPreservedWhenCreatingABot() throws {
        let file = try makeTempDirectory().appendingPathComponent("specialist_bots.json")
        let original = Data("truncated bot index".utf8)
        try original.write(to: file)
        let store = DesktopSpecialistBotStore(storageFile: file)

        XCTAssertThrowsError(try store.create(name: "新助手", rolePrompt: "记录事项"))
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertTrue(store.bots.isEmpty)
    }

    func testSpecialistBotStoreUnreadIdempotencyAndOutOfOrderGuard() throws {
        let dir = try makeTempDirectory()
        let file = dir.appendingPathComponent("bots.json")
        let store = DesktopSpecialistBotStore(storageFile: file, clockMs: { 5_000 })
        let bot = try store.create(name: "英语陪练", rolePrompt: "英文口语纠错")

        // Incoming reply while NOT viewing increments unread
        let first = store.recordIncomingReply(
            conversationID: bot.conversationID,
            preview: "最新回复内容",
            timestampMs: 2_000,
            messageID: "msg-1"
        )
        XCTAssertEqual(first?.unreadCount, 1)
        XCTAssertEqual(first?.lastMessagePreview, "最新回复内容")
        XCTAssertEqual(first?.lastMessageAtMs, 2_000)

        // Same messageID is idempotent (no double count)
        let dup = store.recordIncomingReply(
            conversationID: bot.conversationID,
            preview: "最新回复内容",
            timestampMs: 2_000,
            messageID: "msg-1"
        )
        XCTAssertEqual(dup?.unreadCount, 1)

        // Out-of-order older timestamp must NOT overwrite newer preview or regress timestamp
        let stale = store.recordIncomingReply(
            conversationID: bot.conversationID,
            preview: "更早的旧消息",
            timestampMs: 1_500,
            messageID: "msg-old"
        )
        XCTAssertEqual(stale?.unreadCount, 2)
        XCTAssertEqual(stale?.lastMessagePreview, "最新回复内容")
        XCTAssertEqual(stale?.lastMessageAtMs, 2_000)

        // Viewing clears unread and prevents new unread increment while active
        store.setActiveViewedConversation(bot.conversationID)
        XCTAssertEqual(store.find(id: bot.id)?.unreadCount, 0)
        let whileViewing = store.recordIncomingReply(
            conversationID: bot.conversationID,
            preview: "查看中到达的回复",
            timestampMs: 3_000,
            messageID: "msg-2"
        )
        XCTAssertEqual(whileViewing?.unreadCount, 0)
        XCTAssertEqual(whileViewing?.lastMessagePreview, "查看中到达的回复")
    }

    // MARK: - 2. Persona/Memory Isolation, Host Preservation, and Deletion Fallback

    func testSpecialistBotPersonaIsolationSharedMemoryAndHostPreservation() throws {
        let dir = try makeTempDirectory()
        let mainConv = DesktopConversation(title: "主对话")
        let workspace = try makeWorkspace(dir: dir, initialConversations: [mainConv])

        // Customize main persona and save a global core memory
        _ = try workspace.agentSoul.update(
            displayName: "赵匡胤",
            soulMarkdown: "朕乃宋太祖，说话自带帝王气概。",
            source: "test"
        )
        _ = try workspace.knowledge.saveMemory(
            DesktopMemoryRecord(content: "用户常住上海，偏好简洁回答。", scope: .core, kind: .user)
        )

        // Main session has preferredMainHost = .cloud
        workspace.setPreferredMainHost(.cloud)
        XCTAssertEqual(workspace.activeHostRoute, .cloud)
        XCTAssertTrue(workspace.cloudDialoguePresented)

        // Create and switch into Specialist Bot
        let bot = try workspace.createSpecialistBot(
            name: "薅羊毛助手",
            rolePrompt: "只分析银行卡返现与优惠活动，结论直接给数字。",
            avatarEmoji: "🐑",
            selectImmediately: true
        )
        XCTAssertEqual(workspace.selectedID, bot.conversationID)
        XCTAssertEqual(workspace.activeHostRoute, .local, "Specialist bot must never inherit cloud host")
        XCTAssertFalse(workspace.cloudDialoguePresented)
        XCTAssertFalse(workspace.sidebarResults.contains(where: { $0.conversationID == bot.conversationID }),
                       "Specialist bot conversation must not duplicate in regular conversation list")

        // Core and dynamic recall are scoped to the active agent.
        var own = DesktopMemoryRecord(content: "校对优惠的专属提示", scope: .core, kind: .user)
        own.assistantId = "bot:" + bot.id
        try workspace.knowledge.saveMemory(own)
        let config = try XCTUnwrap(workspace.settings.selectedProvider)
        let botMessages = try workspace.requestMessages(
            [DesktopMessage(role: .user, text: "帮我看看上海餐饮优惠")],
            conversationID: bot.conversationID,
            configuration: config
        )
        let botSystem = try XCTUnwrap(botMessages.first(where: { $0.role == .system })?.text)
        XCTAssertTrue(botSystem.contains("只分析银行卡返现与优惠活动"))
        XCTAssertTrue(botSystem.contains("<host-core-discipline"))
        XCTAssertFalse(botSystem.contains("<agent-soul"), "Main persona <agent-soul> must be isolated from specialist bot")
        XCTAssertFalse(botSystem.contains("<operating-guide>"), "Main Layer 4A <operating-guide> must be isolated from specialist bot")
        XCTAssertFalse(botSystem.contains("朕乃宋太祖"))
        XCTAssertFalse(botMessages.contains(where: { $0.text.contains("用户常住上海，偏好简洁回答") }),
                       "Specialist Bot must not read the main persona's core memory")
        XCTAssertTrue(botMessages.contains(where: { $0.text.contains(own.content) }))
        let mainMessages = try workspace.requestMessages([DesktopMessage(role: .user, text: "上海餐饮")],
            conversationID: mainConv.id, configuration: config)
        XCTAssertTrue(mainMessages.contains(where: { $0.text.contains("用户常住上海，偏好简洁回答") }))
        XCTAssertFalse(mainMessages.contains(where: { $0.text.contains(own.content) }))

        // Switching back to main preserves preferredMainHost
        workspace.select(mainConv.id)
        XCTAssertEqual(workspace.selectedID, mainConv.id)
        XCTAssertEqual(workspace.activeHostRoute, .cloud, "Returning to main session must preserve original host selection")
        XCTAssertTrue(workspace.cloudDialoguePresented)

        // Deleting currently viewed bot safely falls back to main conversation
        workspace.selectSpecialistBot(bot.id)
        XCTAssertEqual(workspace.selectedID, bot.conversationID)
        try workspace.deleteSpecialistBot(id: bot.id)
        XCTAssertEqual(workspace.selectedID, mainConv.id)
        XCTAssertNil(workspace.activeSpecialistBot)
        XCTAssertEqual(workspace.activeHostRoute, .cloud)
        XCTAssertTrue(workspace.cloudDialoguePresented)
    }

    func testDeletingSelectedBotAfterLastMainConversationCreatesNewMain() throws {
        let main = DesktopConversation(title: "主对话")
        let workspace = try makeWorkspace(dir: makeTempDirectory(), initialConversations: [main])
        let other = try workspace.createSpecialistBot(name: "另一位助手", rolePrompt: "记录事项", selectImmediately: false)
        let selected = try workspace.createSpecialistBot(name: "当前助手", rolePrompt: "整理事项")
        workspace.delete(main.id)

        try workspace.deleteSpecialistBot(id: selected.id)

        let fallback = try XCTUnwrap(workspace.selectedConversation)
        XCTAssertNotEqual(fallback.id, main.id)
        XCTAssertNotEqual(fallback.id, other.conversationID)
        XCTAssertNotEqual(fallback.id, selected.conversationID)
        XCTAssertNil(workspace.activeSpecialistBot)
    }

    private func pngAvatar() throws -> DesktopAvatarImport {
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
        return try DesktopAvatarImport(data: XCTUnwrap(Data(base64Encoded: png)))
    }

    func testBotAvatarToolCreateReplaceClearAndScope() async throws {
        let main = DesktopConversation(title: "主对话")
        let workspace = try makeWorkspace(dir: makeTempDirectory(), initialConversations: [main])
        XCTAssertTrue(DesktopToolRegistry.declarations.contains { $0.name == "bot_set_avatar" })
        XCTAssertTrue(DesktopSubagentToolPolicy.deniedToolNames.contains("bot_set_avatar"))
        let image = try pngAvatar()
        _ = try await workspace.files.write(conversationID: main.id, path: "avatar.png", data: image.data)
        let created = try parseJSON(await workspace.botCollaboration.executeTool(
            name: "bot_create", arguments: ["name": "整理", "instructions": "整理资料", "avatar_path": "avatar.png"],
            senderConversationID: main.id))
        XCTAssertEqual(created["ok"] as? Bool, true)
        let bot = try XCTUnwrap(workspace.specialistBots.find(idOrName: "整理"))
        let original = try XCTUnwrap(bot.avatarAsset)
        XCTAssertEqual(try Data(contentsOf: original.url), image.data)

        let blocked = try parseJSON(await workspace.botCollaboration.executeTool(
            name: "bot_set_avatar", arguments: ["target": bot.id, "avatar_path": ""], senderConversationID: bot.conversationID))
        XCTAssertEqual(blocked["error"] as? String, "main_session_only")
        let failed = try parseJSON(await workspace.botCollaboration.executeTool(
            name: "bot_set_avatar", arguments: ["target": bot.id, "avatar_path": "../outside"], senderConversationID: main.id))
        XCTAssertEqual(failed["ok"] as? Bool, false)
        XCTAssertEqual(workspace.specialistBots.find(id: bot.id)?.avatarAsset, original)
        let changed = try parseJSON(await workspace.botCollaboration.executeTool(
            name: "bot_set_avatar", arguments: ["target": bot.name, "avatar_path": "avatar.png"], senderConversationID: main.id))
        XCTAssertEqual(changed["has_custom_avatar"] as? Bool, true)
        let replacement = try XCTUnwrap(workspace.specialistBots.find(id: bot.id)?.avatarAsset)
        XCTAssertNotEqual(original, replacement)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.url.path))
        let cleared = try parseJSON(await workspace.botCollaboration.executeTool(
            name: "bot_set_avatar", arguments: ["target": bot.id, "avatar_path": ""], senderConversationID: main.id))
        XCTAssertEqual(cleared["has_custom_avatar"] as? Bool, false)
        XCTAssertNil(workspace.specialistBots.find(id: bot.id)?.avatarAsset)
        XCTAssertFalse(FileManager.default.fileExists(atPath: replacement.url.path))
        let source = try await workspace.files.read(conversationID: main.id, path: "avatar.png")
        XCTAssertEqual(source, image.data)
        try await workspace.files.removeConversation(main.id)
    }

    func testConversationDeleteFailureKeepsBotIdentity() async throws {
        let workspace = try makeWorkspace(dir: makeTempDirectory(), storageOverride: BotTestFailingDeleteStorage())
        let bot = try workspace.createSpecialistBot(name: "长期助手", rolePrompt: "负责整理", avatar: .replace(pngAvatar()))
        try workspace.deleteSpecialistBot(id: bot.id)
        _ = await workspace.flush()
        let file = try XCTUnwrap(bot.avatarAsset?.url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        XCTAssertEqual(workspace.specialistBots.find(id: bot.id), bot)
        XCTAssertFalse(workspace.sidebarResults.contains { $0.conversationID == bot.conversationID })
        XCTAssertTrue(workspace.conversations.contains { $0.id == bot.conversationID })
    }

    func testCleanupFailureAfterConversationDeletionDoesNotRestoreDeletedBot() async throws {
        let storage = BotTestFailingDeleteStorage(error: DesktopConversationDeletionError.interactionCleanupFailed)
        let workspace = try makeWorkspace(dir: makeTempDirectory(), storageOverride: storage)
        let bot = try workspace.createSpecialistBot(name: "临时助手", rolePrompt: "负责整理", avatar: .replace(pngAvatar()))
        try workspace.deleteSpecialistBot(id: bot.id)
        _ = await workspace.flush()
        let file = try XCTUnwrap(bot.avatarAsset?.url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        XCTAssertNil(workspace.specialistBots.find(id: bot.id))
        XCTAssertFalse(workspace.summaries.contains { $0.id == bot.conversationID })
        XCTAssertNotNil(workspace.errorMessage)
    }

    // MARK: - 3. Bot Collaboration Tools: Permissions, Self-Send Guard, max_hops = 2, Queueing, Subagent Exclusion

    func testBotCollaborationPermissionsLoopGuardAndSubagentExclusion() async throws {
        let dir = try makeTempDirectory()
        let mainConv = DesktopConversation(title: "主对话")
        let workspace = try makeWorkspace(dir: dir, initialConversations: [mainConv])
        let fakeDispatcher = BotTestFakeDispatcher()
        let coordinator = DesktopBotCollaborationCoordinator(
            specialistBotStore: workspace.specialistBots,
            agentSoul: workspace.agentSoul,
            mainConversationIDProvider: { mainConv.id },
            ensureConversationForBot: { _ = workspace.ensureSpecialistBotConversation($0) },
            dispatcher: fakeDispatcher
        )

        // Subagent is strictly excluded from bot tools
        let subagentRaw = await coordinator.executeTool(
            name: DesktopBotCollaborationConstants.botListToolName,
            arguments: [:],
            senderConversationID: mainConv.id,
            isSubagent: true
        )
        let subagentJSON = try parseJSON(subagentRaw)
        XCTAssertEqual(subagentJSON["ok"] as? Bool, false)
        XCTAssertEqual(subagentJSON["error"] as? String, "subagent_forbidden")
        XCTAssertTrue(DesktopSubagentToolPolicy.deniedToolNames.contains("bot_create"))
        XCTAssertTrue(DesktopSubagentToolPolicy.deniedToolNames.contains("bot_list"))
        XCTAssertTrue(DesktopSubagentToolPolicy.deniedToolNames.contains("bot_send_message"))
        XCTAssertTrue(DesktopSubagentToolPolicy.deniedToolNames.contains("react_to_message"))

        // bot_create succeeds from main session
        let createRaw = await coordinator.executeTool(
            name: "bot_create",
            arguments: [
                "name": "研究助手",
                "instructions": "专注整理技术调研",
                "avatar_emoji": "🔍",
                "initial_message": "先列出调研清单"
            ],
            senderConversationID: mainConv.id,
            currentHop: 0
        )
        let createJSON = try parseJSON(createRaw)
        XCTAssertEqual(createJSON["ok"] as? Bool, true)
        XCTAssertEqual(createJSON["initial_message_dispatched"] as? Bool, true)
        let researchBot = try XCTUnwrap(workspace.specialistBots.find(idOrName: "研究助手"))
        XCTAssertEqual(fakeDispatcher.dispatched.count, 1)
        XCTAssertEqual(fakeDispatcher.dispatched[0].relay.hop, 1)

        // bot_create rejected from specialist bot session
        let nestedCreateRaw = await coordinator.executeTool(
            name: "bot_create",
            arguments: ["name": "下级Bot", "instructions": "越权创建"],
            senderConversationID: researchBot.conversationID,
            currentHop: 0
        )
        let nestedJSON = try parseJSON(nestedCreateRaw)
        XCTAssertEqual(nestedJSON["ok"] as? Bool, false)
        XCTAssertEqual(nestedJSON["error"] as? String, "main_session_only")

        // Self-send blocked
        let selfSendRaw = await coordinator.executeTool(
            name: "bot_send_message",
            arguments: ["target": "研究助手", "message": "发给自己"],
            senderConversationID: researchBot.conversationID,
            currentHop: 0
        )
        let selfSendJSON = try parseJSON(selfSendRaw)
        XCTAssertEqual(selfSendJSON["ok"] as? Bool, false)
        XCTAssertEqual(selfSendJSON["error"] as? String, "self_send_forbidden")

        workspace.createConversation()
        let mainSelfSend = try parseJSON(await workspace.botCollaboration.executeTool(
            name: "bot_send_message", arguments: ["target": "main", "message": "发给主化身"],
            senderConversationID: mainConv.id
        ))
        XCTAssertEqual(mainSelfSend["error"] as? String, "self_send_forbidden")

        // max_hops = 2 loop prevention: hop = 2 cannot forward further (nextHop = 3 > 2)
        let maxHopRaw = await coordinator.executeTool(
            name: "bot_send_message",
            arguments: ["target": "main", "message": "超跳数汇报"],
            senderConversationID: researchBot.conversationID,
            currentHop: 2
        )
        let maxHopJSON = try parseJSON(maxHopRaw)
        XCTAssertEqual(maxHopJSON["ok"] as? Bool, false)
        XCTAssertEqual(maxHopJSON["error"] as? String, "max_hops_exceeded")

        // hop = 1 -> nextHop = 2 succeeds, and forces reply_to_sender = false so it can't bounce to hop 3
        let hop2Raw = await coordinator.executeTool(
            name: "bot_send_message",
            arguments: ["target": "main", "message": "第二跳汇报", "reply_to_sender": true],
            senderConversationID: researchBot.conversationID,
            currentHop: 1
        )
        let hop2JSON = try parseJSON(hop2Raw)
        XCTAssertEqual(hop2JSON["ok"] as? Bool, true)
        XCTAssertEqual(hop2JSON["hop"] as? Int, 2)
        XCTAssertEqual(hop2JSON["reply_to_sender"] as? Bool, false)

        _ = try workspace.specialistBots.update(id: researchBot.id, tagline: "https://example.org/?token=hidden123")
        // bot_list reports main + specialist bots
        let listRaw = await coordinator.executeTool(
            name: "bot_list",
            arguments: [:],
            senderConversationID: mainConv.id
        )
        XCTAssertFalse(listRaw.contains("hidden123"))
        let listJSON = try parseJSON(listRaw)
        XCTAssertEqual(listJSON["ok"] as? Bool, true)
        XCTAssertEqual(listJSON["total_specialist_bots"] as? Int, 1)
    }

    func testBotSendMessageQueuesPerTargetWhenTargetIsRunning() async throws {
        let dir = try makeTempDirectory()
        let mainConv = DesktopConversation(title: "主对话")
        let provider = BotTestControlledProvider()
        let workspace = try makeWorkspace(dir: dir, initialConversations: [mainConv], provider: provider)
        let bot = try workspace.createSpecialistBot(
            name: "排班助手",
            rolePrompt: "负责排班",
            selectImmediately: false
        )

        // First dispatch runs immediately
        let first = await workspace.dispatchBotRelayMessage(
            targetConversationID: bot.conversationID,
            text: "任务一",
            relay: DesktopBotRelayMetadata(hop: 1, fromID: "main", fromName: "Amber"),
            onCompleted: { _, _ in }
        )
        XCTAssertTrue(first.dispatched)
        XCTAssertEqual(first.status, "dispatched")
        XCTAssertEqual(provider.startedGenerations.count, 1)

        // Second dispatch to the SAME target while busy queues cleanly
        let second = await workspace.dispatchBotRelayMessage(
            targetConversationID: bot.conversationID,
            text: "任务二",
            relay: DesktopBotRelayMetadata(hop: 1, fromID: "main", fromName: "Amber"),
            onCompleted: { _, _ in }
        )
        XCTAssertTrue(second.dispatched)
        XCTAssertEqual(second.status, "queued")
        XCTAssertEqual(workspace.botDispatchQueues[bot.conversationID]?.count, 1)

        // Completing the first run automatically drains the queued second run
        let gen1 = provider.startedGenerations[0]
        gen1.yield(.snapshot(text: "任务一已完成", reasoning: ""))
        gen1.yield(.complete)
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(provider.startedGenerations.count, 2, "Queued bot message must drain once target finishes")
        XCTAssertTrue(workspace.botDispatchQueues[bot.conversationID]?.isEmpty ?? true)
        XCTAssertEqual(workspace.specialistBots.find(id: bot.id)?.unreadCount, 1)
    }

    func testUnopenedBotRelayAndAutomaticReplyResumeWhenOtherConversationFreesSlot() async throws {
        let dir = try makeTempDirectory()
        let store = DesktopSpecialistBotStore(storageFile: dir.appendingPathComponent("specialist_bots/specialist_bots.json"))
        let bot = try store.create(name: "持久助手", rolePrompt: "负责检索")
        let main = DesktopConversation(title: "主对话")
        let provider = BotTestControlledProvider()
        let workspace = try makeWorkspace(dir: dir, initialConversations: [main, DesktopConversation(id: bot.conversationID)],
            provider: provider, loadFromStorage: true)
        await workspace.waitUntilLoaded()
        XCTAssertFalse(workspace.conversations.contains { $0.id == bot.conversationID })
        workspace.maxConcurrentTasks = 1
        workspace.maxTotalConcurrentTasks = 1
        let request = try workspace.requestConfiguration()
        workspace.startGeneration(conversationID: main.id, configuration: request.0, apiKey: request.1)

        let result = try parseJSON(await workspace.botCollaboration.executeTool(
            name: "bot_send_message", arguments: ["target": bot.id, "message": "查资料", "reply_to_sender": true],
            senderConversationID: main.id
        ))
        XCTAssertEqual(result["status"] as? String, "queued")
        XCTAssertEqual(result["reply_to_sender"] as? Bool, true)
        workspace.apply([.complete], for: main.id)
        XCTAssertEqual(provider.contexts.last?.conversationID, bot.conversationID)
        XCTAssertEqual(provider.contexts.last?.relayHop, 1)
        let reaction = workspace.applyLocalAgentReaction(conversationID: bot.conversationID, emoji: "❤️")
        XCTAssertEqual(reaction.error, "user_message_only")

        workspace.apply([.snapshot(text: "资料已找到", reasoning: ""), .complete], for: bot.conversationID)
        let deadline = Date().addingTimeInterval(2)
        while provider.contexts.count < 3, Date() < deadline { await Task.yield() }
        XCTAssertEqual(provider.contexts.count, 3)
        XCTAssertEqual(provider.contexts.last?.conversationID, main.id)
        XCTAssertEqual(provider.contexts.last?.relayHop, 2)
        XCTAssertEqual(workspace.specialistBots.find(id: bot.id)?.unreadCount, 1)
    }

    func testSpecialistVoiceToolControlsOnlyItsOwnCall() async throws {
        let provider = BotTestControlledProvider()
        let main = DesktopConversation(title: "主对话")
        let session = DesktopVoiceCallSession(
            permissionChecker: DesktopVoiceAndRealtimeTests.StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: DesktopVoiceAndRealtimeTests.StubAudioPipeline(),
            asrFactory: { _ in DesktopVoiceAndRealtimeTests.StubASRService() },
            transportFactory: { DesktopVoiceAndRealtimeTests.StubCascadedTransport() }
        )
        let workspace = try makeWorkspace(dir: makeTempDirectory(), initialConversations: [main],
                                          provider: provider, voiceCall: session)
        let bot = try workspace.createSpecialistBot(name: "健康助手", rolePrompt: "负责健康")
        let started = await workspace.startAgentVoiceCall(conversationID: bot.conversationID, acceptedInvitation: true)
        defer { session.endCall() }
        XCTAssertEqual(VoiceCallTool.resultStatus(started), "started")
        XCTAssertNotNil(workspace.sendVoiceCallMessage("请挂断", in: bot.conversationID, voiceCallID: "call"))
        let owner = try XCTUnwrap(provider.contexts.last?.executeVoiceCall)
        let other = workspace.voiceCallExecutor(for: main.id)
        let status = #"{"action":"status"}"#
        let start = #"{"action":"start"}"#
        let end = #"{"action":"end","immediate":true}"#
        let owned = try parseJSON(await owner(status))
        XCTAssertEqual(owned["conversation_id"] as? String, bot.conversationID.uuidString.lowercased())
        let hidden = try parseJSON(await other(status))
        XCTAssertEqual(hidden["in_call"] as? Bool, false)
        XCTAssertTrue(hidden["conversation_id"] is NSNull)
        for action in [start, end] {
            let result = await other(action)
            XCTAssertEqual(VoiceCallTool.resultStatus(result), "busy_in_other_conversation")
        }
        let duplicate = await owner(start)
        XCTAssertEqual(VoiceCallTool.resultStatus(duplicate), "already_active")
        let ended = await owner(end)
        XCTAssertEqual(VoiceCallTool.resultStatus(ended), "ended")
        XCTAssertFalse(session.isActive)
        workspace.apply([.complete], for: bot.conversationID)
    }

    func testHiddenBotChatGetsUnreadAndClearsItOnReturn() throws {
        let provider = BotTestControlledProvider()
        let workspace = try makeWorkspace(dir: makeTempDirectory(), provider: provider)
        let bot = try workspace.createSpecialistBot(name: "侧栏助手", rolePrompt: "负责事项")
        let request = try workspace.requestConfiguration()
        workspace.startGeneration(conversationID: bot.conversationID, configuration: request.0, apiKey: request.1)
        workspace.activeSurface = .taskBoard
        workspace.apply([.snapshot(text: "已处理", reasoning: ""), .complete], for: bot.conversationID)

        XCTAssertEqual(workspace.specialistBots.find(id: bot.id)?.unreadCount, 1)
        workspace.selectSpecialistBot(bot.id)
        XCTAssertEqual(workspace.specialistBots.find(id: bot.id)?.unreadCount, 0)
    }

    func testToolOnlyCompletionDoesNotBecomeABotReply() async throws {
        let provider = BotTestControlledProvider()
        let workspace = try makeWorkspace(dir: makeTempDirectory(), provider: provider)
        let bot = try workspace.createSpecialistBot(name: "后台助手", rolePrompt: "负责事项", selectImmediately: false)
        var completed = false
        let result = await workspace.dispatchBotRelayMessage(targetConversationID: bot.conversationID, text: "查资料",
            relay: DesktopBotRelayMetadata(hop: 1, fromID: "main", fromName: "Amber"), onCompleted: { text, id in
                XCTAssertNil(text)
                XCTAssertNil(id)
                completed = true
            })
        XCTAssertTrue(result.dispatched)
        workspace.apply([.transcript([DesktopMessage(role: .tool, text: "内部工具输出")]), .complete], for: bot.conversationID)
        let deadline = Date().addingTimeInterval(2)
        while !completed, Date() < deadline { await Task.yield() }
        XCTAssertTrue(completed)
        XCTAssertEqual(workspace.specialistBots.find(id: bot.id)?.unreadCount, 0)
    }

    func testScheduledAppendUsesBotIdentityAndReleasesQueuedRelay() async throws {
        let provider = BotTestControlledProvider()
        let workspace = try makeWorkspace(dir: makeTempDirectory(), provider: provider)
        let bot = try workspace.createSpecialistBot(name: "定时助手", rolePrompt: "负责检查")
        var task = DesktopScheduledTask(name: "检查", prompt: "看待办", schedule: .daily(hour: 9, minute: 0))
        task.output = .appendTo(bot.conversationID)
        let scheduledTask = task
        let scheduled = Task { await workspace.runScheduled(scheduledTask) }
        let deadline = Date().addingTimeInterval(2)
        while provider.contexts.isEmpty, Date() < deadline { await Task.yield() }
        let run = try XCTUnwrap(provider.startedGenerations.first)
        XCTAssertEqual(provider.contexts.first?.isSpecialistBot, true)

        let result = await workspace.dispatchBotRelayMessage(targetConversationID: bot.conversationID, text: "协作",
            relay: DesktopBotRelayMetadata(hop: 2, fromID: "main", fromName: "Amber"), onCompleted: { _, _ in })
        XCTAssertEqual(result.status, "queued")
        run.yield(.snapshot(text: "定时完成", reasoning: ""))
        run.yield(.complete)
        let record = await scheduled.value
        XCTAssertEqual(record.status, .completed)
        XCTAssertEqual(provider.contexts.count, 2)
        XCTAssertEqual(provider.contexts.last?.relayHop, 2)
    }

    // MARK: - 4. Local react_to_message Tool & Reaction Preservation During Merge

    func testLocalReactToMessageUserOnlyDedupRemoveAndStreamingPreservation() async throws {
        let dir = try makeTempDirectory()
        let userMsg = DesktopMessage(role: .user, text: "今天终于搞定上线了！")
        let assistantMsg = DesktopMessage(role: .assistant, text: "太棒了，恭喜！")
        let conv = DesktopConversation(title: "主对话", messages: [userMsg, assistantMsg])
        let workspace = try makeWorkspace(dir: dir, initialConversations: [conv])

        // Tool catalog registration & approval-free contract
        XCTAssertTrue(DesktopToolRegistry.declarations.contains(where: { $0.name == "react_to_message" && !$0.needsApproval }))
        XCTAssertTrue(DesktopToolRegistry.declarations.contains(where: { $0.name == "bot_create" && !$0.needsApproval }))
        XCTAssertTrue(DesktopToolRegistry.declarations.contains(where: { $0.name == "bot_list" && !$0.needsApproval }))
        XCTAssertTrue(DesktopToolRegistry.declarations.contains(where: { $0.name == "bot_send_message" && !$0.needsApproval }))

        // React to latest user message when message_id is omitted
        let setRaw = await DesktopMessageReactionTool.execute(arguments: ["emoji": "🎉"]) { targetID, emoji in
            workspace.applyLocalAgentReaction(conversationID: conv.id, targetMessageID: targetID, emoji: emoji, updatedAtMs: 100)
        }
        let setJSON = try parseJSON(setRaw)
        XCTAssertEqual(setJSON["ok"] as? Bool, true)
        XCTAssertEqual(setJSON["action"] as? String, "set")
        XCTAssertEqual(setJSON["changed"] as? Bool, true)
        XCTAssertEqual(setJSON["message_id"] as? String, userMsg.id.uuidString.lowercased())
        let firstSeq = workspace.conversations[0].messages[0].reactions["agent"]?.seq
        XCTAssertEqual(firstSeq, 1)

        // Same emoji is deduplicated (changed = false, seq unchanged)
        let dupRaw = await DesktopMessageReactionTool.execute(arguments: ["emoji": "🎉"]) { targetID, emoji in
            workspace.applyLocalAgentReaction(conversationID: conv.id, targetMessageID: targetID, emoji: emoji, updatedAtMs: 200)
        }
        let dupJSON = try parseJSON(dupRaw)
        XCTAssertEqual(dupJSON["ok"] as? Bool, true)
        XCTAssertEqual(dupJSON["changed"] as? Bool, false)
        XCTAssertEqual(workspace.conversations[0].messages[0].reactions["agent"]?.seq, firstSeq)

        // Rejects reacting to assistant message
        let assistantRaw = await DesktopMessageReactionTool.execute(
            arguments: ["emoji": "❤️", "message_id": assistantMsg.id.uuidString]
        ) { targetID, emoji in
            workspace.applyLocalAgentReaction(conversationID: conv.id, targetMessageID: targetID, emoji: emoji)
        }
        let assistantJSON = try parseJSON(assistantRaw)
        XCTAssertEqual(assistantJSON["ok"] as? Bool, false)
        XCTAssertEqual(assistantJSON["error"] as? String, "user_message_only")

        let fire = await DesktopMessageReactionTool.execute(arguments: ["emoji": "🔥"]) { targetID, emoji in
            workspace.applyLocalAgentReaction(conversationID: conv.id, targetMessageID: targetID, emoji: emoji)
        }
        XCTAssertEqual(try parseJSON(fire)["ok"] as? Bool, true)
        XCTAssertEqual(workspace.conversations[0].messages[0].reactions["agent"]?.emoji, "🔥")

        // Rejects unsupported emoji
        let badEmojiRaw = await DesktopMessageReactionTool.execute(arguments: ["emoji": "🔥🔥"]) { targetID, emoji in
            workspace.applyLocalAgentReaction(conversationID: conv.id, targetMessageID: targetID, emoji: emoji)
        }
        let badEmojiJSON = try parseJSON(badEmojiRaw)
        XCTAssertEqual(badEmojiJSON["ok"] as? Bool, false)
        XCTAssertEqual(badEmojiJSON["error"] as? String, "unsupported_emoji")

        // Empty emoji removes agent reaction
        let removeRaw = await DesktopMessageReactionTool.execute(arguments: ["emoji": ""]) { targetID, emoji in
            workspace.applyLocalAgentReaction(conversationID: conv.id, targetMessageID: targetID, emoji: emoji, updatedAtMs: 300)
        }
        let removeJSON = try parseJSON(removeRaw)
        XCTAssertEqual(removeJSON["ok"] as? Bool, true)
        XCTAssertEqual(removeJSON["action"] as? String, "removed")
        XCTAssertNil(workspace.conversations[0].messages[0].reactions["agent"])

        // Multi-round assistant merge preserves reactions
        let turnA = DesktopMessage(
            role: .assistant,
            text: "",
            tools: [DesktopToolCall(id: "t1", name: "search_web", input: "{}", output: "ok", status: .complete)],
            reactions: ["user": DesktopMessageReactionState(emoji: "👍", seq: 2, updatedAtMs: 400, sourceLedgerId: "local:c")]
        )
        let turnB = DesktopMessage(role: .assistant, text: "整理完成。")
        let projected = DesktopTranscriptTurnGrouping.projectRows(messages: [turnA, turnB], hidesToolCalls: false)
        XCTAssertEqual(projected.count, 1)
        XCTAssertEqual(projected[0].element.reactions["user"]?.emoji, "👍")

        // Streaming transcript replacement (replaceTaskTurnsInPlace) preserves existing reactions on the streaming message
        let controlledProvider = BotTestControlledProvider()
        let streamConv = DesktopConversation(title: "流式会话")
        let streamWorkspace = try makeWorkspace(dir: dir, initialConversations: [streamConv], provider: controlledProvider)
        streamWorkspace.draft = "帮我查一下"
        streamWorkspace.send()
        let activeGen = try XCTUnwrap(controlledProvider.startedGenerations.first)
        let streamingAssistantID = try XCTUnwrap(streamWorkspace.conversations[0].messages.last(where: { $0.role == .assistant })?.id)
        streamWorkspace.toggleUserReaction(emoji: "❤️", on: streamingAssistantID, in: streamConv.id)
        XCTAssertEqual(streamWorkspace.conversations[0].messages.last?.reactions["user"]?.emoji, "❤️")
        let incomingTurn = DesktopMessage(id: streamingAssistantID, role: .assistant, text: "流式更新正文", state: .streaming)
        streamWorkspace.apply([.transcript([incomingTurn])], for: streamConv.id)
        XCTAssertEqual(streamWorkspace.conversations[0].messages.last?.text, "流式更新正文")
        XCTAssertEqual(streamWorkspace.conversations[0].messages.last?.reactions["user"]?.emoji, "❤️",
                       "Streaming transcript merge must preserve existing message reactions")
        activeGen.yield(.complete)
    }

    // MARK: - 5. Cloud Historical Proactive Cards Prefer createdAtMs

    func testCloudProactiveCardsPreferCreatedAtMsOverArrivalTime() throws {
        let historicalCreatedAt: Int64 = 1_760_000_000_000
        let arrivalNow: Int64 = 1_796_000_000_000
        let json = """
        {
          "items": [
            {
              "id": "proactive-1",
              "kind": "proactive_message",
              "seq": 10,
              "text": "你的日程即将开始",
              "conversationId": "\(DesktopCloudDialogueProjection.primaryConversationID)",
              "createdAtMs": \(historicalCreatedAt),
              "proactive": { "signalId": "sig-1" }
            },
            {
              "id": "proactive-legacy",
              "kind": "proactive_message",
              "seq": 11,
              "text": "旧版无创建时间的主动提醒",
              "conversationId": "\(DesktopCloudDialogueProjection.primaryConversationID)",
              "proactive": { "signalId": "sig-2" }
            }
          ],
          "nextCursor": 11
        }
        """
        let page = try JSONDecoder().decode(DesktopCloudDialoguePage.self, from: Data(json.utf8))
        var projection = DesktopCloudDialogueProjection()
        projection.apply(page, conversationID: DesktopCloudDialogueProjection.primaryConversationID, nowMs: arrivalNow)

        XCTAssertEqual(projection.messages.count, 2)
        XCTAssertEqual(projection.messages[0].createdAtMs, historicalCreatedAt)
        XCTAssertEqual(projection.messages[0].receivedAtMs, historicalCreatedAt)
        XCTAssertEqual(projection.messages[0].effectiveTimestampMs, historicalCreatedAt)

        // Legacy event without createdAtMs falls back to arrival time
        XCTAssertNil(projection.messages[1].createdAtMs)
        XCTAssertEqual(projection.messages[1].receivedAtMs, arrivalNow)
        XCTAssertEqual(projection.messages[1].effectiveTimestampMs, arrivalNow)

        // Round-trip persistence retains createdAtMs and receivedAtMs
        let decoded = try JSONDecoder().decode(
            DesktopCloudDialogueProjection.self,
            from: JSONEncoder().encode(projection)
        )
        XCTAssertEqual(decoded.messages[0].effectiveTimestampMs, historicalCreatedAt)
    }

    func testCloudDialogueReplaysLegacyCacheWithMissingTimestampVersion() throws {
        let connection = DesktopCloudConnection(gatewayId: UUID().uuidString, name: "Fixture", addrs: [],
            port: 0, fingerprint: "", deviceId: "")
        let client = DesktopCloudClient(addrs: [], port: 0, fingerprint: "", token: nil)
        let session = DesktopCloudDialogueSession(client: client, connection: connection)
        defer { session.invalidate() }
        let id = DesktopCloudDialogueProjection.primaryConversationID
        let digest = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = session.cacheDirectory.appendingPathComponent(digest + ".json")
        try FileManager.default.createDirectory(at: session.cacheDirectory, withIntermediateDirectories: true)
        var cached = DesktopCloudDialogueProjection()
        cached.cursor = 42
        cached.timestampVersion = nil
        try JSONEncoder().encode(cached).write(to: file)
        session.select(id)
        XCTAssertEqual(session.projection.cursor, 0)

        cached.timestampVersion = 1
        try JSONEncoder().encode(cached).write(to: file)
        session.select("another")
        session.select(id)
        XCTAssertEqual(session.projection.cursor, 42)
    }

    // MARK: - Helpers

    private func parseJSON(_ raw: String) throws -> [String: Any] {
        let obj = try JSONSerialization.jsonObject(with: Data(raw.utf8))
        return try XCTUnwrap(obj as? [String: Any])
    }
}

// MARK: - Test Doubles

@MainActor
private final class BotTestFakeProvider: DesktopTextProvider {
    func userMessage(id: UUID, text: String, attachments: [DesktopMessageAttachment]) throws -> DesktopMessage {
        DesktopMessage(id: id, role: .user, text: text)
    }
    func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
        let gen = DesktopGeneration()
        gen.yield(.snapshot(text: "OK", reasoning: ""))
        gen.yield(.complete)
        return gen
    }
}

@MainActor
private final class BotTestControlledProvider: DesktopTextProvider {
    var startedGenerations: [DesktopGeneration] = []
    var contexts: [DesktopRunContext] = []

    func userMessage(id: UUID, text: String, attachments: [DesktopMessageAttachment]) throws -> DesktopMessage {
        DesktopMessage(id: id, role: .user, text: text)
    }
    func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
        let gen = DesktopGeneration()
        startedGenerations.append(gen)
        return gen
    }

    func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage],
               responseID: UUID, context: DesktopRunContext) throws -> DesktopGeneration {
        contexts.append(context)
        return try start(configuration: configuration, apiKey: apiKey, messages: messages, responseID: responseID)
    }
}

@MainActor
private final class BotTestFailingDeleteStorage: DesktopConversationStorage {
    let error: any Error

    init(error: any Error = DesktopRuntimeError.message("delete failure")) { self.error = error }

    func loadAll() async throws -> [DesktopConversation] { [] }
    func save(_ conversation: DesktopConversation) async throws -> DesktopConversation { conversation }
    func delete(_ id: UUID) async throws { throw error }
}

@MainActor
private final class BotTestFakeDispatcher: DesktopBotMessageDispatcher {
    struct DispatchedItem {
        let targetConversationID: UUID
        let text: String
        let relay: DesktopBotRelayMetadata
        let onCompleted: @MainActor (String?, UUID?) async -> Void
    }

    var runningIDs: Set<UUID> = []
    var dispatched: [DispatchedItem] = []

    func isRunning(conversationID: UUID) -> Bool { runningIDs.contains(conversationID) }

    func dispatchAsync(
        targetConversationID: UUID,
        text: String,
        relay: DesktopBotRelayMetadata,
        onCompleted: @escaping @MainActor (String?, UUID?) async -> Void
    ) async -> DesktopBotDispatchResult {
        dispatched.append(DispatchedItem(targetConversationID: targetConversationID, text: text, relay: relay, onCompleted: onCompleted))
        return DesktopBotDispatchResult(dispatched: true, status: "dispatched")
    }
}

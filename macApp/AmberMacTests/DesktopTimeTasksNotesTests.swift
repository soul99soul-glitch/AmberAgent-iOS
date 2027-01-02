import Foundation
import XCTest
@testable import AmberMac

@MainActor
final class DesktopTimeTasksNotesTests: XCTestCase {
    private final class StubProvider: DesktopTextProvider {
        var requestMessages: [DesktopMessage] = []
        var taskTitle: String?

        func userMessage(id: UUID, text: String, attachments: [DesktopMessageAttachment]) throws -> DesktopMessage {
            DesktopMessage(id: id, role: .user, text: text)
        }

        func start(configuration: DesktopProviderConfiguration, apiKey: String,
                   messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
            let gen = DesktopGeneration()
            gen.yield(.snapshot(text: "本周巡检已完成，发现 2 项需要关注的变更。", reasoning: ""))
            gen.yield(.complete)
            return gen
        }

        func start(configuration: DesktopProviderConfiguration, apiKey: String,
                   messages: [DesktopMessage], responseID: UUID, context: DesktopRunContext) throws -> DesktopGeneration {
            requestMessages = messages
            taskTitle = context.taskTitle
            return try start(configuration: configuration, apiKey: apiKey, messages: messages, responseID: responseID)
        }
    }

    private func makeWorkspace(
        tempDir: URL? = nil,
        conversations: [DesktopConversation] = [DesktopConversation(title: "主对话")]
    ) -> (DesktopWorkspace, DesktopSettings, UserDefaults) {
        let suite = "amber.time-tasks-notes.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        var config = settings.selectedProvider ?? DesktopProviderConfiguration(
            name: "OpenAI", kind: .openAI, baseURL: "https://api.openai.com/v1", modelID: "gpt-test"
        )
        config.modelID = "gpt-test"
        try? settings.saveProvider(config, apiKey: "test-key")

        let todoFile = tempDir?.appendingPathComponent("personal_todos.json")
        let notesFile = tempDir?.appendingPathComponent("agent_notes.json")
        let botsFile = tempDir?.appendingPathComponent("specialist_bots.json")
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage(conversations),
            provider: StubProvider(),
            initialConversations: conversations,
            specialistBots: DesktopSpecialistBotStore(storageFile: botsFile),
            personalTodos: DesktopPersonalTodoStore(storageFile: todoFile),
            agentNotes: DesktopAgentNotesStore(storageFile: notesFile)
        )
        return (workspace, settings, defaults)
    }

    // MARK: - 1. Per-turn current time injection & resident `get_time_info` tool

    func testInjectCurrentTimeSettingDefaultsOnAndPersists() {
        let suite = "amber.time-setting.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let credentials = DesktopMemoryCredentials()

        let first = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertTrue(first.injectCurrentTimePerTurn, "每轮注入当前时间应默认开启")

        first.injectCurrentTimePerTurn = false
        let restoredOff = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertFalse(restoredOff.injectCurrentTimePerTurn)

        restoredOff.injectCurrentTimePerTurn = true
        let restoredOn = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertTrue(restoredOn.injectCurrentTimePerTurn)
    }

    func testCurrentTimeTagFormatAcrossTimeZones() throws {
        // 2026-11-30T04:43:00Z == 2026-11-30 12:43 星期一 (Asia/Shanghai, UTC+08:00)
        let formatter = ISO8601DateFormatter()
        let instant = try XCTUnwrap(formatter.date(from: "2026-11-30T04:43:00Z"))
        let shanghai = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let ny = try XCTUnwrap(TimeZone(identifier: "America/New_York"))

        XCTAssertEqual(
            DesktopCurrentTime.tag(now: instant, timeZone: shanghai),
            "<current_time>2026-11-30 12:43 星期一 (Asia/Shanghai, UTC+08:00)</current_time>"
        )
        // 2026-11-30T04:43:00Z in America/New_York (EST = UTC-05:00) is 2026-11-29 23:43 星期日
        XCTAssertEqual(
            DesktopCurrentTime.tag(now: instant, timeZone: ny),
            "<current_time>2026-11-29 23:43 星期日 (America/New_York, UTC-05:00)</current_time>"
        )
    }

    func testRequestMessagesInjectsCurrentTimeWithoutPollutingHistoryOrPrefixCache() throws {
        let userMsg = DesktopMessage(role: .user, text: "现在几点了？")
        let conv = DesktopConversation(title: "主对话", messages: [userMsg])
        let (workspace, settings, _) = makeWorkspace(conversations: [conv])
        let config = try XCTUnwrap(settings.selectedProvider)
        let shanghai = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let t1 = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-30T04:43:00Z"))
        let t2 = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-30T05:15:00Z"))

        let req1 = try workspace.requestMessages(conv.messages, conversationID: conv.id, configuration: config, now: t1, timeZone: shanghai)
        let fp1 = workspace.contextPrefixFingerprints[conv.id]
        let lastUser1 = try XCTUnwrap(req1.last(where: { $0.role == .user }))
        XCTAssertTrue(lastUser1.text.hasPrefix("<current_time>2026-11-30 12:43 星期一 (Asia/Shanghai, UTC+08:00)</current_time>\n\n"))
        XCTAssertTrue(lastUser1.text.hasSuffix("现在几点了？"))
        // Stored conversation message must remain untouched.
        XCTAssertEqual(workspace.conversations.first?.messages.first?.text, "现在几点了？")

        // System prefix fingerprint must stay identical when time advances.
        let req2 = try workspace.requestMessages(conv.messages, conversationID: conv.id, configuration: config, now: t2, timeZone: shanghai)
        let fp2 = workspace.contextPrefixFingerprints[conv.id]
        XCTAssertEqual(fp1, fp2, "时间注入不应破坏系统前缀缓存指纹")
        XCTAssertTrue(req2.last(where: { $0.role == .user })?.text.contains("13:15") == true)

        // Turning off the setting disables time injection while preserving other Layer-5 leading prompts and user text.
        settings.injectCurrentTimePerTurn = false
        let reqOff = try workspace.requestMessages(conv.messages, conversationID: conv.id, configuration: config, now: t2, timeZone: shanghai)
        let lastUserOff = try XCTUnwrap(reqOff.last(where: { $0.role == .user }))
        XCTAssertFalse(lastUserOff.text.contains("<current_time>"))
        XCTAssertFalse(lastUserOff.text.contains("2026-11-30"))
        XCTAssertTrue(lastUserOff.text.hasSuffix("现在几点了？"))
        let timeTagPrefix = "<current_time>2026-11-30 12:43 星期一 (Asia/Shanghai, UTC+08:00)</current_time>\n\n"
        XCTAssertEqual(String(lastUser1.text.dropFirst(timeTagPrefix.count)), lastUserOff.text)

        // With intelligent UI planning also disabled, the triggering user message has no injected prefix at all.
        settings.intelligentUIEnabled = false
        let reqOffPlain = try workspace.requestMessages(conv.messages, conversationID: conv.id, configuration: config, now: t2, timeZone: shanghai)
        XCTAssertEqual(reqOffPlain.last(where: { $0.role == .user })?.text, "现在几点了？")
    }

    func testGetTimeInfoToolContractAndOutput() throws {
        let decl = try XCTUnwrap(DesktopToolRegistry.declarations.first(where: { $0.name == DesktopCurrentTime.toolName }))
        XCTAssertFalse(decl.needsApproval)
        XCTAssertEqual(DesktopToolRegistry.effect(for: DesktopCurrentTime.toolName, arguments: "{}"), .pure)
        XCTAssertEqual(DesktopToolRegistry.riskLevel(for: DesktopCurrentTime.toolName, arguments: "{}"), .l1)

        var scope = DesktopSkillToolScope()
        scope.apply(["search_web"])
        XCTAssertTrue(scope.permits(DesktopCurrentTime.toolName), "时间工具在技能限制下也必须始终可用")

        let instant = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-30T04:43:05Z"))
        let shanghai = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let json = try DesktopCurrentTime.toolOutputJSON(now: instant, timeZone: shanghai)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(obj["year"] as? Int, 2026)
        XCTAssertEqual(obj["month"] as? Int, 11)
        XCTAssertEqual(obj["day"] as? Int, 30)
        XCTAssertEqual(obj["weekday"] as? String, "星期一")
        XCTAssertEqual(obj["weekday_en"] as? String, "Monday")
        XCTAssertEqual(obj["weekday_index"] as? Int, 1)
        XCTAssertEqual(obj["date"] as? String, "2026-11-30")
        XCTAssertEqual(obj["time"] as? String, "12:43:05")
        XCTAssertEqual(obj["timezone"] as? String, "Asia/Shanghai")
        XCTAssertEqual(obj["utc_offset"] as? String, "+08:00")
    }

    func testSendKeepsTransientTimeOutOfTaskTitleAndHistory() throws {
        let (workspace, _, _) = makeWorkspace()
        let provider = try XCTUnwrap(workspace.provider as? StubProvider)
        workspace.draft = "请核对发布清单"
        workspace.send()
        XCTAssertEqual(provider.taskTitle, "请核对发布清单")
        XCTAssertTrue(provider.requestMessages.last(where: { $0.role == .user })?.text.hasPrefix("<current_time>") == true)
        XCTAssertEqual(workspace.selectedConversation?.messages.first(where: { $0.role == .user })?.text, "请核对发布清单")
    }

    // MARK: - 2. Personal Todo Store, Tools & Action Inbox Projection

    func testPersonalTodoStoreAtomicPersistenceAndMutations() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("amber-todo-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("personal_todos.json")
        var now: Int64 = 1_700_000_000_000

        let store = DesktopPersonalTodoStore(storageFile: file, clockMs: { now })
        let t1 = try store.add(title: "核对周报数据", note: "重点核对 Q4 增长")
        now += 1_000
        let t2 = try store.add(title: "补充接口文档", note: "上周讨论提到的遗漏项", kind: .suggested)
        now += 1_000
        let t3 = try store.add(title: "整理发布清单", kind: .done, resultSummary: "已归档 12 条核验项")

        XCTAssertEqual(store.list().count, 3)
        XCTAssertFalse(t1.isDoneBucket)
        XCTAssertEqual(t2.kind, .suggested)
        XCTAssertTrue(t3.isDoneBucket)

        _ = try store.togglePinned(id: t1.id)
        _ = try store.completeByQuery(title: "核对周报", completed: true, resultSummary: "数据已复核无误")
        _ = try store.toggleExternalPinned("local:ext-1")
        _ = try store.setExternalCompleted("local:ext-2", completed: true)

        // Reload from disk and verify every mutation survived atomically.
        let reloaded = DesktopPersonalTodoStore(storageFile: file)
        XCTAssertEqual(reloaded.list().count, 3)
        let restoredT1 = try XCTUnwrap(reloaded.findById(t1.id))
        XCTAssertTrue(restoredT1.pinned)
        XCTAssertTrue(restoredT1.completed)
        XCTAssertEqual(restoredT1.resultSummary, "数据已复核无误")
        XCTAssertTrue(reloaded.state.pinnedExternalIds.contains("local:ext-1"))
        XCTAssertTrue(reloaded.state.completedExternalIds.contains("local:ext-2"))

        // Clear completed removes done personal items and dismisses completed external IDs.
        let cleared = try reloaded.clearCompleted()
        XCTAssertEqual(cleared, 3) // t1 + t3 + local:ext-2
        XCTAssertEqual(reloaded.list().map(\.id), [t2.id])
        XCTAssertTrue(reloaded.state.dismissedExternalIds.contains("local:ext-2"))
    }

    func testConcurrentTodoWritesSurviveReload() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("personal_todos.json")
        let store = DesktopPersonalTodoStore(storageFile: file)
        let titles = (1...24).map { "待办 \($0)" }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for title in titles {
                group.addTask { @MainActor in _ = try store.add(title: title) }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(Set(DesktopPersonalTodoStore(storageFile: file).list().map(\.title)), Set(titles))
    }

    func testUnreadableStoresKeepOriginalBytes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let todoFile = dir.appendingPathComponent("personal_todos.json")
        let notesFile = dir.appendingPathComponent("agent_notes.json")
        let damaged = Data(#"{"version":1,"unsaved"#.utf8)
        try damaged.write(to: todoFile)
        try damaged.write(to: notesFile)

        let todos = DesktopPersonalTodoStore(storageFile: todoFile)
        let notes = DesktopAgentNotesStore(storageFile: notesFile)
        XCTAssertThrowsError(try todos.add(title: "新的待办"))
        XCTAssertThrowsError(try notes.add(title: "新的便签", body: "正文", authorName: "Amber"))
        XCTAssertEqual(try Data(contentsOf: todoFile), damaged)
        XCTAssertEqual(try Data(contentsOf: notesFile), damaged)
    }

    func testPersonalTodoToolsAndInboxProjection() throws {
        let (workspace, _, _) = makeWorkspace()
        let convID = try XCTUnwrap(workspace.selectedID)

        // Tool declarations must be resident and approval-free.
        for name in DesktopPersonalTodoTools.allToolNames {
            let decl = try XCTUnwrap(DesktopToolRegistry.declarations.first(where: { $0.name == name }))
            XCTAssertFalse(decl.needsApproval)
        }

        let addOut = workspace.executeTodoTool(
            name: DesktopPersonalTodoTools.addToolName,
            argumentsJSON: #"{"title":"准备周五评审材料","note":"汇总性能基线","kind":"todo","user_request":"帮我准备周五评审材料"}"#,
            conversationID: convID,
            userText: "帮我准备周五评审材料，汇总性能基线"
        )
        let addObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(addOut.utf8)) as? [String: Any])
        XCTAssertEqual(addObj["ok"] as? Bool, true)
        XCTAssertEqual(addObj["status"] as? String, "added")

        _ = workspace.executeTodoTool(
            name: DesktopPersonalTodoTools.addToolName,
            argumentsJSON: #"{"title":"确认测试机证书过期时间","note":"可能月底到期","kind":"suggested"}"#,
            conversationID: convID
        )

        // Noise/placeholder external task must be filtered out; valid human-readable task passes through.
        let noiseTask = DesktopAgentTask(
            id: UUID(), conversationID: convID, title: "生成回复",
            status: .failed, createdAt: Date(), updatedAt: Date(),
            error: "Socket timeout has expired [url=https://api.example.com]"
        )
        let realTask = DesktopAgentTask(
            id: UUID(), conversationID: convID, title: "分析本季度日志趋势",
            status: .running, createdAt: Date(), updatedAt: Date()
        )
        let projection = DesktopTaskInboxBuilder.build(
            todoState: workspace.personalTodos.state,
            agentTasks: [noiseTask, realTask],
            mainConversationId: convID
        )
        XCTAssertEqual(projection.activeItems.count, 2, "应包含 1 条待办 + 1 条有效外部任务，且过滤占位标题")
        XCTAssertEqual(projection.suggestedItems.count, 1)
        XCTAssertEqual(projection.badgeCount, 2)
        XCTAssertNil(DesktopTaskInboxBuilder.sanitizeExternalDisplayText("Socket timeout has expired"))
        XCTAssertNil(DesktopTaskInboxBuilder.sanitizeExternalDisplayText("task 123e4567-e89b-12d3-a456-426614174000 failed"))

        // Complete via tool and verify badge drops immediately.
        let completeOut = workspace.executeTodoTool(
            name: DesktopPersonalTodoTools.completeToolName,
            argumentsJSON: #"{"title":"周五评审","result_summary":"已完成大纲与数据核对"}"#,
            conversationID: convID
        )
        let completeObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(completeOut.utf8)) as? [String: Any])
        XCTAssertEqual(completeObj["ok"] as? Bool, true)
        XCTAssertEqual(completeObj["status"] as? String, "completed")

        let afterProjection = workspace.taskInboxProjection()
        XCTAssertEqual(afterProjection.badgeCount, 0)
        XCTAssertEqual(workspace.personalTasksBadgeCount, afterProjection.badgeCount)
        XCTAssertEqual(afterProjection.recentDoneItems.count, 1)
        XCTAssertEqual(afterProjection.recentDoneItems.first?.subtitle, "已完成大纲与数据核对")

        // List tool returns accurate bucket counts.
        let listOut = workspace.executeTodoTool(
            name: DesktopPersonalTodoTools.listToolName,
            argumentsJSON: #"{"include_completed":true}"#,
            conversationID: convID
        )
        let listObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(listOut.utf8)) as? [String: Any])
        XCTAssertEqual(listObj["active_todo_count"] as? Int, 0)
        XCTAssertEqual(listObj["suggested_count"] as? Int, 1)
        XCTAssertEqual(listObj["completed_count"] as? Int, 1)

        // Delegate suggestion moves it to active todo and populates main chat draft.
        let suggestion = try XCTUnwrap(afterProjection.suggestedItems.first?.todoItem)
        workspace.setPreferredMainHost(.cloud)
        XCTAssertTrue(try workspace.delegateSuggestedTodo(suggestion))
        XCTAssertEqual(workspace.activeSurface, .chat)
        XCTAssertFalse(workspace.cloudDialoguePresented)
        XCTAssertEqual(workspace.preferredMainHost, .cloud)
        XCTAssertTrue(workspace.draft.contains("确认测试机证书过期时间"))
        XCTAssertEqual(workspace.taskInboxProjection().badgeCount, 1)
        XCTAssertEqual(workspace.personalTasksBadgeCount, 1)
        XCTAssertFalse(try workspace.delegateSuggestedTodo(suggestion))
    }

    func testTodoAddNeedsCurrentAssignmentAndOnlySyncsAdoptedSuggestions() async throws {
        let (workspace, _, _) = makeWorkspace()
        let owner = try XCTUnwrap(workspace.selectedID)
        let request = DesktopMessage(role: .user, text: "帮我核对周报。")
        let context = workspace.toolRunContext(conversationID: owner, toolsEnabled: true, subagentsEnabled: false,
            storylineAnchor: request)
        let execute = try XCTUnwrap(context.executeTodoTool)
        _ = await execute("todo_add", #"{"title":"创建自选清单"}"#, owner)
        _ = await execute("todo_add", #"{"title":"猜测的下一步","kind":"todo"}"#, owner)
        _ = await execute("todo_add", #"{"title":"另一轮交办","kind":"todo","user_request":"请确认库存"}"#, owner)
        _ = await execute("todo_add", #"{"title":"核对周报","kind":"todo","user_request":"帮我核对周报"}"#, owner)
        let projection = workspace.taskInboxProjection()
        XCTAssertEqual(projection.activeItems.map(\.title), ["核对周报"])
        XCTAssertEqual(projection.suggestedItems.count, 3)
        XCTAssertEqual(workspace.personalTasksBadgeCount, 1)
        XCTAssertEqual(workspace.personalTodos.exportSyncItems(deviceId: "mac").map(\.title), ["核对周报"])
        let suggestion = try XCTUnwrap(projection.suggestedItems.first?.todoItem)
        XCTAssertTrue(try workspace.delegateSuggestedTodo(suggestion))
        XCTAssertTrue(workspace.personalTodos.exportSyncItems(deviceId: "mac").contains {
            $0.id == suggestion.id && $0.status == "open" && $0.deletedAtMs == nil
        })
    }

    func testRecapExcludesChatJournalWithoutDismissingHistory() throws {
        let owner = UUID()
        func run(_ title: String) -> DesktopAgentTask {
            DesktopAgentTask(id: UUID(), conversationID: owner, title: title, status: .completed,
                createdAt: Date(), updatedAt: Date())
        }
        let chat = run("好像可以了？")
        var lookup = run("今天是星期几")
        lookup.responseID = UUID()
        lookup.transactions = [.init(id: "call", name: "get_time_info", argsDigest: "", effect: "read", state: "finished")]
        var legacyLookup = run("只有工具流水")
        legacyLookup.transactions = lookup.transactions
        XCTAssertFalse(DesktopActivityModule.includes(legacyLookup))
        var background = run("后台导出")
        background.executionSource = .background
        var routed = run("跨设备执行")
        routed.route = .call("phone")
        var scheduled = run("定时检查")
        scheduled.unattended = true
        var recipe = run("发布流程")
        recipe.resultText = "已生成清单"
        let pinned = run("已置顶")
        let manual = run("手动完成")
        let store = DesktopPersonalTodoStore()
        try store.add(title: "已交付", kind: .done, resultSummary: "用户确认完成")
        try store.toggleExternalPinned(DesktopPersonalTodoStore.localTaskExternalId(pinned.id))
        try store.setExternalCompleted(DesktopPersonalTodoStore.localTaskExternalId(manual.id), completed: true)
        let before = store.state
        let view = DesktopTaskInboxBuilder.build(todoState: before,
            agentTasks: [chat, lookup, legacyLookup, background, routed, scheduled, recipe, pinned, manual])
        XCTAssertEqual(Set(view.recentDoneItems.map(\.title)), ["已交付", "后台导出", "跨设备执行", "定时检查", "发布流程", "已置顶", "手动完成"])
        XCTAssertEqual(store.state, before)
        XCTAssertFalse(view.completedExternalIdsInView.contains(DesktopPersonalTodoStore.localTaskExternalId(chat.id)))
        XCTAssertFalse(view.completedExternalIdsInView.contains(DesktopPersonalTodoStore.localTaskExternalId(lookup.id)))
        try store.clearCompleted(completedExternalIdsToDismiss: view.completedExternalIdsInView)
        XCTAssertFalse(store.state.dismissedExternalIds.contains(DesktopPersonalTodoStore.localTaskExternalId(chat.id)))
        XCTAssertFalse(store.state.dismissedExternalIds.contains(DesktopPersonalTodoStore.localTaskExternalId(lookup.id)))
    }

    // MARK: - 3. Agent Notes Store, `leave_note` Tool & Notes Wall Projection

    func testAgentNotesStorePersistenceIdempotencyAndAuthorship() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("amber-notes-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (workspace, _, _) = makeWorkspace(tempDir: dir)
        let mainConvID = try XCTUnwrap(workspace.selectedID)

        // Create a specialist bot to verify distinct authorship.
        let bot = try workspace.createSpecialistBot(
            name: "财务助理",
            rolePrompt: "帮助跟踪消费预算。",
            avatarEmoji: "🧾",
            selectImmediately: false
        )

        // Main persona leaves a note.
        let mainRes = workspace.executeNoteTool(
            argumentsJSON: #"{"title":"今日简报","body":"**摘要**: 已梳理 3 项关键更新。"}"#,
            conversationID: mainConvID
        )
        let mainObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(mainRes.utf8)) as? [String: Any])
        XCTAssertEqual(mainObj["ok"] as? Bool, true)
        XCTAssertEqual((mainObj["note"] as? [String: Any])?["is_main_persona"] as? Bool, true)

        // Specialist bot leaves a note.
        let botRes = workspace.executeNoteTool(
            argumentsJSON: #"{"title":"本周餐饮超支提醒","body":"本周餐饮消费超出预算 `18%`，建议留意。"}"#,
            conversationID: bot.conversationID
        )
        let botObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(botRes.utf8)) as? [String: Any])
        XCTAssertEqual(botObj["ok"] as? Bool, true)
        let botNoteDict = try XCTUnwrap(botObj["note"] as? [String: Any])
        XCTAssertEqual(botNoteDict["is_main_persona"] as? Bool, false)
        XCTAssertEqual(botNoteDict["author_name"] as? String, "财务助理")
        XCTAssertEqual(botNoteDict["author_bot_id"] as? String, bot.id)

        // Idempotent cron note: archiving prevents resurrection on retry with same id.
        let cronNote = try workspace.agentNotes.add(
            title: "每日天气与日程",
            body: "今日多云 22°C",
            authorName: "Amber",
            isMainPersona: true,
            sourceKind: .cron,
            id: "schedule:run-1"
        )
        XCTAssertTrue(try workspace.agentNotes.archive(id: cronNote.id))
        let retried = try workspace.agentNotes.add(
            title: "每日天气与日程",
            body: "今日多云 22°C",
            authorName: "Amber",
            isMainPersona: true,
            sourceKind: .cron,
            id: "schedule:run-1"
        )
        XCTAssertTrue(retried.archived, "归档后的幂等便签不应复活")

        // Project with a Cloud Proactive card.
        let cloudEvent = DesktopCloudDialogueEvent(
            id: "proactive:sig-42",
            kind: "proactive_message",
            text: "### 航班提醒\n你的航班提前 20 分钟登机。",
            seq: 12,
            conversationId: DesktopCloudDialogueProjection.primaryConversationID,
            createdAtMs: 1_900_000_000_000,
            proactive: .init(signalId: "sig-42", topicKey: "flight", category: "reminder", title: "航班登机提醒")
        )
        let cloudCard = try XCTUnwrap(DesktopProactiveCard.fromDialogueEvent(cloudEvent))
        let wall = DesktopNotesWallBuilder.build(
            notesState: workspace.agentNotes.state,
            cloudCards: [cloudCard],
            mainConversationId: mainConvID,
            mainPersonaName: workspace.agentSoul.displayName,
            specialistBots: workspace.specialistBots.bots
        )
        XCTAssertEqual(wall.focusNote?.id, "cloud:sig-42")
        XCTAssertEqual(wall.gridNotes.count, 2)
        XCTAssertEqual(wall.unreadCount, 3)

        // Archiving cloud card persists across reload and removes it from the wall.
        XCTAssertTrue(try workspace.agentNotes.archiveCloudCard(signalId: "sig-42"))
        let reloadedNotes = DesktopAgentNotesStore(storageFile: dir.appendingPathComponent("agent_notes.json"))
        let afterArchive = DesktopNotesWallBuilder.build(
            notesState: reloadedNotes.state,
            cloudCards: [cloudCard],
            mainConversationId: mainConvID,
            mainPersonaName: workspace.agentSoul.displayName,
            specialistBots: workspace.specialistBots.bots
        )
        XCTAssertNil(afterArchive.findById("cloud:sig-42"))
        XCTAssertEqual(afterArchive.unreadCount, 2)

        // Continue in chat switches to specialist bot conversation and seeds draft.
        let botWallEntry = try XCTUnwrap((afterArchive.focusNote.map { [$0] } ?? [])
            .appendingContents(of: afterArchive.gridNotes)
            .first(where: { $0.authorBotId == bot.id }))
        workspace.continueNoteInChat(botWallEntry)
        XCTAssertEqual(workspace.activeSurface, .chat)
        XCTAssertEqual(workspace.selectedID, bot.conversationID)
        XCTAssertTrue(workspace.draft.contains("本周餐饮超支提醒"))
    }

    func testScheduledRunProjectsNoteToNotesWall() async throws {
        let (workspace, _, _) = makeWorkspace()
        let task = DesktopScheduledTask(
            name: "每周技术雷达",
            prompt: "汇总本周重点动态",
            schedule: .daily(hour: 9, minute: 0)
        )
        let record = await workspace.runScheduled(task)
        XCTAssertEqual(record.status, DesktopScheduleRunStatus.completed)
        let cronNotes = workspace.agentNotes.listActive().filter { $0.sourceKind == .cron }
        XCTAssertEqual(cronNotes.count, 1)
        XCTAssertEqual(cronNotes.first?.title, "每周技术雷达")
        XCTAssertTrue(cronNotes.first?.body.contains("本周巡检已完成") == true)
        XCTAssertEqual(workspace.notesWallProjection().focusNote?.pixelHelperKey, task.pixelHelperKey)
    }

    func testNotesArchiveSyncKeepsNewArrivalsAndRetriesOnlyBoundIDs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("notes.json")
        let store = DesktopAgentNotesStore(storageFile: file)
        func card(_ id: String) -> DesktopProactiveCard {
            .init(signalId: id, eventId: "proactive:" + id, seq: 1, title: "提醒", text: "正文")
        }
        let legacy = Set((1...6).map { "old-\($0)" })
        for id in legacy.union(["unrelated"]) { _ = try store.archiveCloudCard(signalId: id) }
        try store.migrateDismissals(gateway: "bound", cards: legacy.map(card))
        XCTAssertEqual(store.state.pendingDismissals?["bound"], legacy)
        _ = try store.add(title: "旧便签", body: "正文", authorName: "Amber", id: "old")
        _ = try store.toggleCloudCardPinned(signalId: "visible")
        let selection = DesktopNotesWallBuilder.build(notesState: store.state, cloudCards: [card("visible")]).entries
        _ = try store.add(title: "刚到", body: "正文", authorName: "Amber", id: "new")
        try store.archiveEntries(selection, gateway: "bound", snapshot: ["older-page", "visible"])
        try store.acknowledgeDismissals(legacy, gateway: "bound")
        let restored = DesktopAgentNotesStore(storageFile: file)
        try restored.migrateDismissals(gateway: "another", cards: [card("unrelated")])
        XCTAssertEqual(restored.state.pendingDismissals, ["bound": ["visible", "older-page"]])
        XCTAssertTrue(restored.state.pinnedCloudSignalIds.isEmpty)
        XCTAssertEqual(restored.listActive().map(\.id), ["new"])
        XCTAssertTrue(restored.state.archivedCloudSignalIds.contains("visible"))
    }

    func testCloudDismissalRefreshHonorsUnchangedCursor() throws {
        let id = DesktopCloudDialogueProjection.primaryConversationID
        let event = DesktopCloudDialogueEvent(
            id: "proactive:sig", kind: "proactive_message", text: "提醒", seq: 1,
            conversationId: id, proactive: .init(signalId: "sig")
        )
        var projection = DesktopCloudDialogueProjection()
        projection.apply(.init(items: [event], nextCursor: 1), conversationID: id)
        XCTAssertEqual(projection.proactiveCards.map(\.signalId), ["sig"])
        projection.apply(.init(items: [], nextCursor: 1, dismissedProactiveSignalIds: ["sig"]), conversationID: id)
        projection.apply(.init(items: [event], nextCursor: 1), conversationID: id)
        let restored = try JSONDecoder().decode(DesktopCloudDialogueProjection.self, from: JSONEncoder().encode(projection))
        XCTAssertTrue(restored.proactiveCards.isEmpty)
        XCTAssertTrue(restored.messages.isEmpty)
        XCTAssertEqual(restored.cursor, 1)
        let notes = DesktopAgentNotesStore()
        try notes.archiveEntries([], gateway: "paired", snapshot: ["sig"])
        try notes.restoreCloudNotes(["sig"], gateway: "paired")
        XCTAssertTrue(notes.state.archivedCloudSignalIds.contains("sig"))
        try notes.acknowledgeDismissals(["sig"], gateway: "paired")
        try notes.restoreCloudNotes(["sig"], gateway: "paired")
        XCTAssertFalse(notes.state.archivedCloudSignalIds.contains("sig"))
        XCTAssertTrue(notes.state.readCloudSignalIds.contains("sig"))
        var refreshed = restored
        refreshed.apply(.init(items: [], nextCursor: 1, restoredProactiveSignalIds: ["sig"],
                              restoredProactiveEvents: [event]), conversationID: id)
        XCTAssertEqual(refreshed.proactiveCards.map(\.signalId), ["sig"])
        XCTAssertTrue(refreshed.messages.isEmpty)
        XCTAssertEqual(refreshed.cursor, 1)
    }

    func testArchivedNoteAndCloudCardStayArchivedAfterRetentionAndReload() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("agent_notes.json")
        let archived = DesktopAgentNoteItem(
            id: "schedule:run-1", authorName: "Amber", title: "旧便签", body: "正文", archived: true, sourceKind: .cron
        )
        let newNotes = (1..<DesktopAgentNotesStore.maxStoredNotes).map {
            DesktopAgentNoteItem(id: "note-\($0)", authorName: "Amber", title: "便签", body: "正文")
        }
        struct Fixture: Encodable {
            var version = 1
            var notes: [DesktopAgentNoteItem]
            var pinnedCloudSignalIds: [String] = []
            var readCloudSignalIds: [String] = []
            var archivedCloudSignalIds = (1...500).map { "cloud-\($0)" }
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(Fixture(notes: newNotes + [archived])).write(to: file)
        let store = DesktopAgentNotesStore(storageFile: file)
        _ = try store.add(title: "新便签", body: "正文", authorName: "Amber")
        XCTAssertNil(store.findById(archived.id))
        XCTAssertTrue(try store.archiveCloudCard(signalId: "aaa-cloud-new"))

        let reloaded = DesktopAgentNotesStore(storageFile: file)
        let retry = try reloaded.add(title: "重试", body: "正文", authorName: "Amber", id: archived.id)
        XCTAssertTrue(retry.archived)
        XCTAssertNil(reloaded.findById(archived.id))
        XCTAssertTrue(reloaded.state.archivedCloudSignalIds.contains("aaa-cloud-new"))
        XCTAssertEqual(reloaded.state.archivedCloudSignalIds.count, 501)
    }

    func testNoteProjectionPreservesMarkdownBodyAndCleansDerivedTitle() throws {
        let store = DesktopAgentNotesStore()
        let body = """
        ### **摘要**: 本周进展
        - 父项
          - 子项 [发布说明](https://example.com/a03fc9b3-12a0-4cb0-98b1-1b77dcf55143)
        """
        let note = try store.add(title: "", body: body, authorName: "Amber")
        let projection = DesktopNotesWallBuilder.build(notesState: store.state)
        let entry = try XCTUnwrap(projection.focusNote)
        XCTAssertEqual(DesktopNotesWallBuilder.unreadCount(notesState: store.state, cloudCards: []), projection.unreadCount)
        XCTAssertEqual(note.title, "摘要: 本周进展")
        XCTAssertEqual(entry.title, "摘要: 本周进展")
        XCTAssertEqual(entry.body, body)
    }

    // MARK: - 4. Markdown Preview Cleaning & Inline Styling

    func testMarkdownPreviewStripsRawSyntaxAndPreservesInlineIntents() {
        let raw = """
        ### **摘要**: 本周进展
        > 重点查看 [发布说明](https://example.com/release) 与 `amber_mac_v2`
        ---
        - [x] **已完成** ~~旧方案~~
        - [ ] 待跟进 *体验细节* 和 ***高优项***
        - 保留变量名 foo_bar_baz 不误解析
        ```swift
        let x = 1
        ```
        """

        let plain = DesktopNoteMarkdownPreview.stripSyntax(raw)
        XCTAssertFalse(plain.contains("**"), "不应裸露 ** 标记: \(plain)")
        XCTAssertFalse(plain.contains("###"), "不应裸露 ### 标记: \(plain)")
        XCTAssertFalse(plain.contains("`"), "不应裸露反引号: \(plain)")
        XCTAssertFalse(plain.contains("https://example.com/release"), "不应裸露链接 URL: \(plain)")
        XCTAssertFalse(plain.contains("~~"), "不应裸露删除线标记: \(plain)")
        XCTAssertTrue(plain.contains("摘要: 本周进展"))
        XCTAssertTrue(plain.contains("发布说明"))
        XCTAssertTrue(plain.contains("amber_mac_v2"))
        XCTAssertTrue(plain.contains("✓ 已完成 旧方案"))
        XCTAssertTrue(plain.contains("○ 待跟进 体验细节 和 高优项"))
        XCTAssertTrue(plain.contains("• 保留变量名 foo_bar_baz 不误解析"))
        XCTAssertTrue(plain.contains("let x = 1"))

        let attributed = DesktopNoteMarkdownPreview.formatAttributed(raw)
        var sawBold = false
        var sawItalic = false
        var sawStrike = false
        var sawCode = false
        for run in attributed.runs {
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.stronglyEmphasized) { sawBold = true }
                if intent.contains(.emphasized) { sawItalic = true }
                if intent.contains(.strikethrough) { sawStrike = true }
                if intent.contains(.code) { sawCode = true }
            }
        }
        XCTAssertTrue(sawBold, "应保留加粗 InlinePresentationIntent")
        XCTAssertTrue(sawItalic, "应保留斜体 InlinePresentationIntent")
        XCTAssertTrue(sawStrike, "应保留删除线 InlinePresentationIntent")
        XCTAssertTrue(sawCode, "应保留行内代码 InlinePresentationIntent")
    }
}

private extension Array {
    func appendingContents(of other: [Element]) -> [Element] {
        var copy = self
        copy.append(contentsOf: other)
        return copy
    }
}

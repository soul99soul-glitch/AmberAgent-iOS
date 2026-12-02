import SwiftUI
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSPersonalTimeInboxNotesTests: XCTestCase {

    // MARK: - 1. Per-Turn Time Injection & Timezone Formatting

    func testCurrentTimeSettingsDefaultTrueAndPersist() throws {
        let suite = "CurrentTimeSetting-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(IOSCurrentTimeInjectionSettings.isEnabled(defaults: defaults))
        IOSCurrentTimeInjectionSettings.setEnabled(false, defaults: defaults)
        XCTAssertFalse(IOSCurrentTimeInjectionSettings.isEnabled(defaults: defaults))
        IOSCurrentTimeInjectionSettings.setEnabled(true, defaults: defaults)
        XCTAssertTrue(IOSCurrentTimeInjectionSettings.isEnabled(defaults: defaults))
    }

    func testCurrentTimeFormatterSupportsPositiveNegativeHalfHourAndUTCOffsets() throws {
        // 2026-11-30T04:43:38Z -> Monday in Asia/Shanghai (12:43 +08:00), Sunday in America/New_York (23:43 -05:00)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let fixedDate = try XCTUnwrap(utcCal.date(from: DateComponents(
            year: 2026, month: 11, day: 30, hour: 4, minute: 43, second: 38
        )))

        let shanghai = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        XCTAssertEqual(
            IOSCurrentTimeFormatter.tagText(date: fixedDate, timeZone: shanghai),
            "<current_time>2026-11-30 12:43 星期一 (Asia/Shanghai, UTC+08:00)</current_time>"
        )

        let newYork = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        XCTAssertEqual(
            IOSCurrentTimeFormatter.tagText(date: fixedDate, timeZone: newYork),
            "<current_time>2026-11-29 23:43 星期日 (America/New_York, UTC-05:00)</current_time>"
        )

        let kolkata = try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))
        XCTAssertEqual(
            IOSCurrentTimeFormatter.tagText(date: fixedDate, timeZone: kolkata),
            "<current_time>2026-11-30 10:13 星期一 (Asia/Kolkata, UTC+05:30)</current_time>"
        )

        let utc = TimeZone(secondsFromGMT: 0)!
        XCTAssertTrue(
            IOSCurrentTimeFormatter.utcOffsetString(for: utc, at: fixedDate) == "UTC+00:00"
        )
    }

    func testPerTurnTimeInjectionRespectsToggleAndPreservesHistoryAndPrefix() throws {
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let fixedDate = try XCTUnwrap(utcCal.date(from: DateComponents(
            year: 2026, month: 11, day: 30, hour: 4, minute: 43, second: 0
        )))
        let shanghai = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))

        let sys = UIMessage.companion.system(prompt: "Stable system prefix")
        let oldUser = UIMessage.companion.user(prompt: "Earlier question")
        let oldAssistant = UIMessage.companion.assistant(prompt: "Earlier answer")
        let latestUser = UIMessage.companion.user(prompt: "现在几点了？")
        let original = [sys, oldUser, oldAssistant, latestUser]

        // Off -> untouched
        let disabledResult = IOSCurrentTimeContextInjector.injectingCurrentTime(
            into: original,
            enabled: false,
            now: fixedDate,
            timeZone: shanghai
        )
        XCTAssertEqual(disabledResult.map { $0.toText() }, original.map { $0.toText() })

        // On -> only last user message gets transient <current_time> prefix
        let enabledResult = IOSCurrentTimeContextInjector.injectingCurrentTime(
            into: original,
            enabled: true,
            now: fixedDate,
            timeZone: shanghai
        )
        XCTAssertEqual(enabledResult[0].toText(), "Stable system prefix")
        XCTAssertEqual(enabledResult[1].toText(), "Earlier question")
        XCTAssertEqual(enabledResult[2].toText(), "Earlier answer")
        let injectedUserText = enabledResult[3].toText()
        XCTAssertTrue(injectedUserText.hasPrefix("<current_time>2026-11-30 12:43 星期一 (Asia/Shanghai, UTC+08:00)</current_time>\n\n"))
        XCTAssertTrue(injectedUserText.hasSuffix("现在几点了？"))

        // Original history message is completely unpolluted
        XCTAssertEqual(latestUser.toText(), "现在几点了？")

        // Idempotent if called again on already-injected messages
        let twice = IOSCurrentTimeContextInjector.injectingCurrentTime(
            into: enabledResult,
            enabled: true,
            now: fixedDate,
            timeZone: shanghai
        )
        XCTAssertEqual(twice[3].toText(), injectedUserText)

        let userQuotedTag = UIMessage.companion.user(prompt: "<current_time>用户引用</current_time>")
        let quotedRequest = IOSCurrentTimeContextInjector.injectingCurrentTime(
            into: [userQuotedTag], enabled: true, now: fixedDate, timeZone: shanghai
        )
        XCTAssertTrue(quotedRequest[0].toText().hasPrefix("<current_time>2026-11-30 12:43"))
        XCTAssertTrue(quotedRequest[0].toText().hasSuffix(userQuotedTag.toText()))
    }

    func testCurrentTimeToolExecutionAndInvalidTimezoneError() throws {
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let fixedDate = try XCTUnwrap(utcCal.date(from: DateComponents(
            year: 2026, month: 11, day: 30, hour: 4, minute: 43, second: 38
        )))
        let shanghai = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))

        let localOutput = IOSCurrentTimeToolService.execute(
            arguments: "{}",
            now: fixedDate,
            defaultTimeZone: shanghai
        )
        let localObj = try XCTUnwrap(ChatToolCallParsing.jsonObject(localOutput))
        XCTAssertEqual(localObj["ok"] as? Bool, true)
        XCTAssertEqual(localObj["timezone"] as? String, "Asia/Shanghai")
        XCTAssertEqual(localObj["utc_offset"] as? String, "UTC+08:00")
        XCTAssertEqual(localObj["weekday"] as? String, "星期一")
        XCTAssertEqual(localObj["date"] as? String, "2026-11-30")
        XCTAssertEqual(localObj["time"] as? String, "12:43:38")

        let tokyoOutput = IOSCurrentTimeToolService.execute(
            arguments: #"{"timezone":"Asia/Tokyo"}"#,
            now: fixedDate,
            defaultTimeZone: shanghai
        )
        let tokyoObj = try XCTUnwrap(ChatToolCallParsing.jsonObject(tokyoOutput))
        XCTAssertEqual(tokyoObj["ok"] as? Bool, true)
        XCTAssertEqual(tokyoObj["timezone"] as? String, "Asia/Tokyo")
        XCTAssertEqual(tokyoObj["utc_offset"] as? String, "UTC+09:00")
        XCTAssertEqual(tokyoObj["time"] as? String, "13:43:38")

        let badOutput = IOSCurrentTimeToolService.execute(
            arguments: #"{"timezone":"Mars/Olympus_Mons"}"#,
            now: fixedDate,
            defaultTimeZone: shanghai
        )
        let badObj = try XCTUnwrap(ChatToolCallParsing.jsonObject(badOutput))
        XCTAssertEqual(badObj["ok"] as? Bool, false)
        XCTAssertEqual(badObj["error"] as? String, "invalid_timezone")
    }

    func testResidentTimeTodoAndNoteToolsAreExposedAndApprovalFree() throws {
        let suite = "ResidentToolExposure-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        IOSCurrentTimeInjectionSettings.setEnabled(false, defaults: defaults)
        var creds: [String: String] = [:]
        let sharedSettings = IOSSharedSettingsStore(
            userDefaults: defaults,
            loadCredential: { creds[$0] },
            storeCredential: { creds[$0] = $1; return true },
            deleteCredential: { creds.removeValue(forKey: $0); return true }
        )
        let settingsStore = SettingsStore(userDefaults: defaults)
        let viewModel = ChatViewModel(settingsStore: settingsStore, sharedSettings: sharedSettings)

        let visibleTools = viewModel.makeTextGenerationParams().tools
        let visibleNames = Set(visibleTools.map(\.name))

        XCTAssertTrue(visibleNames.contains(IOSCurrentTimeToolCatalog.toolName))
        XCTAssertTrue(visibleNames.contains(IOSCurrentTimeToolCatalog.aliasToolName))
        XCTAssertTrue(visibleNames.contains(PersonalTodoToolCatalog.addToolName))
        XCTAssertTrue(visibleNames.contains(PersonalTodoToolCatalog.completeToolName))
        XCTAssertTrue(visibleNames.contains(PersonalTodoToolCatalog.listToolName))
        XCTAssertTrue(visibleNames.contains(LeaveNoteToolCatalog.toolName))

        for name in [
            IOSCurrentTimeToolCatalog.toolName,
            IOSCurrentTimeToolCatalog.aliasToolName,
            PersonalTodoToolCatalog.addToolName,
            PersonalTodoToolCatalog.completeToolName,
            PersonalTodoToolCatalog.listToolName,
            LeaveNoteToolCatalog.toolName,
        ] {
            let tool = try XCTUnwrap(visibleTools.first(where: { $0.name == name }))
            XCTAssertFalse(tool.needsApproval, "\(name) must be approval-free")
            XCTAssertTrue(tool.allowsAutoApproval, "\(name) must allow auto-approval")
        }

        XCTAssertEqual(IOSToolEffectClassMapping.forToolName(IOSCurrentTimeToolCatalog.toolName, input: "{}"), .pure)
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName(PersonalTodoToolCatalog.listToolName, input: "{}"), .pure)
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName(PersonalTodoToolCatalog.addToolName, input: "{}"), .sideEffect)
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName(LeaveNoteToolCatalog.toolName, input: "{}"), .sideEffect)

        let backgroundBridge = IOSChatBackgroundGenerationCoordinator.makeBackgroundToolExposureBridge(
            fullToolNames: visibleTools.map(\.name), handoffVisibleTools: visibleTools
        )
        XCTAssertTrue(backgroundBridge.visibleTools().contains { $0.name == IOSCurrentTimeToolCatalog.aliasToolName })

        let botStore = SpecialistBotStore.shared
        let bot = try botStore.create(name: "时间审查 Bot", instructions: "帮用户安排时间")
        defer { _ = try? botStore.delete(id: bot.id) }
        let botId = try XCTUnwrap(IOSOrchestrationLaunchPolicy.parseKotlinUuid(bot.conversationId))
        let botState = ChatConversationRunState(conversationId: botId)
        let botTools = viewModel.makeTextGenerationParams(state: botState).tools
        let residentNames = IOSCurrentTimeToolCatalog.supportedToolNames
            .union(PersonalTodoToolCatalog.toolNames)
            .union([LeaveNoteToolCatalog.toolName])
        XCTAssertEqual(Set(botTools.filter { !$0.needsApproval }.map(\.name)).intersection(residentNames), residentNames)

        let child = ChatConversationRunState(conversationId: KotlinUuid.companion.random())
        child.isOrchestratedChild = true
        let childNames = Set(viewModel.makeTextGenerationParams(state: child).tools.map(\.name))
        XCTAssertTrue(PersonalTodoToolCatalog.toolNames.isDisjoint(with: childNames))
        XCTAssertFalse(childNames.contains(LeaveNoteToolCatalog.toolName))
    }

    // MARK: - 2. PersonalTodoStore, todo_* Tools & Action Inbox Projection

    func testUnreadableInboxFilesSurviveLaterWrites() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let todoURL = directory.appendingPathComponent("todos.json")
        let noteURL = directory.appendingPathComponent("notes.json")
        let damaged = Data("{ malformed".utf8)
        try damaged.write(to: todoURL)
        try damaged.write(to: noteURL)

        let todos = PersonalTodoStore(storageFileURL: todoURL)
        let notes = AgentNotesStore(storageFileURL: noteURL)
        XCTAssertThrowsError(try todos.add(title: "待办"))
        XCTAssertThrowsError(try notes.add(title: "便签", body: "内容", authorName: "Amber"))
        XCTAssertFalse(notes.archiveCloudCard("cloud-signal"))
        XCTAssertEqual(try Data(contentsOf: todoURL), damaged)
        XCTAssertEqual(try Data(contentsOf: noteURL), damaged)
        XCTAssertEqual(todos.revision, 0)
        XCTAssertEqual(notes.revision, 0)
    }

    func testInboxSuggestionSendsWithoutConsumingComposerDraft() throws {
        let suite = "InboxSuggestion-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let viewModel = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), autoGenerateResponses: false)
        viewModel.inputText = "原来的草稿"

        XCTAssertTrue(viewModel.sendInboxSuggestion("请确认明天的安排"))
        XCTAssertEqual(viewModel.messages.last?.toText(), "请确认明天的安排")
        XCTAssertEqual(viewModel.inputText, "原来的草稿")
    }

    func testPersonalTodoStoreAtomicPersistenceAndToolsRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TodoStoreTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("personal_todos.json")

        var nowMs: Int64 = 1_700_000_000_000
        let store = PersonalTodoStore(storageFileURL: fileURL, clock: {
            nowMs += 1_000
            return nowMs
        })

        // Add via tool (todo, suggested, done)
        let addTodoResp = PersonalTodoToolService.execute(
            toolName: PersonalTodoToolCatalog.addToolName,
            arguments: #"{"title":"整理 Q4 预算表","note":"对比上季度","kind":"todo","pinned":true}"#,
            conversationId: UUID().uuidString.lowercased(),
            store: store
        )
        let addTodoObj = try XCTUnwrap(ChatToolCallParsing.jsonObject(addTodoResp))
        XCTAssertEqual(addTodoObj["ok"] as? Bool, true)
        let todoDict = try XCTUnwrap(addTodoObj["todo"] as? [String: Any])
        let todoId = try XCTUnwrap(todoDict["id"] as? String)
        XCTAssertEqual(todoDict["pinned"] as? Bool, true)

        _ = PersonalTodoToolService.execute(
            toolName: PersonalTodoToolCatalog.addToolName,
            arguments: #"{"title":"补寄报销发票","note":"上周出差差旅还没提交","kind":"suggested"}"#,
            conversationId: nil,
            store: store
        )
        _ = PersonalTodoToolService.execute(
            toolName: PersonalTodoToolCatalog.addToolName,
            arguments: #"{"title":"核对机票改签规则","kind":"done","result_summary":"免费改签一次"}"#,
            conversationId: nil,
            store: store
        )

        // List active only (default)
        let listActiveResp = PersonalTodoToolService.execute(
            toolName: PersonalTodoToolCatalog.listToolName,
            arguments: "{}",
            conversationId: nil,
            store: store
        )
        let listActiveObj = try XCTUnwrap(ChatToolCallParsing.jsonObject(listActiveResp))
        XCTAssertEqual(listActiveObj["active_todo_count"] as? Int, 1)
        XCTAssertEqual(listActiveObj["suggested_count"] as? Int, 1)
        XCTAssertEqual(listActiveObj["completed_count"] as? Int, 1)
        XCTAssertEqual((listActiveObj["todos"] as? [[String: Any]])?.count, 2)

        // Complete via tool
        let completeResp = PersonalTodoToolService.execute(
            toolName: PersonalTodoToolCatalog.completeToolName,
            arguments: #"{"id":"\#(todoId)","result_summary":"已发给财务复核"}"#,
            conversationId: nil,
            store: store
        )
        let completeObj = try XCTUnwrap(ChatToolCallParsing.jsonObject(completeResp))
        XCTAssertEqual(completeObj["ok"] as? Bool, true)
        XCTAssertEqual(completeObj["status"] as? String, "completed")

        // Verify disk atomic persistence across fresh store instance
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let reloaded = PersonalTodoStore(storageFileURL: fileURL)
        XCTAssertEqual(reloaded.list().count, 3)
        let reloadedTodo = try XCTUnwrap(reloaded.findById(todoId))
        XCTAssertTrue(reloadedTodo.isDoneBucket)
        XCTAssertEqual(reloadedTodo.resultSummary, "已发给财务复核")
    }

    func testTaskInboxProjectionFiltersNoiseAndUpdatesBadgeSynchronously() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("InboxProjection-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PersonalTodoStore(storageFileURL: dir.appendingPathComponent("todos.json"))

        let activeTodo = try store.add(title: "联系设计师确认首屏配色", kind: .todo)
        _ = try store.add(title: "复盘本周睡眠数据", note: "连续三天晚于 1 点", kind: .suggested)
        _ = try store.add(title: "已完成年度体检预约", kind: .done, resultSummary: "周六上午 9:00")

        let noisyRunning = AmberUnifiedTaskItem(
            id: "cloud:bad-placeholder",
            title: "生成回复",
            subtitle: "generation · terminal · cleanup",
            statusText: "运行中",
            phase: .running,
            ownership: .delegated,
            source: .cloudTask("bad-placeholder")
        )
        let validFailed = AmberUnifiedTaskItem(
            id: "cloud:real-task",
            title: "监控官网库存变化",
            subtitle: "Socket timeout has expired [url=https://example.com]",
            statusText: "失败",
            phase: .timedOutOrFailedTerminal,
            ownership: .delegated,
            source: .cloudTask("real-task")
        )
        let groups = AmberUnifiedTaskBuilder.Groups(
            needsAttention: [validFailed],
            running: [noisyRunning],
            scheduled: [],
            recent: []
        )

        let p1 = PersonalTasksInboxBuilder.buildProjection(todoState: store.state, unifiedGroups: groups)
        XCTAssertEqual(p1.activeItems.count, 2, "Placeholder '生成回复' must be filtered out")
        XCTAssertEqual(p1.suggestedItems.count, 1)
        XCTAssertEqual(p1.recentDoneItems.count, 1)
        XCTAssertEqual(p1.badgeCount, 2)
        XCTAssertEqual(p1.needsAttentionCount, 1)

        // Raw debug noise must never leak into external subtitle
        let failedEntry = try XCTUnwrap(p1.activeItems.first(where: { $0.id == "cloud:real-task" }))
        XCTAssertFalse(failedEntry.subtitle?.lowercased().contains("socket timeout") ?? false)
        XCTAssertFalse(failedEntry.subtitle?.contains("https://") ?? false)

        // Check off active personal todo -> badge decrements immediately
        _ = store.toggleCompleted(id: activeTodo.id)
        let p2 = PersonalTasksInboxBuilder.buildProjection(todoState: store.state, unifiedGroups: groups)
        XCTAssertEqual(p2.badgeCount, 1)
        XCTAssertEqual(p2.recentDoneItems.count, 2)

        // Swipe left to dismiss residual failed external task -> badge goes to 0
        _ = store.dismissExternal("cloud:real-task")
        let p3 = PersonalTasksInboxBuilder.buildProjection(todoState: store.state, unifiedGroups: groups)
        XCTAssertEqual(p3.badgeCount, 0)
        XCTAssertEqual(p3.activeItems.count, 0)

        // Clear completed cleans recap
        let cleared = store.clearCompleted(completedExternalIdsToDismiss: p3.completedExternalIdsInView)
        XCTAssertEqual(cleared, 2)
        let p4 = PersonalTasksInboxBuilder.buildProjection(todoState: store.state, unifiedGroups: groups)
        XCTAssertTrue(p4.recentDoneItems.isEmpty)
    }

    // MARK: - 3. AgentNotesStore, leave_note, Projection & Markdown Cleaning

    func testAgentNotesStorePersistenceIdempotencyAndLeaveNoteTool() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("NotesStoreTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let notesFile = dir.appendingPathComponent("agent_notes.json")
        let botsFile = dir.appendingPathComponent("bots.json")

        var nowMs: Int64 = 1_750_000_000_000
        let notesStore = AgentNotesStore(storageFileURL: notesFile, clock: {
            nowMs += 1_000
            return nowMs
        })
        let botStore = SpecialistBotStore(storageURL: botsFile)
        let financeBot = try botStore.create(
            name: "管钱助手",
            instructions: "帮我记账和分析消费",
            avatarEmoji: "💰",
            tagline: "预算追踪"
        )

        // Specialist bot leaves a note
        let botResp = LeaveNoteToolService.execute(
            arguments: #"{"title":"**本周餐饮超支**","body":"**摘要**: 本周外卖支出 `¥680`，比预算高出 20%。详见 [消费清单](https://example.com/list)。"}"#,
            conversationId: financeBot.conversationId,
            notesStore: notesStore,
            specialistBotStore: botStore
        )
        let botObj = try XCTUnwrap(ChatToolCallParsing.jsonObject(botResp))
        XCTAssertEqual(botObj["ok"] as? Bool, true)

        // Idempotent wake note must not duplicate or resurrect after archive
        let wakeNote = try notesStore.add(
            title: "晨间天气提醒",
            body: "今天有小雨，记得带伞。",
            authorName: "Amber",
            sourceKind: .cron,
            id: "wake:morning:run-1"
        )
        XCTAssertTrue(notesStore.archive(wakeNote.id))
        let retried = try notesStore.add(
            title: "晨间天气提醒",
            body: "今天有小雨，记得带伞。",
            authorName: "Amber",
            sourceKind: .cron,
            id: "wake:morning:run-1"
        )
        XCTAssertEqual(retried.id, wakeNote.id)
        XCTAssertTrue(retried.archived, "Archived note must never resurrect on retry")

        // Reload from disk
        let reloaded = AgentNotesStore(storageFileURL: notesFile)
        XCTAssertEqual(reloaded.listActive().count, 1)
        let botNote = try XCTUnwrap(reloaded.listActive().first)
        XCTAssertEqual(botNote.authorName, "管钱助手")
        XCTAssertEqual(botNote.authorAvatarEmoji, "💰")
        XCTAssertFalse(botNote.isMainPersona)

        // Cloud proactive card projection + archive persistence
        let cloudEvent = MacGatewayCloudDialogueEvent(
            seq: 10,
            id: "evt-1",
            kind: .proactiveMessage,
            role: "assistant",
            text: "### 新版本发布\n- **版本**: `v2.4.0`\n- 查看 [Release Notes](https://github.com/example/repo)",
            topicId: "proactive:sig-1",
            proactive: MacGatewayCloudProactiveMeta(
                signalId: "sig-1",
                topicKey: "watchtower:repo",
                category: "EXTERNAL_SENSOR",
                title: "**Release 更新**",
                urgency: "normal",
                silent: false,
                sourceLabel: "网页监控",
                actions: ["act", "dismiss"],
                checkPrompt: nil
            ),
            createdAtMs: nowMs + 5_000
        )
        let projection = AgentNotesWallBuilder.buildProjection(
            notesState: reloaded.state,
            cloudProactiveEvents: [cloudEvent],
            mainPersonaName: "Amber",
            specialistBots: [financeBot]
        )
        XCTAssertEqual(projection.unreadCount, 2)
        // Newest unread cloud card promoted to focusNote, bot note in grid
        XCTAssertEqual(projection.focusNote?.id, "cloud:sig-1")
        XCTAssertEqual(projection.focusNote?.title, "Release 更新", "Markdown markers must be stripped from title")
        XCTAssertEqual(projection.gridNotes.count, 1)
        XCTAssertEqual(projection.gridNotes.first?.title, "本周餐饮超支")
        XCTAssertEqual(projection.gridNotes.first?.authorName, "管钱助手")

        // Archiving cloud card hides it permanently
        XCTAssertTrue(reloaded.archiveCloudCard("sig-1"))
        let afterArchive = AgentNotesWallBuilder.buildProjection(
            notesState: reloaded.state,
            cloudProactiveEvents: [cloudEvent],
            mainPersonaName: "Amber",
            specialistBots: [financeBot]
        )
        XCTAssertEqual(afterArchive.unreadCount, 1)
        XCTAssertEqual(afterArchive.focusNote?.authorName, "管钱助手")
        XCTAssertTrue(afterArchive.gridNotes.isEmpty)
    }

    func testNoteMarkdownPreviewCleaningNeverLeaksRawSyntax() {
        let raw = """
        ### 今日要点
        > **摘要**: 已核对 `GTA VI` 发售日，详见 [官方公告](https://rockstargames.com/news) 与 ![封面图](https://img.example/a.png)。
        - [x] 已整理 *核心时间线*
        - [ ] 待补充 ~~旧传闻~~
        - 普通条目与 ***重要提示***
        ```json
        {"status":"ok"}
        ```
        """
        let preview = AgentNoteMarkdownFormatter.previewAttributedString(from: raw)
        let plain = String(preview.characters)

        XCTAssertFalse(plain.contains("**"), "Raw bold markers must not leak: \(plain)")
        XCTAssertFalse(plain.contains("###"), "Raw heading markers must not leak: \(plain)")
        XCTAssertFalse(plain.contains("```"), "Raw code fence markers must not leak: \(plain)")
        XCTAssertFalse(plain.contains("`"), "Raw inline code backticks must not leak: \(plain)")
        XCTAssertFalse(plain.contains("https://rockstargames.com"), "Raw link URL must not leak: \(plain)")
        XCTAssertFalse(plain.contains("~~"), "Raw strikethrough markers must not leak: \(plain)")

        XCTAssertTrue(plain.contains("今日要点"))
        XCTAssertTrue(plain.contains("摘要: 已核对 GTA VI 发售日"))
        XCTAssertTrue(plain.contains("官方公告"))
        XCTAssertTrue(plain.contains("✓ 已整理 核心时间线"))
        XCTAssertTrue(plain.contains("○ 待补充 旧传闻"))
        XCTAssertTrue(plain.contains("• 普通条目与 重要提示"))

        let strippedTitle = AgentNoteMarkdownFormatter.stripMarkdownSyntax("### **摘要**: [测试标题](https://example.com)")
        XCTAssertEqual(strippedTitle, "摘要: 测试标题")
    }

    func testLocalAndCloudDetailKeepOriginalMarkdownWhileTitlesAreClean() throws {
        let markdown = """
            - 清单
              - **子项**

            ```swift
              let id = "a143bc82-dd4c-433f-9036-ec25a924022f"
            ```
            """
        let notes = AgentNotesStore(storageFileURL: nil)
        try notes.add(title: "### **本地便签**", body: markdown, authorName: "Amber", id: "local")
        let cloud = MacGatewayCloudDialogueEvent(
            seq: 1, id: "cloud-event", kind: .proactiveMessage, role: "assistant", text: markdown, topicId: "proactive:cloud-event"
        )
        let projection = AgentNotesWallBuilder.buildProjection(notesState: notes.state, cloudProactiveEvents: [cloud])
        XCTAssertEqual(projection.findById("note:local")?.title, "本地便签")
        XCTAssertEqual(projection.findById("note:local")?.body, markdown)
        XCTAssertEqual(projection.findById("cloud:cloud-event")?.body, markdown)
    }

    func testArchivedExplicitNoteDoesNotReturnAfterEvictionAndRestart() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notes.json")
        let store = AgentNotesStore(storageFileURL: file)
        try store.add(title: "原便签", body: "内容", authorName: "Amber", id: "archived")
        XCTAssertTrue(store.archive("archived"))
        for index in 0..<AgentNotesStore.maxStoredNotes {
            try store.add(title: "新便签", body: "内容", authorName: "Amber", id: "note-\(index)")
        }
        let reopened = AgentNotesStore(storageFileURL: file)
        XCTAssertNil(reopened.findById("archived"))
        let revision = reopened.revision
        let retry = try reopened.add(title: "重新投递", body: "内容", authorName: "Amber", id: "archived")
        XCTAssertTrue(retry.archived)
        XCTAssertEqual(reopened.revision, revision)
        XCTAssertFalse(reopened.listActive().contains { $0.id == "archived" })
    }

    // MARK: - 4. UI Contracts & Settings Wiring

    func testTabLabelsAndIronRulesWiring() throws {
        XCTAssertEqual(AmberDuetModeTab.chat.title, "对话")
        XCTAssertEqual(AmberDuetModeTab.tasks.title, "任务")
        XCTAssertEqual(AmberDuetModeTab.hubs.title, "动态")

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let tasksSource = try String(
            contentsOf: root.appendingPathComponent("iosApp/PersonalInbox/PersonalTasksInboxView.swift"),
            encoding: .utf8
        )
        let notesSource = try String(
            contentsOf: root.appendingPathComponent("iosApp/PersonalInbox/PersonalNotesWallView.swift"),
            encoding: .utf8
        )
        let memorySettingsSource = try String(
            contentsOf: root.appendingPathComponent("iosApp/MemoryOverviewView.swift"),
            encoding: .utf8
        )
        let settingsHomeSource = try String(
            contentsOf: root.appendingPathComponent("iosApp/Settings/SettingsHomeView.swift"),
            encoding: .utf8
        )

        // Tasks iron rules: no sparkles, no TextField quick-add, no developer debug link
        XCTAssertFalse(tasksSource.contains("\"sparkles\""), "Tasks panel must never use sparkles icon")
        XCTAssertFalse(tasksSource.contains("TextField("), "Tasks panel must not include top manual todo TextField")
        XCTAssertTrue(tasksSource.contains("待办、建议与回顾"))
        XCTAssertTrue(tasksSource.contains("进行中与待办"))
        XCTAssertTrue(tasksSource.contains("为你发现"))
        XCTAssertTrue(tasksSource.contains("最近做过"))

        // Notes wall iron rules: no sparkles, no Toggle/TextField config forms, uses AmberMarkdownView in detail
        XCTAssertFalse(notesSource.contains("\"sparkles\""), "Notes wall must never use sparkles icon")
        XCTAssertFalse(notesSource.contains("Toggle("), "Notes wall main surface must have zero settings toggles")
        XCTAssertTrue(notesSource.contains("主动留言与发现"))
        XCTAssertTrue(notesSource.contains("AmberMarkdownView(markdown:"))

        // Settings wiring
        XCTAssertTrue(memorySettingsSource.contains("IOSDisplayPreferenceKeys.injectCurrentTimePerTurn"))
        XCTAssertTrue(memorySettingsSource.contains("每轮注入当前时间"))
        XCTAssertTrue(settingsHomeSource.contains("主动任务与定时"))
        XCTAssertTrue(settingsHomeSource.contains(".proactiveAutomationSettings"))
    }

    func testTasksAndNotesDirectionalSlideTransitionPolicyAndComposerWiring() throws {
        XCTAssertEqual(AmberDuetPanelTransitionPolicy.direction(from: .tasks, to: .hubs), .forward)
        XCTAssertEqual(AmberDuetPanelTransitionPolicy.direction(from: .hubs, to: .tasks), .backward)
        XCTAssertEqual(AmberDuetPanelTransitionPolicy.direction(from: .chat, to: .tasks), .none)
        XCTAssertEqual(AmberDuetPanelTransitionPolicy.direction(from: .chat, to: .hubs), .none)
        XCTAssertEqual(AmberDuetPanelTransitionPolicy.direction(from: .tasks, to: .tasks), .none)

        // Intrinsic edges guarantee tasks->hubs enters from trailing & exits to leading,
        // and hubs->tasks enters from leading & exits to trailing (even across rapid reversals).
        XCTAssertEqual(AmberDuetPanelTransitionPolicy.slideEdge(for: .tasks), .leading)
        XCTAssertEqual(AmberDuetPanelTransitionPolicy.slideEdge(for: .hubs), .trailing)

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let composerSource = try String(
            contentsOf: root.appendingPathComponent("iosApp/Chat/Composer/ChatViewComposer.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(composerSource.contains("AmberDuetSlidingPanels(selection: composerState.activeDuetTab)"))
        XCTAssertTrue(composerSource.contains("AmberDuetPanelTransitionPolicy.transition("))
    }

    func testDismissedCloudProactiveCardNeverResurrectsAcrossResyncAndLegacyEventsAvoidJanFirst() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("NotesResyncTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let notesFile = dir.appendingPathComponent("agent_notes.json")
        let suite = "NotesResync-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let notesStore = AgentNotesStore(storageFileURL: notesFile)
        let gateway = MacGatewayStore(defaults: defaults)
        gateway.onDismissedProactiveSignalIdsReceived = { ids in
            _ = notesStore.mergeArchivedCloudSignalIds(ids)
        }

        let legacyEvent = MacGatewayCloudDialogueEvent(
            seq: 18,
            id: "proactive:brief_2026-11-29",
            kind: .proactiveMessage,
            role: "assistant",
            text: "早安！今日（2026-11-29）共有 1 场日程安排。",
            topicId: "proactive:brief_2026-11-29",
            proactive: MacGatewayCloudProactiveMeta(
                signalId: "brief_2026-11-29",
                topicKey: "cron:morning_briefing:2026-11-29",
                category: "CLOCK_CRON",
                title: "晨间 Pulse 简报 · 2026-11-29"
            ),
            createdAtMs: nil
        )
        let prepEvent = MacGatewayCloudDialogueEvent(
            seq: 25,
            id: "proactive:prep_ev_abc123",
            kind: .proactiveMessage,
            role: "assistant",
            text: "会前要点：1. 明确今日议程",
            topicId: "proactive:prep_ev_abc123",
            proactive: MacGatewayCloudProactiveMeta(
                signalId: "prep_ev_abc123",
                topicKey: "prep:event:abc123",
                category: "EXTERNAL_SENSOR",
                title: "会前主动准备 · Q2/Q5背屏 AI应用卡日会"
            ),
            createdAtMs: 1_796_000_000_000
        )

        _ = gateway.ingestCloudDialogueEventsPage(
            MacGatewayCloudDialogueEventsPage(items: [legacyEvent, prepEvent], nextCursor: 25),
            requestedAfter: 0
        )

        // Legacy event without createdAtMs must keep createdAtMs == 0 (never event.seq -> "1/1").
        let initial = AgentNotesWallBuilder.buildProjection(
            notesState: notesStore.state,
            cloudProactiveEvents: gateway.cloudDialogueEvents
        )
        XCTAssertEqual(initial.focusNote?.rawId, "prep_ev_abc123")
        let legacyEntry = try XCTUnwrap(initial.gridNotes.first(where: { $0.rawId == "brief_2026-11-29" }))
        XCTAssertEqual(legacyEntry.createdAtMs, 0)
        XCTAssertEqual(PersonalTasksInboxBuilder.formatRelativeTaskTime(timestampMs: legacyEntry.createdAtMs), "")

        // Server dismissal tombstone on an otherwise empty poll page prunes cached card and persists tombstone.
        let didMutate = gateway.ingestCloudDialogueEventsPage(
            MacGatewayCloudDialogueEventsPage(
                items: [],
                nextCursor: 25,
                dismissedProactiveSignalIds: ["prep_ev_abc123"]
            ),
            requestedAfter: 25
        )
        XCTAssertTrue(didMutate)
        XCTAssertFalse(gateway.cloudDialogueEvents.contains(where: { $0.proactiveSignalId == "prep_ev_abc123" }))

        // Even if a replay page re-delivers the dismissed event, it never resurrects locally or after disk reload.
        _ = gateway.ingestCloudDialogueEventsPage(
            MacGatewayCloudDialogueEventsPage(
                items: [prepEvent],
                nextCursor: 25,
                dismissedProactiveSignalIds: ["prep_ev_abc123"]
            ),
            requestedAfter: 0
        )
        let reloadedNotes = AgentNotesStore(storageFileURL: notesFile)
        let afterResync = AgentNotesWallBuilder.buildProjection(
            notesState: reloadedNotes.state,
            cloudProactiveEvents: [legacyEvent, prepEvent]
        )
        XCTAssertNil(afterResync.findById("cloud:prep_ev_abc123"), "已删除的主动留言重新同步后不得复活")
        XCTAssertEqual(afterResync.focusNote?.rawId, "brief_2026-11-29")
    }

    func testBranchMutationLockReleasesAndClearsPendingBanner() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BranchLockTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "BranchLock-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = IOSConversationStore(baseDirectory: dir)
        await store.bootstrap()
        let conv = try XCTUnwrap(store.currentConversation)
        let msg1 = UIMessage.companion.user(prompt: "第一条消息")
        let msg2 = UIMessage.companion.assistant(prompt: "第二条回复")
        let saved = await store.save(messages: [msg1, msg2], to: conv.id)
        XCTAssertTrue(saved)

        // Unbalanced finishMessageSnapshotWrite must never underflow below 0 and wedge beginBranchMutation.
        store.finishMessageSnapshotWrite(to: conv.id)
        XCTAssertEqual(store.messageSnapshotWriteCounts[conv.id.toHexDashString(), default: 0], 0)

        let viewModel = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), autoGenerateResponses: false)
        viewModel.conversationStore = store
        viewModel.reloadFromStore(reason: .initialLoad)

        // Simulate a transient busy rejection banner from overlapping mutations.
        viewModel.configurationError = IOSConversationStore.messageMutationPendingMessage
        viewModel.deleteMessage(atMessageIndex: 1)

        // Wait for async deletion task to settle.
        for _ in 0..<50 {
            if store.currentMessages.count == 1 && !store.isMessageMutationInProgress(for: conv.id) {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(store.isMessageMutationInProgress(for: conv.id))
        XCTAssertEqual(store.currentMessages.count, 1)
        XCTAssertNil(viewModel.configurationError, "消息更改完成后不得继续残留『正在保存消息更改』提示")
    }

    func testDeletingLegacyFragmentedVoiceUserBubblesSucceedsConsecutivelyAndPersistsAcrossRestart() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceFragmentDeleteTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "VoiceFragmentDelete-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = IOSConversationStore(baseDirectory: dir)
        await store.bootstrap()
        let conv = try XCTUnwrap(store.currentConversation)

        // Legacy pre-call-card fragmented voice-mode user bubbles (no voiceCall metadata)
        let frag1 = UIMessage.companion.user(prompt: "喂")
        let frag2 = UIMessage.companion.user(prompt: "嗯")
        let frag3 = UIMessage.companion.user(prompt: "那个")
        let keepUser = UIMessage.companion.user(prompt: "帮我整理今天的安排")
        let keepAssistant = UIMessage.companion.assistant(prompt: "好的，已为你整理。")
        let seeded = await store.save(messages: [frag1, frag2, frag3, keepUser, keepAssistant], to: conv.id)
        XCTAssertTrue(seeded)

        let viewModel = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), autoGenerateResponses: false)
        viewModel.conversationStore = store
        viewModel.reloadFromStore(reason: .initialLoad)

        // Also append one fresh voice fragment whose async persistMessages is still in flight,
        // then delete all fragmented voice bubbles back-to-back without waiting.
        let inFlightFragId = try XCTUnwrap(viewModel.appendRealtimeVoiceTranscriptMessage(role: .user, text: "啊"))

        viewModel.deleteMessage(messageId: ChatMessageProjector.messageId(for: frag1))
        viewModel.deleteMessage(messageId: ChatMessageProjector.messageId(for: frag2))
        viewModel.deleteMessage(messageId: ChatMessageProjector.messageId(for: frag3))
        viewModel.deleteMessage(messageId: inFlightFragId)

        for _ in 0..<100 {
            if viewModel.messages.count == 2 && !store.isMessageMutationInProgress(for: conv.id) {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertNil(viewModel.configurationError, "连续删除旧语音碎片气泡不得触发『正在保存消息更改』提示")
        XCTAssertNil(store.lastUserVisibleError, "连续删除旧语音碎片气泡不得触发保存冲突弹窗")
        XCTAssertEqual(viewModel.messages.map { $0.toText() }, ["帮我整理今天的安排", "好的，已为你整理。"])

        // Simulate App restart and verify deleted voice fragments never resurrect.
        let restartedStore = IOSConversationStore(baseDirectory: dir)
        await restartedStore.bootstrap()
        XCTAssertEqual(
            restartedStore.currentMessages.map { $0.toText() },
            ["帮我整理今天的安排", "好的，已为你整理。"],
            "重启 App 后已删除的旧语音碎片气泡不得复活"
        )
    }
}

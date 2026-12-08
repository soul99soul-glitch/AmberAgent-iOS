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
        let cleared = store.clearCompleted(completedExternalIdsToDismiss: p3.completedExternalIdsToDismiss)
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
            specialistBots: [financeBot],
            nowMs: nowMs + 10_000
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
            specialistBots: [financeBot],
            nowMs: nowMs + 10_000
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
            cloudProactiveEvents: gateway.cloudDialogueEvents,
            nowMs: 1_796_000_060_000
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
            cloudProactiveEvents: [legacyEvent, prepEvent],
            nowMs: 1_796_000_060_000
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

    // MARK: - 5. P0-B Tasks Time Window & P0-D Notes Wall Expiration

    func testTaskInboxProjectionAppliesTimeWindowsAndLimits() throws {
        XCTAssertEqual(TaskInboxProjection.recentDoneCompactLimit, 3)

        let nowMs: Int64 = 1_796_436_000_000 // 2026-12-05
        let dayMs: Int64 = 86_400_000
        let dateAt: (Int64) -> Date = { offsetDays in
            Date(timeIntervalSince1970: TimeInterval(nowMs - offsetDays * dayMs) / 1_000)
        }

        // ① Personal completed items: 8d old hidden unless pinned; 5d old kept.
        var todoItems: [PersonalTodoItem] = [
            PersonalTodoItem(
                id: "todo-active",
                title: "提交本周复盘",
                kind: .todo,
                createdAtMs: nowMs - 20 * dayMs,
                updatedAtMs: nowMs - 20 * dayMs
            ),
            PersonalTodoItem(
                id: "done-8d-unpinned",
                title: "八天前完成的普通项",
                kind: .done,
                completed: true,
                pinned: false,
                createdAtMs: nowMs - 9 * dayMs,
                updatedAtMs: nowMs - 8 * dayMs,
                completedAtMs: nowMs - 8 * dayMs
            ),
            PersonalTodoItem(
                id: "done-8d-pinned",
                title: "八天前完成的置顶项",
                kind: .done,
                completed: true,
                pinned: true,
                createdAtMs: nowMs - 9 * dayMs,
                updatedAtMs: nowMs - 8 * dayMs,
                completedAtMs: nowMs - 8 * dayMs
            ),
            PersonalTodoItem(
                id: "done-5d",
                title: "五天前完成的项",
                kind: .done,
                completed: true,
                pinned: false,
                createdAtMs: nowMs - 5 * dayMs,
                updatedAtMs: nowMs - 5 * dayMs,
                completedAtMs: nowMs - 5 * dayMs
            ),
        ]

        // ③ 9 recent suggestions (mix of .suggested & intentCandidate) + 1 old (8d) suggestion -> max 5 visible, 8d hidden.
        for idx in 1...6 {
            todoItems.append(
                PersonalTodoItem(
                    id: "sug-recent-\(idx)",
                    title: "近期建议 \(idx)",
                    kind: .suggested,
                    createdAtMs: nowMs - Int64(idx) * 3_600_000,
                    updatedAtMs: nowMs - Int64(idx) * 3_600_000
                )
            )
        }
        todoItems.append(
            PersonalTodoItem(
                id: "sug-old-8d",
                title: "八天前的旧建议",
                kind: .suggested,
                createdAtMs: nowMs - 8 * dayMs,
                updatedAtMs: nowMs - 8 * dayMs
            )
        )

        let intentCandidates: [AmberIntentCandidate] = [
            AmberIntentCandidate(
                id: "ic-1",
                title: "意图建议 1",
                sourceQuote: "回头看看",
                suggestedKind: .actionTodo,
                suggestedPrompt: "检查",
                createdAt: dateAt(1)
            ),
            AmberIntentCandidate(
                id: "ic-2",
                title: "意图建议 2",
                sourceQuote: "下周处理",
                suggestedKind: .actionTodo,
                suggestedPrompt: "检查",
                createdAt: dateAt(2)
            ),
            AmberIntentCandidate(
                id: "ic-3",
                title: "意图建议 3",
                sourceQuote: "再确认一下",
                suggestedKind: .actionTodo,
                suggestedPrompt: "检查",
                createdAt: dateAt(3)
            ),
            AmberIntentCandidate(
                id: "ic-old-8d",
                title: "八天前的意图建议",
                sourceQuote: "旧对话",
                suggestedKind: .actionTodo,
                suggestedPrompt: "检查",
                createdAt: dateAt(8)
            ),
        ]

        // ② External tasks: 35d failed hidden; 5d failed kept; 2d completed kept; 4d completed hidden; running & waiting unaffected.
        let oldFailedCloud = AmberUnifiedTaskItem(
            id: "cloud:failed-11-1",
            title: "十一月一号失败的云端任务",
            subtitle: "执行失败",
            statusText: "失败",
            phase: .needsAttention,
            ownership: .delegated,
            updatedAt: dateAt(0),
            terminalAt: dateAt(35),
            source: .cloudTask("failed-11-1")
        )
        let recentFailedCloud = AmberUnifiedTaskItem(
            id: "cloud:failed-5d",
            title: "五天前失败的云端任务",
            subtitle: "超时",
            statusText: "失败",
            phase: .timedOutOrFailedTerminal,
            ownership: .delegated,
            updatedAt: dateAt(5),
            source: .cloudTask("failed-5d")
        )
        let waitingApproval = AmberUnifiedTaskItem(
            id: "mac:waiting-10d",
            title: "等待确认的旧审批",
            subtitle: "待确认",
            statusText: "执行中断",
            phase: .needsAttention,
            ownership: .delegated,
            updatedAt: dateAt(10),
            decisionPrompt: "是否继续执行？",
            source: .gatewayBoardItem("waiting-10d")
        )
        let runningLong = AmberUnifiedTaskItem(
            id: "cloud:running-10d",
            title: "长期运行中的任务",
            subtitle: "执行中",
            statusText: "进行中",
            phase: .running,
            ownership: .delegated,
            updatedAt: dateAt(10),
            source: .cloudTask("running-10d")
        )
        let doneTwoDays = AmberUnifiedTaskItem(
            id: "cloud:done-2d",
            title: "两天前成功的外部任务",
            subtitle: "已完成",
            statusText: "已完成",
            phase: .completed,
            ownership: .delegated,
            updatedAt: dateAt(2),
            resultText: "已完成汇总",
            source: .cloudTask("done-2d")
        )
        let doneFourDays = AmberUnifiedTaskItem(
            id: "cloud:done-4d",
            title: "四天前成功的外部任务",
            subtitle: "已完成",
            statusText: "已完成",
            phase: .completed,
            ownership: .delegated,
            updatedAt: dateAt(0),
            terminalAt: dateAt(4),
            resultText: "已完成汇总",
            source: .cloudTask("done-4d")
        )
        let cancelled = [7, 8].map { days in
            AmberUnifiedTaskItem(
                id: "cloud:cancelled-\(days)d",
                title: "已取消的云端任务 \(days)",
                subtitle: "已停止",
                statusText: "已取消",
                phase: .cancelled,
                ownership: .delegated,
                updatedAt: dateAt(0),
                terminalAt: dateAt(Int64(days)),
                source: .cloudTask("cancelled-\(days)d")
            )
        }

        let groups = AmberUnifiedTaskBuilder.Groups(
            needsAttention: [oldFailedCloud, recentFailedCloud, waitingApproval],
            running: [runningLong],
            scheduled: [],
            recent: [doneTwoDays, doneFourDays] + cancelled
        )

        let projection = PersonalTasksInboxBuilder.buildProjection(
            todoState: PersonalTodoState(items: todoItems),
            intentCandidates: intentCandidates,
            unifiedGroups: groups,
            nowMs: nowMs
        )

        // ① Personal completed window & pinned exemption
        let doneIds = Set(projection.recentDoneItems.map(\.rawId))
        XCTAssertFalse(doneIds.contains("done-8d-unpinned"))
        XCTAssertTrue(doneIds.contains("done-8d-pinned"))
        XCTAssertTrue(doneIds.contains("done-5d"))

        // ② External task windows
        let activeIds = Set(projection.activeItems.map(\.id))
        XCTAssertFalse(activeIds.contains("cloud:failed-11-1"))
        XCTAssertTrue(activeIds.contains("cloud:failed-5d"))
        XCTAssertTrue(activeIds.contains("mac:waiting-10d"))
        XCTAssertTrue(activeIds.contains("cloud:running-10d"))
        XCTAssertTrue(doneIds.contains("cloud:done-2d"))
        XCTAssertFalse(doneIds.contains("cloud:done-4d"))
        XCTAssertTrue(doneIds.contains("cloud:cancelled-7d"))
        XCTAssertFalse(doneIds.contains("cloud:cancelled-8d"))
        XCTAssertEqual(projection.completedExternalIdsToDismiss, ["cloud:done-2d", "cloud:done-4d"])
        let onlyHiddenCompletion = PersonalTasksInboxBuilder.buildProjection(
            todoState: PersonalTodoState(),
            unifiedGroups: .init(recent: [doneFourDays]),
            nowMs: nowMs
        )
        XCTAssertTrue(onlyHiddenCompletion.recentDoneItems.isEmpty)
        XCTAssertTrue(onlyHiddenCompletion.hasCompletedToClear)

        // ③ Suggestions capped at 5 and 8d old hidden
        XCTAssertEqual(projection.suggestedItems.count, 5)
        XCTAssertFalse(projection.suggestedItems.contains { $0.rawId == "sug-old-8d" || $0.rawId == "ic-old-8d" })

        // ④ Filtering a terminal failure only changes which cards are visible.
        XCTAssertEqual(projection.activeItems.count, 4) // todo-active + failed-5d + waiting-10d + running-10d
        XCTAssertEqual(projection.badgeCount, 5)
        XCTAssertEqual(projection.needsAttentionCount, 3)
    }

    func testAgentNotesWallProjectionExpiresStaleCloudCardsAndPreservesPinnedAndLocalNotes() throws {
        let nowMs: Int64 = 1_796_436_000_000
        let hourMs: Int64 = 3_600_000
        let dayMs: Int64 = 86_400_000

        // Verify MacGatewayCloudProactiveMeta backward/forward Codable compatibility for expiresAtMs.
        let legacyMetaJSON = Data(#"{"signalId":"s1","topicKey":"prep:event:1","category":"EXTERNAL_SENSOR","title":"旧卡"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(MacGatewayCloudProactiveMeta.self, from: legacyMetaJSON)
        XCTAssertNil(decodedLegacy.expiresAtMs)

        let freshMetaJSON = Data(#"{"signalId":"s2","topicKey":"prep:event:2","category":"EXTERNAL_SENSOR","title":"新卡","expiresAtMs":1796440000000}"#.utf8)
        let decodedFresh = try JSONDecoder().decode(MacGatewayCloudProactiveMeta.self, from: freshMetaJSON)
        XCTAssertEqual(decodedFresh.expiresAtMs, 1_796_440_000_000)

        // 3 legacy prep:event cards created 15–18h ago with no expiresAtMs -> 0 visible, unreadCount == 0.
        let stalePrepEvents: [MacGatewayCloudDialogueEvent] = [15, 16, 18].enumerated().map { idx, hoursAgo in
            MacGatewayCloudDialogueEvent(
                seq: Int64(10 + idx),
                id: "evt-prep-\(idx)",
                kind: .proactiveMessage,
                role: "assistant",
                text: "会前准备要点 \(idx)",
                topicId: "proactive:prep-\(idx)",
                proactive: MacGatewayCloudProactiveMeta(
                    signalId: "prep-\(idx)",
                    topicKey: "prep:event:sig-\(idx)",
                    category: "EXTERNAL_SENSOR",
                    title: "会前准备 · 背屏日会 \(idx)",
                    expiresAtMs: nil
                ),
                createdAtMs: nowMs - Int64(hoursAgo) * hourMs
            )
        }

        let emptyWall = AgentNotesWallBuilder.buildProjection(
            notesState: AgentNotesState(),
            cloudProactiveEvents: stalePrepEvents,
            nowMs: nowMs
        )
        XCTAssertNil(emptyWall.focusNote)
        XCTAssertTrue(emptyWall.gridNotes.isEmpty)
        XCTAssertEqual(emptyWall.unreadCount, 0)

        // Pinning 1 of the 3 stale prep cards keeps that 1 card visible.
        let pinnedState = AgentNotesState(pinnedCloudSignalIds: ["prep-1"])
        let pinnedWall = AgentNotesWallBuilder.buildProjection(
            notesState: pinnedState,
            cloudProactiveEvents: stalePrepEvents,
            nowMs: nowMs
        )
        XCTAssertEqual(pinnedWall.focusNote?.rawId, "prep-1")
        XCTAssertTrue(pinnedWall.gridNotes.isEmpty)
        XCTAssertEqual(pinnedWall.unreadCount, 1)

        // Future expiresAtMs stays visible; expired expiresAtMs hidden; 8d normal cloud card hidden; 10d local note kept.
        let futureCard = MacGatewayCloudDialogueEvent(
            seq: 20,
            id: "evt-future",
            kind: .proactiveMessage,
            role: "assistant",
            text: "即将开始的重要会议要点",
            topicId: "proactive:future",
            proactive: MacGatewayCloudProactiveMeta(
                signalId: "future-1",
                topicKey: "prep:event:future-1",
                category: "EXTERNAL_SENSOR",
                title: "即将开始的会议",
                expiresAtMs: nowMs + hourMs
            ),
            createdAtMs: nowMs - 3 * hourMs
        )
        let expiredCard = MacGatewayCloudDialogueEvent(
            seq: 21,
            id: "evt-expired",
            kind: .proactiveMessage,
            role: "assistant",
            text: "已过期的晨报",
            topicId: "proactive:expired",
            proactive: MacGatewayCloudProactiveMeta(
                signalId: "expired-1",
                topicKey: "cron:morning_briefing:2026-12-04",
                category: "CLOCK_CRON",
                title: "昨日晨报",
                expiresAtMs: nowMs - 60_000
            ),
            createdAtMs: nowMs - 4 * hourMs
        )
        let eightDaysOldNormalCloud = MacGatewayCloudDialogueEvent(
            seq: 22,
            id: "evt-8d",
            kind: .proactiveMessage,
            role: "assistant",
            text: "八天前的普通云端动态",
            topicId: "proactive:old-8d",
            proactive: MacGatewayCloudProactiveMeta(
                signalId: "old-8d",
                topicKey: "watchtower:repo",
                category: "EXTERNAL_SENSOR",
                title: "八天前的动态",
                expiresAtMs: nil
            ),
            createdAtMs: nowMs - 8 * dayMs
        )
        let tenDaysAgoMs = nowMs - 10 * dayMs
        let oldLocalNote = AgentNoteItem(
            id: "local-10d",
            authorName: "Amber",
            isMainPersona: true,
            title: "十天前的本地便签",
            body: "这条本地便签应一直保留",
            createdAtMs: tenDaysAgoMs,
            read: false,
            sourceKind: .botNote
        )

        let mixedWall = AgentNotesWallBuilder.buildProjection(
            notesState: AgentNotesState(notes: [oldLocalNote]),
            cloudProactiveEvents: [futureCard, expiredCard, eightDaysOldNormalCloud],
            nowMs: nowMs
        )
        XCTAssertNotNil(mixedWall.findById("cloud:future-1"))
        XCTAssertNil(mixedWall.findById("cloud:expired-1"))
        XCTAssertNil(mixedWall.findById("cloud:old-8d"))
        XCTAssertNotNil(mixedWall.findById("note:local-10d"))
        XCTAssertEqual(mixedWall.unreadCount, 2)
    }

    func testAgentNotesWallProjectsPublicOpenLoopWithConversationIdAndHidesExpired() throws {
        let nowMs: Int64 = 1_796_436_000_000
        let hourMs: Int64 = 3_600_000
        let sourceConvId = UUID().uuidString.lowercased()

        let activeOpenLoop = MacGatewayCloudDialogueEvent(
            seq: 30,
            id: "proactive:ol-active",
            kind: .proactiveMessage,
            role: "assistant",
            text: "你问的北宋最后一个年号是靖康。",
            topicId: "openloop:1",
            conversationId: sourceConvId,
            proactive: MacGatewayCloudProactiveMeta(
                signalId: "ol-active",
                topicKey: "openloop:\(sourceConvId):1",
                category: "OPEN_LOOP",
                title: "北宋年号补上了",
                sourceLabel: "帮你补上",
                expiresAtMs: nowMs + 24 * hourMs
            ),
            createdAtMs: nowMs - hourMs,
            privateAudienceOnly: false
        )
        let expiredOpenLoop = MacGatewayCloudDialogueEvent(
            seq: 31,
            id: "proactive:ol-expired",
            kind: .proactiveMessage,
            role: "assistant",
            text: "已过期的旧新闻后续。",
            topicId: "openloop:2",
            conversationId: sourceConvId,
            proactive: MacGatewayCloudProactiveMeta(
                signalId: "ol-expired",
                topicKey: "openloop:\(sourceConvId):2",
                category: "OPEN_LOOP",
                title: "已过期的新闻后续",
                sourceLabel: "新闻后续",
                expiresAtMs: nowMs - 1_000
            ),
            createdAtMs: nowMs - 73 * hourMs,
            privateAudienceOnly: false
        )

        let projection = AgentNotesWallBuilder.buildProjection(
            notesState: AgentNotesState(),
            cloudProactiveEvents: [activeOpenLoop, expiredOpenLoop],
            nowMs: nowMs
        )

        let activeEntry = try XCTUnwrap(projection.findById("cloud:ol-active"))
        XCTAssertEqual(activeEntry.conversationId, sourceConvId)
        XCTAssertEqual(activeEntry.cloudEvent?.isWallEligibleFollowup, true)
        XCTAssertEqual(activeEntry.followupSourceLabel, "帮你补上")
        XCTAssertNil(projection.findById("cloud:ol-expired"))
        XCTAssertEqual(projection.unreadCount, 1)
    }

    func testAgentNotesWallCapsDisplayAtOnePlusTwelveAndRanksUnreadAheadOfRead() throws {
        let nowMs: Int64 = 1_796_436_000_000

        // 20 unread cards -> 1 focus + 12 grid = 13 displayed; unreadCount reflects displayed count (13).
        let twentyNotes: [AgentNoteItem] = (0..<20).map { idx in
            AgentNoteItem(
                id: "note-\(idx)",
                authorName: "Amber",
                isMainPersona: true,
                title: "动态 \(idx)",
                body: "正文 \(idx)",
                createdAtMs: nowMs - Int64(20 - idx) * 60_000,
                pinned: false,
                read: false,
                sourceKind: .botNote
            )
        }
        let cappedProjection = AgentNotesWallBuilder.buildProjection(
            notesState: AgentNotesState(notes: twentyNotes),
            nowMs: nowMs
        )
        XCTAssertEqual(cappedProjection.focusNote?.rawId, "note-19")
        XCTAssertEqual(cappedProjection.gridNotes.count, 12)
        XCTAssertEqual(cappedProjection.unreadCount, 13)

        // Ordering: pinned -> unread (newest first) -> read (newest first).
        // A newer read card must rank behind an older unread card.
        let pinnedRead = AgentNoteItem(
            id: "pinned-read",
            authorName: "Amber",
            isMainPersona: true,
            title: "置顶已读",
            body: "置顶",
            createdAtMs: nowMs - 10_000_000,
            pinned: true,
            read: true,
            sourceKind: .botNote
        )
        let newerRead = AgentNoteItem(
            id: "newer-read",
            authorName: "Amber",
            isMainPersona: true,
            title: "较新已读",
            body: "较新已读",
            createdAtMs: nowMs - 1_000,
            pinned: false,
            read: true,
            sourceKind: .botNote
        )
        let olderUnread = AgentNoteItem(
            id: "older-unread",
            authorName: "Amber",
            isMainPersona: true,
            title: "较旧未读",
            body: "较旧未读",
            createdAtMs: nowMs - 5_000_000,
            pinned: false,
            read: false,
            sourceKind: .botNote
        )
        let orderedProjection = AgentNotesWallBuilder.buildProjection(
            notesState: AgentNotesState(notes: [newerRead, olderUnread, pinnedRead]),
            nowMs: nowMs
        )
        XCTAssertEqual(orderedProjection.focusNote?.rawId, "pinned-read")
        XCTAssertEqual(orderedProjection.gridNotes.map(\.rawId), ["older-unread", "newer-read"])
        XCTAssertEqual(orderedProjection.unreadCount, 1)
    }

    func testPersonalTodoStoreCaptureContractSuppressionTombstonesCapAndProjectionHide() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TodoCaptureP1-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("todos.json")

        let dayMs: Int64 = 86_400_000
        var nowMs: Int64 = 1_796_436_000_000
        let store = PersonalTodoStore(storageFileURL: fileURL, clock: { nowMs })

        // ① 明确指令与进行中项重复时合并，条数不变，updatedAtMs 更新
        let active = try XCTUnwrap(store.capture("提醒我整理季度预算", bucket: .todo, sourceLabel: "语音通话", nowMs: nowMs))
        let originalUpdated = active.updatedAtMs
        nowMs += 60_000
        let merged = store.capture("整理季度预算", bucket: .todo, sourceLabel: "语音通话", nowMs: nowMs)
        XCTAssertNil(merged)
        XCTAssertEqual(store.list().count, 1)
        XCTAssertGreaterThan(store.list()[0].updatedAtMs, originalUpdated)

        // ② 明确指令与 3 天前的已完成项重复时照常新建；建议与 14 天内已完成项重复时返回 nil
        _ = store.setCompleted(id: active.id, completed: true)
        nowMs += 3 * dayMs
        let blockedSuggestion = store.capture("整理季度预算", bucket: .suggested, nowMs: nowMs)
        XCTAssertNil(blockedSuggestion)
        let recreatedTodo = store.capture("整理季度预算", bucket: .todo, nowMs: nowMs)
        XCTAssertNotNil(recreatedTodo)
        XCTAssertEqual(store.list().count, 2)

        // ③ 删除建议后屏蔽 30 天（30 天内建议返回 nil，且不导出给同步）
        let sug = try XCTUnwrap(store.capture("复盘下周行程安排", bucket: .suggested, nowMs: nowMs))
        _ = store.delete(id: sug.id)
        nowMs += 10 * dayMs
        XCTAssertNil(store.capture("复盘下周行程安排", bucket: .suggested, nowMs: nowMs))
        // Sync export never carries suppressedFingerprints, only items + tombstones.
        let exported = store.exportSyncItems(deviceId: "dev-1")
        XCTAssertTrue(exported.contains { $0.id == sug.id && $0.deletedAtMs != nil })
        // Explicit todo is unaffected by suppression.
        let explicitDespiteSuppress = store.capture("复盘下周行程安排", bucket: .todo, nowMs: nowMs)
        XCTAssertNotNil(explicitDespiteSuppress)

        // ④ 超过 7 天的建议在 commit 时被移除，并以墓碑形式出现在 exportSyncItems 中（不记为忽略）
        let agingSug = try XCTUnwrap(store.capture("核对季度差旅报销", bucket: .suggested, nowMs: nowMs))
        nowMs += 8 * dayMs
        _ = store.capture("查看下月团建方案", bucket: .suggested, nowMs: nowMs)
        XCTAssertFalse(store.list().contains { $0.id == agingSug.id })
        XCTAssertTrue(store.exportSyncItems(deviceId: "dev-1").contains { $0.id == agingSug.id && $0.deletedAtMs != nil })
        XCTAssertFalse(store.isSuppressed(TaskCaptureContract.fingerprint(agingSug.title), nowMs: nowMs))

        // ⑤ 写入 25 条建议后只存 20 条，超出部分写墓碑
        let capStore = PersonalTodoStore(storageFileURL: dir.appendingPathComponent("cap_todos.json"), clock: { nowMs })
        var createdIds: [String] = []
        for idx in 1...25 {
            nowMs += 1_000
            let item = try XCTUnwrap(capStore.capture("随口建议条目编号 \(idx)", bucket: .suggested, nowMs: nowMs))
            createdIds.append(item.id)
        }
        let remainingSuggestions = capStore.list().filter { $0.kind == .suggested }
        XCTAssertEqual(remainingSuggestions.count, 20)
        let capSync = capStore.exportSyncItems(deviceId: "dev-1")
        for evictedId in createdIds.prefix(5) {
            XCTAssertFalse(remainingSuggestions.contains { $0.id == evictedId })
            XCTAssertTrue(capSync.contains { $0.id == evictedId && $0.deletedAtMs != nil })
        }

        // ⑥ TaskInboxProjection 隐藏与进行中待办同指纹的意图候选
        let activeTodoItem = PersonalTodoItem(
            id: "todo-live-1",
            title: "跟进欧洲市场合规要求",
            kind: .todo,
            completed: false,
            createdAtMs: nowMs,
            updatedAtMs: nowMs
        )
        let matchingCandidate = AmberIntentCandidate(
            id: "cand-dup",
            title: "提醒我跟进欧洲市场合规要求",
            sourceQuote: "回头跟进欧洲市场合规要求",
            suggestedKind: .actionTodo,
            suggestedPrompt: "跟进",
            createdAt: Date(timeIntervalSince1970: Double(nowMs) / 1_000)
        )
        let distinctCandidate = AmberIntentCandidate(
            id: "cand-distinct",
            title: "查看下周国内油价调价窗口",
            sourceQuote: "顺便留意下下周国内油价调价窗口",
            suggestedKind: .scheduledWatch,
            suggestedPrompt: "留意",
            createdAt: Date(timeIntervalSince1970: Double(nowMs) / 1_000)
        )
        let projection = PersonalTasksInboxBuilder.buildProjection(
            todoState: PersonalTodoState(items: [activeTodoItem]),
            intentCandidates: [matchingCandidate, distinctCandidate],
            unifiedGroups: .init(),
            nowMs: nowMs
        )
        XCTAssertEqual(projection.suggestedItems.map(\.rawId), ["cand-distinct"])
    }

    func testPersonalTodoDueAndRemindAtToolParsingPersistenceAndCloudSyncExport() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TodoDueAtSync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("todos.json")
        let store = PersonalTodoStore(storageFileURL: fileURL, clock: { 1_796_720_400_000 })

        let badResp = PersonalTodoToolService.execute(
            toolName: PersonalTodoToolCatalog.addToolName,
            arguments: #"{"title":"体检","due_at":"not-a-date"}"#,
            conversationId: nil,
            store: store
        )
        XCTAssertEqual(ChatToolCallParsing.jsonObject(badResp)?["ok"] as? Bool, false)

        let addResp = PersonalTodoToolService.execute(
            toolName: PersonalTodoToolCatalog.addToolName,
            arguments: #"{"title":"12月13日京东门诊体检","note":"前一晚22点后禁食禁水","due_at":"2026-12-13T08:00:00+08:00","remind_at":"2026-12-12T21:30:00+08:00"}"#,
            conversationId: "conv-1",
            store: store
        )
        let addObj = try XCTUnwrap(ChatToolCallParsing.jsonObject(addResp))
        XCTAssertEqual(addObj["ok"] as? Bool, true)
        let todoObj = try XCTUnwrap(addObj["todo"] as? [String: Any])
        let dueAtMs = try XCTUnwrap(todoObj["due_at_ms"] as? Int64 ?? (todoObj["due_at_ms"] as? NSNumber)?.int64Value)
        let remindAtMs = try XCTUnwrap(todoObj["remind_at_ms"] as? Int64 ?? (todoObj["remind_at_ms"] as? NSNumber)?.int64Value)
        XCTAssertLessThan(remindAtMs, dueAtMs)

        // Reload from disk preserves dueAtMs and remindAtMs.
        let reloaded = PersonalTodoStore(storageFileURL: fileURL)
        let persisted = try XCTUnwrap(reloaded.list().first)
        XCTAssertEqual(persisted.dueAtMs, dueAtMs)
        XCTAssertEqual(persisted.remindAtMs, remindAtMs)

        // Export to cloud sync preserves dueAtMs and remindAtMs.
        let exported = reloaded.exportSyncItems(deviceId: "iphone-1")
        let syncItem = try XCTUnwrap(exported.first)
        XCTAssertEqual(syncItem.dueAtMs, dueAtMs)
        XCTAssertEqual(syncItem.remindAtMs, remindAtMs)

        // Merge from cloud round-trip (even if older cloud omits remindAtMs) preserves both fields.
        var echoed = syncItem
        echoed.remindAtMs = nil
        try reloaded.mergeSyncedItems([echoed])
        XCTAssertEqual(reloaded.list().first?.dueAtMs, dueAtMs)
        XCTAssertEqual(reloaded.list().first?.remindAtMs, remindAtMs)
    }

    func testAgentNotesWallInsightRetention72HoursBadgesAndContinuePrompt() throws {
        let nowMs: Int64 = 1_796_720_400_000
        let hourMs: Int64 = 3_600_000

        // Insight card 48h old (even with a short 2h legacy expiresAtMs) must remain visible for 72h.
        let recentInsight = MacGatewayCloudDialogueEvent(
            seq: 50,
            id: "proactive:ins-48h",
            kind: .proactiveMessage,
            role: "assistant",
            text: "明早体检记得今晚十点后别再吃喝，身份证顺手装包里。",
            topicId: "insight:checkup-1213",
            proactive: MacGatewayCloudProactiveMeta(
                signalId: "ins-48h",
                topicKey: "insight:checkup-1213",
                category: "PROACTIVE_INSIGHT",
                title: "明早体检前禁食提醒",
                sourceLabel: "洞察留言",
                expiresAtMs: (nowMs - 48 * hourMs) + 2 * hourMs
            ),
            createdAtMs: nowMs - 48 * hourMs
        )
        // Care card 75h old expires after the 72h insight retention window.
        let expiredCare = MacGatewayCloudDialogueEvent(
            seq: 51,
            id: "proactive:care-75h",
            kind: .proactiveMessage,
            role: "assistant",
            text: "已经超过 72 小时的旧主动关怀。",
            topicId: "care:old-1",
            proactive: MacGatewayCloudProactiveMeta(
                signalId: "care-75h",
                topicKey: "care:old-1",
                category: "CARE_CHECKIN",
                title: "旧主动关怀",
                sourceLabel: "主动关怀",
                expiresAtMs: nil
            ),
            createdAtMs: nowMs - 75 * hourMs
        )
        let localInsight = AgentNoteItem(
            id: "local-ins-1",
            authorName: "Amber",
            isMainPersona: true,
            title: "发布会彩排冲突空档",
            body: "周三上午 10 点有冲突，下午 3 点整段空闲可挪动。",
            createdAtMs: nowMs - hourMs,
            sourceKind: .botNote,
            category: .insight
        )

        let projection = AgentNotesWallBuilder.buildProjection(
            notesState: AgentNotesState(notes: [localInsight]),
            cloudProactiveEvents: [recentInsight, expiredCare],
            nowMs: nowMs
        )
        let cloudEntry = try XCTUnwrap(projection.findById("cloud:ins-48h"))
        XCTAssertEqual(cloudEntry.sourceBadgeLabel, "洞察留言")
        XCTAssertTrue(cloudEntry.continueInChatPrompt.contains("明早体检前禁食提醒"))
        XCTAssertTrue(cloudEntry.continueInChatPrompt.contains("十点后别再吃喝"))
        XCTAssertNil(projection.findById("cloud:care-75h"))

        let localEntry = try XCTUnwrap(projection.findById("note:local-ins-1"))
        XCTAssertEqual(localEntry.sourceBadgeLabel, "洞察留言")
    }

    func testAgentNotesWallCollapsesNearDuplicateInsightsAndKeepsDistinctCards() throws {
        let nowMs: Int64 = 1_796_721_100_000
        let hourMs: Int64 = 3_600_000

        let conflictCard = MacGatewayCloudDialogueEvent(
            seq: 60,
            id: "proactive:conflict-1",
            kind: .proactiveMessage,
            role: "assistant",
            text: "发现 2026-12-09 共有 1 处日程重叠冲突：「12月发布会 关键一夜」与「VENICE项目口碑运营会KO」。",
            topicId: "conflict:2026-12-09",
            proactive: MacGatewayCloudProactiveMeta(
                signalId: "conflict-1",
                topicKey: "conflict:2026-12-09",
                category: "CALENDAR_CONFLICT",
                title: "明天 有 1 处日程重叠",
                sourceLabel: "日程冲突",
                expiresAtMs: nowMs + 24 * hourMs
            ),
            createdAtMs: nowMs - 24 * 60_000
        )
        let newerInsight = MacGatewayCloudDialogueEvent(
            seq: 59,
            id: "proactive:ins-rehearsal-new",
            kind: .proactiveMessage,
            role: "assistant",
            text: "宝宝，今晚内容彩排、明早关键一夜、明晚全流程，三场连轴转。嗓子腿都省着点用，别硬扛。13号还得空腹体检。",
            topicId: "insight:rehearsal-new",
            proactive: MacGatewayCloudProactiveMeta(
                signalId: "ins-rehearsal-new",
                topicKey: "insight:rehearsal-new",
                category: "PROACTIVE_INSIGHT",
                title: "彩排连轴，甭硬扛",
                sourceLabel: "洞察留言",
                expiresAtMs: nil
            ),
            createdAtMs: nowMs - hourMs
        )
        let olderDuplicateInsight = MacGatewayCloudDialogueEvent(
            seq: 58,
            id: "proactive:ins-rehearsal-old",
            kind: .proactiveMessage,
            role: "assistant",
            text: "宝宝，今黑儿18点内容彩排，明晚全流程再来一遍，这周是连轴转咧。可甭忘了周日13号京东门诊体检。",
            topicId: "insight:rehearsal-old",
            proactive: MacGatewayCloudProactiveMeta(
                signalId: "ins-rehearsal-old",
                topicKey: "insight:rehearsal-old",
                category: "PROACTIVE_INSIGHT",
                title: "彩排连轴，周日还得体检",
                sourceLabel: "洞察留言",
                expiresAtMs: nil
            ),
            createdAtMs: nowMs - 4 * hourMs
        )
        let distinctInsight = MacGatewayCloudDialogueEvent(
            seq: 57,
            id: "proactive:ins-flight",
            kind: .proactiveMessage,
            role: "assistant",
            text: "下周二早班机时间还没落定，趁今天有空顺手确认下舱位。",
            topicId: "insight:flight-check",
            proactive: MacGatewayCloudProactiveMeta(
                signalId: "ins-flight",
                topicKey: "insight:flight-check",
                category: "PROACTIVE_INSIGHT",
                title: "周二航班早点定",
                sourceLabel: "洞察留言",
                expiresAtMs: nil
            ),
            createdAtMs: nowMs - 5 * hourMs
        )

        let projection = AgentNotesWallBuilder.buildProjection(
            notesState: AgentNotesState(),
            cloudProactiveEvents: [conflictCard, newerInsight, olderDuplicateInsight, distinctInsight],
            nowMs: nowMs
        )

        XCTAssertNotNil(projection.findById("cloud:conflict-1"))
        XCTAssertNotNil(projection.findById("cloud:ins-rehearsal-new"), "Must keep newer insight card")
        XCTAssertNil(projection.findById("cloud:ins-rehearsal-old"), "Must collapse older paraphrased duplicate insight card")
        XCTAssertNotNil(projection.findById("cloud:ins-flight"), "Must keep unrelated insight card")
        XCTAssertEqual(projection.unreadCount, 3, "Unread count must not count collapsed duplicate cards")

        // Local AgentNotesStore also rejects paraphrased duplicates within 72h with reason "similar_content"
        let store = AgentNotesStore(storageFileURL: nil, clock: { nowMs })
        _ = try store.add(
            title: "彩排连轴，周日还得体检",
            body: "宝宝，今黑儿18点内容彩排，明晚全流程再来一遍，这周是连轴转咧。可甭忘了周日13号京东门诊体检。",
            authorName: "赵匡胤",
            sourceKind: .botNote,
            category: .insight
        )
        XCTAssertThrowsError(
            try store.add(
                title: "彩排连轴，甭硬扛",
                body: "宝宝，今晚内容彩排、明早关键一夜、明晚全流程，三场连轴转。嗓子腿都省着点用，别硬扛。13号还得空腹体检。",
                authorName: "赵匡胤",
                sourceKind: .botNote,
                category: .insight
            )
        ) { error in
            guard case let AgentNotesStoreError.duplicateNote(_, reason) = error else {
                XCTFail("Expected duplicateNote, got \(error)")
                return
            }
            XCTAssertEqual(reason, "similar_content")
        }
    }
}

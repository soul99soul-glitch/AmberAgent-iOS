import AppIntents
import CoreSpotlight
import Foundation
@preconcurrency import Shared
import Testing
@testable import iosApp

@Suite("iOS Shortcut Runner & Indexed Entities")
struct IOSShortcutRunnerAndIndexedEntitiesTests {

    // MARK: - 1. URL Construction, Strict Encoding & Anti-Injection

    @Test func buildsStrictlyEncodedXCallbackURLWithInputAndCallbacks() throws {
        let url = try IOSShortcutURLBuilder.buildRunURL(
            name: "客厅开灯 & 调暗 50%",
            input: "a=1&x-success=evil://hijack#frag+plus",
            waitForCallback: true,
            callbackToken: "tok_abc-123",
            callbackScheme: "amber"
        )

        #expect(url.scheme == "shortcuts")
        #expect(url.host == "x-callback-url")
        #expect(url.path == "/run-shortcut")
        #expect(url.fragment == nil)

        // Raw percent-encoded query must never allow unencoded parameter injection.
        let rawQuery = try #require(url.query(percentEncoded: true))
        let rawPairs = Dictionary(
            uniqueKeysWithValues: rawQuery.split(separator: "&").compactMap { part -> (String, String)? in
                let kv = part.split(separator: "=", maxSplits: 1)
                guard kv.count == 2 else { return nil }
                return (String(kv[0]), String(kv[1]))
            }
        )
        #expect(rawPairs.count == 7)
        #expect(rawPairs["input"] == "text")
        #expect(rawPairs["x-source"] == "Amber")
        #expect(rawPairs["text"]?.contains("&") == false)
        #expect(rawPairs["text"]?.contains("=") == false)
        #expect(rawPairs["text"]?.contains("#") == false)
        #expect(rawPairs["text"]?.contains("+") == false)
        #expect(rawPairs["x-success"]?.contains("evil") == false)

        let decodedSuccess = try #require(rawPairs["x-success"]?.removingPercentEncoding)
        let decodedError = try #require(rawPairs["x-error"]?.removingPercentEncoding)
        let decodedCancel = try #require(rawPairs["x-cancel"]?.removingPercentEncoding)
        #expect(decodedSuccess == "amber://shortcut-callback/tok_abc-123/success")
        #expect(decodedError == "amber://shortcut-callback/tok_abc-123/error")
        #expect(decodedCancel == "amber://shortcut-callback/tok_abc-123/cancel")
    }

    @Test func omitsCallbackURLsWhenWaitForCallbackIsFalse() throws {
        let url = try IOSShortcutURLBuilder.buildRunURL(
            name: "开启低电量模式",
            input: nil,
            waitForCallback: false
        )
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let queryNames = Set((components.queryItems ?? []).map(\.name))
        #expect(queryNames == ["name"])
    }

    @Test func rejectsSchemeInjectionControlCharactersAndUntrustedCallbackSchemes() {
        #expect(throws: IOSShortcutURLError.emptyName) {
            try IOSShortcutURLBuilder.buildRunURL(name: "   ", waitForCallback: false)
        }
        #expect(throws: IOSShortcutURLError.unsafeSchemeInName) {
            try IOSShortcutURLBuilder.buildRunURL(name: "javascript:alert(1)", waitForCallback: false)
        }
        #expect(throws: IOSShortcutURLError.unsafeSchemeInName) {
            try IOSShortcutURLBuilder.buildRunURL(name: "tel:110", waitForCallback: false)
        }
        #expect(throws: IOSShortcutURLError.unsafeSchemeInName) {
            try IOSShortcutURLBuilder.buildRunURL(name: "foo://bar", waitForCallback: false)
        }
        #expect(throws: IOSShortcutURLError.unsafeNameCharacters) {
            try IOSShortcutURLBuilder.buildRunURL(name: "开灯\n恶意", waitForCallback: false)
        }
        #expect(throws: IOSShortcutURLError.unsafeInputCharacters) {
            try IOSShortcutURLBuilder.buildRunURL(name: "备忘录", input: "hello\0world", waitForCallback: false)
        }
        #expect(throws: IOSShortcutURLError.inputTooLong(max: IOSShortcutURLBuilder.maxInputLength)) {
            try IOSShortcutURLBuilder.buildRunURL(
                name: "备忘录",
                input: String(repeating: "a", count: IOSShortcutURLBuilder.maxInputLength + 1),
                waitForCallback: false
            )
        }
        #expect(throws: IOSShortcutURLError.invalidCallbackScheme("https")) {
            try IOSShortcutURLBuilder.buildRunURL(
                name: "开灯",
                waitForCallback: true,
                callbackToken: "tok_1",
                callbackScheme: "https"
            )
        }
        #expect(throws: IOSShortcutURLError.invalidCallbackScheme("javascript")) {
            try IOSShortcutURLBuilder.buildRunURL(
                name: "开灯",
                waitForCallback: true,
                callbackToken: "tok_1",
                callbackScheme: "javascript"
            )
        }
        #expect(throws: IOSShortcutURLError.invalidCallbackToken) {
            try IOSShortcutURLBuilder.buildRunURL(
                name: "开灯",
                waitForCallback: true,
                callbackToken: "../escape",
                callbackScheme: "amber"
            )
        }
    }

    @Test func shortcutCallbackDeepLinkRoundTripsAndValidates() throws {
        let successPayload = IOSShortcutCallbackPayload(
            token: "run_tok-42",
            outcome: .success,
            result: "客厅主灯已开启"
        )
        let successURL = try #require(IOSAppDeepLink.url(for: .shortcutCallback(successPayload), scheme: "amber"))
        #expect(IOSAppDeepLink.parse(successURL, expectedScheme: "amber") == .shortcutCallback(successPayload))

        let errorPayload = IOSShortcutCallbackPayload(
            token: "run_tok-43",
            outcome: .error,
            errorMessage: "未找到快捷指令",
            errorCode: "404"
        )
        let errorURL = try #require(IOSAppDeepLink.url(for: .shortcutCallback(errorPayload), scheme: "amber"))
        #expect(IOSAppDeepLink.parse(errorURL, expectedScheme: "amber") == .shortcutCallback(errorPayload))

        let cancelURL = try #require(URL(string: "amber://shortcut-callback/run_tok-44/cancel"))
        #expect(
            IOSAppDeepLink.parse(cancelURL, expectedScheme: "amber")
                == .shortcutCallback(IOSShortcutCallbackPayload(token: "run_tok-44", outcome: .cancel))
        )

        // Reject invalid outcome, traversal token, and untrusted scheme.
        #expect(IOSAppDeepLink.parse(try #require(URL(string: "amber://shortcut-callback/tok/unknown")), expectedScheme: "amber") == nil)
        #expect(IOSAppDeepLink.parse(try #require(URL(string: "amber://shortcut-callback/../success")), expectedScheme: "amber") == nil)
        #expect(IOSAppDeepLink.parse(try #require(URL(string: "https://shortcut-callback/tok/success")), expectedScheme: "amber") == nil)
    }

    // MARK: - 2. Allowlist Persistence & Approval Policy

    @Test @MainActor func allowlistPolicyRequiresApprovalByDefaultAndAutoRunsWhitelistedL1() throws {
        let suiteName = "app.amber.tests.shortcutAllowlist.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = IOSShortcutAllowlistStore(defaults: defaults)
        #expect(store.entries.isEmpty)

        // Default unlisted shortcut requires manual confirmation.
        #expect(
            IOSShortcutExecutionPolicy.evaluate(shortcutName: "打开客厅灯", allowlist: store)
                == .requireApproval(tier: .l2HighRiskExternal)
        )

        // Whitelisting grants L1 automatic execution and persists across reload.
        #expect(store.add("打开客厅灯"))
        #expect(
            IOSShortcutExecutionPolicy.evaluate(shortcutName: "打开客厅灯", allowlist: store)
                == .allowAutomatically(tier: .l1RoutineLocalWrite)
        )

        let reloaded = IOSShortcutAllowlistStore(defaults: defaults)
        #expect(reloaded.contains("打开客厅灯"))
        #expect(reloaded.entries == ["打开客厅灯"])

        // Case-insensitive match on ASCII names.
        #expect(reloaded.add("Morning Routine"))
        #expect(reloaded.contains("morning routine"))

        // Explicit capability disable overrides allowlist.
        #expect(
            IOSShortcutExecutionPolicy.evaluate(
                shortcutName: "打开客厅灯",
                allowlist: reloaded,
                capabilityPolicy: .disabled
            ) == .denied(reason: "快捷指令调用已在权限设置中停用。")
        )

        // Removing reverts back to approval required.
        reloaded.remove("打开客厅灯")
        #expect(!reloaded.contains("打开客厅灯"))
        #expect(
            IOSShortcutExecutionPolicy.evaluate(shortcutName: "打开客厅灯", allowlist: reloaded)
                == .requireApproval(tier: .l2HighRiskExternal)
        )
    }

    @Test @MainActor func toolDeclarationAndApprovalCardMetadataMatchContract() {
        let decl = IOSShortcutRunnerToolCatalog.declaration
        #expect(decl.name == "run_ios_shortcut")
        #expect(decl.description_.contains("HomeKit"))
        #expect(decl.description_.contains("米家"))
        #expect(decl.description_.contains("phone_*"))

        let request = IOSShortcutRunRequest(
            name: "米家开灯",
            input: "token=sk-1234567890abcdef",
            waitForCallback: true
        )
        let toolPart = UIMessagePart.Tool(
            toolCallId: "tc-shortcut-1",
            toolName: IOSShortcutRunnerToolCatalog.toolName,
            input: #"{"name":"米家开灯"}"#,
            output: [],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let approval = ChatToolApprovalRequestBuilder.iosShortcutRun(for: toolPart, request: request)
        #expect(approval.shortcutWhitelistName == "米家开灯")
        #expect(approval.title == "确认运行快捷指令")
        #expect(approval.isHighRiskLocalMutation)
        #expect(!approval.argumentsPreview.contains("sk-1234567890abcdef"))
        #expect(approval.argumentsPreview.contains("[REDACTED]"))
    }

    // MARK: - 3. Callback Matching, Outcome Handling & Timeout Cleanup

    @Test @MainActor func callbackCoordinatorMatchesTokenHandlesOutcomesAndCleansUp() async throws {
        let coordinator = IOSShortcutCallbackCoordinator()

        // 3a. Async x-success delivery
        let successJSON = await IOSShortcutRunnerToolExecutor.execute(
            arguments: #"{"name":"查询室温","wait_for_callback":true}"#,
            coordinator: coordinator,
            callbackScheme: "amber",
            timeoutNanoseconds: 2_000_000_000,
            tokenGenerator: { "tok_success" },
            openURL: { _ in
                Task { @MainActor in
                    // Wrong token must be ignored
                    #expect(!coordinator.deliver(IOSShortcutCallbackPayload(token: "wrong_tok", outcome: .success, result: "nope")))
                    #expect(coordinator.deliver(IOSShortcutCallbackPayload(token: "tok_success", outcome: .success, result: "24.5°C")))
                }
                return true
            }
        )
        let successObj = try #require(ChatToolCallParsing.jsonObject(successJSON))
        #expect(successObj["ok"] as? Bool == true)
        #expect(successObj["status"] as? String == "success")
        #expect(successObj["result"] as? String == "24.5°C")
        #expect(coordinator.pendingCount == 0)

        // 3b. Synchronous delivery during openURL must not race
        let syncJSON = await IOSShortcutRunnerToolExecutor.execute(
            arguments: #"{"name":"即时返回","wait_for_callback":true}"#,
            coordinator: coordinator,
            callbackScheme: "amber",
            timeoutNanoseconds: 2_000_000_000,
            tokenGenerator: { "tok_sync" },
            openURL: { _ in
                #expect(coordinator.deliver(IOSShortcutCallbackPayload(token: "tok_sync", outcome: .success, result: "instant")))
                return true
            }
        )
        let syncObj = try #require(ChatToolCallParsing.jsonObject(syncJSON))
        #expect(syncObj["ok"] as? Bool == true)
        #expect(syncObj["result"] as? String == "instant")
        #expect(coordinator.pendingCount == 0)

        // 3c. x-error delivery
        let errorJSON = await IOSShortcutRunnerToolExecutor.execute(
            arguments: #"{"name":"不存在的指令"}"#,
            coordinator: coordinator,
            callbackScheme: "amber",
            timeoutNanoseconds: 2_000_000_000,
            tokenGenerator: { "tok_err" },
            openURL: { _ in
                Task { @MainActor in
                    coordinator.deliver(IOSShortcutCallbackPayload(
                        token: "tok_err",
                        outcome: .error,
                        errorMessage: "快捷指令未找到",
                        errorCode: "NOT_FOUND"
                    ))
                }
                return true
            }
        )
        let errorObj = try #require(ChatToolCallParsing.jsonObject(errorJSON))
        #expect(errorObj["ok"] as? Bool == false)
        #expect(errorObj["status"] as? String == "error")
        #expect(errorObj["error"] as? String == "shortcut_error")
        #expect(errorObj["error_code"] as? String == "NOT_FOUND")
        #expect(errorObj["message"] as? String == "快捷指令未找到")
        #expect(coordinator.pendingCount == 0)

        // 3d. x-cancel delivery
        let cancelJSON = await IOSShortcutRunnerToolExecutor.execute(
            arguments: #"{"name":"手动取消测试"}"#,
            coordinator: coordinator,
            callbackScheme: "amber",
            timeoutNanoseconds: 2_000_000_000,
            tokenGenerator: { "tok_cancel" },
            openURL: { _ in
                Task { @MainActor in
                    coordinator.deliver(IOSShortcutCallbackPayload(token: "tok_cancel", outcome: .cancel))
                }
                return true
            }
        )
        let cancelObj = try #require(ChatToolCallParsing.jsonObject(cancelJSON))
        #expect(cancelObj["ok"] as? Bool == false)
        #expect(cancelObj["status"] as? String == "cancelled")
        #expect(cancelObj["error"] as? String == "shortcut_cancelled")
        #expect(coordinator.pendingCount == 0)

        // 3e. Timeout cleans up waiter and rejects late callbacks
        let timeoutJSON = await IOSShortcutRunnerToolExecutor.execute(
            arguments: #"{"name":"会超时的指令"}"#,
            coordinator: coordinator,
            callbackScheme: "amber",
            timeoutNanoseconds: 50_000_000, // 50ms
            tokenGenerator: { "tok_timeout" },
            openURL: { _ in true }
        )
        let timeoutObj = try #require(ChatToolCallParsing.jsonObject(timeoutJSON))
        #expect(timeoutObj["ok"] as? Bool == false)
        #expect(timeoutObj["status"] as? String == "timeout")
        #expect(timeoutObj["error"] as? String == "callback_timeout")
        #expect(coordinator.pendingCount == 0)
        #expect(!coordinator.deliver(IOSShortcutCallbackPayload(token: "tok_timeout", outcome: .success, result: "late")))

        // 3f. openURL failure cleans up waiter immediately
        let failedOpenJSON = await IOSShortcutRunnerToolExecutor.execute(
            arguments: #"{"name":"拉起失败"}"#,
            coordinator: coordinator,
            callbackScheme: "amber",
            timeoutNanoseconds: 2_000_000_000,
            tokenGenerator: { "tok_fail_open" },
            openURL: { _ in false }
        )
        let failedOpenObj = try #require(ChatToolCallParsing.jsonObject(failedOpenJSON))
        #expect(failedOpenObj["ok"] as? Bool == false)
        #expect(failedOpenObj["status"] as? String == "open_failed")
        #expect(coordinator.pendingCount == 0)

        // 3g. Fire-and-forget (wait_for_callback: false) does not register waiter
        let dispatchedJSON = await IOSShortcutRunnerToolExecutor.execute(
            arguments: #"{"name":"开灯","wait_for_callback":false}"#,
            coordinator: coordinator,
            callbackScheme: "amber",
            openURL: { _ in true }
        )
        let dispatchedObj = try #require(ChatToolCallParsing.jsonObject(dispatchedJSON))
        #expect(dispatchedObj["ok"] as? Bool == true)
        #expect(dispatchedObj["status"] as? String == "dispatched")
        #expect(dispatchedObj["waited_for_callback"] as? Bool == false)
        #expect(coordinator.pendingCount == 0)
    }

    // MARK: - 4. IndexedEntity Mapping, Privacy Redaction, Queries & Handoff Intent

    @Test @MainActor func indexedEntitiesRedactSecretsAndExcludeSensitiveFields() {
        let rawBot = SpecialistBot(
            id: "bot-finance",
            name: "财务助手",
            avatarEmoji: "💰",
            tagline: "管理账单 api_key=sk-secret999999999999",
            instructions: "SUPER SECRET SYSTEM PROMPT WITH PRIVATE TOKEN ghp_1234567890abcdef",
            conversationId: "conv-1",
            unreadCount: 3
        )
        let botEntity = IOSSpecialistBotEntity(bot: rawBot)
        #expect(botEntity.id == "bot-finance")
        #expect(botEntity.name == "财务助手")
        #expect(botEntity.unreadCount == 3)
        #expect(!botEntity.tagline.contains("sk-secret999999999999"))
        #expect(botEntity.tagline.contains("[REDACTED]"))
        #expect(botEntity.attributeSet.title == "财务助手")
        #expect(!(botEntity.attributeSet.contentDescription ?? "").contains("SUPER SECRET"))
        #expect(!(botEntity.attributeSet.contentDescription ?? "").contains("sk-secret"))

        let nowMs: Int64 = 1_700_000_000_000
        let todoState = PersonalTodoState(items: [
            PersonalTodoItem(
                id: "todo-1",
                title: "续费服务器",
                note: "Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abc123456789",
                kind: .todo,
                pinned: true,
                createdAtMs: nowMs,
                updatedAtMs: nowMs,
                sourceLabel: "主对话"
            ),
            PersonalTodoItem(
                id: "todo-2",
                title: "核对机票",
                kind: .suggested,
                createdAtMs: nowMs,
                updatedAtMs: nowMs
            ),
        ])
        let projection = PersonalTasksInboxBuilder.buildProjection(todoState: todoState, nowMs: nowMs)
        let taskEntities = IOSAmberIndexedEntityDataSource.mapActionInboxProjection(projection)
        #expect(taskEntities.count == 2)
        let serverTask = taskEntities.first { $0.title == "续费服务器" }
        #expect(serverTask != nil)
        #expect(serverTask?.isPinned == true)
        #expect(!(serverTask?.summary.contains("eyJhbGci") ?? false))

        let notesState = AgentNotesState(
            notes: [
                AgentNoteItem(
                    id: "note-archived",
                    authorName: "Amber",
                    title: "已归档便签",
                    body: "不应出现",
                    createdAtMs: 2_000,
                    archived: true
                ),
                AgentNoteItem(
                    id: "note-live",
                    authorName: "赵匡胤",
                    title: "**明晚体检禁食**",
                    body: "记住明晚 22:00 后禁食。\n-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA\n-----END RSA PRIVATE KEY-----",
                    createdAtMs: 1_000,
                    pinned: true,
                    category: .reminder
                ),
            ]
        )
        let noteEntities = IOSAmberIndexedEntityDataSource.mapNotesState(notesState)
        #expect(noteEntities.count == 1)
        #expect(noteEntities[0].id == "note-live")
        #expect(noteEntities[0].title == "明晚体检禁食")
        #expect(noteEntities[0].categoryLabel == "关键提醒")
        #expect(!noteEntities[0].excerpt.contains("BEGIN RSA PRIVATE KEY"))
        #expect(!noteEntities[0].excerpt.contains("MIIEowIBAAKCAQEA"))
        #expect(noteEntities[0].attributeSet.authorNames == ["赵匡胤"])
    }

    @Test @MainActor func indexedEntityQueriesReturnExactMatchingAndSuggestedResults() async throws {
        let previousProvider = IOSAmberIndexedEntityDataSource.testingSnapshotProvider
        defer { IOSAmberIndexedEntityDataSource.testingSnapshotProvider = previousProvider }

        let bot1 = IOSSpecialistBotEntity(id: "b1", name: "健康管家", tagline: "追踪步数与睡眠", avatarEmoji: "💪")
        let bot2 = IOSSpecialistBotEntity(id: "b2", name: "差旅助手", tagline: "机票与酒店比价", avatarEmoji: "✈️")
        let task1 = IOSActionInboxTaskEntity(id: "t1", title: "准备周会纪要", statusLabel: "进行中", summary: "整理本周进度", sourceName: "主对话")
        let task2 = IOSActionInboxTaskEntity(id: "t2", title: "预订飞往东京机票", statusLabel: "为你发现", summary: "下月出行", sourceName: "差旅助手")
        let note1 = IOSAgentNoteEntity(id: "n1", title: "体检前禁食提醒", excerpt: "明晚十点后不再进食", authorName: "健康管家", categoryLabel: "关键提醒")
        let note2 = IOSAgentNoteEntity(id: "n2", title: "本周消费小结", excerpt: "餐饮环比下降 12%", authorName: "财务助手", categoryLabel: "洞察留言")

        IOSAmberIndexedEntityDataSource.testingSnapshotProvider = {
            IOSAmberIndexedEntitySnapshot(
                bots: [bot1, bot2],
                tasks: [task1, task2],
                notes: [note1, note2]
            )
        }

        let botQuery = IOSSpecialistBotEntityQuery()
        #expect(try await botQuery.entities(for: ["b2"]).map(\.id) == ["b2"])
        #expect(try await botQuery.entities(matching: "睡眠").map(\.id) == ["b1"])
        #expect(try await botQuery.suggestedEntities().count == 2)

        let taskQuery = IOSActionInboxTaskEntityQuery()
        #expect(try await taskQuery.entities(for: ["t1"]).map(\.id) == ["t1"])
        #expect(try await taskQuery.entities(matching: "东京").map(\.id) == ["t2"])
        #expect(try await taskQuery.suggestedEntities().count == 2)

        let noteQuery = IOSAgentNoteEntityQuery()
        #expect(try await noteQuery.entities(for: ["n1"]).map(\.id) == ["n1"])
        #expect(try await noteQuery.entities(matching: "餐饮").map(\.id) == ["n2"])
        #expect(try await noteQuery.suggestedEntities().count == 2)
    }

    @Test func handoffIntentComposesBoundedPromptAndRejectsEmptyInput() throws {
        #expect(throws: IOSAppIntentError.emptyPrompt) {
            try IOSHandOffContentToAmberIntent.composeHandoffPrompt()
        }

        let bot = IOSSpecialistBotEntity(id: "b1", name: "差旅助手", tagline: "行程规划")
        let task = IOSActionInboxTaskEntity(id: "t1", title: "订机票", statusLabel: "进行中", summary: "周五出发")
        let note = IOSAgentNoteEntity(id: "n1", title: "航班降价", excerpt: "CA925 降价 300 元", authorName: "差旅助手")

        let prompt = try IOSHandOffContentToAmberIntent.composeHandoffPrompt(
            text: "屏幕上看到的航班号 CA925",
            instruction: "帮我确认是否值得现在下单",
            bot: bot,
            task: task,
            note: note
        )
        #expect(prompt.contains("指定专职助手：差旅助手"))
        #expect(prompt.contains("关联任务：「订机票」"))
        #expect(prompt.contains("关联动态便签：「航班降价」"))
        #expect(prompt.contains("屏幕上看到的航班号 CA925"))
        #expect(prompt.contains("处理要求：帮我确认是否值得现在下单"))

        // Oversized text is safely bounded within IOSAppDeepLink.maximumPromptLength.
        let huge = String(repeating: "字", count: IOSAppDeepLink.maximumPromptLength + 500)
        let bounded = try IOSHandOffContentToAmberIntent.composeHandoffPrompt(text: huge)
        #expect(bounded.count <= IOSAppDeepLink.maximumPromptLength)
    }
}

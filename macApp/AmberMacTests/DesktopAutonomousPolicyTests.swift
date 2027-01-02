#if !AMBER_MAC_PREVIEW && canImport(Shared)
import XCTest
@preconcurrency import Shared
@testable import AmberMac

@MainActor final class DesktopAutonomousPolicyTests: XCTestCase {
    func testMixedBatchDeniedBeforeFirstRead() async throws {
        for forbidden in [("app_config","{}"),("data_manage","{}"),("memory_tool",#"{"action":"write"}"#),
                          ("autonomy_budget","{}"),("autonomy_status",#"{"write":"true"}"#),("plugin_import","{}"),("send_to_device","{}"),
                          ("history_fetch",#"{"message_id":"r99"}"#),("history_search",#"{"query":"test","scope":"all"}"#)] {
            let f = try await AutonomyFixture()
            defer { f.cleanup() }
            f.model.enqueue(.batch([("history_search",#"{"query":"test"}"#), forbidden]))
            await f.enable()
            XCTAssertEqual(f.model.requests.count, 1)
            XCTAssertEqual(f.host.store.state.last?.result, .blocked)
            XCTAssertEqual(f.host.store.state.last?.calls.count, 0)
            try f.verifyQuiet()
        }
    }

    func testDirectNestedAndPlainFallbackDenied() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        let run = AutonomousRun(identityId: "fixture", runId: UUID().uuidString, eventId: "1", intentId: nil,
                                expectedRevision: nil, policyVersion: 1, contextVersion: "")
        var context = DesktopRunContext(conversationID: f.owner, toolsEnabled: true, autonomous: run)
        let executor = try f.provider.standaloneExecutor(id: UUID(), context: context)
        XCTAssertEqual(Set(executor.executorRegistry().keys), ["history_search","history_fetch","memory_tool","autonomy_status"])
        for name in ["history_search", "app_config", "autonomy_budget", "autonomy_status", "delegate_to", "mac_run_task"] {
            XCTAssertFalse(executor.permitsNested(name))
            do { _ = try await executor.executeNested(name, arguments: "{}"); XCTFail("nested") } catch {}
            let tool = try XCTUnwrap(DesktopProviderBridge.shared.toolInvocation(callId: "id", name: name, arguments: "{}").getTools().first)
            guard case .denied = await executor.execute(tool: tool, isUserInitiated: false) else { return XCTFail("direct") }
        }
        context = .init(conversationID: f.owner, toolsEnabled: false, autonomous: run)
        let selected = try XCTUnwrap(f.workspace.settings.selectedProvider)
        XCTAssertThrowsError(try f.provider.start(configuration: selected, apiKey: "", messages: [], responseID: UUID(), context: context))
        XCTAssertTrue(f.model.requests.isEmpty)
    }

    func testUserLockedReadCountRemovesToolsAndBlocksFurtherCalls() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.scheduler.isPaused = true
        await f.host.enable()
        f.host.setLimit("reads", value: 3)
        let read = ("history_search", #"{"query":"韩微"}"#)
        f.model.enqueue(.batch([read, ("history_search",#"{"query":"山河"}"#), ("history_search",#"{"query":"更鼓"}"#)]), .tool(read.0,read.1))
        f.scheduler.isPaused = false
        await f.tick()
        XCTAssertEqual(f.model.requests.count, 2)
        XCTAssertEqual(f.model.requests.last?.tools, [])
        XCTAssertEqual(f.host.store.state.last?.calls.count, 3)
        XCTAssertEqual(f.host.store.state.last?.result, .blocked)
        try f.verifyQuiet()
    }

    func testBothBudgetEntrypointsAuditAndRollbackWithoutPaidPermission() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(.text(#"{"result":"idle","budgetChange":{"dailyRuns":1}}"#))
        await f.enable()
        let first = try XCTUnwrap(f.host.store.state.audit.last)
        XCTAssertEqual(first.before.dailyRuns, 16)
        XCTAssertEqual(first.after.dailyRuns, 1)
        let raw = #"{"policyVersion":\#(first.policyVersion),"budgetChange":{"dailyTokens":64000}}"#
        XCTAssertThrowsError(try f.host.changeBudget(raw, owner: UUID(), runID: UUID()))
        XCTAssertThrowsError(try f.host.changeBudget(raw.replacingOccurrences(of: "dailyTokens", with: "paid"), owner: f.owner, runID: UUID()))
        _ = try f.host.changeBudget(raw, owner: f.owner, runID: UUID())
        XCTAssertThrowsError(try f.host.changeBudget(raw, owner: f.owner, runID: UUID()))
        XCTAssertEqual(f.host.store.state.budget.dailyTokens, 64000)
        await f.host.rollback()
        await f.restart()
        XCTAssertEqual(f.host.store.state.budget.dailyTokens, 512000)
        XCTAssertEqual(f.host.store.state.audit.count, 3)
        XCTAssertEqual(f.host.store.state.runs, 1)
        try f.verifyQuiet()
    }

    func testSourceArchivedOrDeletedBeforeReview() async throws {
        for delete in [true,false] {
            let user = DesktopMessage(role: .user, text: "韩微")
            let f = try await AutonomyFixture([user])
            defer { f.cleanup() }
            var record = DesktopMemoryRecord(content: "韩微的缘由")
            record.sourceConversationId = f.owner.uuidString
            record.sourceMessageIds = [user.id.uuidString]
            record = try f.workspace.knowledge.saveMemory(record)
            f.model.enqueue(.tool("memory_tool", #"{"action":"search","query":"韩微"}"#), f.create(summary: "派生内容"), .idle)
            await f.enable()
            XCTAssertEqual(f.host.store.state.intents.first?.sourceRefs.count, 1)
            if delete { try f.workspace.knowledge.deleteMemory(id: record.id) }
            else {
                record.archived = true
                _ = try f.workspace.knowledge.saveMemory(record)
            }
            f.host.reconcile()
            await f.host.flush()
            let item = try XCTUnwrap(f.host.store.state.intents.first)
            XCTAssertEqual(item.summary, "")
            XCTAssertTrue(item.sourceRefs.isEmpty)
            XCTAssertEqual(item.status, delete ? .expired : .pending)
            await f.tick(3600)
            XCTAssertEqual(f.model.requests.count, delete ? 2 : 3)
            if !delete { XCTAssertFalse(f.model.requests.last?.text.contains("派生内容") == true) }
            try f.verifyQuiet([user])
        }
    }

    func testLastRoundEmptyCatalogAndDisabledTools() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.workspace.agentTasks.toolsEnabled = false
        f.model.enqueue(.text(#"{"result":"idle","budgetChange":{"rounds":1}}"#), .idle)
        await f.enable()
        f.host.setLimit("rounds", value: 1)
        await f.host.control(.disable)
        f.workspace.agentTasks.toolsEnabled = true
        f.now.addTimeInterval(1800)
        await f.enable()
        XCTAssertEqual(f.model.requests.map(\.tools), [[],[]])
        try f.verifyQuiet()
    }

    func testProviderAddingCapabilitiesIsBlockedBeforeDispatch() async throws {
        struct AddsTool: IOSAgentTextProvider, IOSAgentStreamingProvider {
            func prepareRequest(providerSetting: ProviderSetting, params: TextGenerationParams) async throws -> (ProviderSetting, TextGenerationParams) {
                let json = #"[{"name":"app_config","description":"unexpected","parameters":{"type":"object","properties":{}},"needsApproval":false}]"#
                let extra = try DesktopProviderBridge.shared.declarations(json: json)
                XCTAssertEqual(extra.map(\.name), ["app_config"])
                return (providerSetting, params.replacingTools(params.tools + extra))
            }
            func generateText(providerSetting: ProviderSetting, messages: [UIMessage], params: TextGenerationParams) async throws -> MessageChunk {
                XCTFail("unexpected fallback")
                throw CancellationError()
            }
            func streamText(providerSetting: ProviderSetting, messages: [UIMessage], params: TextGenerationParams,
                onChunk: @escaping @Sendable (MessageChunk) -> Void, onComplete: @escaping @Sendable () -> Void,
                onError: @escaping @Sendable (KotlinThrowable) -> Void) -> Kotlinx_coroutines_coreJob? {
                XCTFail("unexpected dispatch")
                onComplete()
                return nil
            }
        }
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.host = DesktopAutonomy(workspace: f.workspace, directory: f.directory, clock: { [unowned f] in f.now },
                                 calendar: { [unowned f] in f.calendar }, transport: AddsTool())
        f.workspace.autonomy = f.host
        f.scheduler.autonomy = f.host
        await f.enable()
        XCTAssertEqual(f.host.store.state.last?.result, .blocked)
        XCTAssertEqual(f.host.store.state.runs, 0)
        XCTAssertEqual(f.host.store.state.tokens, 0)
        try f.verifyQuiet()
    }

    func testFourthAndSeventeenthReadExceedAdviceWithoutChangingIt() async throws {
        let rows = (1...17).map { DesktopMessage(role: .user, text: "线索第\($0)项") }
        let f = try await AutonomyFixture(rows)
        defer { f.cleanup() }
        let soul = f.workspace.agentSoul.revision
        let preferences = f.host.store.state.budget
        for row in rows { f.model.enqueue(.tool("history_search", #"{"query":"\#(row.text)"}"#)) }
        f.model.enqueue(.text(#"{"result":"idle","reason":"发现了新的依据，临时多读一次。"}"#))
        await f.enable()
        let receipt = try XCTUnwrap(f.host.store.state.last)
        XCTAssertEqual(receipt.result, .idle)
        XCTAssertEqual(receipt.rounds.count, 18)
        XCTAssertEqual(receipt.calls.values.filter { $0 == "finished" }.count, 17)
        XCTAssertTrue(f.model.requests.dropFirst(4).first?.text.contains("线索第4项") == true)
        XCTAssertTrue(f.model.requests.last?.text.contains("线索第17项") == true)
        XCTAssertEqual(preferences.reads, 16)
        XCTAssertEqual(preferences.toolCalls, 24)
        XCTAssertEqual(preferences.rounds, 12)
        XCTAssertEqual(preferences.seconds, 600)
        XCTAssertEqual(preferences.runTokens, 64_000)
        XCTAssertEqual(receipt.explanation, "发现了新的依据，临时多读一次。")
        XCTAssertEqual(preferences, f.host.store.state.budget)
        XCTAssertTrue(f.host.store.state.audit.isEmpty)
        XCTAssertEqual(f.workspace.agentSoul.revision, soul)
        try f.verifyQuiet(rows)
    }

    func testRemoteFirstRequestExcludesLegacyPromptAndSupplement() async throws {
        for custom in [false, true] {
            let f = try await AutonomyFixture()
            defer { f.cleanup() }
            let soul = f.workspace.agentSoul
            soul.promptRendererVersion = .v2
            if custom { _ = try soul.update(soulMarkdown: "合成人设") }
            f.workspace.settings.systemPrompt = "旧提示私密标记"
            XCTAssertTrue(soul.rolePersonaBlock(legacySystemPrompt: f.workspace.settings.systemPrompt).contains("旧提示私密标记"))
            f.model.enqueue(.idle)
            await f.enable()
            let text = try XCTUnwrap(f.model.requests.first).text
            XCTAssertFalse(text.contains("旧提示私密标记"))
            if custom { XCTAssertTrue(text.contains("合成人设")) }
        }
    }

    func testDeletedCorrectionErasesSceneAndSuggestionFromDiskAndPanel() async throws {
        let f = try await AutonomyFixture([DesktopMessage(role: .user, text: "以后合成私有场景时，保留私有建议")])
        defer { f.cleanup() }
        f.model.enqueue(.idle)
        await f.enable()
        XCTAssertEqual(f.host.store.state.activeHabits.first?.habit?.scene, "合成私有场景")
        await f.host.control(.disable)
        f.workspace.conversations[0].messages = [DesktopMessage(role: .user, text: "以后停用时，不应学习")]
        f.workspace.persist(f.workspace.conversations[0])
        await f.workspace.persistence?.value
        await f.host.flush()
        XCTAssertTrue(f.host.store.state.habitHistory.allSatisfy { $0.habit?.scene.isEmpty == true })
        await f.restart()
        let audit = f.host.store.state.habitHistory
        XCTAssertEqual(audit.map { $0.habit?.action }, [.correction, .withdraw])
        let panel = await f.host.panel()
        XCTAssertTrue(panel.habits.allSatisfy { $0.scene == "已撤回来源" && $0.suggestion.isEmpty })
        let file = try String(contentsOf: f.directory.appendingPathComponent("autonomy/state-v1.json"), encoding: .utf8)
        XCTAssertFalse(file.contains("合成私有场景") || file.contains("保留私有建议"))
    }

    func testChangingQueryAfterTwoMissesCanStillFindEvidence() async throws {
        let f = try await AutonomyFixture([DesktopMessage(role: .user, text: "作者韩微")])
        defer { f.cleanup() }
        f.model.enqueue(.tool("history_search", #"{"query":"旧书名"}"#),
                        .tool("history_search", #"{"query":"别名"}"#),
                        .tool("history_search", #"{"query":"韩微"}"#), .idle)
        await f.enable()
        XCTAssertEqual(f.host.store.state.last?.reads, 3)
        XCTAssertTrue(try XCTUnwrap(f.model.requests.last).text.contains("作者韩微"))
        XCTAssertEqual(f.host.store.state.last?.result, .idle)
    }

    func testLoginRoutesWithoutWireCapBlockOnlyLockedTokenRequests() async throws {
        for mode in [DesktopProviderAuthMode.codexOAuth, .chatgptSiwc] {
            let f = try await AutonomyFixture()
            defer { f.cleanup() }
            let settings = f.workspace.settings
            var config = try XCTUnwrap(settings.selectedProvider)
            config.kind = .responses
            config.authMode = mode
            try settings.saveProvider(config, apiKey: "")
            f.scheduler.isPaused = true
            await f.host.enable()
            f.host.setLimit("outputTokens", value: 128)
            f.scheduler.isPaused = false
            await f.tick()
            XCTAssertTrue(f.model.requests.isEmpty)
            XCTAssertEqual(f.host.store.state.last?.result, .blocked)
            XCTAssertEqual(f.host.store.state.tokens, 0)
            XCTAssertTrue(f.host.message?.contains("上限") == true)
            f.host.setLimit("outputTokens", value: nil)
            f.now = try XCTUnwrap(f.host.nextDate)
            f.model.enqueue(.idle)
            await f.tick()
            XCTAssertEqual(f.model.requests.count, 1)
        }
    }

    func testSwitchingLoginAccountInvalidatesConsentOnSameProvider() async throws {
        for mode in [DesktopProviderAuthMode.codexOAuth, .chatgptSiwc] {
            let f = try await AutonomyFixture()
            defer { f.cleanup() }
            let settings = f.workspace.settings
            var config = try XCTUnwrap(settings.selectedProvider)
            config.kind = .responses
            config.authMode = mode
            try settings.saveProvider(config, apiKey: "")
            f.model.enqueue(.idle)
            await f.enable()
            let file = f.directory.appendingPathComponent("autonomy/state-v1.json")
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("synthetic-account-A"))
            await f.restart()
            XCTAssertTrue(f.host.enabled)
            let generation = settings.credentialGeneration(for: config.id)
            f.login.accountID = "synthetic-account-B"
            await f.tick(7200)
            XCTAssertEqual(settings.credentialGeneration(for: config.id), generation)
            XCTAssertFalse(f.host.enabled)
            XCTAssertEqual(f.model.requests.count, 1)
            f.scheduler.isPaused = true
            await f.enable()
            XCTAssertTrue(f.host.enabled)
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("synthetic-account-B"))
            f.login.accountID = nil
            f.host.reconcile()
            XCTAssertFalse(f.host.enabled)
        }
    }

    func testReplacingOrClearingKeyInvalidatesPaidConsentButRenamingDoesNot() async throws {
        for key in ["synthetic-next", ""] {
            let f = try await AutonomyFixture()
            defer { f.cleanup() }
            let settings = f.workspace.settings
            f.model.enqueue(.idle)
            await f.enable()
            var config = try XCTUnwrap(settings.selectedProvider)
            config.name = "更名"
            try settings.saveProvider(config, apiKey: " fixture ")
            f.host.reconcile()
            await f.host.flush()
            XCTAssertTrue(f.host.enabled)
            try settings.saveProvider(config, apiKey: key)
            f.host.reconcile()
            await f.host.flush()
            await f.restart()
            await f.tick(7200)
            XCTAssertFalse(f.host.enabled)
            XCTAssertEqual(f.model.requests.count, 1)
            let raw = try String(contentsOf: f.directory.appendingPathComponent("autonomy/state-v1.json"), encoding: .utf8)
            XCTAssertFalse(raw.contains("synthetic-next"))
        }
    }

    func testLockedDayRollsBeforeTransportComputesFirstOutputCap() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.scheduler.isPaused = true
        await f.host.enable()
        f.host.setLimit("dailyTokens", value: 64_000)
        let yesterday = f.now.autonomyMillis / 86_400_000
        try f.host.store.update { s in
            s.day = yesterday
            s.tokens = 64_000
            s.runs = 9
        }
        f.scheduler.isPaused = false
        await f.tick()
        XCTAssertTrue(f.model.requests.isEmpty)
        f.model.enqueue(.idle)
        await f.tick(86_400)
        XCTAssertEqual(f.model.requests.count, 1)
        XCTAssertEqual(f.host.store.state.day, yesterday + 1)
        XCTAssertEqual(f.host.store.state.tokens, 150)
        XCTAssertEqual(f.host.store.state.runs, 1)
    }

    func testRepeatedEmptySearchStopsButDoesNotChangeBudget() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(.tool("history_search", #"{"query":"无结果"}"#),
                        .tool("history_search", #"{"query":"无结果"}"#),
                        .tool("history_search", #"{"query":"不应执行"}"#))
        await f.enable()
        XCTAssertEqual(f.host.store.state.last?.result, .blocked)
        XCTAssertEqual(f.host.store.state.last?.calls.count, 2)
        XCTAssertEqual(f.model.requests.last?.tools, [])
        XCTAssertGreaterThan(try XCTUnwrap(f.host.nextDate), f.now)
        try f.verifyQuiet()
    }

    func testDailyAndRunAdviceDoesNotStopOrResetCosts() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        let next = f.now.autonomyMillis + 60_000
        f.model.enqueue(.text(#"{"result":"idle","budgetChange":{"runTokens":100,"dailyTokens":120,"dailyRuns":1,"rounds":1},"nextOpportunityAt":\#(next)}"#),
                        .tool("history_search", #"{"query":"变化"}"#), .idle)
        await f.enable()
        await f.tick(60)
        XCTAssertEqual(f.model.requests.count, 3)
        XCTAssertEqual(f.host.store.state.runs, 2)
        XCTAssertEqual(f.host.store.state.tokens, 450)
        XCTAssertEqual(f.host.store.state.last?.tokens, 300)
        XCTAssertEqual(f.host.store.state.last?.result, .idle)
        XCTAssertEqual(f.host.store.state.budget.runTokens, 100)
        XCTAssertEqual(f.host.store.state.audit.count, 1)
        try f.verifyQuiet()
    }

    func testLockDuringRequestStopsAndCannotBeRemovedByModel() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(.wait)
        await f.host.enable()
        try await f.waitForRequest(1)
        f.host.setLimit("dailyRuns", value: 1)
        await f.host.flush()
        XCTAssertTrue(f.model.cancelled)
        let change = #"{"policyVersion":\#(f.host.store.state.policyVersion),"budgetChange":{"dailyRuns":8}}"#
        XCTAssertThrowsError(try f.host.changeBudget(change, owner: f.owner, runID: UUID()))
        await f.restart()
        await f.tick(5*3600)
        XCTAssertEqual(f.model.requests.count, 1)
        XCTAssertEqual(f.host.store.state.locks?["dailyRuns"], 1)
        try f.verifyQuiet()
    }

    func testExternalWaitDoesNotConsumeRunningTimeOrUserLock() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.scheduler.isPaused = true
        await f.host.enable()
        f.host.setLimit("seconds", value: 1)
        f.model.enqueue(.wait)
        f.scheduler.isPaused = false
        f.scheduler.tick()
        try await f.waitForRequest(1)
        let run = try XCTUnwrap(f.host.store.state.activeRun?.run)
        f.now.addTimeInterval(720)
        XCTAssertTrue(f.host.store.state.valid(run, now: f.now.autonomyMillis))
        await f.host.control(.stop)
        let last = try XCTUnwrap(f.host.store.state.last)
        XCTAssertEqual(last.waitMillis, 720_000)
        XCTAssertEqual(last.runningMillis(at: f.now.autonomyMillis), 0)
        let panel = await f.host.panel()
        XCTAssertEqual(panel.runs.first?.waitingSeconds, 720)
        XCTAssertTrue(f.model.cancelled)
        try f.verifyQuiet()
    }

    func testTotalToolLockAlsoCoversReads() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.scheduler.isPaused = true
        await f.host.enable()
        f.host.setLimit("toolCalls", value: 1)
        f.model.enqueue(.tool("history_search", #"{"query":"韩微"}"#), .idle)
        f.scheduler.isPaused = false
        await f.tick()
        XCTAssertEqual(f.host.store.state.last?.tools, 1)
        XCTAssertEqual(f.model.requests.last?.tools, [])
        try f.verifyQuiet()
    }

    private func feedbackTrial(_ f: AutonomyFixture, measure: Bool = false) async {
        f.model.enqueue(.tool("history_search", #"{"query":"反馈"}"#))
        if measure { f.model.enqueue(.tool("history_search", #"{"query":"原始资料"}"#)) }
        f.model.enqueue(.text(#"{"result":"idle","trial":{"scene":"整理","suggestion":"先对出处","resources":{"reads":22},"sourceRefs":["r1","r2"],"measureSearch":\#(measure)}} "#))
        await f.enable()
    }

    private func record(_ text: String, in f: AutonomyFixture) async {
        f.workspace.conversations[0].messages.append(DesktopMessage(role: .user, text: text))
        f.workspace.persist(f.workspace.conversations[0])
        await f.workspace.persistence?.value
        await f.host.flush()
    }

    func testRepeatedFeedbackFormsScopedTrialAndCorrectionTakesPrecedence() async throws {
        let rows = ["反馈（整理）：先查出处", "反馈（整理）：对好出处更准确"].map { DesktopMessage(role: .user, text: $0) }
        let f = try await AutonomyFixture(rows)
        defer { f.cleanup() }
        let original = f.workspace.agentSoul.revision
        await feedbackTrial(f)
        await f.restart()
        let trial = try XCTUnwrap(f.host.store.state.activeHabits.first)
        XCTAssertEqual(Set(trial.habit?.sources.map(\.id) ?? []), Set(rows.map { $0.id.uuidString }))
        XCTAssertEqual(trial.before.reads,16)
        XCTAssertEqual(trial.after.reads,22)
        XCTAssertNil(f.host.store.state.lastBudget)
        XCTAssertEqual(f.host.store.state.budget, AutonomyBudget())
        let panel = await f.host.panel()
        XCTAssertTrue(panel.habits.first?.source.contains(rows[0].id.uuidString) == true)
        XCTAssertTrue(panel.habits.first?.source.contains(rows[1].id.uuidString) == true)
        await record("以后整理时，先看结论", in:f)
        let correction = try XCTUnwrap(f.host.store.state.activeHabits.first)
        XCTAssertEqual(correction.habit?.action,.correction)
        XCTAssertEqual(correction.habit?.suggestion,"先看结论")
        f.model.enqueue(.idle)
        f.now = try XCTUnwrap(f.host.nextDate)
        await f.tick()
        XCTAssertTrue(f.model.requests.last?.text.contains("先看结论") == true)
        XCTAssertFalse(f.model.requests.last?.text.contains("先对出处") == true)
        await f.host.rollback(id:correction.runId)
        XCTAssertEqual(f.host.store.state.activeHabits.first?.runId,trial.runId)
        await f.host.rollback(id:trial.runId)
        await f.restart()
        XCTAssertTrue(f.host.store.state.activeHabits.isEmpty)
        XCTAssertEqual(f.workspace.agentSoul.revision,original)
        XCTAssertTrue(f.workspace.knowledge.memories.isEmpty)
    }

    func testOneOffExceptionAndSilenceNeverChangeHabitOrPersona() async throws {
        let rows = [DesktopMessage(role:.user, text:"纠正（整理）：先说结论")]
        let f = try await AutonomyFixture(rows)
        defer { f.cleanup() }
        let revision = f.workspace.agentSoul.revision
        f.model.enqueue(.idle)
        await f.enable()
        let first = try XCTUnwrap(f.host.store.state.activeHabits.first)
        await record("纠正（整理）：这次先查出处", in:f)
        f.model.enqueue(.text(#"{"result":"note","summary":"本次先查出处"}"#), .idle)
        for _ in 0..<2 {
            f.now = try XCTUnwrap(f.host.nextDate)
            await f.tick()
        }
        let panel = await f.host.panel()
        XCTAssertEqual(panel.notes.first?.summary, "本次先查出处")
        XCTAssertEqual(f.host.store.state.last?.result,.idle)
        XCTAssertEqual(f.host.store.state.activeHabits.first?.runId,first.runId)
        XCTAssertEqual(f.host.store.state.audit.count,1)
        XCTAssertEqual(f.workspace.agentSoul.revision,revision)
        XCTAssertEqual(f.host.store.state.budget, AutonomyBudget())
    }

    func testMeasuredTrialRollsBackOnlyAfterComparableRealSearch() async throws {
        let rows = ["原始资料", "反馈（整理）：找依据", "反馈（整理）：多找出处"].map { DesktopMessage(role:.user, text:$0) }
        let f = try await AutonomyFixture(rows)
        defer { f.cleanup() }
        await feedbackTrial(f,measure:true)
        let trial = try XCTUnwrap(f.host.store.state.activeHabits.first)
        XCTAssertEqual(trial.habit?.searchYield,1)
        XCTAssertEqual(f.host.store.state.last?.searches,1)
        XCTAssertEqual(f.host.store.state.last?.reads,2)
        let applied = AutonomyModel.Reply.text(#"{"result":"idle","appliedTrial":"\#(trial.runId)"}"#)
        f.model.enqueue(applied,.tool("history_search", #"{"query":"不存在的资料"}"#),applied)
        f.now = try XCTUnwrap(f.host.nextDate)
        await f.tick()
        XCTAssertEqual(f.host.store.state.activeHabits.first?.runId,trial.runId)
        f.now = try XCTUnwrap(f.host.nextDate)
        await f.tick()
        XCTAssertTrue(f.host.store.state.activeHabits.isEmpty)
        let audit = try XCTUnwrap(f.host.store.state.audit.last)
        XCTAssertEqual(audit.habit?.action,.revert)
        XCTAssertEqual(audit.habit?.replaces,trial.runId)
        XCTAssertEqual(audit.runId,f.host.store.state.last?.run.runId)
        XCTAssertEqual(audit.before.reads,22)
        XCTAssertEqual(audit.after.reads,16)
        XCTAssertEqual(f.host.store.state.last?.searchYield,0)
        try f.verifyQuiet(rows)
    }

    func testFeedbackProvenanceRefusesAssistantAndRetractsDeletedSources() async throws {
        for role in [DesktopMessageRole.user,.assistant] {
            let rows = [DesktopMessage(role:.user,text:"反馈（整理）：查出处"),
                        DesktopMessage(role:role,text:"反馈（整理）：多看出处")]
            let f = try await AutonomyFixture(rows)
            defer { f.cleanup() }
            await feedbackTrial(f)
            XCTAssertEqual(f.host.store.state.activeHabits.count, role == .user ? 1 : 0)
            f.workspace.conversations[0].messages.removeLast()
            f.workspace.persist(f.workspace.conversations[0])
            await f.workspace.persistence?.value
            await f.host.flush()
            XCTAssertTrue(f.host.store.state.activeHabits.isEmpty)
            XCTAssertFalse(f.host.store.state.audit.contains { $0.habit?.suggestion == "先对出处" })
        }
    }

    func testCrossesUnmodifiedDailyAndRunSuggestionsWithRealLedgerSettlement() async throws {
        let rows = [DesktopMessage(role:.user, text:"核对新材料")]
        let f = try await AutonomyFixture(rows)
        defer { f.cleanup() }
        f.scheduler.isPaused = true
        await f.host.enable()
        try f.host.store.update {
            $0.day = f.now.autonomyMillis / 86_400_000
            $0.runs = 16
            $0.tokens = 511_999
        }
        f.model.reportUsage(64_001)
        f.model.enqueue(.tool("history_search", #"{"query":"核对"}"#),
                        .text(#"{"result":"idle","reason":"还有新材料，核完这一条再停。"}"#))
        f.scheduler.isPaused = false
        await f.tick()
        let state = f.host.store.state
        XCTAssertEqual(state.last?.tokens,128_002)
        XCTAssertEqual(state.tokens,640_001)
        XCTAssertEqual(state.runs,17)
        XCTAssertEqual(state.last?.reads,1)
        XCTAssertEqual(state.last?.result,.idle)
        XCTAssertEqual(state.budget,AutonomyBudget())
        XCTAssertTrue(state.audit.isEmpty)
        let panel = await f.host.panel()
        XCTAssertEqual(panel.runs.first?.adjustment?.scope,.temporary)
        XCTAssertEqual(panel.runs.first?.adjustment?.reason,"还有新材料，核完这一条再停。")
        try f.verifyQuiet(rows)
    }

    func testExplicitNoImprovementRollsBackCommunicationAdvice() async throws {
        let rows = ["反馈（整理）：开头简短一些", "反馈（整理）：先说重点"].map { DesktopMessage(role:.user, text:$0) }
        let f = try await AutonomyFixture(rows)
        defer { f.cleanup() }
        f.model.enqueue(.tool("history_search", #"{"query":"反馈"}"#),
                        .text(#"{"result":"idle","trial":{"scene":"整理","suggestion":"先说重点","sourceRefs":["r1","r2"]}}"#))
        await f.enable()
        XCTAssertEqual(f.host.store.state.activeHabits.count,1)
        await record("效果（整理）：没有改善", in:f)
        XCTAssertTrue(f.host.store.state.activeHabits.isEmpty)
        let audit = try XCTUnwrap(f.host.store.state.audit.last)
        XCTAssertEqual(audit.habit?.action,.revert)
        XCTAssertEqual(audit.habit?.sources.first?.id,f.workspace.conversations[0].messages.last?.id.uuidString)
        await f.restart()
        XCTAssertTrue(f.host.store.state.activeHabits.isEmpty)
    }
}
#endif

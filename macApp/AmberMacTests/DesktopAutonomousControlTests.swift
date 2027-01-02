#if !AMBER_MAC_PREVIEW && canImport(Shared)
import XCTest
@preconcurrency import Shared
@testable import AmberMac

@MainActor final class DesktopAutonomousControlTests: XCTestCase {
    func testStopCancelsAndLateResultCannotCreate() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(.wait)
        await f.host.enable()
        try await f.waitForRequest(1)
        let old = try XCTUnwrap(f.host.store.state.activeRun?.run)
        await f.host.control(.stop)
        XCTAssertTrue(f.model.cancelled)
        XCTAssertTrue(f.host.enabled)
        XCTAssertEqual(f.host.store.state.last?.reason, "cancelled")
        XCTAssertFalse(f.host.store.state.valid(old, now: f.now.autonomyMillis))
        await f.tick(3600)
        XCTAssertEqual(f.model.requests.count, 1)
        try f.verifyQuiet()
    }

    func testForegroundTakesPriority() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(.wait)
        await f.host.enable()
        try await f.waitForRequest(1)
        let input = DesktopMessage(role: .user, text: "我自己来")
        f.workspace.conversations[0].messages.append(input)
        f.workspace.persist(f.workspace.conversations[0])
        await f.workspace.persistence?.value
        await f.host.flush()
        XCTAssertTrue(f.model.cancelled)
        XCTAssertEqual(f.model.requests.count, 1)
        try f.verifyQuiet([input])
    }

    func testDisableFreezeClearAndExistingReminder() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(f.create(), .wait, .idle)
        await f.enable()
        let reminder = DesktopScheduledTask(name: "提醒", prompt: "保留", schedule: .once(f.now.addingTimeInterval(3700)))
        let error = await f.scheduler.save(task: reminder)
        XCTAssertNil(error)
        f.now.addTimeInterval(3600)
        f.scheduler.tick()
        try await f.waitForRequest(2)
        await f.host.control(.disable)
        await f.restart()
        XCTAssertFalse(f.host.enabled)
        XCTAssertTrue(f.host.store.state.intents.first?.frozen == true)
        XCTAssertNil(f.host.store.state.intents.first?.revisitAfter)
        await f.tick(100)
        await f.scheduler.flush()
        await f.tick(1800)
        XCTAssertEqual(f.scheduled, 1)
        XCTAssertEqual(f.notifications, 1)
        XCTAssertEqual(f.model.requests.count, 2)
        await f.enable()
        XCTAssertTrue(f.host.store.state.intents.first?.frozen == true)
        let tokens = f.host.store.state.tokens
        await f.host.control(.clear)
        XCTAssertTrue(f.host.enabled)
        XCTAssertTrue(f.host.store.state.intents.isEmpty)
        XCTAssertEqual(f.host.store.state.tokens, tokens)
        XCTAssertEqual(f.scheduler.tasks.first?.id, reminder.id)
    }

    func testSamePreferencesDifferentChoicesWithNoPersonaOrMemoryWrite() async throws {
        let rows = [DesktopMessage(role: .user, text:"讨论山河更鼓")]
        let f = try await AutonomyFixture(rows, localChat:true)
        defer { f.cleanup() }
        let prefs = f.host.store.state.budget
        let persona = f.workspace.agentSoul.revision
        let memory = f.workspace.knowledge.memories
        f.model.enqueue(.idle)
        await f.enable()
        let initial = await f.host.panel()
        XCTAssertTrue(initial.notes.isEmpty)
        f.host.setGrant(.continuation, allowed: true)
        f.host.setConfirmedLocalChat(true)
        let next = try XCTUnwrap(f.host.nextDate)
        f.model.enqueue(.tool("history_search", #"{"query":"山河"}"#),
                        .text(#"{"result":"later","summary":"聊聊韩微的转变"}"#))
        await f.tick(next.timeIntervalSince(f.now))
        let panel = await f.host.panel()
        XCTAssertEqual(panel.notes.map(\.summary), ["聊聊韩微的转变"])
        let user = DesktopMessage(role:.user, text:"接着聊")
        let model = try XCTUnwrap(f.workspace.settings.selectedProvider)
        let context = try XCTUnwrap(f.host.continuation(owner:f.owner, user:user, model:model))
        XCTAssertTrue(context.text.contains("聊聊韩微的转变"))
        XCTAssertTrue(context.permits("继续讨论"))
        XCTAssertNil(f.host.continuation(owner:f.owner, user:user, model:model))
        await f.host.forget(.note(try XCTUnwrap(panel.notes.first?.id)))
        XCTAssertFalse(context.permits("旧内容"))
        XCTAssertNil(f.host.continuation(owner:f.owner, user:.init(role:.user,text:"还有吗"), model:model))
        XCTAssertEqual(f.host.store.state.budget,prefs)
        XCTAssertEqual(f.workspace.agentSoul.revision,persona)
        XCTAssertEqual(f.workspace.knowledge.memories,memory)
        try f.verifyQuiet(rows)
    }

    func testPrivateNoteNeverTravelsToChatAndSensitiveResultIsNotStored() async throws {
        let f = try await AutonomyFixture(localChat:true)
        defer { f.cleanup() }
        f.model.enqueue(.text(#"{"result":"note","summary":"私下保留的兴趣"}"#))
        await f.enable()
        f.host.setGrant(.continuation, allowed:true)
        let model = try XCTUnwrap(f.workspace.settings.selectedProvider)
        XCTAssertNil(f.host.continuation(owner:f.owner,user:.init(role:.user,text:"随便聊聊"),model:model))
        let next = try XCTUnwrap(f.host.nextDate)
        f.model.enqueue(.text(#"{"result":"later","summary":"密码 PRIVATE_FIXTURE"}"#))
        await f.tick(next.timeIntervalSince(f.now))
        let panel = await f.host.panel()
        XCTAssertEqual(panel.notes.map(\.summary), ["私下保留的兴趣"])
        XCTAssertEqual(f.host.store.state.last?.result,.blocked)
        XCTAssertFalse(f.model.requests.last?.text.contains("私下保留的兴趣") == true)
        try f.verifyQuiet()
    }

    func testContactRequiresSeparateGrantAndDoesNotReplayAfterRevocation() async throws {
        final class Isolated: DesktopAutonomyContactChannel {
            var calls = 0
            func send(id: String, owner: UUID, body: String) throws -> String? {
                calls += 1
                return id
            }
        }
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        let channel = Isolated()
        f.host.contactChannel = channel
        let reply = AutonomyModel.Reply.text(#"{"result":"contact","topic":"随想","summary":"想起一个有趣的问题"}"#)
        f.model.enqueue(reply, reply, reply)
        await f.enable()
        XCTAssertEqual(channel.calls,0)
        f.host.setGrant(.contact,allowed:true)
        await f.tick(try XCTUnwrap(f.host.nextDate).timeIntervalSince(f.now))
        XCTAssertEqual(channel.calls,1)
        XCTAssertEqual(f.host.store.state.last?.route,"已写入本机动态")
        f.host.setGrant(.contact,allowed:false)
        await f.tick(try XCTUnwrap(f.host.nextDate).timeIntervalSince(f.now))
        XCTAssertEqual(channel.calls,1)
        try f.verifyQuiet()
    }

    func testLocalProposalCannotOpenAnUnboundInbox() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.scheduler.isPaused = true
        await f.host.enable()
        f.host.setGrant(.drafts, allowed: true)
        f.model.enqueue(.text(#"{"result":"proposal","operation":"submit","topic":"导出建议","summary":"缺少格式选项","expected":"可选择格式"}"#))
        f.scheduler.isPaused = false
        await f.tick()
        XCTAssertEqual(f.host.store.state.last?.route, "仅本机开发草稿")
        XCTAssertTrue(f.workspace.mcp.store.servers.isEmpty)
        try f.verifyQuiet()
    }

    func testAuthorizedDirectChatGetsOnlyTransientContinuation() async throws {
        let f = try await AutonomyFixture([DesktopMessage(role:.user, text:"上一轮聊了什么")],localChat:true)
        defer { f.cleanup() }
        f.provider.testTransport = f.model
        f.model.enqueue(.text(#"{"result":"later","summary":"接续线索甲"}"#), .text("聊聊新的理解。"))
        await f.enable()
        f.host.setGrant(.continuation, allowed: true)
        f.host.setConfirmedLocalChat(true)
        f.workspace.draft = "继续聊"
        f.workspace.send()
        try await f.waitForRequest(2)
        for _ in 0..<200 where f.workspace.isGenerating { try await Task.sleep(for:.milliseconds(5)) }
        XCTAssertFalse(f.workspace.isGenerating)
        let request = try XCTUnwrap(f.model.requests.last)
        XCTAssertTrue(request.text.contains("接续线索甲"))
        XCTAssertEqual(request.roles.first, "system")
        XCTAssertFalse(try DesktopJSON.encode(f.storage.values).contains("接续线索甲"))
        XCTAssertFalse(try DesktopJSON.encode(f.workspace.agentTasks.records).contains("接续线索甲"))
        let chat = try XCTUnwrap(f.workspace.selectedConversation)
        XCTAssertEqual(chat.messages.filter { $0.role == .user }.map(\.text), ["上一轮聊了什么", "继续聊"])
        XCTAssertFalse(try DesktopJSON.encode(chat).contains("接续线索甲"))
        XCTAssertEqual(chat.messages.last?.text, "聊聊新的理解。")
    }

    func testDirectFollowupReusesTransientContextOnlyForSupersededFirstRequest() async throws {
        let f = try await AutonomyFixture(localChat: true)
        defer { f.cleanup() }
        f.provider.testTransport = f.model
        f.model.enqueue(.text(#"{"result":"later","summary":"只在本机的接续线索"}"#), .wait, .wait)
        await f.enable()
        f.host.setGrant(.continuation, allowed: true)
        f.host.setConfirmedLocalChat(true)
        let w = f.workspace
        w.draft = "接着说"
        w.send()
        try await f.waitForRequest(2)
        let active = try XCTUnwrap(w.composerFollowupTask)
        w.draft = "先谈重点"
        w.send()
        try await f.waitForRequest(3)
        for request in f.model.requests.suffix(2) {
            XCTAssertTrue(request.text.contains("只在本机的接续线索"))
        }
        XCTAssertTrue(try XCTUnwrap(f.model.requests.last).text.contains("先谈重点"))
        XCTAssertFalse(w.canDetach(active))
        XCTAssertNotNil(active.run.permitsAutonomyOutput)
        f.host.setGrant(.continuation, allowed: false)
        w.apply([.snapshot(text: "不能展示", reasoning: ""), .complete], for: f.owner, token: active.token)
        await w.persistence?.value
        XCTAssertEqual(w.selectedConversation?.messages.filter { $0.role == .user }.suffix(2).map(\.text), ["接着说", "先谈重点"])
        XCTAssertFalse(try DesktopJSON.encode(f.storage.values).contains("只在本机的接续线索"))
        XCTAssertFalse(try DesktopJSON.encode(f.storage.values).contains("不能展示"))
    }

    func testContinuationCannotDetachAfterCheckpointAndRevocationClearsDisk() async throws {
        let f = try await AutonomyFixture(localChat: true, diskBacked: true)
        defer { f.cleanup() }
        let w = f.workspace
        f.provider.testTransport = f.model
        f.model.enqueue(.text(#"{"result":"later","summary":"本机待聊线索"}"#), .wait)
        await f.enable()
        f.host.setGrant(.continuation, allowed: true)
        f.host.setConfirmedLocalChat(true)
        w.draft = "继续说"
        w.send()
        try await f.waitForRequest(2)
        XCTAssertTrue(try XCTUnwrap(f.model.requests.last).text.contains("本机待聊线索"))
        let token = try XCTUnwrap(w.activeTasks.keys.first)
        let active = try XCTUnwrap(w.activeTasks[token])
        XCTAssertNotNil(active.run.permitsAutonomyOutput)
        let partial = DesktopMessage(id: active.initialAssistantID, role: .assistant, text: "撤权前暂存的回答", state: .streaming)
        let saved = await w.persistAgentTurns([partial], owner: f.owner, token: token)
        XCTAssertTrue(saved)
        let disk = DesktopKMPConversationStorage(directory: f.directory)
        let before = try await disk.load(f.owner)
        XCTAssertEqual(before?.messages.last?.text, partial.text)
        XCTAssertFalse(w.canDetach(active))
        do {
            _ = try await w.detachToBackground(token)
            XCTFail("接续轮不能转后台")
        } catch DesktopRuntimeError.message { }
        XCTAssertNil(w.backgroundTokens[token])
        XCTAssertNotNil(w.activeTasks[token])
        f.host.setGrant(.continuation, allowed: false)
        w.apply([.complete], for: f.owner, token: token)
        await w.persistence?.value
        let after = try await disk.load(f.owner)
        XCTAssertEqual(after?.messages.filter { $0.role == .user }.map(\.text), ["继续说"])
        XCTAssertFalse(try DesktopJSON.encode(after).contains(partial.text))
        let journal = f.directory.appendingPathComponent("journal")
        let records = try FileManager.default.contentsOfDirectory(at: journal, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .map { try JSONDecoder().decode(DesktopAgentTask.self, from: Data(contentsOf: $0)) }
        XCTAssertFalse(records.isEmpty)
        XCTAssertTrue(records.allSatisfy { $0.background == nil })
        XCTAssertFalse(try DesktopJSON.encode(records).contains(partial.text))
    }

    func testRevokedContinuationDiscardsStreamingCheckpointAndBareCompletion() async throws {
        for terminal in [true, false] {
            let f = try await AutonomyFixture(localChat: true)
            defer { f.cleanup() }
            let w = f.workspace
            f.provider.testTransport = f.model
            f.model.enqueue(.text(#"{"result":"later","summary":"本机待聊"}"#), .wait)
            await f.enable()
            f.host.setGrant(.continuation, allowed: true)
            f.host.setConfirmedLocalChat(true)
            w.draft = "继续"
            w.send()
            try await f.waitForRequest(2)
            let token = try XCTUnwrap(w.activeTasks.keys.first)
            let active = try XCTUnwrap(w.activeTasks[token])
            XCTAssertNotNil(active.run.permitsAutonomyOutput)
            let partial = DesktopMessage(id: active.initialAssistantID, role: .assistant, text: "待丢弃的私有回答",
                                         reasoning: "私有推理", state: .streaming)
            let saved = await w.persistAgentTurns([partial], owner: f.owner, token: token)
            XCTAssertTrue(saved)
            XCTAssertTrue(try DesktopJSON.encode(f.storage.values).contains(partial.text))
            f.host.setGrant(.continuation, allowed: false)
            if terminal {
                w.apply([.complete], for: f.owner, token: token)
            } else {
                w.apply([.snapshot(text: "继续追加", reasoning: "")], for: f.owner, token: token)
            }
            await w.persistence?.value
            XCTAssertNil(w.activeTasks[token])
            XCTAssertEqual(w.conversations.first?.messages.last?.state, .cancelled)
            for value in [try DesktopJSON.encode(w.conversations), try DesktopJSON.encode(f.storage.values)] {
                XCTAssertFalse(value.contains(partial.text) || value.contains("私有推理") || value.contains("继续追加"))
                XCTAssertTrue(value.contains("继续"))
            }
        }
    }

    func testRevokedToolOnlyCheckpointCannotStartAnotherStep() async throws {
        let f = try await AutonomyFixture(localChat: true)
        defer { f.cleanup() }
        let w = f.workspace
        f.provider.testTransport = f.model
        f.model.enqueue(.text(#"{"result":"later","summary":"待聊"}"#), .wait)
        await f.enable()
        f.host.setGrant(.continuation, allowed: true)
        f.host.setConfirmedLocalChat(true)
        w.draft = "今天"
        w.send()
        try await f.waitForRequest(2)
        let token = try XCTUnwrap(w.activeTasks.keys.first)
        let active = try XCTUnwrap(w.activeTasks[token])
        let tool = try DesktopProviderBridge.shared.toolInvocation(callId: "private-call", name: "history_search",
                                                                  arguments: #"{"query":"私有参数"}"#)
        let json = try DesktopProviderBridge.shared.snapshot(messages: [tool], assistantId: active.initialAssistantID.uuidString)
        let turns = try DesktopJSON.decode([DesktopMessage].self, from: json)
        XCTAssertTrue(try XCTUnwrap(turns.first).text.isEmpty)
        XCTAssertFalse(try XCTUnwrap(turns.first).tools.isEmpty)
        f.host.setGrant(.continuation, allowed: false)
        XCTAssertFalse(active.run.permitsOutput([.snapshot(text: "", reasoning: "私有推理")]))
        let saved = await w.persistAgentTurns(turns, owner: f.owner, token: token)
        XCTAssertFalse(saved)
        await w.persistence?.value
        XCTAssertNil(w.activeTasks[token])
        XCTAssertFalse(try DesktopJSON.encode(f.storage.values).contains("私有参数"))
        XCTAssertEqual(f.model.requests.count, 2)
    }

    func testFollowupBeforeInitialUploadBindsOnceAndRechecksPermission() async throws {
        let generation = DesktopGeneration()
        let sink = DesktopEngineTranscript(input: [], responseID: UUID(), generation: generation)
        var permitted = true
        generation.prepareAutonomyContext = {
            generation.permitsAutonomyOutput = { _ in permitted }
            return "接续"
        }
        let first = try await sink.initialLocalContext(count: 1, trailingUsers: 1)
        XCTAssertEqual(first, "接续")
        XCTAssertFalse(sink.allowsAutomationRoute)
        permitted = false
        do {
            _ = try await sink.initialLocalContext(count: 2, trailingUsers: 2)
            XCTFail("撤权后不得重发接续线索")
        } catch is CancellationError {}
    }

    func testLocalContinuationPinsSubsequentAutomationToChat() async throws {
        let generation = DesktopGeneration()
        let sink = DesktopEngineTranscript(input: [], responseID: UUID(), generation: generation)
        XCTAssertTrue(sink.allowsAutomationRoute)
        generation.prepareAutonomyContext = {
            generation.permitsAutonomyOutput = { _ in true }
            return "本机接续"
        }
        let context = try await sink.initialLocalContext(count: 0)
        XCTAssertNotNil(context)
        XCTAssertFalse(sink.allowsAutomationRoute)
        let later = try await sink.initialLocalContext(count: 2)
        XCTAssertNil(later)
        XCTAssertFalse(sink.allowsAutomationRoute)
    }

    func testForgetCancelsInFlightAndRefusesRecreatedTopic() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(f.create(), .wait)
        await f.enable()
        let id = try XCTUnwrap(f.host.store.state.intents.first?.intentId)
        f.now.addTimeInterval(3600)
        f.scheduler.tick()
        try await f.waitForRequest(2)
        await f.host.forget(.intent(id))
        XCTAssertTrue(f.model.cancelled)
        XCTAssertTrue(f.host.store.state.intents.isEmpty)
        f.now = try XCTUnwrap(f.host.nextDate)
        f.model.enqueue(f.create())
        await f.tick()
        XCTAssertTrue(f.host.store.state.intents.isEmpty)
        XCTAssertEqual(f.host.store.state.last?.result, .blocked)
        try f.verifyQuiet()
    }

    // Exercise the real host and local note adapter using only a temporary
    // workspace. Advancing the synthetic clock leaves the contact ledger intact.
    private func contactTick(_ f: AutonomyFixture, after seconds: Int = 60,
                             _ replies: AutonomyModel.Reply...) async throws {
        f.now.addTimeInterval(Double(seconds))
        try f.host.store.update { $0.nextWindow = f.now.autonomyMillis }
        for reply in replies { f.model.enqueue(reply) }
        await f.tick()
    }

    func testHostContactReadbackDedupAndExplicitFeedbackAcrossRestart() async throws {
        for feedback in [DesktopAutonomyContactGate.Feedback.declined, .resolved] {
            let rows = ["新展览", "美术馆"].map { DesktopMessage(role:.user, text:$0) }
            let f = try await AutonomyFixture(rows, persistTestNotes: true)
            defer { f.cleanup() }
            f.model.enqueue(.idle)
            await f.enable()
            XCTAssertFalse(f.host.permits(.contact))
            f.host.setGrant(.contact,allowed:true)
            let search = AutonomyModel.Reply.tool("history_search", #"{"query":"展览"}"#)
            let other = AutonomyModel.Reply.tool("history_search", #"{"query":"美术馆"}"#)
            let body = AutonomyModel.Reply.text(#"{"result":"contact","topic":"展讯","sourceRefs":["r1"],"summary":"新展览开幕了"}"#)
            try await contactTick(f,search,body)
            let notes = f.workspace.agentNotes
            let note = try XCTUnwrap(notes.listActive().first)
            let reloaded = DesktopAgentNotesStore(storageFile:f.directory.appendingPathComponent("test-notes.json"))
            XCTAssertEqual(reloaded.findById(note.id),note)
            XCTAssertEqual(note.body,"新展览开幕了")
            XCTAssertTrue(note.isMainPersona)
            XCTAssertFalse(note.read)
            XCTAssertEqual(reloaded.unreadCount(),1)
            XCTAssertEqual(f.host.store.state.contactLedger?.attempts[note.id]?.confirmed,true)
            XCTAssertTrue(try notes.markRead(id: note.id))
            XCTAssertTrue(f.host.canRespondToContact(note.id))
            XCTAssertFalse(f.host.canRespondToContact("other"))
            await f.restart()
            try await contactTick(f, after: 1801, other,search,
                .text(#"{"result":"contact","topic":"展讯","sourceRefs":["r2"],"summary":"换种表述再发一次"}"#))
            XCTAssertEqual(f.host.store.state.last?.route,"已有同主题留言，本次未写入")
            let version = f.host.store.state.policyVersion
            try f.host.respondToContact(note.id,feedback:feedback)
            XCTAssertGreaterThan(f.host.store.state.policyVersion,version)
            XCTAssertFalse(f.host.canRespondToContact(note.id))
            await f.restart()
            try await contactTick(f,after:1801,other,body)
            XCTAssertEqual(f.host.store.state.last?.route,"已停止联系")
            XCTAssertEqual(notes.listActive().count,1)
            XCTAssertEqual(notes.unreadCount(),0)
            XCTAssertEqual(f.workspace.conversations[0].messages,rows)
            XCTAssertEqual(f.notifications,0)
            XCTAssertEqual(f.host.store.state.contactLedger?.attempts.count,1)
        }
    }

    func testHostContactNeedsSafeExceptionReasonAndRespectsSeparateUserLimits() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(.idle)
        await f.enable()
        f.host.setGrant(.contact,allowed:true)
        try await contactTick(f, .text(#"{"result":"contact","topic":"新书","summary":"发现一本新书"}"#))
        let valid = AutonomyModel.Reply.text(#"{"result":"contact","topic":"书展","summary":"展会提前开场","reason":"开场时间刚刚提前。"}"#)
        try await contactTick(f, .text(#"{"result":"contact","topic":"书展","summary":"展会提前开场"}"#))
        XCTAssertEqual(f.workspace.agentNotes.listActive().count,1)
        try await contactTick(f, .text(#"{"result":"contact","topic":"书展","summary":"展会提前开场","reason":"<analysis>PRIVATE_FIXTURE</analysis>"}"#))
        XCTAssertEqual(f.host.store.state.last?.result,.blocked)
        XCTAssertFalse(try DesktopJSON.encode(f.host.store.state).contains("PRIVATE_FIXTURE"))
        XCTAssertEqual(f.workspace.agentNotes.listActive().count,1)
        f.host.setLimit("contactCooldownMinutes", value:10)
        await f.restart()
        try await contactTick(f, valid)
        XCTAssertEqual(f.workspace.agentNotes.listActive().count,1)
        try await contactTick(f,after:7 * 60,valid)
        let confirmed = try XCTUnwrap(f.host.store.state.contactLedger?.attempts)
        XCTAssertEqual(confirmed.count,2)
        XCTAssertEqual(confirmed.values.compactMap(\.exceptionReason),["开场时间刚刚提前。"])
        f.host.setLimit("dailyContacts",value:2)
        let version = f.host.store.state.policyVersion
        XCTAssertThrowsError(try f.host.changeBudget(#"{"policyVersion":\#(version),"budgetChange":{"dailyContacts":9}}"#,owner:f.owner,runID:UUID()))
        await f.restart()
        try await contactTick(f,after:2000,.text(#"{"result":"contact","summary":"今天第三个话题","reason":"有新情况"}"#))
        XCTAssertEqual(f.workspace.agentNotes.listActive().count,2)
        XCTAssertEqual(f.host.store.state.budget,AutonomyBudget())
        XCTAssertGreaterThan(f.host.store.state.runs,2)
    }

    func testReviewWithoutNewEvidenceCannotContactAndLaterNeverSends() async throws {
        let f = try await AutonomyFixture([DesktopMessage(role:.user,text:"第一场")])
        defer { f.cleanup() }
        f.model.enqueue(.tool("history_search",#"{"query":"第一场"}"#),f.create(after:60))
        await f.enable()
        f.host.setGrant(.contact,allowed:true)
        f.model.enqueue(.text(#"{"result":"contact","summary":"没有变化","sourceRefs":["r1"]}"#))
        await f.tick(60)
        XCTAssertEqual(f.host.store.state.last?.route,"已停止联系")
        try await contactTick(f,.text(#"{"result":"later","summary":"留到下次自然聊"}"#))
        let panel = await f.host.panel()
        XCTAssertEqual(panel.notes.first?.state,.forLater)
        XCTAssertTrue(f.workspace.agentNotes.listActive().isEmpty)
        XCTAssertTrue(f.host.store.state.contactLedger?.attempts.isEmpty ?? true)
    }

    func testHostContactRevocationInvalidatesInflightDecision() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(.idle,.wait)
        await f.enable()
        f.host.setGrant(.contact,allowed:true)
        f.now = try XCTUnwrap(f.host.nextDate)
        f.scheduler.tick()
        try await f.waitForRequest(2)
        let version = f.host.store.state.policyVersion
        f.host.setGrant(.contact,allowed:false)
        await f.host.flush()
        XCTAssertTrue(f.model.cancelled)
        XCTAssertGreaterThan(f.host.store.state.policyVersion,version)
        XCTAssertNil(f.host.store.state.contactLedger)
        try f.verifyQuiet()
    }

    func testLegacyContactReceiptStillPreventsReplayAndHasNoInventedFeedback() throws {
        let raw = #"{"attempts":{"old":{"time":0,"confirmed":true}},"mutedTopics":[]}"#
        let decoded = try JSONDecoder().decode(DesktopAutonomyContactGate.Ledger.self,from:Data(raw.utf8))
        XCTAssertEqual(decoded.attempts["old"]?.confirmed,true)
        XCTAssertFalse(decoded.acceptsFeedback(for:"old"))
    }

    func testExternalChatAndLegacyGrantsCannotReceiveOrConsumeNotes() async throws {
        for local in [false, true] {
            let f = try await AutonomyFixture(localChat: local)
            defer { f.cleanup() }
            f.provider.testTransport = f.model
            // Ungrounded note (no verified shareable sources) stays share=.local.
            f.model.enqueue(.text(#"{"result":"later","summary":"只在本机出现的线索"}"#), .text("正常聊天"))
            await f.enable()
            if local {
                try f.host.store.update { $0.grants = [.continuation] }
            } else { f.host.setGrant(.continuation, allowed:true) }
            XCTAssertTrue(f.host.permits(.continuation))
            XCTAssertFalse(f.host.isLocalInferenceConfirmed)
            f.workspace.draft = "继续"
            f.workspace.send()
            try await f.waitForRequest(2)
            for _ in 0..<200 where f.workspace.isGenerating { try await Task.sleep(for:.milliseconds(5)) }
            XCTAssertFalse(try XCTUnwrap(f.model.requests.last).text.contains("只在本机出现的线索"))
            let panel = await f.host.panel()
            XCTAssertEqual(panel.notes.first?.share, .local)
            XCTAssertTrue(try XCTUnwrap(panel.notes.first).offeredTo.isEmpty)
        }
        for endpoint in ["http://127.0.0.1:3425/v1", "http://localhost:9000/v1", "https://example.invalid/v1"] {
            XCTAssertFalse(DesktopAutonomy.localCandidate(.init(name:"Ollama",kind:.openAI,baseURL:endpoint,modelID:"chat")))
        }
        XCTAssertFalse(DesktopAutonomy.localCandidate(.init(name:"Ollama",kind:.openAI,
            baseURL:"http://localhost:11434/v1",modelID:"chat:cloud")))
    }

    func testCloudMainChatContinuesAccountNotesWhileBlockingLocalAndLegacyNotes() async throws {
        let user = DesktopMessage(role: .user, text: "周六去上海看宋代绘画展", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        let f = try await AutonomyFixture([user], localChat: false)
        defer { f.cleanup() }
        try f.pairCloudSync(acceptedMessages: [user])
        await f.restart()
        f.provider.testTransport = f.model
        f.model.enqueue(
            .tool("history_search", #"{"query":"宋代绘画"}"#),
            .text(#"{"result":"later","summary":"宋代绘画展加开了夜场","verified":false}"#),
            .tool("history_search", #"{"query":"宋代绘画"}"#),
            .text(#"{"result":"later","summary":"仅留本机的随想","private":true}"#),
            .text("好的，我们聊聊夜场。")
        )
        await f.enable()
        f.host.setGrant(.continuation, allowed: true)
        XCTAssertTrue(f.host.permits(.continuation))
        XCTAssertFalse(f.host.isLocalInferenceConfirmed)
        f.now = try XCTUnwrap(f.host.nextDate)
        await f.tick()
        let panel = await f.host.panel()
        XCTAssertEqual(panel.notes.count, 2)
        let accountNote = try XCTUnwrap(panel.notes.first { $0.summary.contains("夜场") })
        let localNote = try XCTUnwrap(panel.notes.first { $0.summary.contains("仅留本机") })
        XCTAssertEqual(accountNote.share, .account)
        XCTAssertEqual(accountNote.verified, false)
        XCTAssertEqual(localNote.share, .local)

        // Inject a legacy note JSON (no share field) on disk to confirm it stays local-only.
        let notesFile = f.directory.appendingPathComponent("autonomy/notes/v1.json")
        var rawArray = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: notesFile)) as? [[String: Any]])
        rawArray.append([
            "id": UUID().uuidString,
            "scope": ["identityID": accountNote.scope.identityID.uuidString, "owner": f.owner.uuidString],
            "kind": "share",
            "summary": "旧版遗留本机笔记",
            "uncertainty": "medium",
            "sources": [["role": "user", "id": user.id.uuidString, "version": AutonomousSource.digest(user.text)]],
            "createdAt": f.now.autonomyMillis,
            "expiresAt": Int64.max,
            "state": "forLater",
            "offeredTo": []
        ])
        try JSONSerialization.data(withJSONObject: rawArray).write(to: notesFile, options: .atomic)

        f.workspace.draft = "周末有什么安排？"
        f.workspace.send()
        try await f.waitForRequest(5)
        for _ in 0..<200 where f.workspace.isGenerating { try await Task.sleep(for: .milliseconds(5)) }
        let mainRequest = try XCTUnwrap(f.model.requests.last).text
        XCTAssertTrue(mainRequest.contains("宋代绘画展加开了夜场"))
        XCTAssertTrue(mainRequest.contains("待核实"))
        XCTAssertFalse(mainRequest.contains("仅留本机的随想"))
        XCTAssertFalse(mainRequest.contains("旧版遗留本机笔记"))
    }

    func testFourWaySplitAndTunableContinuationDefaults() async throws {
        let user = DesktopMessage(role: .user, text: "记录一场音乐会", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        let f = try await AutonomyFixture([user], localChat: false)
        defer { f.cleanup() }
        try f.pairCloudSync(acceptedMessages: [user])
        await f.restart()
        f.model.enqueue(
            .tool("history_search", #"{"query":"音乐会"}"#),
            .text(#"{"result":"later","summary":"音乐会曲目已公布"}"#)
        )
        await f.enable()
        let panel = await f.host.panel()
        let note = try XCTUnwrap(panel.notes.first)
        XCTAssertEqual(note.share, .account)
        // 1. Cross-device share requires pairing + chat sync.
        XCTAssertTrue(f.host.canShareWorkNoteCrossDevice(note))
        // 2. Continuation requires .continuation grant, independent of .contact and .delegation.
        let model = try XCTUnwrap(f.workspace.settings.selectedProvider)
        XCTAssertNil(f.host.continuation(owner: f.owner, user: .init(role: .user, text: "聊点啥"), model: model))
        f.host.setGrant(.continuation, allowed: true)
        XCTAssertFalse(f.host.permits(.contact))
        XCTAssertFalse(f.host.permits(.delegation))
        // Default continuationPerNote is 5 (tunable in budget).
        XCTAssertEqual(f.host.store.state.budget.continuationPerTurn, 2)
        XCTAssertEqual(f.host.store.state.budget.continuationPerNote, 5)
        for i in 1...5 {
            let offer = f.host.continuation(owner: f.owner, user: .init(role: .user, text: "回合\(i)"), model: model)
            XCTAssertNotNil(offer, "Expected offer on turn \(i)")
        }
        XCTAssertNil(f.host.continuation(owner: f.owner, user: .init(role: .user, text: "回合6"), model: model))
        // Disabling chat sync immediately revokes cross-device shareability and cloud continuation.
        f.workspace.cloudSelf?.setChatSync(false)
        XCTAssertFalse(f.host.canShareWorkNoteCrossDevice(note))
        XCTAssertNil(f.host.continuation(owner: f.owner, user: .init(role: .user, text: "音乐会曲目"), model: model))
    }

    func testExistingUserTurnCannotBeReusedByAnAutomaticGeneration() async throws {
        let user = DesktopMessage(role:.user,text:"老话题")
        let f = try await AutonomyFixture([user],localChat:true)
        defer { f.cleanup() }
        f.provider.testTransport = f.model
        f.model.enqueue(.text(#"{"result":"later","summary":"只在下次主动聊天出现"}"#), .text("收到"))
        await f.enable()
        f.host.setGrant(.continuation,allowed:true)
        let model = try XCTUnwrap(f.workspace.settings.selectedProvider)
        XCTAssertTrue(f.workspace.startGeneration(conversationID:f.owner,configuration:model,apiKey:"",
                                                  triggerUserMessageID:user.id))
        try await f.waitForRequest(2)
        for _ in 0..<200 where f.workspace.isGenerating { try await Task.sleep(for:.milliseconds(5)) }
        XCTAssertFalse(try XCTUnwrap(f.model.requests.last).text.contains("只在下次主动聊天出现"))
        let panel = await f.host.panel()
        XCTAssertTrue(try XCTUnwrap(panel.notes.first).offeredTo.isEmpty)
    }

    func testDedupDoesNotMarkDifferentPendingBodyAsWritten() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(.idle)
        await f.enable()
        f.host.setGrant(.contact, allowed: true)
        try await contactTick(f, .text(#"{"result":"contact","topic":"展讯","summary":"正文甲"}"#))
        try await contactTick(f, .text(#"{"result":"later","topic":"展讯","summary":"正文乙"}"#))
        try await contactTick(f, after: 1801, .text(#"{"result":"contact","topic":"展讯","summary":"正文乙"}"#))
        let panel = await f.host.panel()
        XCTAssertEqual(panel.runs.first?.result, "已有同主题留言，本次未写入")
        XCTAssertEqual(panel.notes.first?.state, .forLater)
        XCTAssertEqual(f.workspace.agentNotes.listActive().map(\.body), ["正文甲"])
    }

    func testForgetMutesExplicitTopicForLaterAndContactAcrossRestart() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(.text(#"{"result":"later","topic":"展讯","summary":"摄影展"}"#))
        await f.enable()
        f.host.setGrant(.contact, allowed: true)
        let panel = await f.host.panel()
        await f.host.forget(.note(try XCTUnwrap(panel.notes.first?.id)))
        await f.restart()
        try await contactTick(f, .text(#"{"result":"later","topic":"展讯","summary":"绘画展"}"#))
        try await contactTick(f, .text(#"{"result":"contact","topic":"展讯","summary":"书法展"}"#))
        let after = await f.host.panel()
        XCTAssertTrue(after.notes.isEmpty)
        XCTAssertTrue(f.workspace.agentNotes.listActive().isEmpty)
        XCTAssertEqual(f.host.store.state.last?.route, "已停止联系")
    }

    func testNoteFinishesOnlyForReceiptAndExplicitTopicFeedback() async throws {
        for feedback in [DesktopAutonomyContactGate.Feedback.declined, .resolved] {
            let f = try await AutonomyFixture(localChat:true)
            defer { f.cleanup() }
            f.model.enqueue(.text(#"{"result":"later","topic":"新展讯","summary":"本周摄影展"}"#))
            await f.enable()
            f.host.setGrant(.continuation,allowed:true)
            let contact = AutonomyModel.Reply.text(#"{"result":"contact","topic":"新展讯","summary":"本周摄影展"}"#)
            try await contactTick(f,contact)
            var panel = await f.host.panel()
            XCTAssertEqual(panel.notes.first?.state,.forLater)
            f.host.setGrant(.contact,allowed:true)
            try await contactTick(f,contact)
            let note = try XCTUnwrap(f.workspace.agentNotes.listActive().first)
            panel = await f.host.panel()
            XCTAssertEqual(panel.notes.first?.state,.sent)
            XCTAssertEqual(panel.runs.first?.result, "已写入本机动态")
            XCTAssertFalse(note.read)
            XCTAssertEqual(f.host.store.state.last?.route, "已写入本机动态")
            try f.host.respondToContact(note.id,feedback:feedback)
            await f.restart()
            panel = await f.host.panel()
            XCTAssertEqual(panel.notes.first?.state,feedback == .declined ? .declined : .resolved)
            try await contactTick(f,.text(#"{"result":"later","topic":"新展讯","summary":"换句话再问一次"}"#))
            panel = await f.host.panel()
            XCTAssertEqual(panel.notes.count,1)
            XCTAssertNil(f.host.continuation(owner:f.owner,user:.init(role:.user,text:"本周摄影展"),
                                             model:try XCTUnwrap(f.workspace.settings.selectedProvider)))
        }
    }
}
#endif

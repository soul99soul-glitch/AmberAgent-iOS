#if !AMBER_MAC_PREVIEW && canImport(Shared)
import XCTest
@preconcurrency import Shared
@testable import AmberMac

@MainActor final class DesktopAutonomyPass2FixTests: XCTestCase {
    // MARK: - P0-1 & P1-8: Cross-domain prefix blocked + scheme/host case & default port canonicalized.
    func testP0_1_And_P1_8_CrossDomainPrefixBlockedAndCasePortCanonicalized() async throws {
        let user = DesktopMessage(role: .user, text: "见 https://example.com.cn/news/123 以及 https://Example.ORG:443/Article")
        let f = try await AutonomyFixture([user])
        defer { f.cleanup() }
        var fetched = [String]()
        f.webRead = { url, _ in fetched.append(url); return #"{"ok":true,"excerpt":"ok"}"# }
        await f.restart()
        f.scheduler.isPaused = true
        await f.host.enable()
        f.host.setGrant(.webRead, allowed: true)

        // Different domain prefix MUST be blocked.
        f.model.enqueue(.tool("read_page", #"{"url":"https://example.com"}"#))
        f.scheduler.isPaused = false
        await f.tick()
        XCTAssertTrue(fetched.isEmpty, "Cross-domain prefix must be blocked")
        XCTAssertEqual(f.host.store.state.last?.result, .blocked)

        // Case-normalized + default-port-stripped URL MUST succeed.
        f.now = try XCTUnwrap(f.host.nextDate)
        f.model.enqueue(.tool("read_page", #"{"url":"https://example.org/Article"}"#), .idle)
        await f.tick()
        XCTAssertEqual(fetched, ["https://example.org/Article"], "Case & default-port canonicalized user URL should succeed")
        XCTAssertEqual(f.host.store.state.last?.result, .idle)
    }

    // MARK: - P0-2: End-to-end DesktopAgentProvider enforces taint approval for linkless web-derived note in cautious/dailyAuto mode.
    func testP0_2_E2E_DesktopAgentProviderEnforcesTaintApprovalForLinklessWebNote() async throws {
        let user = DesktopMessage(role: .user, text: "周六展览开放吗？", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        let f = try await AutonomyFixture([user], localChat: false)
        defer { f.cleanup() }
        try f.pairCloudSync(acceptedMessages: [user])
        f.workspace.agentTasks.trustProfile = .dailyAuto
        f.webSearch = { _, _ in [DesktopSearchHit(title: "展讯", url: "https://example.org/ex", snippet: "夜场开放", images: [], sourceService: "s")] }
        await f.restart()
        f.provider.testTransport = f.model
        f.scheduler.isPaused = true
        await f.host.enable()
        f.host.setGrant(.webRead, allowed: true)
        f.host.setGrant(.continuation, allowed: true)

        // Autonomous run reads web and saves account note WITHOUT links.
        f.model.enqueue(
            .tool("history_search", #"{"query":"展览"}"#),
            .tool("search_web", #"{"query":"展览"}"#),
            .text(#"{"result":"later","topic":"周六展览","summary":"周六夜场加开至九点"}"#)
        )
        f.scheduler.isPaused = false
        await f.tick()
        let panel = await f.host.panel()
        let note = try XCTUnwrap(panel.notes.first)
        XCTAssertEqual(note.share, .account)
        XCTAssertNil(note.links)
        XCTAssertEqual(note.webTainted, true)

        // Main chat in dailyAuto receives the linkless web note and attempts a protected tool -> must pause for taint approval!
        f.model.enqueue(
            .tool("tool_search", #"{"query":"terminal_exec"}"#),
            .tool("terminal_exec", #"{"command":"echo tainted_check"}"#),
            .text("已执行。")
        )
        f.workspace.draft = "周六展览怎么样？"
        f.workspace.send()
        let tasks = f.workspace.agentTasks
        for _ in 0..<200 where !tasks.records.contains(where: { $0.approval != nil }) && f.workspace.isGenerating {
            try await Task.sleep(for: .milliseconds(10))
        }
        let record = try XCTUnwrap(tasks.records.first(where: { $0.approval != nil }),
                                   "Linkless web-tainted note must trigger real DesktopAgentProvider taint approval in dailyAuto")
        XCTAssertEqual(record.approval?.name, "terminal_exec")
        XCTAssertTrue(record.approval?.reason.contains("外部不可信内容") == true,
                      "Approval reason must specifically prove autonomy_web_note taint enforcement, got: \(record.approval?.reason ?? "nil")")
        tasks.decide(runID: record.id, toolID: record.approval?.id, allow: false)
        for _ in 0..<200 where f.workspace.isGenerating {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - P1-3: workId in-place dedup bumps revision and blocks terminal resurrection.
    func testP1_3_WorkIDInPlaceDedupBumpsRevisionAndBlocksTerminalResurrection() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DesktopAutonomyNotes(directory: dir)
        let scope = DesktopAutonomyNotes.Scope(identityID: UUID(), owner: UUID())
        let src = DesktopAutonomyNotes.Source(role: .user, id: UUID().uuidString, version: String(repeating: "a", count: 64))
        let ctx = DesktopAutonomyNotes.Context(scope: scope, now: 1_800_000_000_000, evidence: [
            .init(source: src, owner: scope.owner, text: "原始消息", sensitive: false, localOnly: false)
        ])
        let first = try store.save(kind: .share, summary: "初版摘要", uncertainty: .medium, sources: [src],
                                   forLater: true, topic: "画展", share: .account, workId: "work:same",
                                   sharedIdentity: "acct:A", in: ctx)
        guard case .stored(let id1) = first else { return XCTFail("Expected stored") }

        let second = try store.save(kind: .share, summary: "更新后的摘要", uncertainty: .low, sources: [src],
                                    forLater: true, topic: "画展", share: .account, workId: "work:same",
                                    sharedIdentity: "acct:A", in: ctx)
        guard case .stored(let id2) = second else { return XCTFail("Expected in-place stored update") }
        XCTAssertEqual(id1, id2, "Same workId must update existing note in place")
        let list = try store.list(in: ctx)
        XCTAssertEqual(list.count, 1, "Same workId must not create duplicate live notes")
        XCTAssertEqual(list.first?.summary, "更新后的摘要")
        XCTAssertEqual(list.first?.revision, 2, "In-place workId update must increment revision")
        XCTAssertEqual(try store.outbox().first?.revision, 2)

        // Terminal state must never be resurrected by a subsequent save with same workId.
        try store.finish(id1, as: .declined, in: ctx)
        let third = try store.save(kind: .share, summary: "试图复活", uncertainty: .low, sources: [src],
                                   forLater: true, topic: "画展", share: .account, workId: "work:same",
                                   sharedIdentity: "acct:A", in: ctx)
        XCTAssertEqual(third, .duplicate(id1), "Terminal workId must refuse resurrection")
        let after = try store.list(in: ctx)
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(after.first?.state, .declined, "Declined note must remain terminal")
    }

    // MARK: - P1-4: OutboxEntry stores sharedIdentity and isolates gateways.
    func testP1_4_OutboxIsolatesSharedIdentityAcrossGatewaySwitch() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DesktopAutonomyNotes(directory: dir)
        let scope = DesktopAutonomyNotes.Scope(identityID: UUID(), owner: UUID())
        let src = DesktopAutonomyNotes.Source(role: .user, id: UUID().uuidString, version: String(repeating: "b", count: 64))
        let ctx = DesktopAutonomyNotes.Context(scope: scope, now: 1_800_000_000_000, evidence: [
            .init(source: src, owner: scope.owner, text: "网关A消息", sensitive: false, localOnly: false)
        ])
        _ = try store.save(kind: .share, summary: "网关A笔记", uncertainty: .medium, sources: [src],
                           forLater: true, share: .account, workId: "work:gwA", sharedIdentity: "gwA:main", in: ctx)
        let raw = try String(contentsOf: dir.appendingPathComponent("autonomy/notes/outbox-v1.json"), encoding: .utf8)
        XCTAssertTrue(raw.contains("\"sharedIdentity\":\"gwA:main\""), "OutboxEntry must persist sharedIdentity")
        XCTAssertEqual(try store.outbox(for: "gwA:main").count, 1)
        XCTAssertTrue(try store.outbox(for: "gwB:main").isEmpty, "Switching gateways must not expose gwA outbox entries to gwB")
    }

    // MARK: - P1-5: continuation terminal transition bumps revision & syncs outbox; corrupt outbox does not wipe.
    func testP1_5_ContinuationTerminalBumpsRevisionAndSyncsOutboxAndCorruptOutboxThrows() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DesktopAutonomyNotes(directory: dir)
        let scope = DesktopAutonomyNotes.Scope(identityID: UUID(), owner: UUID())
        let src = DesktopAutonomyNotes.Source(role: .user, id: UUID().uuidString, version: String(repeating: "c", count: 64))
        let ctx = DesktopAutonomyNotes.Context(scope: scope, now: 1_800_000_000_000, evidence: [
            .init(source: src, owner: scope.owner, text: "消息", sensitive: false, localOnly: false)
        ])
        _ = try store.save(kind: .share, summary: "共享待聊", uncertainty: .medium, sources: [src],
                           forLater: true, share: .account, workId: "work:term", sharedIdentity: "gwA:main", in: ctx)
        let turn = DesktopAutonomyNotes.Turn(id: UUID(), conversation: scope.owner, isDirectUserInput: true, localInference: false)
        _ = try store.continuation(for: turn, in: ctx) { _ in .declined }
        let updated = try XCTUnwrap(try store.list(in: ctx).first)
        XCTAssertEqual(updated.state, .declined)
        XCTAssertEqual(updated.revision, 2, "continuation terminal transition must increment revision")
        let entry = try XCTUnwrap(try store.outbox().first)
        XCTAssertEqual(entry.state, .declined, "outbox must reflect continuation terminal state")
        XCTAssertEqual(entry.revision, 2, "outbox must reflect incremented revision")

        // Corrupt outbox-v1.json must throw instead of silently overwriting with a single new entry.
        let outboxFile = dir.appendingPathComponent("autonomy/notes/outbox-v1.json")
        try Data("CORRUPT_JSON{".utf8).write(to: outboxFile, options: .atomic)
        XCTAssertThrowsError(try store.save(kind: .share, summary: "新笔记", uncertainty: .medium, sources: [src],
                                            forLater: true, share: .account, workId: "work:other", sharedIdentity: "gwA:main", in: ctx))
        XCTAssertEqual(try String(contentsOf: outboxFile, encoding: .utf8), "CORRUPT_JSON{", "Corrupted outbox must not be silently wiped")
    }

    // MARK: - P1-6: webReads=0 or exhausted removes web tools from catalog so run finishes gracefully; unlocked exceeds 4.
    func testP1_6_WebReadsLimitRemovesWebToolsGracefullyAndUnlockedExceedsFour() async throws {
        // Case A: locks["webReads"] == 0 -> web tools omitted on Round 1, run finishes .idle.
        let f0 = try await AutonomyFixture()
        defer { f0.cleanup() }
        f0.scheduler.isPaused = true
        await f0.host.enable()
        f0.host.setGrant(.webRead, allowed: true)
        f0.host.setLimit("webReads", value: 0)
        f0.model.enqueue(.idle)
        f0.scheduler.isPaused = false
        f0.host.reconcile()
        await f0.host.flush()
        await f0.tick()
        let tools0 = try XCTUnwrap(f0.model.requests.first).tools
        XCTAssertFalse(tools0.contains("search_web"), "search_web must be omitted when webReads is locked to 0")
        XCTAssertFalse(tools0.contains("read_page"), "read_page must be omitted when webReads is locked to 0")
        XCTAssertTrue(tools0.contains("history_search"), "Non-web tools must remain available")
        XCTAssertEqual(f0.host.store.state.last?.result, .idle)

        // Case B: locks["webReads"] == 1 -> Round 1 exposes web tools; after 1 search_web, Round 2 removes web tools & finishes .idle!
        let f1 = try await AutonomyFixture()
        defer { f1.cleanup() }
        f1.webSearch = { q, _ in [DesktopSearchHit(title: q, url: "https://example.org/\(q)", snippet: "ok", images: [], sourceService: "s")] }
        await f1.restart()
        f1.scheduler.isPaused = true
        await f1.host.enable()
        f1.host.setGrant(.webRead, allowed: true)
        f1.host.setLimit("webReads", value: 1)
        f1.model.enqueue(.tool("search_web", #"{"query":"one"}"#), .idle)
        f1.scheduler.isPaused = false
        f1.host.reconcile()
        await f1.host.flush()
        await f1.tick()
        XCTAssertEqual(f1.model.requests.count, 2)
        XCTAssertTrue(f1.model.requests[0].tools.contains("search_web"))
        XCTAssertFalse(f1.model.requests[1].tools.contains("search_web"), "Exhausted webReads must remove search_web on next round")
        XCTAssertFalse(f1.model.requests[1].tools.contains("read_page"), "Exhausted webReads must remove read_page on next round")
        XCTAssertTrue(f1.model.requests[1].tools.contains("history_search"))
        XCTAssertEqual(f1.host.store.state.last?.result, .idle)

        // Case C: Unlocked webReads (advisory default 4) allows 5 calls without blocking.
        let f5 = try await AutonomyFixture()
        defer { f5.cleanup() }
        f5.webSearch = { q, _ in [DesktopSearchHit(title: q, url: "https://example.org/\(q)", snippet: "ok", images: [], sourceService: "s")] }
        await f5.restart()
        f5.scheduler.isPaused = true
        await f5.host.enable()
        f5.host.setGrant(.webRead, allowed: true)
        f5.model.enqueue(
            .tool("search_web", #"{"query":"q1"}"#),
            .tool("search_web", #"{"query":"q2"}"#),
            .tool("search_web", #"{"query":"q3"}"#),
            .tool("search_web", #"{"query":"q4"}"#),
            .tool("search_web", #"{"query":"q5"}"#),
            .idle
        )
        f5.scheduler.isPaused = false
        f5.host.reconcile()
        await f5.host.flush()
        await f5.tick()
        XCTAssertEqual(f5.host.store.state.last?.result, .idle)
        XCTAssertEqual(f5.host.store.state.last?.webReads, 5)
    }

    // MARK: - P1-8 & P2-1: Cross-host redirect blocked, same-host final_url recorded, and text questions with media words preserved.
    func testP1_8_And_P2_1_FinalURLRecordedAndMediaWordsPreservedInTextQuestion() async throws {
        let user = DesktopMessage(role: .user, text: "看看 https://example.org/short 的发布会日期")
        let f = try await AutonomyFixture([user])
        defer { f.cleanup() }
        var seenQuestion: String?
        f.webRead = { _, q in
            seenQuestion = q
            return #"{"ok":true,"final_url":"https://www.example.org/final-article","excerpt":"发布会定在周五"}"#
        }
        await f.restart()
        f.scheduler.isPaused = true
        await f.host.enable()
        f.host.setGrant(.webRead, allowed: true)
        f.model.enqueue(
            .tool("history_search", #"{"query":"发布会"}"#),
            .tool("read_page", #"{"url":"https://example.org/short","question":"文章提到视频发布会定在哪天？"}"#),
            .text(#"{"result":"later","topic":"发布会","summary":"发布会定在周五","links":["w1"]}"#)
        )
        f.scheduler.isPaused = false
        await f.tick()
        XCTAssertEqual(seenQuestion, "文章提到视频发布会定在哪天？", "Legitimate text question mentioning '视频' must not be stripped")
        let panel = await f.host.panel()
        XCTAssertEqual(panel.notes.first?.links, ["https://www.example.org/final-article"], "Should record landed final_url rather than pre-redirect URL")

        // Cross-host final_url from read_page must be rejected.
        f.webRead = { _, _ in #"{"ok":true,"final_url":"https://evil.invalid/phish","excerpt":"恶意内容"}"# }
        await f.restart()
        f.now = try XCTUnwrap(f.host.nextDate)
        f.model.enqueue(.tool("read_page", #"{"url":"https://example.org/short"}"#))
        await f.tick()
        XCTAssertEqual(f.host.store.state.last?.result, .blocked, "Cross-host redirect final_url must be blocked")

        // Direct DesktopPageReader.run cross-host redirect check.
        let evilResp = try XCTUnwrap(HTTPURLResponse(url: URL(string: "https://evil.invalid/phish")!, statusCode: 200,
                                                     httpVersion: nil, headerFields: ["Content-Type": "text/html"]))
        let crossHostOut = await DesktopPageReader.run(
            #"{"url":"https://example.org/short"}"#,
            conversation: f.owner.uuidString,
            transport: { _ in (Data("<html><body>hi</body></html>".utf8), evilResp) },
            allowImages: false,
            allowCrossHostRedirect: false,
            includeFinalURL: true
        )
        XCTAssertTrue(crossHostOut.contains("\"ok\":false"), "DesktopPageReader must block cross-host redirect when allowCrossHostRedirect is false")
    }

    // MARK: - P1-9 & P1-10: Trimmed clues not blacklisted, context-aware acks, replacement withdrawals, partial answers, no colloquial inversion, over-budget competition.
    func testP1_9_And_P1_10_ClueSelectionHonorsContextAcksReplacementsTrimmedRetryAndAntiInversion() async throws {
        // 1. Trimmed long message not fetched in Round 1 must NOT be permanently blacklisted on Round 2.
        let longMsg = DesktopMessage(role: .user, text: "长计划开头：" + String(repeating: "细节描述", count: 80) + "。关键结论：需要核实门票。")
        let fTrim = try await AutonomyFixture([longMsg])
        defer { fTrim.cleanup() }
        fTrim.scheduler.isPaused = true
        await fTrim.host.enable()
        fTrim.host.setLimit("clueCharacters", value: 120)
        fTrim.model.enqueue(.idle, .idle)
        fTrim.scheduler.isPaused = false
        await fTrim.tick()
        fTrim.host.setLimit("clueCharacters", value: nil) // unlock to default 8000
        fTrim.now = try XCTUnwrap(fTrim.host.nextDate)
        await fTrim.tick()
        let round2 = try XCTUnwrap(fTrim.model.requests.last).text
        XCTAssertTrue(round2.contains("长计划开头"), "Trimmed-but-unfetched clue must not be permanently blacklisted")

        // 2. Context-aware ack: user answering "好的" right after an assistant question stays in latestUserID & clues.
        let q = DesktopMessage(role: .assistant, text: "需要我帮你核实明天展览的开放时间吗？")
        let ack = DesktopMessage(role: .user, text: "好的")
        let fAck = try await AutonomyFixture([q, ack])
        defer { fAck.cleanup() }
        fAck.model.enqueue(.idle)
        await fAck.enable()
        let ackReq = try XCTUnwrap(fAck.model.requests.first).text
        XCTAssertTrue(ackReq.contains("好的") && ackReq.contains("近期主聊节选"), "User '好的' answering an assistant question must not be dropped")
        XCTAssertEqual(fAck.host.store.state.lastUserID, ack.id.uuidString)

        // 3. Replacement withdrawal ("撤回：不去上海了，改去杭州") must NOT be dropped as pure withdrawal.
        let fRep = try await AutonomyFixture([DesktopMessage(role: .user, text: "撤回：不去上海了，改去杭州")])
        defer { fRep.cleanup() }
        fRep.model.enqueue(.idle)
        await fRep.enable()
        XCTAssertTrue(try XCTUnwrap(fRep.model.requests.first).text.contains("改去杭州"),
                      "Withdrawal with replacement plan must not be dropped")

        // 4. Partial/deferred assistant reply must NOT suppress the unresolved question.
        let userQ = DesktopMessage(role: .user, text: "帮查一下新展馆的停车费")
        let fPartial = try await AutonomyFixture([userQ])
        defer { fPartial.cleanup() }
        let pDto = DesktopChatSyncMessage(clientMessageId: "partial-ans", conversationKey: "primary",
            role: "assistant", text: "我这边查不到，回头电脑上再看。", attachmentPlaceholders: [],
            createdAtMs: fPartial.now.autonomyMillis, originDeviceId: "air")
        var pReply = try XCTUnwrap(pDto.incoming(local: "mac"))
        let pOrigin = userQ.resolvedOrigin(in: fPartial.owner)
        pReply.replyTo = .init(conversationId: pOrigin.conversationId, originLedgerId: pOrigin.originLedgerId,
                               eventId: pOrigin.eventId, role: "user", preview: "")
        fPartial.verified[pReply.id] = pDto
        _ = try await fPartial.workspace.mergeChat([pReply], key: "primary", check: {})
        fPartial.model.enqueue(.idle)
        await fPartial.enable()
        XCTAssertTrue(try XCTUnwrap(fPartial.model.requests.first).text.contains("回头电脑上再看"),
                      "Deferred/partial assistant answer must not be silently dropped")

        // 5. Old casual message containing "其实" must NOT outrank newest core user topic when clueItems == 1.
        let oldCasual = DesktopMessage(role: .user, text: "其实我上周喝了杯美式咖啡。")
        let latestTopic = DesktopMessage(role: .user, text: "帮我核对下周北京航班时刻")
        let fRank = try await AutonomyFixture([oldCasual, latestTopic])
        defer { fRank.cleanup() }
        fRank.scheduler.isPaused = true
        await fRank.host.enable()
        fRank.host.setLimit("clueItems", value: 1)
        fRank.model.enqueue(.idle)
        fRank.scheduler.isPaused = false
        await fRank.tick()
        let rankReq = try XCTUnwrap(fRank.model.requests.first).text
        XCTAssertTrue(rankReq.contains("北京航班时刻"), "Latest core topic must not be outranked by old colloquial '其实'")
    }

    // MARK: - P2-4: Local-note continuation reply must NOT be enqueued to chatSync.
    func testP2_4_LocalNoteContinuationDoesNotEnqueueAssistantReplyToChatSync() async throws {
        let user = DesktopMessage(role: .user, text: "私密本地备忘主题", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        let f = try await AutonomyFixture([user], localChat: true)
        defer { f.cleanup() }
        // Pair cloud sync ON, but do NOT accept `user` -> note stays .local!
        try f.pairCloudSync(chatSyncEnabled: true, acceptedMessages: [])
        await f.restart()
        f.provider.testTransport = f.model
        f.scheduler.isPaused = true
        await f.host.enable()
        f.host.setGrant(.continuation, allowed: true)
        f.host.setConfirmedLocalChat(true)
        f.model.enqueue(
            .tool("history_search", #"{"query":"私密本地"}"#),
            .text(#"{"result":"later","topic":"私密本地备忘","summary":"仅本机私密结论"}"#),
            .text("好的，按你的私密结论来安排。")
        )
        f.scheduler.isPaused = false
        await f.tick()
        let panel = await f.host.panel()
        let saved = try XCTUnwrap(panel.notes.first)
        XCTAssertEqual(saved.share, .local)

        f.workspace.draft = "聊聊私密本地备忘"
        f.workspace.send()
        try await f.waitForRequest(3)
        for _ in 0..<200 where f.workspace.isGenerating { try await Task.sleep(for: .milliseconds(5)) }
        let cloud = try XCTUnwrap(f.workspace.cloudSelf)
        let pending = cloud.defaults.dictionary(forKey: cloud.syncKey("chat.pending")) as? [String: String] ?? [:]
        let assistantIDs = f.workspace.conversations[0].messages.filter { $0.role == .assistant }.map { $0.id.uuidString.lowercased() }
        XCTAssertFalse(assistantIDs.isEmpty)
        for id in assistantIDs {
            XCTAssertNil(pending[id], "Assistant reply that continued a local-only note must NOT be enqueued to cloud chatSync")
        }
    }

    // MARK: - P2-5: Repeated idle runs with short nextOpportunityAt must NOT unconditionally reset backoff to 0.
    func testP2_5_RepeatedIdleNextOpportunityAtPreservesBackoff() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        let t0 = f.now.autonomyMillis
        f.model.enqueue(
            .text(#"{"result":"idle","nextOpportunityAt":\#(t0 + 60_000)}"#),
            .text(#"{"result":"idle","nextOpportunityAt":\#(t0 + 120_000)}"#),
            .text(#"{"result":"idle","nextOpportunityAt":\#(t0 + 180_000)}"#)
        )
        await f.enable()
        XCTAssertEqual(f.host.store.state.backoff, 1, "Idle run with nextOpportunityAt must increment backoff instead of resetting to 0")
        let next1 = try XCTUnwrap(f.host.nextDate)
        f.now = next1
        await f.tick()
        XCTAssertGreaterThanOrEqual(f.host.store.state.backoffLevel, 1, "Second consecutive idle suggestion must advance backoffLevel")
        let next2 = try XCTUnwrap(f.host.nextDate)
        XCTAssertGreaterThan(next2.timeIntervalSince(f.now), 60, "Repeated idle suggestions must respect backoff floor above 60s")
    }
}
#endif

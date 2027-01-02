#if !AMBER_MAC_PREVIEW && canImport(Shared)
import XCTest
@preconcurrency import Shared
@testable import AmberMac

@MainActor final class DesktopAutonomousReviewTests: XCTestCase {
    private func merge(_ f: AutonomyFixture, authorized: Bool) async throws {
        let dto = DesktopChatSyncMessage(clientMessageId: "lunch", conversationKey: "primary", role: "user",
            text: "已吃完，出去散步", attachmentPlaceholders: [], createdAtMs: f.now.autonomyMillis, originDeviceId: "phone")
        let row = try XCTUnwrap(dto.incoming(local: "mac"))
        if authorized { f.verified[row.id] = dto }
        for _ in 0..<2 {
            let ok = try await f.workspace.mergeChat([row], key: "primary", liveIDs: [], check: {})
            XCTAssertTrue(ok)
        }
        await f.host.flush()
    }

    func testNewInputAdvancesReviewWithoutRenewal() async throws {
        for authorized in [true, false] {
            let f = try await AutonomyFixture()
            defer { f.cleanup() }
            f.model.enqueue(f.create(summary: "午饭后散步"), .tool("history_search", #"{"query":"散步"}"#),
                            .text(#"{"result":"internal_update","operation":"complete"}"#))
            await f.enable()
            let initial = try XCTUnwrap(f.host.store.state.intents.first)
            let initialVersion = f.host.store.state.contextVersion
            try await merge(f, authorized: authorized)
            let changed = try XCTUnwrap(f.host.store.state.intents.first)
            XCTAssertNotEqual(f.host.store.state.contextVersion, initialVersion)
            XCTAssertEqual(changed.summary, initial.summary)
            XCTAssertEqual(changed.reviewCount, 0)
            XCTAssertEqual(changed.expiresAt, initial.expiresAt)
            XCTAssertEqual(f.model.requests.count, 1)
            if authorized {
                XCTAssertEqual(changed.revision, initial.revision + 1)
                XCTAssertTrue(changed.needsReview)
                await f.tick()
                XCTAssertEqual(f.model.requests.last?.text.contains("已吃完"), true)
                XCTAssertEqual(f.host.store.state.intents.first?.status, .completed)
            } else {
                // P1-6: Unverified sync markers update contextVersion without advancing future intents or exposing unverified text.
                XCTAssertEqual(changed.revision, initial.revision)
                XCTAssertFalse(changed.needsReview)
                XCTAssertEqual(changed.revisitAfter, initial.revisitAfter)
                f.now = try XCTUnwrap(changed.revisitAfter.map(Date.init(autonomyMillis:)))
                await f.tick()
                XCTAssertEqual(f.model.requests.last?.text.contains("已吃完"), false)
                XCTAssertEqual(f.host.store.state.intents.first?.status, .completed)
            }
            XCTAssertEqual(f.workspace.conversations.first?.messages.count, 1)
            XCTAssertTrue(f.workspace.agentTasks.records.isEmpty)
        }
    }

    private func linkedMessage(_ dto: DesktopChatSyncMessage, source: DesktopMessage, owner: UUID) throws -> DesktopMessage {
        var row = try XCTUnwrap(dto.incoming(local: "mac"))
        // Some local histories have the interaction sidecar. Basic /sync/messages
        // alone does not transport a quote, so do not infer one from its text.
        let origin = source.resolvedOrigin(in: owner)
        row.replyTo = .init(conversationId: origin.conversationId, originLedgerId: origin.originLedgerId,
                            eventId: origin.eventId, role: source.role.rawValue, preview: "")
        return row
    }

    func testSyncedReplySuppressesContactOnlyForExactSourceLedger() async throws {
        let user = DesktopMessage(role: .user, text: "展览几点开门")
        for sameLedger in [true, false] {
            let f = try await AutonomyFixture([user])
            defer { f.cleanup() }
            f.model.enqueue(.idle)
            await f.enable()
            f.host.setGrant(.contact, allowed: true)
            let dto = DesktopChatSyncMessage(clientMessageId: "answer", conversationKey: "primary", role: "assistant",
                text: "周六九点", attachmentPlaceholders: [], createdAtMs: f.now.autonomyMillis, originDeviceId: "other")
            var reply = try linkedMessage(dto, source: user, owner: f.owner)
            if !sameLedger { reply.replyTo?.originLedgerId = "local:another-ledger" }
            let merged = try await f.workspace.mergeChat([reply], key: "primary", check: {})
            XCTAssertTrue(merged)
            await f.host.flush()
            f.now = try XCTUnwrap(f.host.nextDate)
            f.model.enqueue(.tool("history_search", #"{"query":"展览"}"#),
                .text(#"{"result":"contact","topic":"展讯","summary":"有个新的开放时间","sourceRefs":["r1"]}"#))
            await f.tick()
            XCTAssertEqual(f.host.store.state.last?.route, sameLedger ? "已停止联系" : "已写入本机动态")
            XCTAssertEqual(f.workspace.agentNotes.listActive().count, sameLedger ? 0 : 1)
            XCTAssertEqual(f.host.store.state.contactLedger?.attempts.count ?? 0, sameLedger ? 0 : 1)
        }
    }

    func testReconnectRechecksRevokedOrCorrectedSyncedSourceBeforeAction() async throws {
        for correction in [false, true] {
            let original = DesktopChatSyncMessage(clientMessageId: "plan", conversationKey: "primary", role: "user",
                text: "先核对旧行程", attachmentPlaceholders: [], createdAtMs: 1000, originDeviceId: "phone")
            let user = try XCTUnwrap(original.incoming(local: "mac"))
            let f = try await AutonomyFixture([user])
            defer { f.cleanup() }
            f.verified[user.id] = original
            f.model.enqueue(.tool("history_search", #"{"query":"旧行程"}"#), f.create(after: 60, summary: "旧意图"))
            await f.enable()
            f.host.setGrant(.contact, allowed: true)
            f.host.setGrant(.delegation, allowed: true)
            let active = try XCTUnwrap(f.host.store.state.intents.first)
            XCTAssertEqual(active.sourceRefs.first?.id, user.id.uuidString)
            f.host.suspend()
            f.now.addTimeInterval(60)
            if correction {
                let change = DesktopChatSyncMessage(clientMessageId: "change", conversationKey: "primary", role: "user",
                    text: "更正：改走新路线", attachmentPlaceholders: [], createdAtMs: 2000, originDeviceId: "phone")
                let row = try linkedMessage(change, source: user, owner: f.owner)
                f.verified[row.id] = change
                let merged = try await f.workspace.mergeChat([row], key: "primary", check: {})
                XCTAssertTrue(merged)
            } else {
                // The old cache is still present, but the authoritative source was withdrawn.
                f.verified[user.id] = nil
            }
            f.host.wake()
            await f.host.flush()
            let closed = try XCTUnwrap(f.host.store.state.intents.first)
            XCTAssertEqual(closed.intentId, active.intentId)
            XCTAssertEqual(closed.status, .expired)
            XCTAssertTrue(closed.summary.isEmpty && closed.sourceRefs.isEmpty)
            f.now = try XCTUnwrap(f.host.nextDate)
            f.model.enqueue(.tool("history_search", #"{"query":"旧行程"}"#), .idle)
            await f.tick()
            await f.restart()
            XCTAssertFalse(f.host.store.state.intents.contains(where: \.pending))
            XCTAssertFalse(try XCTUnwrap(f.model.requests.last).text.contains(original.text))
            XCTAssertFalse(f.model.requests.contains { $0.text.contains("旧意图") })
            XCTAssertNil(f.host.store.state.pendingWork)
            XCTAssertNil(f.host.store.state.contactLedger)
            XCTAssertTrue(f.workspace.agentTasks.records.isEmpty)
            XCTAssertTrue(f.workspace.agentNotes.listActive().isEmpty)
        }
    }

    func testDueAfterRestartDeferThenAbandonOrComplete() async throws {
        for operation in ["abandon", "complete"] {
            let f = try await AutonomyFixture()
            defer { f.cleanup() }
            f.model.enqueue(f.create(), .text(#"{"result":"deferred","operation":"defer","revisitAfter":\#(f.now.autonomyMillis + 7200000)}"#),
                .text(#"{"result":"internal_update","operation":"\#(operation)"}"#))
            await f.enable()
            let before = try XCTUnwrap(f.host.store.state.intents.first)
            await f.restart()
            await f.tick(3599)
            XCTAssertEqual(f.model.requests.count, 1)
            await f.tick(1)
            let after = try XCTUnwrap(f.host.store.state.intents.first)
            XCTAssertEqual(after.intentId, before.intentId)
            XCTAssertEqual(after.revision, 2)
            XCTAssertEqual(after.status, .deferred)
            XCTAssertEqual(after.expiresAt, before.expiresAt)
            await f.tick(3600)
            XCTAssertEqual(f.model.requests.count, 3)
            XCTAssertEqual(f.host.store.state.last?.result, .internalUpdate)
            XCTAssertEqual(f.host.store.state.intents.first?.status, operation == "abandon" ? .abandoned : .completed)
            XCTAssertEqual(f.host.store.state.intents.first?.summary, "")
            XCTAssertNil(f.host.store.state.intents.first?.revisitAfter)
            // P1-5: The preserved free wakeup window from t0+5400s runs as a free wakeup (intentId == nil), never re-running the closed intent.
            f.model.enqueue(.idle)
            await f.tick(3600)
            XCTAssertEqual(f.model.requests.count, 4)
            XCTAssertNil(f.host.store.state.last?.run.intentId)
            XCTAssertGreaterThan(try XCTUnwrap(f.host.nextDate), f.now)
            try f.verifyQuiet()
        }
    }

    func testInputWhileReviewIsInFlightRejectsStaleCommit() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(f.create(), .wait)
        await f.enable()
        f.now.addTimeInterval(3600)
        f.scheduler.tick()
        try await f.waitForRequest(2)
        let old = try XCTUnwrap(f.host.store.state.activeRun?.run)
        try await merge(f, authorized: false)
        let finish = try AutonomousDecision.parse(#"{"result":"internal_update","operation":"complete"}"#, review: true, now: f.now.autonomyMillis)
        XCTAssertThrowsError(try f.host.store.finish(old, decision: finish, refs: [], now: f.now.autonomyMillis))
        XCTAssertTrue(f.host.store.state.intents.first?.needsReview == true)
        XCTAssertEqual(f.host.store.state.intents.first?.reviewCount, 1)
        XCTAssertFalse(f.host.running)
    }

    func testSoftReviewCountAndAgeDoNotEndLongTermInterest() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(f.create(after: 60))
        await f.enable()
        for index in 1...13 {
            let when = try XCTUnwrap(f.host.nextDate)
            f.now = when
            f.model.enqueue(.text(#"{"result":"deferred","operation":"defer","revisitAfter":\#(f.now.autonomyMillis + 120000)}"#))
            await f.tick()
            XCTAssertEqual(f.host.store.state.intents.first?.reviewCount, index)
        }
        f.model.enqueue(.text(#"{"result":"internal_update","operation":"abandon"}"#))
        f.now = f.calendar.startOfDay(for:f.now).addingTimeInterval(31 * 86400 + 36000)
        await f.tick()
        XCTAssertEqual(f.host.store.state.intents.first?.status, .abandoned)
        XCTAssertEqual(f.host.store.state.intents.first?.reviewCount, 14)
        XCTAssertEqual(f.host.store.state.budget, AutonomyBudget())
        try f.verifyQuiet()
    }

    func testCorrectionsAndWithdrawalInvalidateEvidenceBeforeReconsidering() async throws {
        for deleted in [false, true] {
            let user = DesktopMessage(role: .user, text: "午饭没到")
            let f = try await AutonomyFixture([user])
            defer { f.cleanup() }
            f.model.enqueue(.tool("history_search", #"{"query":"午饭"}"#), f.create(summary:"旧结论"))
            await f.enable()
            XCTAssertEqual(f.host.store.state.intents.first?.sourceRefs.count, 1)
            if deleted { f.workspace.conversations[0].messages.removeAll() }
            else { f.workspace.conversations[0].messages[0].text = "午饭已经到了" }
            f.workspace.persist(f.workspace.conversations[0])
            await f.workspace.persistence?.value
            await f.host.flush()
            XCTAssertEqual(f.host.store.state.intents.first?.summary, "")
            if !deleted { f.model.enqueue(.text(#"{"result":"internal_update","operation":"abandon"}"#)) }
            await f.tick()
            XCTAssertEqual(f.host.store.state.intents.first?.status, deleted ? .expired : .abandoned)
            XCTAssertFalse(f.model.requests.last?.text.contains("旧结论") == true)
            XCTAssertTrue(f.workspace.agentNotes.listActive().isEmpty)
        }
    }

    func testChangingMindAfterReadDoesNotCommitOrReplayTheEarlierConclusion() async throws {
        let row = DesktopMessage(role:.user, text:"先核对本地资料")
        let f = try await AutonomyFixture([row])
        defer { f.cleanup() }
        f.model.enqueue(f.create(after:60, summary:"原先想讨论的事"),
                        .tool("history_search", #"{"query":"资料"}"#),
                        .text(#"{"result":"internal_update","operation":"abandon"}"#))
        await f.enable()
        await f.tick(60)
        let intent = try XCTUnwrap(f.host.store.state.intents.first)
        XCTAssertEqual(intent.status,.abandoned)
        XCTAssertTrue(intent.summary.isEmpty && intent.sourceRefs.isEmpty)
        XCTAssertEqual(f.host.store.state.last?.reads,1)
        await f.restart()
        f.now = try XCTUnwrap(f.host.nextDate)
        f.model.enqueue(.idle)
        await f.tick()
        XCTAssertEqual(f.model.requests.count,4)
        XCTAssertFalse(f.model.requests.last?.text.contains("原先想讨论的事") == true)
        let panel = await f.host.panel()
        XCTAssertTrue(panel.intents.isEmpty && panel.notes.isEmpty)
        XCTAssertNil(f.host.store.state.pendingWork)
        XCTAssertNil(f.host.store.state.contactLedger)
        try f.verifyQuiet([row])
    }
}
#endif

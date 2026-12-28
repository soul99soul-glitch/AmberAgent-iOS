import Foundation
import XCTest
@preconcurrency import GatewayCore
@testable import AmberMac

@MainActor
final class DesktopMacDialogueTests: XCTestCase {
    // Mirror of iosApp/iosApp/MacGatewayCloudDialogue.swift Codable models for strict wire-contract decoding verification.
    private struct IOSReceiptMirror: Codable, Equatable {
        enum State: String, Codable { case received, consumed, cancelled }
        var eventId: String
        var requestId: String
        var topicId: String
        var workItemIds: [String]
        var state: State
        var replayed: Bool
        var soulRevision: Int64?
        var conversationId: String?
        var causedByInputId: String?
        var causedByRequestId: String?
        var parentRunId: String?
        var executorKind: String?
        var executorId: String?
        var epoch: Int64?
        var observedSeq: Int64?
        var ledgerId: String?
        var outcomeUnknown: Bool?
    }

    private struct IOSEventMirror: Codable, Equatable {
        enum Kind: String, Codable {
            case userMessage = "user_message"
            case followup = "followup"
            case stopRequested = "stop_requested"
            case stopTooLate = "stop_too_late"
            case assistantReply = "assistant_reply"
            case inputConsumed = "input_consumed"
            case inputCancelled = "input_cancelled"
            case processEvent = "process_event"
            case taskResult = "task_result"
            case unknown
            init(from decoder: Decoder) throws {
                let raw = try decoder.singleValueContainer().decode(String.self)
                self = Self(rawValue: raw) ?? .unknown
            }
        }
        enum Outcome: String, Codable {
            case completed, blocked, failed, cancelled, unknown
            init(from decoder: Decoder) throws {
                let raw = try decoder.singleValueContainer().decode(String.self)
                self = Self(rawValue: raw) ?? .unknown
            }
        }
        var seq: Int64
        var id: String
        var kind: Kind
        var role: String
        var text: String
        var topicId: String
        var workItemId: String?
        var outcome: Outcome?
        var soulRevision: Int64?
        var conversationId: String?
        var causedByInputId: String?
        var causedByRequestId: String?
        var parentRunId: String?
        var executorKind: String?
        var executorId: String?
        var epoch: Int64?
        var observedSeq: Int64?
        var ledgerId: String?
        var outcomeUnknown: Bool?
        var sourceRefs: [String]?
        var sourcePaths: [String]?
    }

    private struct IOSPageMirror: Codable, Equatable {
        var items: [IOSEventMirror]
        var nextCursor: Int64
        var soulRevision: Int64?
    }

    private func tempDir(_ prefix: String = "mac-dialogue") -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func encodeJSON(_ obj: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - 1. Contract Invariants, Persistence, Soul Revision & iOS Wire Compatibility

    func testCachedDialogueFeaturesDecodeBeforeAttachmentsV1() throws {
        let old = Data(#"{"negotiated":true,"replyRef":true,"reaction":false,"raw":["reply-ref-v1"]}"#.utf8)
        let decoded = try JSONDecoder().decode(DesktopDialogueFeatureSupport.self, from: old)
        XCTAssertTrue(decoded.replyRef)
        XCTAssertFalse(decoded.attachments)
    }

    func testIdempotencyConflictStaleEpochTerminalProtectionAndRestartPersistence() async throws {
        let dir = tempDir()
        let stateFile = dir.appendingPathComponent("mac-dialogue-state.json")
        let soulStore = DesktopAgentSoulStore(directory: dir.appendingPathComponent("soul", isDirectory: true))
        _ = try soulStore.update(displayName: "MacAmber", tagline: "本地执行者", source: "test")
        XCTAssertEqual(soulStore.revision, 1)

        let paths = GatewayPaths(stateDir: dir.appendingPathComponent("gw", isDirectory: true))
        let tasks = DesktopAgentTasks(defaults: UserDefaults(suiteName: "amber.dialogue.test.\(UUID().uuidString)")!)
        await tasks.waitUntilLoaded()
        let reporter = DesktopGatewayReporter(paths: paths, isEnabled: { false }, process: nil)

        let coordinator = DesktopMacDialogueCoordinator(
            fileURL: stateFile,
            executorId: "mac-node-test",
            soulRevisionProvider: { soulStore.revision }
        )
        let control = DesktopGatewayControl(paths: paths, tasks: tasks, reporter: reporter, scheduler: nil)
        control.soulStore = soulStore
        control.dialogue = coordinator

        // 1. Submit message (v1) -> 202 + decodes cleanly into iOS mirror
        let msgBody = try encodeJSON(["requestId": "req-msg-1", "text": "帮我检查工程", "conversationId": "conv-1", "epoch": 2])
        let msgResp = await control.handle(.init(
            action: .dialogueMessage, deviceName: "iPhone", deviceId: "dev-1",
            dialogueVersion: "1", rawBody: msgBody
        ))
        XCTAssertEqual(msgResp.status, 202)
        let msgReceipt = try JSONDecoder().decode(IOSReceiptMirror.self, from: Data(try XCTUnwrap(msgResp.rawJSON).utf8))
        XCTAssertEqual(msgReceipt.requestId, "req-msg-1")
        XCTAssertEqual(msgReceipt.state, .received)
        XCTAssertFalse(msgReceipt.replayed)
        XCTAssertEqual(msgReceipt.executorKind, "mac")
        XCTAssertEqual(msgReceipt.executorId, "mac-node-test")
        XCTAssertEqual(msgReceipt.soulRevision, 1)
        XCTAssertEqual(msgReceipt.conversationId, "conv-1")
        let workItemId = try XCTUnwrap(msgReceipt.workItemIds.first)

        // 2. Replay same (deviceId, requestId, payload) -> 200 replayed=true
        let replayResp = await control.handle(.init(
            action: .dialogueMessage, deviceName: "iPhone", deviceId: "dev-1",
            dialogueVersion: "1", rawBody: msgBody
        ))
        XCTAssertEqual(replayResp.status, 200)
        let replayedReceipt = try JSONDecoder().decode(IOSReceiptMirror.self, from: Data(try XCTUnwrap(replayResp.rawJSON).utf8))
        XCTAssertTrue(replayedReceipt.replayed)
        XCTAssertEqual(replayedReceipt.eventId, msgReceipt.eventId)

        // 3. Same (deviceId, requestId) with different payload -> 409 request_id_conflict
        let conflictResp = await control.handle(.init(
            action: .dialogueMessage, deviceName: "iPhone", deviceId: "dev-1",
            dialogueVersion: "1", rawBody: try encodeJSON(["requestId": "req-msg-1", "text": "篡改内容", "conversationId": "conv-1", "epoch": 2])
        ))
        XCTAssertEqual(conflictResp.status, 409)
        XCTAssertEqual(conflictResp.error, "request_id_conflict")

        // 4. Stale epoch (< 2) -> 409 stale_epoch
        let staleResp = await control.handle(.init(
            action: .dialogueFollowup, deviceName: "iPhone", deviceId: "dev-1",
            dialogueVersion: "1", workItemId: workItemId,
            rawBody: try encodeJSON(["requestId": "req-stale", "text": "旧代际补充", "epoch": 1])
        ))
        XCTAssertEqual(staleResp.status, 409)
        XCTAssertEqual(staleResp.error, "stale_epoch")

        // 5. Missing workItemId / missing receipt / invalid cursor
        let missingTask = await control.handle(.init(
            action: .dialogueFollowup, deviceName: "iPhone", deviceId: "dev-1",
            dialogueVersion: "1", workItemId: "work:nope",
            rawBody: try encodeJSON(["requestId": "req-nf", "text": "hi"])
        ))
        XCTAssertEqual(missingTask.status, 404)
        XCTAssertEqual(missingTask.error, "task_not_found")

        let missingReceipt = await control.handle(.init(
            action: .dialogueReceipt, deviceName: "iPhone", deviceId: "dev-1",
            dialogueVersion: "1", requestId: "req-unknown"
        ))
        XCTAssertEqual(missingReceipt.status, 404)
        XCTAssertEqual(missingReceipt.error, "receipt_not_found")

        let badCursor = await control.handle(.init(
            action: .dialogueEvents, deviceName: "iPhone", deviceId: "dev-1",
            dialogueVersion: "1", after: -1, limit: 10
        ))
        XCTAssertEqual(badCursor.status, 400)
        XCTAssertEqual(badCursor.error, "invalid_cursor")

        // 6. Settle as completed, then test late followup (v1 vs legacy) and stop_too_late (v1 vs legacy)
        coordinator.settle(workItemId: workItemId, outcome: "completed", text: "已完成检查。")

        // v1 followup after completion -> 200 + state=cancelled + input_cancelled with causedByInputId/causedByRequestId
        let lateFollowupV1 = await control.handle(.init(
            action: .dialogueFollowup, deviceName: "iPhone", deviceId: "dev-1",
            dialogueVersion: "1", workItemId: workItemId,
            rawBody: try encodeJSON(["requestId": "req-late-f-v1", "text": "迟到的补充"])
        ))
        XCTAssertEqual(lateFollowupV1.status, 200)
        let lateFollowupReceipt = try JSONDecoder().decode(IOSReceiptMirror.self, from: Data(try XCTUnwrap(lateFollowupV1.rawJSON).utf8))
        XCTAssertEqual(lateFollowupReceipt.state, .cancelled)

        // legacy followup after completion -> 409 task_terminal
        let lateFollowupLegacy = await control.handle(.init(
            action: .dialogueFollowup, deviceName: "iPhone", deviceId: "dev-1",
            dialogueVersion: nil, workItemId: workItemId,
            rawBody: try encodeJSON(["requestId": "req-late-f-legacy", "text": "旧端迟到补充"])
        ))
        XCTAssertEqual(lateFollowupLegacy.status, 409)
        XCTAssertEqual(lateFollowupLegacy.error, "task_terminal")

        // v1 stop after completion -> 200 + state=cancelled + stop_too_late; completed state preserved!
        let lateStopV1 = await control.handle(.init(
            action: .dialogueStop, deviceName: "iPhone", deviceId: "dev-1",
            dialogueVersion: "1", workItemId: workItemId,
            rawBody: try encodeJSON(["requestId": "req-late-stop-v1"])
        ))
        XCTAssertEqual(lateStopV1.status, 200)
        let lateStopReceipt = try JSONDecoder().decode(IOSReceiptMirror.self, from: Data(try XCTUnwrap(lateStopV1.rawJSON).utf8))
        XCTAssertEqual(lateStopReceipt.state, .cancelled)
        XCTAssertEqual(coordinator.workItem(workItemId)?.lifecycle, .completed, "stop_too_late must never overwrite completed state")

        // 7. Verify v1 events page decodes cleanly into IOSPageMirror with causal IDs & soulRevision
        let pageResp = await control.handle(.init(
            action: .dialogueEvents, deviceName: "iPhone", deviceId: "dev-1",
            dialogueVersion: "1", after: 0, limit: 100
        ))
        XCTAssertEqual(pageResp.status, 200)
        let v1Page = try JSONDecoder().decode(IOSPageMirror.self, from: Data(try XCTUnwrap(pageResp.rawJSON).utf8))
        XCTAssertEqual(v1Page.soulRevision, 1)
        let cancelledEvent = try XCTUnwrap(v1Page.items.first { $0.kind == .inputCancelled && $0.causedByRequestId == "req-late-f-v1" })
        XCTAssertEqual(cancelledEvent.causedByInputId, lateFollowupReceipt.eventId)
        let stopTooLateEvent = try XCTUnwrap(v1Page.items.first { $0.kind == .stopTooLate })
        XCTAssertEqual(stopTooLateEvent.causedByInputId, lateStopReceipt.eventId)
        XCTAssertEqual(stopTooLateEvent.causedByRequestId, "req-late-stop-v1")

        // Legacy events page omits stop_too_late, run_finished, and the closed-on-arrival stop_requested
        let legacyPageResp = await control.handle(.init(
            action: .dialogueEvents, deviceName: "iPhone", deviceId: "dev-1",
            dialogueVersion: nil, after: 0, limit: 100
        ))
        let legacyPage = try JSONDecoder().decode(IOSPageMirror.self, from: Data(try XCTUnwrap(legacyPageResp.rawJSON).utf8))
        XCTAssertFalse(legacyPage.items.contains { $0.kind == .stopTooLate || $0.kind == .stopRequested })

        // 8. Restart persistence: reload coordinator from disk and query receipt + paginated events
        let reloaded = DesktopMacDialogueCoordinator(
            fileURL: stateFile,
            executorId: "mac-node-test",
            soulRevisionProvider: { soulStore.revision }
        )
        let persistedReceipt = try XCTUnwrap(reloaded.receipt(deviceId: "dev-1", requestId: "req-msg-1"))
        XCTAssertEqual(persistedReceipt.eventId, msgReceipt.eventId)
        XCTAssertTrue(persistedReceipt.replayed)
        let reloadedPage = try reloaded.page(after: 0, limit: 100)
        XCTAssertEqual(reloadedPage.items.count, v1Page.items.count)
        XCTAssertEqual(reloadedPage.nextCursor, v1Page.nextCursor)
    }

    func testFailedLedgerWriteDoesNotDispatchAndRetryRunsOnce() throws {
        let dir = tempDir()
        let file = dir.appendingPathComponent("ledger")
        let coordinator = DesktopMacDialogueCoordinator(fileURL: file)
        var dispatches = 0
        coordinator.onStartWorkItem = { _ in dispatches += 1 }
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let request = AmberControl.Request(action: .dialogueMessage, deviceId: "phone", rawBody: #"{"requestId":"key","text":"hello"}"#)
        XCTAssertEqual(coordinator.handleControl(request).status, 503)
        XCTAssertEqual(dispatches, 0)
        XCTAssertNil(coordinator.receipt(deviceId: "phone", requestId: "key"))
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(coordinator.handleControl(request).status, 202)
        XCTAssertEqual(coordinator.handleControl(request).status, 200)
        XCTAssertEqual(dispatches, 1)
        let broken = Data("damaged ledger".utf8)
        try broken.write(to: file)
        XCTAssertEqual(DesktopMacDialogueCoordinator(fileURL: file).handleControl(request).status, 503)
        XCTAssertEqual(try Data(contentsOf: file), broken)
    }

    func testSecondWriterWaitsForOwnerBeforeRecovery() throws {
        let file = tempDir().appendingPathComponent("ledger")
        var owner: DesktopMacDialogueCoordinator? = DesktopMacDialogueCoordinator(fileURL: file)
        XCTAssertTrue(try XCTUnwrap(owner).acquireWriter())
        let receipt = try XCTUnwrap(owner).submit(deviceId: "phone", requestId: "k", text: "hello", kind: "message").receipt
        let next = DesktopMacDialogueCoordinator(fileURL: file)
        XCTAssertFalse(try next.acquireWriter())
        let work = try XCTUnwrap(receipt.workItemIds.first)
        XCTAssertEqual(owner?.workItem(work)?.lifecycle, .active)
        owner = nil
        XCTAssertTrue(try next.acquireWriter())
        let events = try next.page(after: 0, limit: 100).items
        XCTAssertEqual(events.filter { $0.kind == "task_result" && $0.outcomeUnknown }.count, 1)
    }

    // MARK: - 2. Local Agent Bridge: Missing Provider Fails Clearly (Never Stalls)

    func testWorkspaceLifecycleArchiveAndInboxIsolation() async throws {
        let suite = "test.lifecycle.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let first = DesktopConversation(title: "当前对话", messages: [])
        let old = DesktopConversation(title: "一次性问题", messages: [DesktopMessage(role: .user, text: "保留")])
        let storage = DesktopMemoryConversationStorage([first, old])
        let workspace = DesktopWorkspace(settings: settings, storage: storage,
            provider: StubDialogueProvider(), initialConversations: [first, old])
        let folder = tempDir("inbox-state")
        let ledger = folder.appendingPathComponent("state.json")
        let coordinator = DesktopMacDialogueCoordinator(fileURL: ledger)
        workspace.attachMacDialogue(coordinator)
        let owner = first.id.uuidString
        @discardableResult
        func apply(_ domain: String, _ action: String, _ id: String, _ values: [String: Any] = [:]) async throws -> [String: Any] {
            let result = try await workspace.manageExtendedData(domain: domain, action: action,
                arguments: ["id": id, "values": values, "_owner": owner])
            XCTAssertEqual(result["ok"] as? Bool, true)
            return result
        }
        try await apply("conversation", "pin", old.id.uuidString)
        try await apply("conversation", "rename", old.id.uuidString, ["title": "已完成"])
        try await apply("conversation", "archive", old.id.uuidString)
        XCTAssertEqual(workspace.visibleFallbackConversationID, first.id)
        XCTAssertFalse(workspace.sidebarResults.contains { $0.conversationID == old.id })
        let retained = try await storage.load(old.id)
        XCTAssertEqual(retained?.title, "已完成")
        XCTAssertTrue(retained?.isPinned == true)
        XCTAssertEqual(retained?.messages.first?.text, "保留")
        try await apply("conversation", "unarchive", old.id.uuidString)
        XCTAssertTrue(workspace.sidebarResults.contains { $0.conversationID == old.id })

        let entry = try coordinator.submit(deviceId: "amber-cli", requestId: "notice", text: "通知", kind: "message",
                                           externalAgent: .init(intent: .notify)).receipt.eventId
        try await apply("inbox", "mark_read", entry)
        XCTAssertEqual(workspace.externalUnreadCount, 0)
        try await apply("inbox", "resolve", entry)
        try coordinator.releaseExternalLetter(entry)
        XCTAssertEqual(coordinator.externalLetters.count, 1)
        XCTAssertTrue(coordinator.externalLetters.first?.resolved == true)
        XCTAssertFalse(coordinator.externalLetters.first?.pending == true)
        try await apply("inbox", "archive", entry)
        let reloaded = DesktopMacDialogueCoordinator(fileURL: ledger)
        XCTAssertTrue(reloaded.externalLetters.isEmpty)
        XCTAssertEqual(reloaded.inboxLetters(archived: true).first?.id, entry)
        try await apply("inbox", "unarchive", entry)
        XCTAssertEqual(coordinator.externalLetters.first?.id, entry)
        XCTAssertEqual(workspace.summaries.count, 2)
        workspace.artifactShelf.pin(messageID: UUID(), kind: .code, text: "snippet", in: first.id)
        let artifact = try XCTUnwrap(workspace.artifactShelf.pins(for: first.id).first)
        try await apply("artifact", "rename", artifact.id.uuidString, ["name": "代码"])
        XCTAssertEqual(workspace.artifactShelf.pins(for: first.id).first?.displayName, "代码")
        try await apply("artifact", "delete", artifact.id.uuidString)
        XCTAssertTrue(workspace.artifactShelf.pins(for: first.id).isEmpty)
    }

    func testExternalInboxAndNoCallback() async throws {
        let defaults = UserDefaults(suiteName: "mac.external.\(UUID())")!
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        var config = try XCTUnwrap(settings.selectedProvider)
        config.modelID = "stub"
        try settings.saveProvider(config, apiKey: "fake")
        let provider = StubDialogueProvider()
        let main = DesktopConversation(title: "我的主对话", messages: [DesktopMessage(role: .user, text: "私有历史")])
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([main]),
            provider: provider, initialConversations: [main])
        let c = DesktopMacDialogueCoordinator()
        workspace.attachMacDialogue(c)
        let inbound = #"{"external_agent":{"sender":"Grok Bot","intent":"ask","hop":1,"max_hops":2},"text":"在吗？"}"#
        let data = try JSONEncoder().encode(["text": inbound, "requestId": "first", "conversationId": "foo"])
        let response = c.handleControl(.init(action: .dialogueMessage, deviceId: "amber-cli",
            dialogueVersion: "1", rawBody: String(decoding: data, as: UTF8.self)))
        let receipt = try JSONDecoder().decode(DesktopDialogueReceipt.self, from: Data(XCTUnwrap(response.rawJSON).utf8))
        let work = try XCTUnwrap(receipt.workItemIds.first)
        try await waitUntil { provider.startedRuns.count == 1 }
        XCTAssertNil(provider.lastContext)
        XCTAssertTrue(provider.requests[0].last?.text.contains("external_agent") == true)
        XCTAssertFalse(provider.requests[0].contains { $0.text.contains("私有历史") })
        provider.startedRuns[0].yield(.snapshot(text: "收到", reasoning: ""))
        provider.startedRuns[0].yield(.complete)
        try await waitUntil { c.terminalResult(workItemId: work) != nil }
        let event = try XCTUnwrap(c.terminalResult(workItemId: work))
        XCTAssertEqual(event.external_agent?.hop, 2)
        XCTAssertEqual(event.external_agent?.expect_reply, false)
        XCTAssertEqual(event.external_agent?.intent, .ack)
        XCTAssertEqual(workspace.externalLetters.first?.sender, "Grok Bot")
        XCTAssertEqual(workspace.externalLetters.first?.reply, "收到")
        XCTAssertEqual(workspace.externalUnreadCount, 1)
        workspace.openExternalInbox()
        XCTAssertEqual(workspace.activeSurface, .personalTasks)
        XCTAssertEqual(workspace.taskSection, .crossDevice)
        XCTAssertEqual(workspace.collabFilter, .mail)
        XCTAssertEqual(workspace.externalUnreadCount, 0)
        XCTAssertEqual(workspace.selectedID, main.id)
        XCTAssertEqual(workspace.summaries.map(\.id), [main.id])
        XCTAssertEqual(workspace.selectedConversation?.messages.map(\.text), ["私有历史"])
        _ = try c.submit(deviceId: "amber-cli", requestId: "ack", text: "收到", kind: "message", externalAgent: event.external_agent)
        XCTAssertEqual(provider.startedRuns.count, 1)
        XCTAssertEqual(workspace.externalLetters.count, 2)
    }

    func testExternalFollowupRetainsSenderAndHopBudget() throws {
        let c = DesktopMacDialogueCoordinator()
        let request = try c.submit(deviceId: "amber-cli", requestId: "ask", text: "来信", kind: "message",
            externalAgent: .init(sender: "Bot", hop: 0, max_hops: 1))
        let id = try XCTUnwrap(request.receipt.workItemIds.first)
        _ = try c.submit(deviceId: "amber-cli", requestId: "plain", text: "补充", kind: "followup", workItemId: id)
        XCTAssertEqual(c.pendingFollowups(workItemId: id).first?.external?.sender, "Bot")
        XCTAssertThrowsError(try c.submit(deviceId: "amber-cli", requestId: "other", text: "冒用", kind: "followup",
            workItemId: id, externalAgent: .init(sender: "Other")))
        _ = try c.submit(deviceId: "amber-cli", requestId: "limit", text: "再转", kind: "followup",
            workItemId: id, externalAgent: .init(hop: 1, max_hops: 10))
        XCTAssertEqual(c.pendingFollowups(workItemId: id).count, 1)
        XCTAssertEqual(c.externalLetters.first?.pending, true)
        let held = try XCTUnwrap(c.externalLetters.first?.id)
        var accepted: [String] = []
        c.onFollowupAccepted = { accepted.append($0) }
        try c.releaseExternalLetter(held)
        try c.releaseExternalLetter(held)
        XCTAssertEqual(accepted, [id])
        XCTAssertEqual(c.pendingFollowups(workItemId: id).last?.text, "再转")
        XCTAssertEqual(c.externalLetters.first?.pending, false)
    }

    func testExternalTraceBindingAndTenMinuteLimit() throws {
        var now = Date()
        let c = DesktopMacDialogueCoordinator(arrivalTime: { now })
        var count = 0
        c.onStartWorkItem = { _ in count += 1 }
        let agent = DesktopExternalAgent(sender_id: "bot", sender_name: "同名", trace_id: "trace")
        for id in ["1", "1", "2"] {
            _ = try c.submit(deviceId: "amber-cli", requestId: id, text: "消息", kind: "message",
                             externalAgent: agent, peer: "app-a")
        }
        XCTAssertEqual(count, 1)
        XCTAssertTrue(c.externalLetters.first?.pending == true)
        _ = try c.submit(deviceId: "amber-cli", requestId: "3", text: "转发", kind: "message",
                         externalAgent: agent, peer: "app-b")
        XCTAssertEqual(count, 1)
        XCTAssertEqual(Set(c.externalLetters.map(\.senderID)).count, 2)
        XCTAssertThrowsError(try c.submit(deviceId: "amber-cli", requestId: "invalid", text: "消息", kind: "message",
            externalAgent: .init(reply_mode: "callback")))
        _ = try c.submit(deviceId: "amber-cli", requestId: "hop", text: "消息", kind: "message", externalAgent: .init(hop: 1))
        XCTAssertEqual(count, 1)
        for i in 0..<21 {
            if i % 5 == 0 { now.addTimeInterval(61) }
            _ = try c.submit(deviceId: "amber-cli", requestId: "window-\(i)", text: "测试", kind: "message",
                             externalAgent: .init(sender_id: "bot-\(i)", sender_name: "变化的名称\(i)"), peer: "app-c")
        }
        XCTAssertEqual(count, 21)
        XCTAssertTrue(c.externalLetters.first?.pending == true)
        now.addTimeInterval(601)
        _ = try c.submit(deviceId: "amber-cli", requestId: "after", text: "测试", kind: "message", peer: "app-c")
        XCTAssertEqual(count, 22)
    }

    func testExternalLimitsAndRestart() throws {
        let file = tempDir("external-limits").appendingPathComponent("state.json")
        let c = DesktopMacDialogueCoordinator(fileURL: file)
        var starts = 0
        c.onStartWorkItem = { _ in starts += 1 }
        for (index, agent) in [DesktopExternalAgent(intent: .notify), .init(intent: .ack),
            .init(expect_reply: false), .init(hop: 2, max_hops: 99)].enumerated() {
            let receipt = try c.submit(deviceId: "amber-cli", requestId: "n\(index)", text: "来信", kind: "message",
                externalAgent: agent).receipt
            XCTAssertNotNil(c.terminalResult(workItemId: try XCTUnwrap(receipt.workItemIds.first)))
            XCTAssertEqual(c.externalLetters.first?.pending, index == 3)
            if index < 3 { try c.releaseExternalLetter(receipt.eventId) }
        }
        XCTAssertEqual(starts, 0)
        for i in 0..<5 {
            _ = try c.submit(deviceId: "amber-cli", requestId: "m\(i)", text: "普通 ask", kind: "message")
        }
        XCTAssertEqual(starts, 5)
        let reloaded = DesktopMacDialogueCoordinator(fileURL: file)
        reloaded.onStartWorkItem = { _ in starts += 1 }
        let limited = try reloaded.submit(deviceId: "amber-cli", requestId: "limit", text: "再试", kind: "message").receipt
        XCTAssertEqual(starts, 5)
        XCTAssertTrue(reloaded.externalLetters.first?.pending == true)
        let replay = try reloaded.submit(deviceId: "amber-cli", requestId: "limit", text: "再试", kind: "message").receipt
        XCTAssertTrue(replay.replayed)
        XCTAssertEqual(replay.eventId, limited.eventId)
        try reloaded.releaseExternalLetter(limited.eventId)
        try reloaded.releaseExternalLetter(limited.eventId)
        XCTAssertEqual(starts, 6)
        XCTAssertFalse(reloaded.externalLetters.first?.pending == true)
    }

    func testMissingProviderProducesClearFailedTaskResult() async throws {
        let dir = tempDir("no-provider")
        let settings = DesktopSettings(
            defaults: UserDefaults(suiteName: "amber.dialogue.noprovider.\(UUID().uuidString)")!,
            credentials: DesktopMemoryCredentials()
        )
        let provider = StubDialogueProvider()
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage(),
            provider: provider,
            initialConversations: []
        )
        let coordinator = DesktopMacDialogueCoordinator(
            fileURL: dir.appendingPathComponent("state.json"),
            executorId: "mac-local",
            soulRevisionProvider: { workspace.agentSoul.revision }
        )
        workspace.attachMacDialogue(coordinator)

        let (status, receipt) = try coordinator.submit(
            deviceId: "ios-1", requestId: "req-no-provider", text: "运行构建", kind: "message"
        )
        XCTAssertEqual(status, 202)
        let workItemId = try XCTUnwrap(receipt.workItemIds.first)

        try await waitUntil {
            coordinator.workItem(workItemId)?.lifecycle == .failed
        }
        let page = try coordinator.page(after: 0, limit: 50)
        let result = try XCTUnwrap(page.items.first { $0.kind == "task_result" && $0.workItemId == workItemId })
        XCTAssertEqual(result.outcome, "failed")
        XCTAssertEqual(result.executorKind, "mac")
        XCTAssertTrue(result.text.contains("尚未配置") || result.text.contains("API Key") || result.text.contains("Model ID"))
        XCTAssertTrue(page.items.contains { $0.kind == "run_finished" && $0.outcome == "failed" })
    }

    // MARK: - 3. Local Agent Bridge: Followup Consumption, Completion & Live Stop

    func testLocalAgentBridgeConsumesFollowupAndCompletesThenSupportsStopCancellation() async throws {
        let dir = tempDir("bridge")
        let settings = DesktopSettings(
            defaults: UserDefaults(suiteName: "amber.dialogue.bridge.\(UUID().uuidString)")!,
            credentials: DesktopMemoryCredentials()
        )
        var providerConfig = try XCTUnwrap(settings.selectedProvider)
        providerConfig.modelID = "stub-model"
        try settings.saveProvider(providerConfig, apiKey: "test-key")

        let provider = StubDialogueProvider()
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage(),
            provider: provider,
            initialConversations: [],
            agentTasks: DesktopAgentTasks(defaults: UserDefaults(suiteName: "amber.dialogue.tasks.\(UUID().uuidString)")!)
        )
        let coordinator = DesktopMacDialogueCoordinator(
            fileURL: dir.appendingPathComponent("state.json"),
            executorId: "mac-bridge",
            soulRevisionProvider: { workspace.agentSoul.revision }
        )
        workspace.attachMacDialogue(coordinator)

        workspace.agentTasks.autoApprove = true

        // Scenario A: submit message -> enqueue followup while active -> provider completes -> followup consumed & completed
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
        let (_, msgReceipt) = try coordinator.submit(
            deviceId: "ios-1", requestId: "req-run-1", text: "分析日志", kind: "message", conversationId: "conv-a",
            attachments: [.init(mimeType: "image/png", filename: "screenshot.png", dataBase64: png)]
        )
        let work1 = try XCTUnwrap(msgReceipt.workItemIds.first)
        try await waitUntil { provider.startedRuns.count == 1 }
        XCTAssertEqual(provider.requests[0].last?.images.first?.url, "data:image/png;base64,\(png)")

        let context = try XCTUnwrap(provider.lastContext)
        let policy = try XCTUnwrap(context.approvalPolicy)
        XCTAssertFalse(policy.autoApproves("spawn_agent"))
        XCTAssertTrue(policy.autoApproves("workspace_file_write"))
        workspace.select(context.conversationID)
        workspace.draft = "本机草稿"
        workspace.send()
        XCTAssertEqual(workspace.draft, "本机草稿")
        XCTAssertEqual(provider.startedRuns.count, 1)

        let fileText = "const receivedAttachment = 42"
        let file = DesktopDialogueAttachmentInput(relayId: "rly_first", mimeType: "text/plain", filename: "details.ts",
            dataBase64: Data(fileText.utf8).base64EncodedString())
        let (fStatus, fReceipt) = try coordinator.submit(
            deviceId: "ios-1", requestId: "req-follow-1", text: "顺便输出结论摘要", kind: "followup", workItemId: work1,
            attachments: [file], attachmentFingerprint: "stable-gateway-fingerprint"
        )
        XCTAssertEqual(fStatus, 202)
        XCTAssertEqual(fReceipt.state, .received)
        var replayedFile = file
        replayedFile.relayId = "rly_replayed"
        let (_, replay) = try coordinator.submit(
            deviceId: "ios-1", requestId: "req-follow-1", text: "顺便输出结论摘要", kind: "followup", workItemId: work1,
            attachments: [replayedFile], attachmentFingerprint: "stable-gateway-fingerprint"
        )
        XCTAssertTrue(replay.replayed)
        let steered = await context.drainSteer?()
        XCTAssertTrue(steered?.first?.text.contains(fileText) == true)

        // Finish first turn -> workspace drains pending followup, emits input_consumed, and runs continuation turn
        provider.startedRuns[0].yield(.snapshot(text: "初步分析完成", reasoning: ""))
        provider.startedRuns[0].yield(.complete)

        try await waitUntil { provider.startedRuns.count == 2 }
        XCTAssertTrue(provider.requests[1].last?.text.contains(fileText) == true)
        let localMessages = try XCTUnwrap(workspace.selectedConversation?.messages)
        XCTAssertTrue(localMessages.contains { $0.role == .user && $0.text.contains(fileText) })
        XCTAssertTrue(localMessages.contains { $0.role == .user && !$0.images.isEmpty })
        provider.startedRuns[1].yield(.snapshot(text: "最终结论摘要：一切正常。", reasoning: ""))
        provider.startedRuns[1].yield(.complete)

        try await waitUntil { coordinator.workItem(work1)?.lifecycle == .completed }
        let pageA = try coordinator.page(after: 0, limit: 100)
        let consumed = try XCTUnwrap(pageA.items.first { $0.kind == "input_consumed" && $0.causedByRequestId == "req-follow-1" })
        XCTAssertEqual(consumed.causedByInputId, fReceipt.eventId)
        let resultA = try XCTUnwrap(pageA.items.first { $0.kind == "task_result" && $0.workItemId == work1 })
        XCTAssertEqual(resultA.outcome, "completed")
        XCTAssertEqual(resultA.text, "最终结论摘要：一切正常。")
        XCTAssertEqual(resultA.executorKind, "mac")

        // Scenario B: submit second task -> queue followup -> send stop -> task cancelled & pending followup abandoned
        let (_, msg2) = try coordinator.submit(
            deviceId: "ios-1", requestId: "req-run-2", text: "长任务", kind: "message", conversationId: "conv-b"
        )
        let work2 = try XCTUnwrap(msg2.workItemIds.first)
        try await waitUntil { provider.startedRuns.count == 3 }

        let (_, pendingFollowup) = try coordinator.submit(
            deviceId: "ios-1", requestId: "req-follow-2", text: "未执行的补充", kind: "followup", workItemId: work2
        )
        let (stopStatus, _) = try coordinator.submit(
            deviceId: "ios-1", requestId: "req-stop-2", text: "", kind: "stop", workItemId: work2
        )
        XCTAssertEqual(stopStatus, 200)

        try await waitUntil { coordinator.workItem(work2)?.lifecycle == .cancelled }
        let pageB = try coordinator.page(after: pageA.nextCursor, limit: 100)
        let cancelledFollowup = try XCTUnwrap(pageB.items.first { $0.kind == "input_cancelled" && $0.causedByRequestId == "req-follow-2" })
        XCTAssertEqual(cancelledFollowup.causedByInputId, pendingFollowup.eventId)
        let resultB = try XCTUnwrap(pageB.items.first { $0.kind == "task_result" && $0.workItemId == work2 })
        XCTAssertEqual(resultB.outcome, "cancelled")
    }

    func testMacRunTaskReportsRelayFailureAlongsideDeliveredFiles() async throws {
        let executor = DesktopDeviceToolExecutor(consentStore: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        let large = Data(repeating: 0x25, count: 80 * 1024)
        executor.uploadRelayMedia = { _, _, _, name, _, _ in
            if name == "sent.pdf" { return "rly_success" }
            throw DesktopRuntimeError.message("private transport diagnostics")
        }
        let payload = await executor.buildMacTaskFinalResultPayload(callId: "call-mac",
            workItemId: "task", succeeded: true, summary: "整理完成", detailText: "已生成两份报告",
            artifacts: [.init(name: "sent.pdf", mimeType: "application/pdf", data: large),
                        .init(name: "missing.pdf", mimeType: "application/pdf", data: large)], durationMs: 10)
        XCTAssertEqual(payload.status, "ok")
        let result = try XCTUnwrap(payload.result.objectValue)
        XCTAssertEqual(result["relayId"]?.stringValue, "rly_success")
        guard case .array(let attachments) = result["attachments"] else { return XCTFail("Missing delivered file") }
        XCTAssertEqual(attachments.map { $0.objectValue?["name"]?.stringValue }, ["sent.pdf"])
        XCTAssertTrue(result["summary"]?.stringValue?.contains("整理完成") == true)
        XCTAssertTrue(result["detailText"]?.stringValue?.contains("已生成两份报告") == true)
        for key in ["summary", "detailText"] {
            let text = try XCTUnwrap(result[key]?.stringValue)
            XCTAssertTrue(text.contains("missing.pdf") && text.contains("中继上传失败"))
            XCTAssertFalse(text.contains("sent.pdf") || text.contains("private transport diagnostics"))
        }
    }

    func testMacRunTaskShrinksDetailBeforeDroppingAnAttachmentOrRelayReference() async throws {
        let executor = DesktopDeviceToolExecutor(consentStore: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        let detail = String(repeating: "报告", count: 6_000)
        let artifacts = [
            DesktopMacTaskOutputArtifact(name: "preview.txt", mimeType: "text/plain", data: Data(repeating: 1, count: 47 * 1024)),
            DesktopMacTaskOutputArtifact(name: "report.pdf", mimeType: "application/pdf", data: Data(repeating: 2, count: 80 * 1024))
        ]
        executor.uploadRelayMedia = { _, _, _, name, _, _ in
            XCTAssertEqual(name, "report.pdf")
            return "rly_full"
        }
        let payload = await executor.buildMacTaskFinalResultPayload(callId: "call-mac",
            workItemId: "task", succeeded: true, summary: "整理完成", detailText: detail,
            artifacts: artifacts, durationMs: 10)
        XCTAssertLessThanOrEqual(try payload.encodeJSONData().count, DesktopDeviceToolExecutor.maxPayloadBytes)
        let result = try XCTUnwrap(payload.result.objectValue)
        XCTAssertEqual(result["summary"]?.stringValue, "整理完成")
        XCTAssertLessThan(try XCTUnwrap(result["detailText"]?.stringValue).count, detail.count)
        guard case .array(let attachments) = result["attachments"] else { return XCTFail("Missing attachments") }
        XCTAssertEqual(attachments.count, 2)
        XCTAssertNotNil(attachments.first?.objectValue?["dataBase64"])
        XCTAssertEqual(attachments.last?.objectValue?["relayId"]?.stringValue, "rly_full")

        executor.uploadRelayMedia = { _, _, _, _, _, _ in String(repeating: "x", count: 2_000) }
        let partial = await executor.buildMacTaskFinalResultPayload(callId: "call-mac",
            workItemId: "task", succeeded: true, summary: "整理完成", detailText: detail,
            artifacts: artifacts, durationMs: 10)
        XCTAssertLessThanOrEqual(try partial.encodeJSONData().count, DesktopDeviceToolExecutor.maxPayloadBytes)
        XCTAssertEqual(partial.status, "ok")
        let fields = try XCTUnwrap(partial.result.objectValue)
        XCTAssertNil(fields["relayId"])
        let summary = try XCTUnwrap(fields["summary"]?.stringValue)
        XCTAssertTrue(summary.contains("整理完成") && summary.contains("report.pdf") && summary.contains("64 KiB"))
        guard case .array(let kept) = fields["attachments"] else { return XCTFail("Missing preview") }
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(kept.first?.objectValue?["name"]?.stringValue, "preview.txt")
    }

    private func waitUntil(timeout: TimeInterval = 3, condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date().timeIntervalSince(deadline) >= 0 {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

// MARK: - Minimal Test Doubles

@MainActor
private final class StubDialogueProvider: DesktopTextProvider {
    private let messageProvider = DesktopKMPProvider()
    var startedRuns: [DesktopGeneration] = []
    var requests: [[DesktopMessage]] = []
    var lastContext: DesktopRunContext?

    func userMessage(id: UUID, text: String, attachments: [DesktopMessageAttachment]) throws -> DesktopMessage {
        try messageProvider.userMessage(id: id, text: text, attachments: attachments)
    }

    func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage],
               responseID: UUID, context: DesktopRunContext) throws -> DesktopGeneration {
        lastContext = context
        return try start(configuration: configuration, apiKey: apiKey, messages: messages, responseID: responseID)
    }

    func start(
        configuration: DesktopProviderConfiguration,
        apiKey: String,
        messages: [DesktopMessage],
        responseID: UUID
    ) throws -> DesktopGeneration {
        let run = DesktopGeneration()
        requests.append(messages)
        startedRuns.append(run)
        return run
    }
}

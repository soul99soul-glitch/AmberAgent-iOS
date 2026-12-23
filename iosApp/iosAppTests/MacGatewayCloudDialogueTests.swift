import Foundation
import SwiftUI
import Testing
import UIKit
@testable import iosApp

@Suite("Mac Gateway Cloud Dialogue v1", .serialized)
struct MacGatewayCloudDialogueTests {
    @Test @MainActor func connectedScopedHistoryReceivesStreamDuringAndAfterCatchUp() async throws {
        actor HistoryGateway {
            private(set) var requestedCursors: [Int64] = []
            private var firstPage: CheckedContinuation<Void, Never>?
            private var released = false

            func waitForFirstPage(after cursor: Int64) async {
                requestedCursors.append(cursor)
                guard cursor == 0, !released else { return }
                await withCheckedContinuation { firstPage = $0 }
            }

            func release() {
                released = true
                firstPage?.resume()
                firstPage = nil
            }
        }

        let conversationID = "scoped-history"
        let deviceID = "scoped-device"
        func reply(_ seq: Int64) -> MacGatewayCloudDialogueEvent {
            .init(seq: seq, id: "reply-\(seq)", kind: .assistantReply, role: "assistant", text: "Reply \(seq)",
                  topicId: "turn-\(seq)", conversationId: conversationID, privateAudienceOnly: true,
                  audienceOwnerId: deviceID)
        }
        let pages = [
            0: try JSONEncoder().encode(MacGatewayCloudDialogueEventsPage(
                items: (1...100).map { reply(Int64($0)) }, nextCursor: 100
            )),
            100: try JSONEncoder().encode(MacGatewayCloudDialogueEventsPage(items: [reply(101)], nextCursor: 101))
        ]
        let gateway = HistoryGateway()
        defer { Task { await gateway.release() } }
        let store = MacGatewayStore(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        let client = MacGatewayClient(
            addrs: ["example.invalid"], port: 443, fingerprint: "scoped-fingerprint", token: "scoped-token",
            transport: { request, _ in
                let url = try #require(request.url)
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                let cursor = query?.first(where: { $0.name == "after" })?.value.flatMap(Int64.init) ?? -1
                await gateway.waitForFirstPage(after: cursor)
                let data = try #require(pages[Int(cursor)])
                return (data, try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
        )
        store.configureForTesting(
            connection: .init(gatewayId: "scoped-gateway", name: "Cloud", addrs: ["example.invalid"],
                              port: 443, fingerprint: "scoped-fingerprint", deviceId: deviceID),
            client: client
        )
        store.crossDeviceEventStreamState = .connected
        store.markScopedConversationDelegated(conversationID)
        let scope = try #require(MacGatewayDialogueReadScope(store: store, conversationId: conversationID))
        let history = ScopedCloudDialogueHistory()
        let host = UIHostingController(rootView: Text("Scoped history")
            .modifier(ScopedCloudDialoguePolling(store: store, scope: scope, history: history))
            .environment(\.scenePhase, .active))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }

        let clock = ContinuousClock()
        let startDeadline = clock.now.advanced(by: .seconds(2))
        while await gateway.requestedCursors.isEmpty, clock.now < startDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let initialRequests = await gateway.requestedCursors
        try #require(initialRequests == [0])
        func streamReply(_ seq: Int64) async throws {
            let event = reply(seq)
            let envelope = CrossDeviceEventEnvelope(
                eventSeq: seq, eventId: event.id, type: "dialogue.event", occurredAtMs: 1000,
                conversationId: conversationID, payloadData: try JSONEncoder().encode(event)
            )
            await store.handleCrossDeviceStreamEvent(envelope)
        }

        try await streamReply(250)
        #expect(history.rows(in: scope).map(\.seq) == [250])
        await gateway.release()
        let catchUpDeadline = clock.now.advanced(by: .seconds(2))
        while history.cursor < 101, clock.now < catchUpDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let cursors = await gateway.requestedCursors
        #expect(cursors == [0, 100], "SSE must not skip an intervening page")
        #expect(history.rows(in: scope).suffix(2).map(\.seq) == [101, 250])

        try await streamReply(251)
        #expect(history.rows(in: scope).suffix(3).map(\.seq) == [101, 250, 251])
    }

    @Test @MainActor func approvalResolutionKeepsRecentWorkWithoutRevivingOldOrphan() throws {
        let now = Date()
        let store = MacGatewayStore(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        func decision(_ outcome: String, at date: Date) throws -> MacGatewayCloudDialogueEvent {
            let raw = #"{"seq":7,"id":"approval-resolved:a","kind":"process_event","topicId":"primary","workItemId":"w","conversationId":"chat","outcome":"\#(outcome)","approvalId":"a","createdAtMs":\#(Int64(date.timeIntervalSince1970 * 1000))}"#
            let event = try JSONDecoder().decode(MacGatewayCloudDialogueEvent.self, from: Data(raw.utf8))
            return try JSONDecoder().decode(MacGatewayCloudDialogueEvent.self, from: JSONEncoder().encode(event))
        }
        for outcome in ["approval_approved", "approval_answered", "approval_denied"] {
            let event = try decision(outcome, at: now.addingTimeInterval(-1))
            store.cloudDialogueEvents = [event]
            store.applyCloudDialogueEvent(event)
            #expect(store.hasActiveCloudDialogueWork == (outcome != "approval_denied"))
        }
        let receipt = MacGatewayCloudDialogueReceipt(eventId: "new-input", requestId: "new-request",
            topicId: "primary", workItemIds: [], state: .received, replayed: false)
        store.cloudDialogueSubmissions = [.init(gatewayId: "g", deviceId: "d", kind: .mainMessage,
            requestId: "new-request", workItemId: nil, text: "今天的提问", receipt: receipt, lastError: nil,
            updatedAt: now, conversationId: "chat")]
        #expect(store.activeCloudDialogueWorkItemIds.contains("w"))
        let input = MacGatewayCloudDialogueEvent(seq: 8, id: "new-input", kind: .userMessage, role: "user",
            text: "今天的提问", topicId: "primary", conversationId: "chat", causedByRequestId: "new-request",
            createdAtMs: Int64(now.timeIntervalSince1970 * 1000))
        store.cloudDialogueEvents = [try decision("approval_approved", at: now.addingTimeInterval(-86400)), input]
        let runs = store.unifiedMacDelegatedRuns(for: "chat")
        #expect(runs.count == 1)
        let fresh = try #require(runs.first)
        #expect(fresh.id == "cloud-sub:new-request" && fresh.badge == .running && fresh.workItemId == nil)
        #expect(fresh.promptText == "今天的提问" && !store.activeCloudDialogueWorkItemIds.contains("w"))
    }

    @Test @MainActor func legacyReceiptUsesOriginalInputWhenRefreshChangedUpdatedAt() throws {
        let store = MacGatewayStore(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        let receipt = MacGatewayCloudDialogueReceipt(eventId: "original", requestId: "r",
            topicId: "primary", workItemIds: [], state: .received, replayed: false)
        var submission = MacGatewayCloudDialoguePersistedSubmission(gatewayId: "g", deviceId: "d", kind: .mainMessage,
            requestId: "r", workItemId: nil, text: "OPPO", receipt: receipt, lastError: nil, updatedAt: Date(), conversationId: "chat")
        submission.createdAt = nil
        store.cloudDialogueSubmissions = [submission]
        store.cloudDialogueEvents = [.init(seq: 1, id: "original", kind: .userMessage, role: "user",
            text: "OPPO", topicId: "primary", conversationId: "chat", createdAtMs: 1000)]
        let old = try #require(store.unifiedMacDelegatedRuns(for: "chat").first)
        #expect(old.timelineDate == Date(timeIntervalSince1970: 1) && old.badge == .trackingEnded)
        #expect(!store.hasActiveCloudDialogueWork)
    }

    @Test @MainActor func streamProgressIgnoresNonPositiveTimestamps() async throws {
        let store = MacGatewayStore(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        store.configureForTesting(connection: .init(gatewayId: "g", name: "Cloud", addrs: ["example.invalid"],
            port: 443, fingerprint: "fp", deviceId: "d"),
            client: MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "fp", token: "fixture"))
        let before = Date()
        for seq: Int64 in [1, 2] {
            let payload = #"{"workItemId":"w\#(seq)","statusText":"执行中","updatedAtMs":0}"#
            await store.handleCrossDeviceStreamEvent(.init(eventSeq: seq, eventId: "event-\(seq)", type: "dialogue.process",
                occurredAtMs: seq == 1 ? 123456 : -1, conversationId: "chat", payloadData: Data(payload.utf8)))
        }
        #expect(store.cloudDialogueProgressByWorkItem["w1"]?.lastStreamActivityAt == Date(timeIntervalSince1970: 123.456))
        let fallback = try #require(store.cloudDialogueProgressByWorkItem["w2"]?.lastStreamActivityAt)
        #expect(fallback >= before && fallback <= Date())
    }

    @Test @MainActor func staleReceiptStopsWaitingWithoutCancellingOrLosingHistory() throws {
        let store = MacGatewayStore(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        let receipt = MacGatewayCloudDialogueReceipt(eventId: "input", requestId: "request", topicId: "topic",
            workItemIds: [], state: .received, replayed: false)
        let yesterday = Date().addingTimeInterval(-86400)
        var submission = MacGatewayCloudDialoguePersistedSubmission(gatewayId: "g", deviceId: "d", kind: .mainMessage,
            requestId: "request", workItemId: nil, text: "OPPO", receipt: receipt, lastError: nil,
            updatedAt: yesterday, conversationId: "chat")
        submission.updatedAt = Date() // A lookup of the same receipt is not new work.
        store.cloudDialogueSubmissions = [submission]
        store.cloudDialogueReceipts["request"] = receipt
        store.cloudDialogueEvents = [.init(seq: 1, id: "another", kind: .userMessage, role: "user",
            text: "另一次提问", topicId: "topic", causedByRequestId: "another", createdAtMs: Int64(Date().timeIntervalSince1970 * 1000))]
        let old = try #require(store.unifiedMacDelegatedRuns(for: "chat").first)
        #expect(old.badge == .trackingEnded && old.promptText == "OPPO" && old.timelineDate == yesterday)
        #expect(!old.canFollowup && !old.canStop && !store.hasActiveCloudDialogueWork)
        #expect(store.cloudDialogueReceipts["request"]?.state == .received)
        store.busyCloudDialogueRequestIds.insert("request")
        let busy = try #require(store.unifiedMacDelegatedRuns(for: "chat").first)
        #expect(busy.badge == .running && !store.dismissUnifiedDelegatedRun(busy))
        #expect(!store.dismissUnifiedDelegatedRun(old))
        store.busyCloudDialogueRequestIds.removeAll()
        store.cloudDialogueSubmissions[0].createdAt = Date()
        #expect(store.isAwaitingCloudMainReply && store.unifiedMacDelegatedRuns(for: "chat").first?.badge == .running)
        store.cloudDialogueSubmissions[0].createdAt = yesterday
        store.cloudDialogueEvents = [.init(seq: 3, id: "answer", kind: .assistantReply, role: "assistant",
            text: "实际结果", topicId: "topic", causedByRequestId: "request", createdAtMs: Int64(Date().timeIntervalSince1970 * 1000))]
        #expect(!store.isAwaitingCloudMainReply)
        #expect(store.unifiedMacDelegatedRuns(for: "chat").first?.resultText == "实际结果")
    }

    @Test @MainActor func resolvedApprovalAloneCannotKeepOrphanAliveAndRealActivityWins() throws {
        let store = MacGatewayStore(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        let raw = #"{"seq":3,"id":"approval-resolved:a","kind":"process_event","role":"system","text":"已在其他设备拒绝操作（search_web）","topicId":"topic","workItemId":"w","conversationId":"chat","outcome":"approval_denied","approvalId":"a","createdAtMs":1000}"#
        let denial = try JSONDecoder().decode(MacGatewayCloudDialogueEvent.self, from: Data(raw.utf8))
        store.ingestCloudDialogueEventsPage(.init(items: [denial], nextCursor: 3), requestedAfter: 0)
        #expect(store.unifiedMacDelegatedRuns(for: "chat").isEmpty)
        #expect(!store.hasActiveCloudDialogueWork && store.liveCloudDialogueProgressItems.isEmpty)
        #expect(!store.cloudDialogueWorkItemAcceptsInput("w") && store.latestStoppableUnifiedWorkItemId(for: "chat") == nil)
        #expect(store.activeCloudDialogueTargetWorkItemIds.isEmpty)
        let pending = MacGatewayApprovalCardItem(sessionKey: "s", toolCallId: "b", tool: "search_web",
            summary: "确认", targetDeviceName: "云端", workItemId: "w", conversationId: "chat")
        let waiting = try #require(store.unifiedMacDelegatedRuns(for: "chat", approvals: [pending]).first)
        #expect(waiting.pendingApproval == pending && !store.dismissUnifiedDelegatedRun(waiting))
        let work = MacGatewayCloudWorkItem(id: "w", agentId: "main", title: "真实任务", state: .working, updatedAtMs: 1000)
        store.cloudTasks = [.init(gatewayId: "g", deviceId: "d", request: .init(requestId: "r", text: "任务"),
            workItemId: "w", workItem: work, detail: nil, lastError: nil, createdAt: Date(), updatedAt: Date())]
        #expect(store.hasActiveCloudDialogueWork && store.unifiedMacDelegatedRuns(for: "chat").first?.canStop == true)
        store.cloudTasks = []
        store.cloudDialogueEvents = [] // Clipped ledger after restoring the same progress.
        #expect(store.unifiedMacDelegatedRuns(for: "chat").isEmpty && store.liveCloudDialogueProgressItems.isEmpty)
        let resumed = MacGatewayCloudDialogueEvent(seq: 4, id: "progress", kind: .processEvent, role: "system",
            text: "继续执行", topicId: "topic", workItemId: "w", conversationId: "chat", createdAtMs: Int64(Date().timeIntervalSince1970 * 1000))
        store.ingestCloudDialogueEventsPage(.init(items: [resumed], nextCursor: 4), requestedAfter: 3)
        #expect(store.hasActiveCloudDialogueWork && store.unifiedMacDelegatedRuns(for: "chat").first?.canFollowup == true)
    }

    @Test @MainActor func delegatedWorkDatesDistinguishBackfillFromLiveArrival() throws {
        let store = MacGatewayStore(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        func item(_ seq: Int64, _ work: String, updated: Int64? = nil) -> MacGatewayCloudDialogueEvent {
            MacGatewayCloudDialogueEvent(seq: seq, id: work, kind: .processEvent, role: "assistant",
                text: "working", topicId: work, workItemId: work, conversationId: "chat", updatedAtMs: updated)
        }
        let old = item(5, "legacy"), dated = item(6, "dated", updated: 1500), live = item(7, "live")
        _ = store.ingestCloudDialogueEventsPage(.init(items: [old], nextCursor: 5), requestedAfter: 0, limit: 1)
        _ = store.ingestCloudDialogueEventsPage(.init(items: [dated], nextCursor: 6), requestedAfter: 5, limit: 2)
        _ = store.ingestCloudDialogueEventsPage(.init(items: [live], nextCursor: 7), requestedAfter: 6)
        let runs = store.allUnifiedDelegatedRuns(for: "chat")
        #expect(runs.count == 3)
        #expect(runs.first { $0.workItemId == "legacy" }?.timelineDate == nil)
        #expect(runs.first { $0.workItemId == "dated" }?.timelineDate == Date(timeIntervalSince1970: 1.5))
        let arrival = try #require(store.cloudDialogueFirstSeenAtByEventId["live"])
        #expect(runs.first { $0.workItemId == "live" }?.timelineDate == arrival)

        let record = Data(#"{"gatewayId":"g","deviceId":"d","kind":"mainMessage","requestId":"r","updatedAt":100,"conversationId":"chat"}"#.utf8)
        store.cloudDialogueSubmissions = [try JSONDecoder().decode(MacGatewayCloudDialoguePersistedSubmission.self, from: record)]
        #expect(store.allUnifiedDelegatedRuns(for: "chat").first { $0.requestId == "r" }?.timelineDate
                == Date(timeIntervalSinceReferenceDate: 100))
    }


    @Test @MainActor func newCloudAcknowledgmentActuallyClaimsEntranceButHistoryDoesNot() async throws {
        let defaults = try #require(UserDefaults(suiteName: "CloudEntrance-\(UUID().uuidString)"))
        let store = MacGatewayStore(defaults: defaults)
        store.isCloudMainDialogueSelected = true
        let host = UIHostingController(rootView: AmberInlineCloudMainDialogueView(store: store, topInset: 0, onOpenPairingSettings: {})
            .environment(\.scenePhase, .active))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene); window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        try await Task.sleep(for: .milliseconds(150))
        let identifier = UUID().uuidString
        let history = MacGatewayCloudDialogueEvent(seq: 1, id: "history-\(identifier)", kind: .assistantReply, role: "assistant",
            text: "合成历史", topicId: "synthetic-topic", workItemId: nil, outcome: nil, soulRevision: nil)
        store.ingestCloudDialogueEventsPage(.init(items: [history], nextCursor: 1, soulRevision: nil), requestedAfter: 0)
        try await Task.sleep(for: .milliseconds(200))
        #expect(!ChatLiveEntranceRegistry.hasRevealed("cloud-entry:\(history.id)"))
        let ack = MacGatewayCloudDialogueEvent(seq: 2, id: "ack:\(identifier)", kind: .assistantReply, role: "assistant",
            text: "合成承接：我去核对资料。", topicId: "synthetic-topic", workItemId: nil, outcome: nil, soulRevision: nil)
        store.ingestCloudDialogueEventsPage(.init(items: [ack], nextCursor: 2, soulRevision: nil), requestedAfter: 1)
        try await Task.sleep(for: .milliseconds(400))
        #expect(ChatLiveEntranceRegistry.hasRevealed("cloud-entry:\(ack.id)"), "Actual acknowledgment row must enter the shared fade, independently of completion")
        #expect(store.cloudDialogueEntranceEventIds.isEmpty, "Mounted entrances are consumed once")
        store.ingestCloudDialogueEventsPage(.init(items: [ack], nextCursor: 2, soulRevision: nil), requestedAfter: 1)
        #expect(store.cloudDialogueEntranceEventIds.isEmpty)
    }

    @Test @MainActor func assistantNamesOnlyStartANewVisibleTurn() throws {
        let defaults = try #require(UserDefaults(suiteName: "CloudNames-\(UUID().uuidString)"))
        let store = MacGatewayStore(defaults: defaults)
        func event(_ seq: Int64, _ id: String, _ kind: MacGatewayCloudDialogueEventKind, _ role: String, topic: String = "turn") -> MacGatewayCloudDialogueEvent {
            .init(seq: seq, id: id, kind: kind, role: role, text: "合成正文 \(id)", topicId: topic,
                workItemId: nil, outcome: nil, soulRevision: nil)
        }
        let events = [event(1, "user", .userMessage, "user"), event(2, "ack", .assistantReply, "assistant"),
            event(3, "progress", .processEvent, "system"), event(4, "detail", .assistantReply, "assistant"),
            event(5, "result", .taskResult, "assistant"), event(6, "next-user", .userMessage, "user"),
            event(7, "next-reply", .assistantReply, "assistant"), event(8, "other-topic", .assistantReply, "assistant", topic: "different")]
        store.ingestCloudDialogueEventsPage(.init(items: events, nextCursor: 8, soulRevision: nil), requestedAfter: 0)
        #expect(store.cloudDialogueContinuationEventIds == ["detail", "result"])
        store.ingestCloudDialogueEventsPage(.init(items: events, nextCursor: 8, soulRevision: nil), requestedAfter: 0)
        #expect(store.cloudDialogueContinuationEventIds == ["detail", "result"], "History/repeated pages preserve turn boundaries")
    }

    @Test @MainActor func terminalTaskPreparationAndFollowupDeliveryAreTruthful() async throws {
        let defaults = try #require(UserDefaults(suiteName: "CloudTaskRecovery-\(UUID().uuidString)"))
        let store = MacGatewayStore(defaults: defaults)
        store.cloudDialogueProgressByWorkItem["synthetic-failed"] = .init(workItemId: "synthetic-failed", topicId: "synthetic-topic",
            statusLine: "超过最大步数仍未完成: 合成承接", processEventCount: 20, lastEventSeq: 4, outcome: .failed)
        #expect(!store.prepareCloudDialogueTaskInput(workItemId: "synthetic-failed"), "Terminal work cannot accept followups")
        #expect(store.selectedCloudDialogueWorkItemId == nil)
        let groups = AmberUnifiedTaskBuilder.buildTasks(gateway: store, subAgentStore: IOSSubAgentActivityStore.shared,
            hubStore: AmberHubStore(defaults: defaults))
        let failedItem = try #require(groups.needsAttention.first { $0.id == "cloud-dialogue:synthetic-failed" })
        #expect(failedItem.actionTitle == "填写重试说明")
        let action = try #require(failedItem.quickActions.first)
        #expect(action.kind == .adjustDirection)
        var opened: [String] = []
        let panel = AmberDuetTaskCenterCard(gateway: store, onOpenFullTaskBoard: {}, onOpenTask: { opened.append($0.id) })
        await panel.handleQuickDecision(action, for: failedItem)
        #expect(opened == [failedItem.id], "Recovery action opens an explicit draft instead of silently sending")
        #expect(store.cloudDialogueFollowups.isEmpty)
        #expect(store.cloudDialogueSubmissions.isEmpty)
        store.cloudDialogueProgressByWorkItem["synthetic-live"] = .init(workItemId: "synthetic-live", topicId: "synthetic-topic",
            statusLine: "合成搜索中", processEventCount: 1, lastEventSeq: 3, outcome: nil)
        #expect(store.prepareCloudDialogueTaskInput(workItemId: "synthetic-live"))
        #expect(store.selectedCloudDialogueWorkItemId == "synthetic-live")
        var record = MacGatewayCloudDialogueFollowupRecord(requestId: "synthetic-input", eventId: nil, workItemId: "synthetic-live",
            topicId: nil, text: "合成补充", state: .received, lastError: nil)
        #expect(record.deliveryStatus(isSending: true) == "发送中…")
        #expect(record.deliveryStatus(isSending: false) == "发送未确认")
        record.lastError = "合成网络中断"
        #expect(record.deliveryStatus(isSending: false).hasPrefix("发送未确认"))
        record.lastError = nil; record.eventId = "synthetic-receipt"
        #expect(record.deliveryStatus(isSending: false) == record.state.displayBadgeText)
        record.state = .consumed
        #expect(record.isShownAsExecuted)
    }

    @Test @MainActor func terminalInputRejectionPreservesDraftAndRequiresAnotherExplicitSend() {
        var composer = ChatComposerLocalState()
        var draft = "合成补充说明"
        var target: String? = "synthetic-finished"
        let attempt = composer.beginCloudDialogueSubmit(text: draft, targetWorkItemId: target)
        composer.finishCloudDialogueSubmit(generation: attempt.generation, submittedText: draft,
            submittedTargetWorkItemId: target, submittedFingerprint: attempt.fingerprint,
            currentInputText: &draft, selectedWorkItemId: &target, result: .failure(MacGatewayError.conflict("task_terminal")))
        #expect(draft == "合成补充说明")
        #expect(target == nil)
        #expect(!composer.isSubmittingCloudDialogue)
        #expect(composer.cloudDialogueErrorMessage?.contains("未被接收") == true)
        #expect(composer.cloudDialogueTaskNotice?.contains("再次发送") == true)
    }

    @Test @MainActor func stepLimitResultDoesNotRepeatAnEarlierExactAcknowledgment() throws {
        let defaults = try #require(UserDefaults(suiteName: "CloudStepLimit-\(UUID().uuidString)"))
        let store = MacGatewayStore(defaults: defaults)
        let ack = MacGatewayCloudDialogueEvent(seq: 1, id: "synthetic-ack", kind: .assistantReply, role: "assistant",
            text: "合成承接：我去查官方资料。", topicId: "synthetic-topic", workItemId: "synthetic-work", outcome: nil, soulRevision: nil)
        let failed = MacGatewayCloudDialogueEvent(seq: 2, id: "synthetic-failure", kind: .taskResult, role: "assistant",
            text: "超过最大步数仍未完成: \(ack.text)", topicId: ack.topicId, workItemId: ack.workItemId, outcome: .failed, soulRevision: nil)
        store.ingestCloudDialogueEventsPage(.init(items: [ack, failed], nextCursor: 2, soulRevision: nil), requestedAfter: 0)
        #expect(!store.cloudDialogueDisplayText(for: failed).contains(ack.text))
        #expect(store.cloudDialogueDisplayText(for: failed).contains("步数上限"))
        #expect(store.cloudDialogueEvents.first(where: { $0.id == failed.id })?.text == failed.text, "Raw receipt is preserved")
        var other = failed; other.id = "synthetic-other"; other.workItemId = "different-work"
        #expect(store.cloudDialogueDisplayText(for: other) == other.text, "Never suppress another task's content")
    }

    @Test @MainActor func foregroundCloudReplyCompletionHonorsToggleAndDoesNotReplayHistory() async throws {
        let suite = "CloudCompletion-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let standard = UserDefaults.standard
        let key = IOSDisplayPreferenceKeys.completionHaptic
        let previous = standard.object(forKey: key)
        var events: [AmberHapticEvent] = []
        AmberHaptics.onTriggerForTesting = { events.append($0) }
        defer {
            AmberHaptics.onTriggerForTesting = nil
            if let previous { standard.set(previous, forKey: key) } else { standard.removeObject(forKey: key) }
        }
        let store = MacGatewayStore(defaults: defaults)
        store.isCloudMainDialogueSelected = true
        let host = UIHostingController(rootView: AmberInlineCloudMainDialogueView(
            store: store, topInset: 0, onOpenPairingSettings: {})
            .environment(\.scenePhase, .active))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey() }
        try await Task.sleep(for: .milliseconds(100))
        standard.set(true, forKey: key)
        let history = MacGatewayCloudDialogueEvent(seq: 1, id: "history", kind: .taskResult,
            role: "assistant", text: "合成历史", topicId: "topic", workItemId: "old", outcome: .completed, soulRevision: nil)
        store.ingestCloudDialogueEventsPage(.init(items: [history], nextCursor: 1, soulRevision: nil), requestedAfter: 0)
        try await Task.sleep(for: .milliseconds(350))
        #expect(events.isEmpty, "Initial history never vibrates")
        for (seq, enabled) in [(Int64(2), false), (Int64(3), true), (Int64(4), true)] {
            standard.set(enabled, forKey: key)
            let event = MacGatewayCloudDialogueEvent(seq: seq, id: "reply-\(seq)", kind: .taskResult,
                role: "assistant", text: "合成完成回复", topicId: "topic", workItemId: "work-\(seq)",
                outcome: .completed, soulRevision: nil)
            let page = MacGatewayCloudDialogueEventsPage(items: [event], nextCursor: seq, soulRevision: nil)
            store.ingestCloudDialogueEventsPage(page, requestedAfter: seq - 1)
            try await Task.sleep(for: .milliseconds(450))
            #expect(events.count == (enabled ? Int(seq) - 2 : 0))
            store.ingestCloudDialogueEventsPage(page, requestedAfter: seq - 1)
            try await Task.sleep(for: .milliseconds(50))
            #expect(events.count == (enabled ? Int(seq) - 2 : 0), "Overlapping event pages must not replay feedback")
        }
        for (offset, outcome) in [MacGatewayCloudDialogueOutcome.failed, .cancelled, .blocked].enumerated() {
            let seq = Int64(5 + offset)
            let event = MacGatewayCloudDialogueEvent(seq: seq, id: "negative-\(seq)", kind: .taskResult,
                role: "assistant", text: "合成非成功结果", topicId: "topic", workItemId: "negative", outcome: outcome, soulRevision: nil)
            store.ingestCloudDialogueEventsPage(.init(items: [event], nextCursor: seq, soulRevision: nil), requestedAfter: seq - 1)
        }
        try await Task.sleep(for: .milliseconds(350))
        #expect(events.count == 2, "Failure, cancellation and blocking are not successful completion")
    }

    @Test @MainActor func stopInFlightBelongsToItsConversation() throws {
        let suite = "GatewayStopScope.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacGatewayStore(defaults: defaults)
        store.cloudDialogueSubmissions = [MacGatewayCloudDialoguePersistedSubmission(
            gatewayId: "gateway", deviceId: "device", kind: .stopWorkItem, requestId: "stop-a",
            workItemId: "work:a", text: nil, receipt: nil, lastError: nil, updatedAt: Date(),
            isConfirmedNotExecuted: false, conversationId: "Conversation-A"
        )]
        store.busyCloudDialogueRequestIds.insert("stop-a")

        #expect(store.hasInFlightStopWorkItemRequest(forConversationId: "conversation-a"))
        #expect(!store.hasInFlightStopWorkItemRequest(forConversationId: "conversation-b"))
        store.busyCloudDialogueRequestIds.remove("stop-a")
        #expect(!store.hasInFlightStopWorkItemRequest(forConversationId: "conversation-a"))
    }

    @Test @MainActor func firstDialoguePollUsesTheHydratedCursor() async throws {
        let suite = "GatewayHydration.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacGatewayStore(defaults: defaults)
        let connection = MacGatewayConnection(gatewayId: "gateway", name: "Gateway", addrs: ["example.invalid"],
                                              port: 443, fingerprint: "fixture", deviceId: "device")
        let client = MacGatewayClient(
            addrs: connection.addrs, port: 443, fingerprint: "fixture", token: "fixture",
            transport: { request, _ in
                let url = try #require(request.url)
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                #expect(query?.first { $0.name == "after" }?.value == "11")
                let page = MacGatewayCloudDialogueEventsPage(items: [], nextCursor: 11)
                let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (try JSONEncoder().encode(page), response)
            }
        )
        store.configureForTesting(connection: connection, client: client)
        let persisted = MacGatewayCloudDialoguePersistedEnvelope(
            gatewayId: connection.gatewayId, deviceId: connection.deviceId, isCloudMainDialogueSelected: true,
            cursor: 11, events: [], receipts: [:], followups: [], progressByWorkItem: [:], submissions: []
        )
        defaults.set(try JSONEncoder().encode(persisted), forKey: MacGatewayStore.cloudDialogueStateKey)
        store.initialPayloadHydrationTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(20))
            store.loadPersistedCloudDialogueState()
        }
        defer { store.initialPayloadHydrationTask = nil }

        _ = try await store.pollCloudDialogueEvents(reconcileSubmissions: false).get()
        #expect(store.cloudDialogueCursor == 11)
    }

    @Test @MainActor func standaloneResultNormalizesEveryDisplayConsumerAndPersistence() throws {
        let suite = "SyntheticCloudDisplay.Ingest.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacGatewayStore(defaults: defaults)
        let connection = MacGatewayConnection(gatewayId: "synthetic-gateway", name: "Synthetic", addrs: ["example.invalid"],
                                              port: 443, fingerprint: "synthetic-fingerprint", deviceId: "synthetic-device")
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "synthetic-fingerprint",
                                      token: "synthetic-test-token", transport: { _, _ in throw URLError(.unsupportedURL) })
        store.configureForTesting(connection: connection, client: client)
        let raw = #"{"structured_summary":{"conclusion":"Synthetic cloud result"},"run_ended":true,"session_read":{"offset":0}}"#
        let result = MacGatewayCloudDialogueEvent(seq: 1, id: "synthetic-result", kind: .taskResult, role: "assistant",
                                                  text: raw, topicId: "synthetic-topic", workItemId: "synthetic-work",
                                                  outcome: .completed, soulRevision: nil)
        let page = MacGatewayCloudDialogueEventsPage(items: [result], nextCursor: 1, soulRevision: nil)
        store.ingestCloudDialogueEventsPage(page, requestedAfter: 0)
        #expect(store.cloudDialogueVisibleEvents.first?.text == "Synthetic cloud result")
        #expect(store.cloudDialogueProgressByWorkItem["synthetic-work"]?.statusLine == "Synthetic cloud result")
        #expect(store.cloudDialogueProgressByWorkItem["synthetic-work"]?.displaySingleLine.contains("run_ended") == false)
        #expect(store.cloudDialogueCursor == 1)
        store.persistCloudDialogueState()
        let data = try #require(defaults.data(forKey: MacGatewayStore.cloudDialogueStateKey))
        let saved = try JSONDecoder().decode(MacGatewayCloudDialoguePersistedEnvelope.self, from: data)
        #expect(saved.events.first?.text == "Synthetic cloud result")
        #expect(saved.progressByWorkItem["synthetic-work"]?.statusLine == "Synthetic cloud result")
        #expect(page.items[0].text == raw, "Normalization must not mutate the received transport page")
    }

    @Test @MainActor func persistedLegacyEnvelopesNormalizeWithoutResettingCursorOrReceipts() throws {
        let suite = "SyntheticCloudDisplay.Restore.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let connection = MacGatewayConnection(gatewayId: "synthetic-gateway", name: "Synthetic", addrs: ["example.invalid"],
                                              port: 443, fingerprint: "synthetic-fingerprint", deviceId: "synthetic-device")
        let raw = #"{"structured_summary":{"conclusion":"Synthetic restored result"},"run_ended":true,"session_read":{"offset":0}}"#
        let receipt = MacGatewayCloudDialogueReceipt(eventId: "synthetic-user", requestId: "synthetic-request",
                                                     topicId: "synthetic-topic", workItemIds: ["synthetic-work"],
                                                     state: .received, replayed: false, soulRevision: nil)
        let event = MacGatewayCloudDialogueEvent(seq: 11, id: "synthetic-old-result", kind: .taskResult, role: "assistant",
                                                 text: raw, topicId: "synthetic-topic", workItemId: "synthetic-work",
                                                 outcome: .completed, soulRevision: nil)
        let reply = MacGatewayCloudDialogueEvent(seq: 10, id: "synthetic-old-reply", kind: .assistantReply, role: "assistant",
                                                 text: raw, topicId: "synthetic-topic", workItemId: nil,
                                                 outcome: nil, soulRevision: nil)
        let progress = MacGatewayCloudDialogueWorkItemProgress(workItemId: "synthetic-work", topicId: "synthetic-topic",
                                                               statusLine: raw, processEventCount: 3, lastEventSeq: 11, outcome: .completed)
        let followup = MacGatewayCloudDialogueFollowupRecord(requestId: "synthetic-followup", eventId: nil,
                                                             workItemId: "synthetic-work", topicId: "synthetic-topic",
                                                             text: "Synthetic pending input", state: .received, lastError: nil)
        let old = MacGatewayCloudDialoguePersistedEnvelope(
            gatewayId: connection.gatewayId, deviceId: connection.deviceId, isCloudMainDialogueSelected: true,
            cursor: 11, events: [reply, event], receipts: [receipt.requestId: receipt], followups: [followup],
            progressByWorkItem: ["synthetic-work": progress], submissions: []
        )
        defaults.set(try JSONEncoder().encode(old), forKey: MacGatewayStore.cloudDialogueStateKey)
        let store = MacGatewayStore(defaults: defaults)
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "synthetic-fingerprint",
                                      token: "synthetic-test-token", transport: { _, _ in throw URLError(.unsupportedURL) })
        store.configureForTesting(connection: connection, client: client)
        #expect(store.cloudDialogueCursor == 11)
        #expect(store.isCloudMainDialogueSelected)
        #expect(store.cloudDialogueVisibleEvents.map(\.text) == ["Synthetic restored result", "Synthetic restored result"])
        #expect(store.cloudDialogueProgressByWorkItem["synthetic-work"]?.statusLine == "Synthetic restored result")
        #expect(store.cloudDialogueProgressByWorkItem["synthetic-work"]?.processEventCount == 3)
        #expect(store.cloudDialogueProgressByWorkItem["synthetic-work"]?.lastEventSeq == 11)
        #expect(store.cloudDialogueReceipts == old.receipts)
        #expect(store.cloudDialogueFollowups == old.followups)
        let migratedData = try #require(defaults.data(forKey: MacGatewayStore.cloudDialogueStateKey))
        let migrated = try JSONDecoder().decode(MacGatewayCloudDialoguePersistedEnvelope.self, from: migratedData)
        #expect(migrated.events.map(\.text) == ["Synthetic restored result", "Synthetic restored result"])
        #expect(migrated.progressByWorkItem["synthetic-work"]?.statusLine == "Synthetic restored result")
        #expect(migrated.cursor == 11)
        store.loadPersistedCloudDialogueState()
        #expect(store.cloudDialogueEvents == migrated.events, "Migration must be idempotent at a nonzero cursor")
    }

    @Test func inputAndStopRequestsEncodeStrictContractKeysAndValidate() throws {
        let msgReq = MacGatewayCloudDialogueInputRequest(
            requestId: "550e8400-e29b-41d4-a716-446655440000",
            text: "帮我检查今天的服务状态"
        )
        #expect(msgReq.validationError == nil)
        let msgData = try JSONEncoder().encode(msgReq)
        let msgObj = try #require(JSONSerialization.jsonObject(with: msgData) as? [String: Any])
        #expect(Set(msgObj.keys) == ["requestId", "text"])

        let stopReq = MacGatewayCloudDialogueStopRequest(
            requestId: "770e8400-e29b-41d4-a716-446655440002"
        )
        #expect(stopReq.validationError == nil)
        let stopData = try JSONEncoder().encode(stopReq)
        let stopObj = try #require(JSONSerialization.jsonObject(with: stopData) as? [String: Any])
        #expect(Set(stopObj.keys) == ["requestId"])

        #expect(MacGatewayCloudDialogueInputRequest(requestId: "bad id", text: "ok").validationError != nil)
        #expect(MacGatewayCloudDialogueInputRequest(requestId: "req-1", text: "   ").validationError != nil)
    }

    @Test @MainActor func cloudDialogueContractEndToEndFlowInPlaceProgressAndFollowupCancellation() async throws {
        let suiteName = "MacGatewayCloudDialogueTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        actor MockDialogueGateway {
            var seenRequests: [(method: String, path: String, query: String?, body: String?)] = []
            var phase = 0

            func setPhase(_ value: Int) {
                phase = value
            }

            func handle(_ request: URLRequest) throws -> (Data, URLResponse) {
                let url = request.url!
                let method = request.httpMethod ?? "GET"
                let path = url.path
                let query = url.query
                let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                seenRequests.append((method, path, query, body))
                #expect(request.value(forHTTPHeaderField: "X-Amber-Dialogue-Version") == "1")

                func respond(_ status: Int, _ json: String) -> (Data, URLResponse) {
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: status,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    return (Data(json.utf8), response)
                }

                switch (method, path) {
                case ("POST", "/v2/dialogue/messages"):
                    let count = seenRequests.filter { $0.path == "/v2/dialogue/messages" }.count
                    let replayed = count > 1
                    return respond(replayed ? 200 : 202, """
                    {"eventId":"evt-msg-1","requestId":"550e8400-e29b-41d4-a716-446655440000","topicId":"topic-1","workItemIds":["work:1"],"state":"received","replayed":\(replayed)}
                    """)

                case ("POST", "/v2/work-items/work:1/inputs"):
                    if let body, body.contains("660e8400-e29b-41d4-a716-446655440001") {
                        return respond(202, #"""
                        {"eventId":"evt-in-1","requestId":"660e8400-e29b-41d4-a716-446655440001","topicId":"topic-1","workItemIds":["work:1"],"state":"received","replayed":false}
                        """#)
                    }
                    if let body, body.contains("660e8400-e29b-41d4-a716-446655440002") {
                        return respond(202, #"""
                        {"eventId":"evt-in-2","requestId":"660e8400-e29b-41d4-a716-446655440002","topicId":"topic-1","workItemIds":["work:1"],"state":"received","replayed":false}
                        """#)
                    }
                    if phase >= 3 {
                        return respond(409, #"{"code":"task_terminal","error":"task_terminal"}"#)
                    }
                    return respond(409, #"{"code":"request_id_conflict","error":"request_id_conflict"}"#)

                case ("POST", "/v2/work-items/work:1/stop"):
                    return respond(200, #"""
                    {"eventId":"evt-stop-1","requestId":"770e8400-e29b-41d4-a716-446655440002","topicId":"topic-1","workItemIds":["work:1"],"state":"consumed","replayed":false}
                    """#)

                case ("GET", "/v2/dialogue/receipts/660e8400-e29b-41d4-a716-446655440001"):
                    return respond(200, #"""
                    {"eventId":"evt-in-1","requestId":"660e8400-e29b-41d4-a716-446655440001","topicId":"topic-1","workItemIds":["work:1"],"state":"consumed","replayed":true}
                    """#)

                case ("GET", "/v2/dialogue/receipts/660e8400-e29b-41d4-a716-446655440002"):
                    return respond(200, #"""
                    {"eventId":"evt-in-2","requestId":"660e8400-e29b-41d4-a716-446655440002","topicId":"topic-1","workItemIds":["work:1"],"state":"cancelled","replayed":true}
                    """#)

                case ("GET", "/v2/dialogue/events"):
                    if phase == 0 {
                        return respond(200, #"""
                        {
                          "items": [
                            {"seq":1,"id":"evt-msg-1","kind":"user_message","role":"user","text":"帮我检查今天的服务状态","topicId":"topic-1","workItemId":"work:1","outcome":null},
                            {"seq":2,"id":"evt-proc-1","kind":"process_event","role":"assistant","text":"正在连接服务节点…","topicId":"topic-1","workItemId":"work:1","outcome":null},
                            {"seq":3,"id":"evt-proc-2","kind":"process_event","role":"assistant","text":"正在采集 CPU 与磁盘指标…","topicId":"topic-1","workItemId":"work:1","outcome":null}
                          ],
                          "nextCursor": 3
                        }
                        """#)
                    } else if phase == 1 {
                        // Empty page must not advance cursor
                        return respond(200, #"{"items":[],"nextCursor":3}"#)
                    } else if phase == 2 {
                        return respond(200, #"""
                        {
                          "items": [
                            {"seq":4,"id":"evt-in-1","kind":"followup","role":"user","text":"补充：重点看磁盘空间","topicId":"topic-1","workItemId":"work:1","outcome":null},
                            {"seq":5,"id":"consumed:evt-in-1","kind":"input_consumed","role":"system","text":"补充已被任务消费","topicId":"topic-1","workItemId":"work:1","outcome":null},
                            {"seq":6,"id":"evt-proc-3","kind":"process_event","role":"assistant","text":"已根据补充聚焦磁盘空间…","topicId":"topic-1","workItemId":"work:1","outcome":null},
                            {"seq":7,"id":"evt-in-2","kind":"followup","role":"user","text":"再补充：顺便看归档日志","topicId":"topic-1","workItemId":"work:1","outcome":null}
                          ],
                          "nextCursor": 7
                        }
                        """#)
                    } else {
                        return respond(200, #"""
                        {
                          "items": [
                            {"seq":8,"id":"evt-stop-1","kind":"stop_requested","role":"user","text":"停止任务","topicId":"topic-1","workItemId":"work:1","outcome":"cancelled"},
                            {"seq":9,"id":"cancelled:evt-in-2","kind":"input_cancelled","role":"system","text":"任务已停止，这条补充未执行","topicId":"topic-1","workItemId":"work:1","outcome":"cancelled"},
                            {"seq":10,"id":"evt-res-1","kind":"task_result","role":"assistant","text":"任务已按请求停止","topicId":"topic-1","workItemId":"work:1","outcome":"cancelled"}
                          ],
                          "nextCursor": 10
                        }
                        """#)
                    }

                default:
                    return respond(404, #"{"error":"not found"}"#)
                }
            }
        }

        let server = MockDialogueGateway()
        let client = MacGatewayClient(
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp",
            token: "paired-token-dialogue",
            transport: { request, _ in
                try await server.handle(request)
            }
        )
        let connection = MacGatewayConnection(
            gatewayId: "gw-cloud",
            name: "Amber Cloud",
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp",
            deviceId: "device-dialogue-1"
        )
        let store = MacGatewayStore(defaults: defaults)
        store.configureForTesting(connection: connection, client: client)

        // Default is false until user explicitly selects Paired Cloud Main Dialogue
        #expect(!store.isCloudMainDialogueSelected)
        store.setCloudMainDialogueSelected(true)
        store.stopCloudDialoguePolling()
        #expect(store.isCloudMainDialogueSelected)

        // 1. Send message + idempotent replay with same requestId
        let msgReqId = "550e8400-e29b-41d4-a716-446655440000"
        let firstMsg = try await store.sendCloudDialogueMessage(text: "帮我检查今天的服务状态", requestId: msgReqId).get()
        store.stopCloudDialoguePolling()
        #expect(firstMsg.workItemIds == ["work:1"])
        #expect(!firstMsg.replayed)

        let firstSentAt = try #require(store.cloudDialogueSubmissions.first { $0.requestId == msgReqId }?.createdAt)
        let replayedMsg = try await store.sendCloudDialogueMessage(text: "帮我检查今天的服务状态", requestId: msgReqId).get()
        store.stopCloudDialoguePolling()
        #expect(store.cloudDialogueSubmissions.first { $0.requestId == msgReqId }?.createdAt == firstSentAt)
        #expect(replayedMsg.replayed)
        #expect(replayedMsg.eventId == "evt-msg-1")

        // 2. Poll events: 2 process_events collapse into 1 in-place progress entry for work:1
        _ = try await store.pollCloudDialogueEvents().get()
        #expect(store.cloudDialogueCursor == 3)
        let progress1 = try #require(store.cloudDialogueProgressByWorkItem["work:1"])
        #expect(progress1.statusLine == "正在采集 CPU 与磁盘指标…")
        #expect(progress1.processEventCount == 2)
        #expect(progress1.isLive)
        #expect(store.cloudDialogueVisibleEvents.count == 1, "process_events must not be rendered as separate cards/rows")

        // 3. Empty page does not advance cursor
        await server.setPhase(1)
        _ = try await store.pollCloudDialogueEvents().get()
        #expect(store.cloudDialogueCursor == 3)

        // 4. Send two follow-up inputs to work:1; first is consumed at reasoning boundary, second remains received before stop
        let in1 = try await store.sendCloudWorkItemInput(
            workItemId: "work:1",
            text: "补充：重点看磁盘空间",
            requestId: "660e8400-e29b-41d4-a716-446655440001"
        ).get()
        store.stopCloudDialoguePolling()
        #expect(in1.state == .received)
        #expect(store.cloudDialogueFollowups.first(where: { $0.requestId == "660e8400-e29b-41d4-a716-446655440001" })?.isShownAsExecuted == false)

        _ = try await store.sendCloudWorkItemInput(
            workItemId: "work:1",
            text: "再补充：顺便看归档日志",
            requestId: "660e8400-e29b-41d4-a716-446655440002"
        ).get()
        store.stopCloudDialoguePolling()

        await server.setPhase(2)
        _ = try await store.pollCloudDialogueEvents().get()
        #expect(store.cloudDialogueCursor == 7)

        let followup1AfterReasoning = try #require(store.cloudDialogueFollowups.first(where: { $0.requestId == "660e8400-e29b-41d4-a716-446655440001" }))
        #expect(followup1AfterReasoning.state == .consumed)
        #expect(followup1AfterReasoning.isShownAsExecuted == true)

        let followup2BeforeStop = try #require(store.cloudDialogueFollowups.first(where: { $0.requestId == "660e8400-e29b-41d4-a716-446655440002" }))
        #expect(followup2BeforeStop.state == .received)
        #expect(followup2BeforeStop.isShownAsExecuted == false)

        // The stop receipt acknowledges the control request. Each follow-up has its own disposition.
        let stopReceipt = try await store.stopCloudWorkItem(
            workItemId: "work:1",
            requestId: "770e8400-e29b-41d4-a716-446655440002"
        ).get()
        store.stopCloudDialoguePolling()
        #expect(stopReceipt.state == .consumed)
        #expect(store.cloudDialogueProgressByWorkItem["work:1"]?.displaySingleLine == "已请求停止")
        #expect(store.cloudDialogueProgressByWorkItem["work:1"]?.outcome == nil)

        let followup2AfterStop = try #require(store.cloudDialogueFollowups.first(where: { $0.requestId == "660e8400-e29b-41d4-a716-446655440002" }))
        #expect(followup2AfterStop.state == .received)
        #expect(followup2AfterStop.needsReceiptReconciliation)
        #expect(followup2AfterStop.isShownAsExecuted == false)

        // Verify GET /v2/dialogue/receipts/{requestId} also confirms consumed vs cancelled
        let queried1 = try await store.refreshCloudDialogueReceipt(requestId: "660e8400-e29b-41d4-a716-446655440001").get()
        #expect(queried1.state == .consumed)
        let queried2 = try await store.refreshCloudDialogueReceipt(requestId: "660e8400-e29b-41d4-a716-446655440002").get()
        #expect(queried2.state == .cancelled)
        #expect(store.cloudDialogueFollowups.first { $0.requestId == queried2.requestId }?.state.displayBadgeText == "已取消（未执行）")

        await server.setPhase(3)
        _ = try await store.pollCloudDialogueEvents().get()
        #expect(store.cloudDialogueCursor == 10)
        #expect(store.cloudDialogueProgressByWorkItem["work:1"]?.outcome == .cancelled)
        #expect(store.cloudDialogueProgressByWorkItem["work:1"]?.isLive == false)

        // Sending a new follow-up to a terminal task surfaces 409 task_terminal
        let terminalInputResult = await store.sendCloudWorkItemInput(
            workItemId: "work:1",
            text: "终态后补充",
            requestId: "880e8400-e29b-41d4-a716-446655440009"
        )
        if case .failure(let error) = terminalInputResult {
            #expect(error as? MacGatewayError == .conflict("task_terminal"))
        } else {
            Issue.record("Expected 409 task_terminal conflict")
        }
    }

    @Test @MainActor func cloudDialogueSessionHealthAndMainTurnPendingReplyLifecycle() async throws {
        let suiteName = "MacGatewayCloudDialogueTests.Health.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        actor HealthGateway {
            enum Mode {
                case legacyGatewayNoV2Dialogue
                case cloudDaemonMissingKey
                case cloudDaemonReadyBeforeReply
                case cloudDaemonReadyAfterReply
            }

            var mode: Mode = .legacyGatewayNoV2Dialogue

            func setMode(_ newMode: Mode) {
                mode = newMode
            }

            func handle(_ request: URLRequest) throws -> (Data, URLResponse) {
                let url = request.url!
                let method = request.httpMethod ?? "GET"
                let path = url.path

                func respond(_ status: Int, _ json: String) -> (Data, URLResponse) {
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: status,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    return (Data(json.utf8), response)
                }

                switch (method, path) {
                case ("GET", "/v1/status"):
                    return respond(200, #"""
                    {"gatewayId":"gw-cloud","hostname":"Amber-Mac","osVersion":"macOS","cpuLoad":0.1,"memUsedBytes":1024,"memTotalBytes":2048,"diskFreeBytes":4096,"uptimeSeconds":100,"activeTasks":0,"scheduledCount":0}
                    """#)
                case ("GET", "/v2/configuration"):
                    switch mode {
                    case .legacyGatewayNoV2Dialogue:
                        return respond(404, #"{"error":"not found"}"#)
                    case .cloudDaemonMissingKey:
                        return respond(200, #"""
                        {"gatewayId":"gw-cloud","revision":1,"model":{"provider":"openai","modelId":"gpt-5.4","baseUrl":"https://api.openai.com/v1"},"search":{"sources":["duckduckgo"],"mode":"fallback"},"credentials":{"modelApiKey":{"configured":false},"exaApiKey":{"configured":false},"braveApiKey":{"configured":false}},"supportedModelProviders":["openai","claude"],"supportedSearchSources":["duckduckgo","bing","exa","brave"]}
                        """#)
                    case .cloudDaemonReadyBeforeReply, .cloudDaemonReadyAfterReply:
                        return respond(200, #"""
                        {"gatewayId":"gw-cloud","revision":2,"model":{"provider":"openai","modelId":"gpt-5.4","baseUrl":"https://api.openai.com/v1"},"search":{"sources":["duckduckgo"],"mode":"fallback"},"credentials":{"modelApiKey":{"configured":true},"exaApiKey":{"configured":false},"braveApiKey":{"configured":false}},"supportedModelProviders":["openai","claude"],"supportedSearchSources":["duckduckgo","bing","exa","brave"]}
                        """#)
                    }
                case ("POST", "/v2/dialogue/messages"):
                    return respond(202, #"""
                    {"eventId":"evt-user-1","requestId":"990e8400-e29b-41d4-a716-446655440000","topicId":"topic-main","workItemIds":[],"state":"received","replayed":false}
                    """#)
                case ("GET", "/v2/dialogue/events"):
                    switch mode {
                    case .legacyGatewayNoV2Dialogue:
                        return respond(404, #"{"error":"not found"}"#)
                    case .cloudDaemonMissingKey:
                        return respond(200, #"{"items":[],"nextCursor":0}"#)
                    case .cloudDaemonReadyBeforeReply:
                        return respond(200, #"""
                        {"items":[{"seq":1,"id":"evt-user-1","kind":"user_message","role":"user","text":"你好，云端在吗？","topicId":"topic-main","workItemId":null,"outcome":null}],"nextCursor":1}
                        """#)
                    case .cloudDaemonReadyAfterReply:
                        return respond(200, #"""
                        {"items":[{"seq":2,"id":"evt-reply-1","kind":"assistant_reply","role":"assistant","text":"我在，云端对话已就绪。","topicId":"topic-main","workItemId":null,"outcome":null}],"nextCursor":2}
                        """#)
                    }
                default:
                    return respond(404, #"{"error":"not found"}"#)
                }
            }
        }

        let server = HealthGateway()
        let client = MacGatewayClient(
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp",
            token: "paired-token-health",
            transport: { request, _ in
                try await server.handle(request)
            }
        )
        let connection = MacGatewayConnection(
            gatewayId: "gw-cloud",
            name: "Amber Cloud",
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp",
            deviceId: "device-health-1"
        )
        let store = MacGatewayStore(defaults: defaults)
        store.configureForTesting(connection: connection, client: client)

        // Before first refresh, health is .checking (never falsely .ready)
        #expect(store.cloudDialogueSessionHealth == .checking)

        // 1. When /v1/status is 200 OK but /v2/dialogue/events returns 404 (legacy amber-gateway),
        // health must report .unavailable instead of claiming online!
        _ = await store.pollCloudDialogueEvents()
        if case .unavailable(let reason) = store.cloudDialogueSessionHealth {
            #expect(reason.contains("/v2/dialogue"))
        } else {
            Issue.record("Expected .unavailable when /v2/dialogue/events returns 404")
        }

        // 2. When /v2/dialogue/events succeeds but cloudConfig has keyConfigured == false,
        // health must report .actionRequired
        await server.setMode(.cloudDaemonMissingKey)
        await store.refreshCloudConfig()
        _ = await store.pollCloudDialogueEvents()
        if case .actionRequired(let reason) = store.cloudDialogueSessionHealth {
            #expect(reason.contains("API Key"))
        } else {
            Issue.record("Expected .actionRequired when model API Key is not configured")
        }

        // 3. When model key is configured and /v2/dialogue/events is healthy, health becomes .ready
        await server.setMode(.cloudDaemonReadyBeforeReply)
        await store.refreshCloudConfig()
        _ = try await store.sendCloudDialogueMessage(
            text: "你好，云端在吗？",
            requestId: "990e8400-e29b-41d4-a716-446655440000"
        ).get()
        store.stopCloudDialoguePolling()
        #expect(store.cloudDialogueSessionHealth.isReady)
        // Before poll returns evt-user-1, unmerged submission is tracked and awaiting reply is true
        #expect(store.isAwaitingCloudMainReply)

        // Poll phase 1: user_message arrives, submission merges into visible events, still awaiting assistant reply
        _ = try await store.pollCloudDialogueEvents().get()
        #expect(store.unmergedCloudMainSubmissions.isEmpty)
        #expect(store.isAwaitingCloudMainReply)

        // Poll phase 2: assistant_reply arrives, awaiting reply clears and receipt transitions to .consumed
        await server.setMode(.cloudDaemonReadyAfterReply)
        _ = try await store.pollCloudDialogueEvents().get()
        #expect(!store.isAwaitingCloudMainReply)
        let savedSubmission = try #require(store.cloudDialogueSubmissions.first { $0.requestId == "990e8400-e29b-41d4-a716-446655440000" })
        #expect(savedSubmission.receipt?.state == .consumed)
    }

    @Test @MainActor func cloudSessionHealthAndReplyStateReflectGatewayState() throws {
        let suiteName = "MacGatewayCloudDialogueTests.health.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MacGatewayStore(defaults: defaults)
        #expect(store.cloudSessionHealth == .unpaired)

        let connection = MacGatewayConnection(
            gatewayId: "gw-health",
            name: "Amber Cloud",
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp",
            deviceId: "device-health-1"
        )
        let client = MacGatewayClient(
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp",
            token: "paired-token-health",
            transport: { request, _ in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (Data(#"{"items":[],"nextCursor":0}"#.utf8), response)
            }
        )
        store.configureForTesting(connection: connection, client: client)

        // Paired but reachability not yet checked -> checking
        store.isReachable = nil
        #expect(store.cloudSessionHealth == .checking)

        // Reachable with configured cloud model -> healthy
        store.isReachable = true
        store.cloudConfig = IOSCloudConfigSnapshot(
            gatewayId: "gw-health",
            revision: 1,
            model: IOSCloudConfigSnapshot.Model(
                provider: "openai",
                modelId: "gpt-5",
                baseUrl: "https://api.openai.com/v1",
                keyConfigured: true
            ),
            search: [],
            searchSources: [],
            searchMode: "fallback",
            supportedModelProviders: ["openai", "claude"],
            supportedSearchSources: ["bing", "duckduckgo", "exa", "brave"]
        )
        #expect(store.cloudSessionHealth == .healthy)
        #expect(store.cloudSessionHealth.badgeText == "在线")

        // Missing active model -> modelUnconfigured
        store.cloudConfig?.model = nil
        if case .modelUnconfigured = store.cloudSessionHealth {
            #expect(store.cloudSessionHealth.badgeText == "待配置模型")
        } else {
            Issue.record("Expected modelUnconfigured state when model is nil")
        }

        // Reply state diagnostics for unanswered vs stalled vs answered user_message
        let userEvent = MacGatewayCloudDialogueEvent(
            seq: 1,
            id: "evt-u1",
            kind: .userMessage,
            role: "user",
            text: "你好",
            topicId: "t1",
            workItemId: "work:u1",
            outcome: nil
        )
        store.cloudDialogueEvents = [userEvent]
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        store.cloudDialogueFirstSeenAtByEventId["evt-u1"] = t0

        // Unconfigured model immediately surfaces stalled diagnostic
        if case .stalled(let reason) = store.cloudDialogueReplyState(for: userEvent, now: t0.addingTimeInterval(2)) {
            #expect(reason.contains("尚未配置对话模型"))
        } else {
            Issue.record("Expected stalled state when cloud model is unconfigured")
        }

        // Restore healthy model -> within 18s shows waiting, after 18s shows stalled
        store.cloudConfig?.model = IOSCloudConfigSnapshot.Model(
            provider: "openai",
            modelId: "gpt-5",
            baseUrl: "https://api.openai.com/v1",
            keyConfigured: true
        )
        #expect(store.cloudDialogueReplyState(for: userEvent, now: t0.addingTimeInterval(3)) == .waiting)

        if case .stalled(let timeoutMsg) = store.cloudDialogueReplyState(for: userEvent, now: t0.addingTimeInterval(20)) {
            #expect(timeoutMsg.contains("响应超时"))
        } else {
            Issue.record("Expected stalled state after 18s without process_event or reply")
        }

        // Adding assistant reply marks userEvent as answered
        let replyEvent = MacGatewayCloudDialogueEvent(
            seq: 2,
            id: "evt-a1",
            kind: .assistantReply,
            role: "assistant",
            text: "收到，一切正常。",
            topicId: "t1",
            workItemId: "work:u1",
            outcome: .completed
        )
        store.cloudDialogueEvents = [userEvent, replyEvent]
        #expect(store.cloudDialogueReplyState(for: userEvent, now: t0.addingTimeInterval(25)) == .answered)
    }

    @Test @MainActor func persistsSendIntentBeforeReceiptAndRecoversOnColdStartViaReceiptOrResend() async throws {
        let suiteName = "MacGatewayCloudDialogueTests.Recovery.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        actor RecoveryGateway {
            var serverAcceptedMessageIds: Set<String> = []
            var postMessageAttemptsByRequestId: [String: Int] = [:]
            var receiptQueriesByRequestId: [String: Int] = [:]
            var hangPostForRequestIds: Set<String> = []

            func configure(hangRequestIds: Set<String>, preAcceptedRequestIds: Set<String>) {
                hangPostForRequestIds = hangRequestIds
                serverAcceptedMessageIds = preAcceptedRequestIds
            }

            func handle(_ request: URLRequest) async throws -> (Data, URLResponse) {
                let url = request.url!
                let method = request.httpMethod ?? "GET"
                let path = url.path
                let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""

                func respond(_ status: Int, _ json: String) -> (Data, URLResponse) {
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: status,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    return (Data(json.utf8), response)
                }

                switch (method, path) {
                case ("POST", "/v2/dialogue/messages"):
                    let reqId = body.contains("00000000-0000-4000-8000-000000000301")
                        ? "00000000-0000-4000-8000-000000000301"
                        : "00000000-0000-4000-8000-000000000302"
                    postMessageAttemptsByRequestId[reqId, default: 0] += 1
                    if hangPostForRequestIds.remove(reqId) != nil {
                        try await Task.sleep(for: .seconds(30))
                    }
                    let alreadyAccepted = !serverAcceptedMessageIds.insert(reqId).inserted
                    if reqId == "00000000-0000-4000-8000-000000000301" {
                        return respond(alreadyAccepted ? 200 : 202, #"""
                        {"eventId":"evt-claim-301","requestId":"00000000-0000-4000-8000-000000000301","topicId":"topic-301","workItemIds":["work:301"],"state":"received","replayed":\#(alreadyAccepted)}
                        """#)
                    } else {
                        return respond(alreadyAccepted ? 200 : 202, #"""
                        {"eventId":"evt-resend-302","requestId":"00000000-0000-4000-8000-000000000302","topicId":"topic-302","workItemIds":["work:302"],"state":"received","replayed":\#(alreadyAccepted)}
                        """#)
                    }

                case ("GET", "/v2/dialogue/receipts/00000000-0000-4000-8000-000000000301"):
                    receiptQueriesByRequestId["00000000-0000-4000-8000-000000000301", default: 0] += 1
                    return respond(200, #"""
                    {"eventId":"evt-claim-301","requestId":"00000000-0000-4000-8000-000000000301","topicId":"topic-301","workItemIds":["work:301"],"state":"consumed","replayed":true}
                    """#)

                case ("GET", "/v2/dialogue/receipts/00000000-0000-4000-8000-000000000302"):
                    receiptQueriesByRequestId["00000000-0000-4000-8000-000000000302", default: 0] += 1
                    if serverAcceptedMessageIds.contains("00000000-0000-4000-8000-000000000302") {
                        return respond(200, #"""
                        {"eventId":"evt-resend-302","requestId":"00000000-0000-4000-8000-000000000302","topicId":"topic-302","workItemIds":["work:302"],"state":"received","replayed":true}
                        """#)
                    }
                    return respond(404, #"{"error":"receipt_not_found"}"#)

                case ("GET", "/v2/dialogue/events"):
                    var items: [String] = [
                        #"{"seq":1,"id":"evt-claim-301","kind":"user_message","role":"user","text":"合成消息：服务端已受理但回执未达","topicId":"topic-301","workItemId":"work:301","outcome":null}"#,
                        #"{"seq":2,"id":"evt-res-301","kind":"task_result","role":"assistant","text":"合成结果：任务 301 已完成","topicId":"topic-301","workItemId":"work:301","outcome":"completed"}"#
                    ]
                    var nextCursor = 2
                    if serverAcceptedMessageIds.contains("00000000-0000-4000-8000-000000000302") {
                        items.append(#"{"seq":3,"id":"evt-resend-302","kind":"user_message","role":"user","text":"合成消息：服务端未受理需补发","topicId":"topic-302","workItemId":"work:302","outcome":null}"#)
                        items.append(#"{"seq":4,"id":"evt-res-302","kind":"task_result","role":"assistant","text":"合成结果：任务 302 已完成","topicId":"topic-302","workItemId":"work:302","outcome":"completed"}"#)
                        nextCursor = 4
                    }
                    return respond(200, """
                    {"items":[\(items.joined(separator: ","))],"nextCursor":\(nextCursor)}
                    """)

                default:
                    return respond(404, #"{"error":"not found"}"#)
                }
            }
        }

        let reqAcceptedId = "00000000-0000-4000-8000-000000000301"
        let reqUnacceptedId = "00000000-0000-4000-8000-000000000302"
        let server = RecoveryGateway()
        await server.configure(
            hangRequestIds: [reqAcceptedId, reqUnacceptedId],
            preAcceptedRequestIds: [reqAcceptedId]
        )

        let connection = MacGatewayConnection(
            gatewayId: "gw-recovery",
            name: "Amber Cloud",
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp",
            deviceId: "device-recovery-1"
        )
        let client1 = MacGatewayClient(
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp",
            token: "paired-token-recovery",
            transport: { request, _ in try await server.handle(request) }
        )
        let storeBeforeExit = MacGatewayStore(defaults: defaults)
        storeBeforeExit.configureForTesting(connection: connection, client: client1)

        // Start two sends whose responses do not return before the app exits.
        let inFlightAccepted = Task { @MainActor in
            await storeBeforeExit.sendCloudDialogueMessage(
                text: "合成消息：服务端已受理但回执未达",
                requestId: reqAcceptedId
            )
        }
        let inFlightUnaccepted = Task { @MainActor in
            await storeBeforeExit.sendCloudDialogueMessage(
                text: "合成消息：服务端未受理需补发",
                requestId: reqUnacceptedId
            )
        }
        for _ in 0..<50 {
            let count = await server.postMessageAttemptsByRequestId.count
            if count == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        // Verify send intent was persisted to disk BEFORE the POST response returned.
        let persistedBeforeReceiptData = try #require(defaults.data(forKey: MacGatewayStore.cloudDialogueStateKey))
        let persistedBeforeReceipt = try JSONDecoder().decode(MacGatewayCloudDialoguePersistedEnvelope.self, from: persistedBeforeReceiptData)
        #expect(Set(persistedBeforeReceipt.submissions.map(\.requestId)) == [reqAcceptedId, reqUnacceptedId])
        #expect(persistedBeforeReceipt.submissions.allSatisfy { $0.receipt == nil })

        // Simulate app exit before receipt arrives.
        inFlightAccepted.cancel()
        inFlightUnaccepted.cancel()
        storeBeforeExit.stopCloudDialoguePolling()

        // Cold-start a fresh MacGatewayStore with the same UserDefaults and connection.
        let client2 = MacGatewayClient(
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp",
            token: "paired-token-recovery",
            transport: { request, _ in try await server.handle(request) }
        )
        let storeAfterRelaunch = MacGatewayStore(defaults: defaults)
        storeAfterRelaunch.configureForTesting(connection: connection, client: client2)
        defer { storeAfterRelaunch.stopCloudDialoguePolling() }

        _ = try await storeAfterRelaunch.pollCloudDialogueEvents().get()
        storeAfterRelaunch.stopCloudDialoguePolling()

        // 1. reqAcceptedId was claimed via GET /v2/dialogue/receipts/{requestId} without re-POSTing.
        #expect(await server.receiptQueriesByRequestId[reqAcceptedId] == 1)
        #expect(await server.postMessageAttemptsByRequestId[reqAcceptedId] == 1)

        // 2. reqUnacceptedId got 404 receipt_not_found and was re-sent with the same requestId and text.
        #expect(await server.receiptQueriesByRequestId[reqUnacceptedId] == 1)
        #expect(await server.postMessageAttemptsByRequestId[reqUnacceptedId] == 2)

        // 3. Both local bubbles merged with server events (no duplicate unmerged bubbles left).
        #expect(storeAfterRelaunch.unmergedCloudMainSubmissions.isEmpty)
        let visibleUserTexts = storeAfterRelaunch.cloudDialogueVisibleEvents.filter { $0.kind == .userMessage }.map(\.text)
        #expect(visibleUserTexts == ["合成消息：服务端已受理但回执未达", "合成消息：服务端未受理需补发"])
        #expect(storeAfterRelaunch.cloudDialogueProgressByWorkItem["work:301"]?.outcome == .completed)
        #expect(storeAfterRelaunch.cloudDialogueProgressByWorkItem["work:302"]?.outcome == .completed)
    }

    @Test @MainActor func stopRequestShowsIntermediateStateAndPreservesCompletedSettlementInRaceAndDuplicatePages() throws {
        let suiteName = "MacGatewayCloudDialogueTests.StopRace.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MacGatewayStore(defaults: defaults)
        let connection = MacGatewayConnection(
            gatewayId: "gw-race",
            name: "Amber Cloud",
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp",
            deviceId: "device-race-1"
        )
        let client = MacGatewayClient(
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp",
            token: "paired-token-race",
            transport: { _, _ in throw URLError(.unsupportedURL) }
        )
        store.configureForTesting(connection: connection, client: client)

        // Step 1: Ingest two process events and a stop_requested event (before task_result).
        let page1 = MacGatewayCloudDialogueEventsPage(
            items: [
                MacGatewayCloudDialogueEvent(
                    seq: 1, id: "evt-p1", kind: .processEvent, role: "assistant",
                    text: "正在执行步骤 1…", topicId: "topic-race", workItemId: "work:race",
                    outcome: nil, soulRevision: nil
                ),
                MacGatewayCloudDialogueEvent(
                    seq: 2, id: "evt-p2", kind: .processEvent, role: "assistant",
                    text: "正在执行步骤 2…", topicId: "topic-race", workItemId: "work:race",
                    outcome: nil, soulRevision: nil
                ),
                MacGatewayCloudDialogueEvent(
                    seq: 3, id: "evt-stop-req", kind: .stopRequested, role: "user",
                    text: "停止任务", topicId: "topic-race", workItemId: "work:race",
                    outcome: nil, soulRevision: nil
                )
            ],
            nextCursor: 3,
            soulRevision: nil
        )
        store.ingestCloudDialogueEventsPage(page1, requestedAfter: 0)

        let stoppingProgress = try #require(store.cloudDialogueProgressByWorkItem["work:race"])
        #expect(stoppingProgress.displaySingleLine == "已请求停止")
        #expect(stoppingProgress.outcome == nil, "stop_requested alone must show intermediate '已请求停止' rather than final outcome")
        #expect(stoppingProgress.processEventCount == 2)

        // Re-ingesting the live page before settlement must not double-count processEventCount.
        store.ingestCloudDialogueEventsPage(page1, requestedAfter: 0)
        #expect(store.cloudDialogueProgressByWorkItem["work:race"]?.processEventCount == 2)

        // Step 2: Executor finishes with completed task_result interleaved with stop_requested.
        let page2 = MacGatewayCloudDialogueEventsPage(
            items: [
                MacGatewayCloudDialogueEvent(
                    seq: 4, id: "evt-res-complete", kind: .taskResult, role: "assistant",
                    text: "合成结果：已在停止生效前完成汇总", topicId: "topic-race", workItemId: "work:race",
                    outcome: .completed, soulRevision: nil
                ),
                MacGatewayCloudDialogueEvent(
                    seq: 5, id: "evt-stop-late", kind: .stopRequested, role: "user",
                    text: "停止任务", topicId: "topic-race", workItemId: "work:race",
                    outcome: .cancelled, soulRevision: nil
                )
            ],
            nextCursor: 5,
            soulRevision: nil
        )
        store.ingestCloudDialogueEventsPage(page2, requestedAfter: 3)

        let settledProgress = try #require(store.cloudDialogueProgressByWorkItem["work:race"])
        #expect(settledProgress.outcome == .completed, "Authoritative completed task_result must not be overwritten by stop_requested")
        #expect(settledProgress.displaySingleLine == "已完成 · 合成结果：已在停止生效前完成汇总")
        #expect(settledProgress.processEventCount == 2)

        // Step 3: Re-ingesting duplicate / overlapping pages must keep settlement and processEventCount identical.
        let duplicatePage = MacGatewayCloudDialogueEventsPage(
            items: page1.items + page2.items,
            nextCursor: 5,
            soulRevision: nil
        )
        store.ingestCloudDialogueEventsPage(duplicatePage, requestedAfter: 0)

        let afterDuplicate = try #require(store.cloudDialogueProgressByWorkItem["work:race"])
        #expect(afterDuplicate.outcome == .completed)
        #expect(afterDuplicate.processEventCount == 2, "Duplicate event pages must not double-count process_event items")
        #expect(afterDuplicate.displaySingleLine == "已完成 · 合成结果：已在停止生效前完成汇总")
        #expect(store.cloudDialogueCursor == 5)

        // Step 4: Late page containing an unseen earlier historical event preserves historical order without re-applying seen events.
        let lateHistoricalEvent = MacGatewayCloudDialogueEvent(
            seq: 1, id: "evt-user-origin", kind: .userMessage, role: "user",
            text: "合成起源消息", topicId: "topic-race", workItemId: "work:race",
            outcome: nil, soulRevision: nil
        )
        store.ingestCloudDialogueEventsPage(
            MacGatewayCloudDialogueEventsPage(items: [lateHistoricalEvent] + page2.items, nextCursor: 5, soulRevision: nil),
            requestedAfter: 5
        )
        #expect(store.cloudDialogueVisibleEvents.first?.id == "evt-user-origin")
        #expect(store.cloudDialogueProgressByWorkItem["work:race"]?.processEventCount == 2)
        #expect(store.cloudDialogueCursor == 5)
    }

    @Test @MainActor func staleClient401AndOrdinaryErrorsNeverUnpairOrPolluteReplacementConnection() async throws {
        let suiteName = "MacGatewayCloudDialogueTests.P107.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        actor Gate {
            private var continuations: [CheckedContinuation<Void, Never>] = []
            private(set) var arrivedCount = 0

            func waitForRelease() async {
                arrivedCount += 1
                await withCheckedContinuation { cont in
                    continuations.append(cont)
                }
            }

            func releaseAll() {
                let pending = continuations
                continuations.removeAll()
                for cont in pending {
                    cont.resume()
                }
            }
        }

        let gate = Gate()
        let oldConnection = MacGatewayConnection(
            gatewayId: "gw-old", name: "Old Cloud", addrs: ["old.example"],
            port: 443, fingerprint: "fp-old", deviceId: "device-old"
        )
        let oldClient = MacGatewayClient(
            addrs: ["old.example"], port: 443, fingerprint: "fp-old", token: "old-token",
            transport: { request, _ in
                await gate.waitForRelease()
                let url = request.url!
                if url.path.contains("/v2/dialogue/messages") {
                    let resp = HTTPURLResponse(url: url, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: nil)!
                    return (Data(#"{"error":"unauthorized"}"#.utf8), resp)
                }
                throw URLError(.cannotConnectToHost)
            }
        )

        let newConnection = MacGatewayConnection(
            gatewayId: "gw-new", name: "New Cloud", addrs: ["new.example"],
            port: 443, fingerprint: "fp-new", deviceId: "device-new", role: .cloud
        )
        let newClient = MacGatewayClient(
            addrs: ["new.example"], port: 443, fingerprint: "fp-new", token: "new-token",
            transport: { request, _ in
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(#"{"items":[],"nextCursor":0}"#.utf8), resp)
            }
        )

        let store = MacGatewayStore(defaults: defaults)
        store.configureForTesting(connection: oldConnection, client: oldClient)

        // Launch in-flight requests on oldClient that will later fail with 401 and unreachable.
        let staleSendTask = Task { @MainActor in
            await store.sendCloudDialogueMessage(
                text: "旧连接在途消息",
                requestId: "00000000-0000-4000-8000-000000000701"
            )
        }
        let stalePollTask = Task { @MainActor in
            await store.pollCloudDialogueEvents()
        }
        for _ in 0..<50 {
            if await gate.arrivedCount >= 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(await gate.arrivedCount >= 2)

        // Switch pairing to newConnection + newClient before old requests fail.
        store.configureForTesting(connection: newConnection, client: newClient)
        #expect(store.connection == newConnection)
        store.isReachable = true
        store.cloudDialogueTransportState = .healthy
        store.notice = nil

        // Now let oldClient's 401 and unreachable errors land.
        await gate.releaseAll()
        _ = await staleSendTask.value
        _ = await stalePollTask.value

        #expect(store.connection == newConnection, "Late 401 from old client must not unpair the new connection")
        #expect(store.client === newClient)
        #expect(store.isReachable == true, "Late unreachable from old client must not mark new connection offline")
        #expect(store.cloudDialogueTransportState == .healthy, "Late error from old client must not pollute new transport state")
        #expect(store.notice == nil, "Late 401 from old client must not post a revoked notice on the new connection")
        #expect(store.cloudDialogueSubmissions.allSatisfy { $0.gatewayId == newConnection.gatewayId })
    }

    @Test @MainActor func editingDraftOrChangingTargetDuringCloudSendPreservesNewDraftAndTargetAndIgnoresStaleFailure() throws {
        var composerState = ChatComposerLocalState()
        var currentInputText = "初始消息 A"
        var selectedWorkItemId: String? = "work:1"

        // 1. Start send #1 for ("初始消息 A", "work:1")
        let send1 = composerState.beginCloudDialogueSubmit(
            text: currentInputText,
            targetWorkItemId: selectedWorkItemId
        )
        #expect(composerState.isSubmittingCloudDialogue)

        // While send #1 is awaiting response, user edits draft and switches target to "work:2".
        currentInputText = "等待期间新编辑的草稿 B"
        selectedWorkItemId = "work:2"

        let receipt1 = MacGatewayCloudDialogueReceipt(
            eventId: "evt-1", requestId: send1.requestId, topicId: "topic-1",
            workItemIds: ["work:1"], state: .received, replayed: false, soulRevision: nil
        )
        composerState.finishCloudDialogueSubmit(
            generation: send1.generation,
            submittedText: "初始消息 A",
            submittedTargetWorkItemId: "work:1",
            submittedFingerprint: send1.fingerprint,
            currentInputText: &currentInputText,
            selectedWorkItemId: &selectedWorkItemId,
            result: .success(receipt1)
        )

        #expect(currentInputText == "等待期间新编辑的草稿 B", "Old send success receipt must not clear a newly edited draft")
        #expect(selectedWorkItemId == "work:2", "Old send success receipt must not clear a newly selected target WorkItem")
        #expect(!composerState.isSubmittingCloudDialogue)

        // 2. Start send #2 for ("等待期间新编辑的草稿 B", "work:2"), then user edits draft and starts send #3 before send #2 fails.
        let send2 = composerState.beginCloudDialogueSubmit(
            text: currentInputText,
            targetWorkItemId: selectedWorkItemId
        )
        currentInputText = "再次修改后的草稿 C"
        selectedWorkItemId = nil
        let send3 = composerState.beginCloudDialogueSubmit(
            text: currentInputText,
            targetWorkItemId: selectedWorkItemId
        )
        #expect(send3.requestId != send2.requestId)

        // Stale send #2 fails late: must not clear isSubmittingCloudDialogue for send #3 or pollute cloudDialogueErrorMessage.
        composerState.finishCloudDialogueSubmit(
            generation: send2.generation,
            submittedText: "等待期间新编辑的草稿 B",
            submittedTargetWorkItemId: "work:2",
            submittedFingerprint: send2.fingerprint,
            currentInputText: &currentInputText,
            selectedWorkItemId: &selectedWorkItemId,
            result: .failure(MacGatewayError.server("旧请求超时"))
        )
        #expect(composerState.isSubmittingCloudDialogue, "Stale failure must not clear in-flight state of a newer submission")
        #expect(composerState.cloudDialogueErrorMessage == nil, "Stale failure must not attach an error banner to a newer draft/submission")
        #expect(currentInputText == "再次修改后的草稿 C")
    }

    @Test @MainActor func cloudMainDialogueMountsWaveDotsAndSingleLineStatusShimmerAtConversationTail() async throws {
        let suiteName = "MacGatewayCloudDialogueTests.StatusMotion.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MacGatewayStore(defaults: defaults)
        let connection = MacGatewayConnection(
            gatewayId: "gw-motion",
            name: "Amber Cloud",
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp-motion",
            deviceId: "device-motion"
        )
        let client = MacGatewayClient(
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp-motion",
            token: "token-motion",
            transport: { request, _ in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(#"{"items":[],"nextCursor":10}"#.utf8), response)
            }
        )
        store.configureForTesting(connection: connection, client: client)
        store.isCloudMainDialogueSelected = true
        store.cloudDialogueTransportState = .healthy
        store.isReachable = true

        // Seed synthetic multi-turn history so the scroll view is taller than one viewport,
        // plus a completed historical WorkItem and a new turn with a persona waiting acknowledgement.
        var initialEvents: [MacGatewayCloudDialogueEvent] = []
        for turn in 1...4 {
            initialEvents.append(
                MacGatewayCloudDialogueEvent(
                    seq: Int64(turn * 2 - 1),
                    id: "evt-hist-u-\(turn)",
                    kind: .userMessage,
                    role: "user",
                    text: "合成历史提问 \(turn)：请梳理模块架构与关键路径。",
                    topicId: "topic-hist-\(turn)",
                    workItemId: "work:hist-\(turn)",
                    outcome: nil
                )
            )
            initialEvents.append(
                MacGatewayCloudDialogueEvent(
                    seq: Int64(turn * 2),
                    id: "evt-hist-a-\(turn)",
                    kind: .taskResult,
                    role: "assistant",
                    text: "合成历史回答 \(turn)：已完成第一阶段与第二阶段的链路核对，各项指标平稳运行，无异常阻断。",
                    topicId: "topic-hist-\(turn)",
                    workItemId: "work:hist-\(turn)",
                    outcome: .completed
                )
            )
        }
        let activeUserEvent = MacGatewayCloudDialogueEvent(
            seq: 9,
            id: "evt-live-user",
            kind: .userMessage,
            role: "user",
            text: "合成当前提问：请继续检查实时同步状态。",
            topicId: "topic-live",
            workItemId: nil,
            outcome: nil
        )
        let personaAckEvent = MacGatewayCloudDialogueEvent(
            seq: 10,
            id: "evt-live-persona-ack",
            kind: .assistantReply,
            role: "assistant",
            text: "正在处理，请稍候。",
            topicId: "topic-live",
            workItemId: nil,
            outcome: nil
        )
        initialEvents.append(contentsOf: [activeUserEvent, personaAckEvent])
        store.cloudDialogueSubmissions = [
            MacGatewayCloudDialoguePersistedSubmission(
                gatewayId: connection.gatewayId,
                deviceId: connection.deviceId,
                kind: .mainMessage,
                requestId: "00000000-0000-4000-8000-000000000901",
                workItemId: "work:live",
                text: activeUserEvent.text,
                receipt: MacGatewayCloudDialogueReceipt(
                    eventId: activeUserEvent.id,
                    requestId: "00000000-0000-4000-8000-000000000901",
                    topicId: "topic-live",
                    workItemIds: ["work:live"],
                    state: .received,
                    replayed: false,
                    soulRevision: nil
                ),
                lastError: nil,
                updatedAt: Date()
            )
        ]
        store.ingestCloudDialogueEventsPage(
            MacGatewayCloudDialogueEventsPage(items: initialEvents, nextCursor: 10, soulRevision: nil),
            requestedAfter: 0
        )

        // Upfront persona waiting feedback ("正在处理，请稍候。") must remain a visible bubble AND keep awaiting state active.
        #expect(personaAckEvent.isUpfrontAcknowledgement)
        #expect(store.isAwaitingCloudMainReply, "Upfront persona acknowledgement must not prematurely end awaiting state before WorkItem progress or final reply arrives")
        #expect(store.cloudDialogueVisibleEvents.contains(where: { $0.id == "evt-live-persona-ack" }))

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let host = UIHostingController(
            rootView: AmberInlineCloudMainDialogueView(
                store: store,
                topInset: 64,
                isInputFocused: false,
                onOpenPairingSettings: {}
            )
        )
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
            store.stopCloudDialoguePolling()
        }

        try await Task.sleep(for: .milliseconds(260))
        host.view.layoutIfNeeded()

        func findSubviews<T: UIView>(of type: T.Type, in root: UIView) -> [T] {
            var matches: [T] = []
            if let typed = root as? T {
                matches.append(typed)
            }
            for child in root.subviews {
                matches.append(contentsOf: findSubviews(of: type, in: child))
            }
            return matches
        }

        // Phase 1: While awaiting cloud reply (after persona ack, before first process_event),
        // the three-dot wave (ChatTaskWaveLayerView) and single-line shimmer (ChatTaskShimmerLayerView) must be mounted at the tail.
        let waveViewsPhase1 = findSubviews(of: ChatTaskWaveLayerView.self, in: host.view)
        let shimmerViewsPhase1 = findSubviews(of: ChatTaskShimmerLayerView.self, in: host.view)
        #expect(!waveViewsPhase1.isEmpty, "Cloud Amber awaiting state must render ChatTaskProgressDot three-dot wave (ChatTaskWaveLayerView)")
        #expect(!shimmerViewsPhase1.isEmpty, "Cloud Amber awaiting state must render ChatTaskProgressTextShimmer single-line shimmer (ChatTaskShimmerLayerView)")

        // Phase 2: Ingest live process_event updates and verify the status row stays at the bottom tail of the viewport.
        store.ingestCloudDialogueEventsPage(
            MacGatewayCloudDialogueEventsPage(
                items: [
                    MacGatewayCloudDialogueEvent(
                        seq: 11,
                        id: "evt-live-p1",
                        kind: .processEvent,
                        role: "assistant",
                        text: "正在检索合成资料…",
                        topicId: "topic-live",
                        workItemId: "work:live",
                        outcome: nil
                    )
                ],
                nextCursor: 11,
                soulRevision: nil
            ),
            requestedAfter: 10
        )
        try await Task.sleep(for: .milliseconds(380))
        host.view.layoutIfNeeded()

        let waveViewsPhase2 = findSubviews(of: ChatTaskWaveLayerView.self, in: host.view)
        let shimmerViewsPhase2 = findSubviews(of: ChatTaskShimmerLayerView.self, in: host.view)
        #expect(waveViewsPhase2.count == 1, "Only the active live cloud status row should mount a wave indicator")
        #expect(!shimmerViewsPhase2.isEmpty, "Active live cloud status row must keep a shimmer indicator mounted")
        #expect(store.liveCloudDialogueProgressItems.first?.displaySingleLine == "正在检索合成资料…")
        if let waveView = waveViewsPhase2.first {
            let waveFrame = waveView.convert(waveView.bounds, to: window)
            #expect(waveFrame.midY > window.bounds.height * 0.45, "Live cloud status row must be rendered at the bottom tail of the conversation, not scrolled off at the top")
        }
    }

    @Test @MainActor func cloudBottomSuggestionStripAppearingAsynchronouslyNeverOverlapsLastMessageBubble() async throws {
        let suiteName = "MacGatewayCloudDialogueTests.SuggestionInset.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MacGatewayStore(defaults: defaults)
        let connection = MacGatewayConnection(
            gatewayId: "gw-suggest",
            name: "Amber Cloud",
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp-suggest",
            deviceId: "device-suggest"
        )
        let client = MacGatewayClient(
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp-suggest",
            token: "token-suggest",
            transport: { request, _ in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(#"{"items":[],"nextCursor":12}"#.utf8), response)
            }
        )
        store.configureForTesting(connection: connection, client: client)
        store.isCloudMainDialogueSelected = true
        store.cloudDialogueTransportState = .healthy
        store.isReachable = true

        var events: [MacGatewayCloudDialogueEvent] = []
        for idx in 1...5 {
            events.append(
                MacGatewayCloudDialogueEvent(
                    seq: Int64(idx * 2 - 1),
                    id: "evt-s-u-\(idx)",
                    kind: .userMessage,
                    role: "user",
                    text: "合成对话提问 \(idx)",
                    topicId: "topic-s-\(idx)",
                    workItemId: nil,
                    outcome: nil
                )
            )
            events.append(
                MacGatewayCloudDialogueEvent(
                    seq: Int64(idx * 2),
                    id: "evt-s-a-\(idx)",
                    kind: .assistantReply,
                    role: "assistant",
                    text: "合成云端回复段落 \(idx)：用于验证多轮对话滚动到底部后，异步生成的底部建议胶囊条不会压住最后一条回复气泡的正文或底边。包含充足文本高度以撑满视口。",
                    topicId: "topic-s-\(idx)",
                    workItemId: nil,
                    outcome: .completed
                )
            )
        }
        store.ingestCloudDialogueEventsPage(
            MacGatewayCloudDialogueEventsPage(items: events, nextCursor: 10, soulRevision: nil),
            requestedAfter: 0
        )

        @MainActor
        final class SuggestionInsetHarnessModel: ObservableObject {
            @Published var suggestions: [String] = []
        }

        struct SuggestionInsetHarness: View {
            let store: MacGatewayStore
            @ObservedObject var model: SuggestionInsetHarnessModel

            var body: some View {
                ZStack {
                    AmberInlineCloudMainDialogueView(
                        store: store,
                        topInset: 64,
                        isInputFocused: false,
                        onOpenPairingSettings: {}
                    )
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        if !model.suggestions.isEmpty {
                            ChatSuggestionStrip(suggestions: model.suggestions) { _ in }
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(AmberTheme.surfaceElevated)
                            .frame(height: 92)
                    }
                    .padding(.horizontal, ChatLayout.contentHorizontalInset)
                    .padding(.top, 8)
                    .padding(.bottom, 16)
                    .animation(.easeOut(duration: 0.2), value: model.suggestions.isEmpty)
                }
            }
        }

        let model = SuggestionInsetHarnessModel()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let host = UIHostingController(rootView: SuggestionInsetHarness(store: store, model: model))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
            store.stopCloudDialoguePolling()
        }

        try await Task.sleep(for: .milliseconds(300))
        host.view.layoutIfNeeded()

        func findScrollViews(in root: UIView) -> [UIScrollView] {
            var result: [UIScrollView] = []
            if let sv = root as? UIScrollView {
                result.append(sv)
            }
            for sub in root.subviews {
                result.append(contentsOf: findScrollViews(in: sub))
            }
            return result
        }

        let verticalScrollView = try #require(
            findScrollViews(in: host.view).first { $0.contentSize.height > $0.bounds.height }
        )
        let bottomOffsetBefore = max(
            -verticalScrollView.adjustedContentInset.top,
            verticalScrollView.contentSize.height - verticalScrollView.bounds.height + verticalScrollView.adjustedContentInset.bottom
        )
        verticalScrollView.setContentOffset(CGPoint(x: 0, y: bottomOffsetBefore), animated: false)
        host.view.layoutIfNeeded()

        // Simulate async suggestion generation completing after the assistant reply is already on screen at the bottom.
        model.suggestions = [
            "合成建议一：继续展开说明细节，看看下一步怎么安排更稳妥",
            "合成建议二：整理成简明清单"
        ]
        try await Task.sleep(for: .milliseconds(380))
        host.view.layoutIfNeeded()

        let horizontalSuggestionScroll = try #require(
            findScrollViews(in: host.view).first { $0 !== verticalScrollView && $0.bounds.height < 80 }
        )
        let suggestionFrameInWindow = horizontalSuggestionScroll.convert(horizontalSuggestionScroll.bounds, to: window)

        // Check how far verticalScrollView is from the new bottom target after suggestions appeared:
        let bottomOffsetAfter = max(
            -verticalScrollView.adjustedContentInset.top,
            verticalScrollView.contentSize.height - verticalScrollView.bounds.height + verticalScrollView.adjustedContentInset.bottom
        )
        let uncompensatedInsetGrowth = bottomOffsetAfter - verticalScrollView.contentOffset.y
        // Also compute the last bubble's bottom Y in window coordinates:
        // In AmberInlineCloudMainDialogueView, the bottom anchor spacer is 12pt + 14pt spacing = 26pt below the last bubble.
        let contentBottomInWindow = verticalScrollView.convert(
            CGPoint(x: 0, y: verticalScrollView.contentSize.height - 26),
            to: window
        ).y

        #expect(
            uncompensatedInsetGrowth <= 1.0,
            "When ChatSuggestionStrip appears asynchronously, cloud ScrollView must re-anchor to bottom (uncompensated growth was \(uncompensatedInsetGrowth)pt)"
        )
        #expect(
            contentBottomInWindow <= suggestionFrameInWindow.minY - 4.0,
            "Last cloud message bubble bottom (\(contentBottomInWindow)) must stay above ChatSuggestionStrip top (\(suggestionFrameInWindow.minY))"
        )
    }

    @Test @MainActor func cloudStatusRowAndOptimisticUserBubblePreserveVerticalStabilityAndSingleSendEntrance() async throws {
        ChatUserSendEntranceGate.resetForTesting()
        defer { ChatUserSendEntranceGate.resetForTesting() }

        // 1. Cloud single-line status row stays locked at 30pt with and without action pills across Dynamic Type sizes.
        for dynamicSize in [DynamicTypeSize.large, .accessibility5] {
            let thinkingHost = UIHostingController(
                rootView: AmberCloudTaskProgressRowView(
                    headline: "正在思考",
                    isLive: true,
                    showsActions: false,
                    animationTimeOverride: 0.2
                )
                .environment(\.dynamicTypeSize, dynamicSize)
                .frame(width: 361, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
            )
            let actionHost = UIHostingController(
                rootView: AmberCloudTaskProgressRowView(
                    headline: "正在搜索网页 (12s)",
                    isLive: true,
                    showsActions: true,
                    onSupplement: {},
                    onStop: {},
                    animationTimeOverride: 0.8
                )
                .environment(\.dynamicTypeSize, dynamicSize)
                .frame(width: 361, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
            )
            let settledHost = UIHostingController(
                rootView: AmberCloudTaskProgressRowView(
                    headline: "已完成",
                    isLive: false,
                    outcome: .completed,
                    showsActions: false
                )
                .environment(\.dynamicTypeSize, dynamicSize)
                .frame(width: 361, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
            )

            let h1 = thinkingHost.sizeThatFits(in: CGSize(width: 361, height: 200)).height
            let h2 = actionHost.sizeThatFits(in: CGSize(width: 361, height: 200)).height
            let h3 = settledHost.sizeThatFits(in: CGSize(width: 361, height: 200)).height
            #expect(abs(h1 - 30) <= 0.1)
            #expect(abs(h2 - 30) <= 0.1)
            #expect(abs(h3 - 30) <= 0.1)
        }

        // 2. Optimistic main submission -> received -> merged user_message + live progress keeps identical content height
        //    and plays entrance motion once via shared requestId key.
        let suite = "CloudMotionStability-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MacGatewayStore(defaults: defaults)
        let connection = MacGatewayConnection(
            gatewayId: "gw-motion",
            name: "Amber Cloud",
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp-motion",
            deviceId: "device-motion"
        )
        let client = MacGatewayClient(
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp-motion",
            token: "token-motion",
            transport: { request, _ in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                if request.url?.path.contains("configuration") == true {
                    return (
                        Data(#"{"model":{"provider":"openai","modelId":"gpt-test","keyConfigured":true},"soulRevision":1}"#.utf8),
                        response
                    )
                }
                return (Data(#"{"items":[],"nextCursor":3}"#.utf8), response)
            }
        )
        store.configureForTesting(connection: connection, client: client)
        store.isCloudMainDialogueSelected = true
        store.cloudDialogueTransportState = .healthy
        store.isReachable = true

        let host = UIHostingController(
            rootView: AmberInlineCloudMainDialogueView(
                store: store,
                topInset: 0,
                onOpenPairingSettings: {}
            )
            .environment(\.scenePhase, .active)
        )
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            store.stopCloudDialoguePolling()
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }

        func findMainScrollView(in view: UIView) -> UIScrollView? {
            if let sv = view as? UIScrollView { return sv }
            for sub in view.subviews {
                if let found = findMainScrollView(in: sub) { return found }
            }
            return nil
        }

        // Historical replay before any foreground send does NOT arm or claim user entrance.
        let historyUser = MacGatewayCloudDialogueEvent(
            seq: 1,
            id: "evt-history-user",
            kind: .userMessage,
            role: "user",
            text: "历史消息不应重播上屏动效",
            topicId: "topic-1",
            workItemId: nil,
            outcome: nil,
            soulRevision: 1
        )
        store.ingestCloudDialogueEventsPage(.init(items: [historyUser], nextCursor: 1, soulRevision: 1), requestedAfter: 0)
        try await Task.sleep(for: .milliseconds(120))
        host.view.layoutIfNeeded()
        #expect(store.cloudUserSendEntranceKey(for: historyUser) == nil)

        // Foreground send arms "cloud-user:req-send-1" and inserts optimistic main submission + busy state ("正在思考").
        let requestId = "req-send-1"
        ChatUserSendEntranceGate.arm("cloud-user:\(requestId)")
        store.busyCloudDialogueRequestIds.insert(requestId)
        store.cloudDialogueSubmissions = [
            MacGatewayCloudDialoguePersistedSubmission(
                gatewayId: "gw-motion",
                deviceId: "device-motion",
                kind: .mainMessage,
                requestId: requestId,
                workItemId: nil,
                text: "测试云端发送与合并高度零跳变",
                receipt: nil,
                lastError: nil,
                updatedAt: Date(),
                isConfirmedNotExecuted: false
            )
        ]
        try await Task.sleep(for: .milliseconds(400))
        host.view.layoutIfNeeded()
        let scrollView = try #require(findMainScrollView(in: host.view))
        let optimisticContentHeight = scrollView.contentSize.height
        #expect(ChatUserSendEntranceGate.hasStarted("cloud-user:\(requestId)"))

        // Receipt arrives (.received) + merged user_message event + delegated workItem status with actions.
        let receipt = MacGatewayCloudDialogueReceipt(
            eventId: "evt-user-live-2",
            requestId: requestId,
            topicId: "topic-2",
            workItemIds: ["work-live-2"],
            state: .received,
            replayed: false,
            soulRevision: 1
        )
        store.busyCloudDialogueRequestIds.remove(requestId)
        store.cloudDialogueReceipts[requestId] = receipt
        store.cloudDialogueSubmissions[0].receipt = receipt

        let mergedUser = MacGatewayCloudDialogueEvent(
            seq: 2,
            id: "evt-user-live-2",
            kind: .userMessage,
            role: "user",
            text: "测试云端发送与合并高度零跳变",
            topicId: "topic-2",
            workItemId: "work-live-2",
            outcome: nil,
            soulRevision: 1
        )
        let processEvt = MacGatewayCloudDialogueEvent(
            seq: 3,
            id: "evt-proc-3",
            kind: .processEvent,
            role: "system",
            text: "正在检索相关文档",
            topicId: "topic-2",
            workItemId: "work-live-2",
            outcome: nil,
            soulRevision: 1
        )
        store.ingestCloudDialogueEventsPage(
            .init(items: [mergedUser, processEvt], nextCursor: 3, soulRevision: 1),
            requestedAfter: 1
        )
        #expect(store.cloudUserSendEntranceKey(for: mergedUser) == "cloud-user:\(requestId)")

        try await Task.sleep(for: .milliseconds(400))
        host.view.layoutIfNeeded()
        let mergedContentHeight = scrollView.contentSize.height
        #expect(
            abs(mergedContentHeight - optimisticContentHeight) <= 1.0,
            "Cloud optimistic -> merged user_message + live progress height drifted (\(optimisticContentHeight) -> \(mergedContentHeight))"
        )
        #expect(ChatUserSendEntranceGate.claimOrResume("cloud-user:\(requestId)") == nil, "Settled cloud send entrance must not replay")
    }

    @Test @MainActor func f2UnknownEventKindAndOutcomeDecodeSafelyAndAdvanceCursor() throws {
        let json = """
        {
          "items": [
            {
              "seq": 10,
              "id": "evt-known-user",
              "kind": "user_message",
              "role": "user",
              "text": "开始检查",
              "topicId": "topic-f2"
            },
            {
              "seq": 11,
              "id": "evt-future-kind",
              "kind": "future_approval_card",
              "role": "system",
              "text": "未来服务端事件",
              "topicId": "topic-f2",
              "workItemId": "work-f2",
              "outcome": "waiting_human"
            },
            {
              "seq": 12,
              "id": "evt-known-process-unknown-outcome",
              "kind": "process_event",
              "role": "system",
              "text": "正在等待人工确认",
              "topicId": "topic-f2",
              "workItemId": "work-f2",
              "outcome": "waiting_human"
            }
          ],
          "nextCursor": 12,
          "soulRevision": 3
        }
        """
        let page = try JSONDecoder().decode(MacGatewayCloudDialogueEventsPage.self, from: Data(json.utf8))
        #expect(page.items.count == 3)
        #expect(page.items[1].kind == .unknown)
        #expect(page.items[1].outcome == .unknown)
        #expect(page.items[2].kind == .processEvent)
        #expect(page.items[2].outcome == .unknown)
        #expect(MacGatewayCloudDialogueOutcome.unknown.isTerminal == false)

        let suite = "CloudDialogueF2.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacGatewayStore(defaults: defaults)
        store.ingestCloudDialogueEventsPage(page, requestedAfter: 0)

        #expect(store.cloudDialogueCursor == 12)
        #expect(store.cloudDialogueEvents.map(\.id) == ["evt-known-user", "evt-known-process-unknown-outcome"])
        #expect(store.cloudDialogueVisibleEvents.map(\.id) == ["evt-known-user"])
        #expect(store.cloudDialogueProgressByWorkItem["work-f2"]?.isLive == true)
    }
}

extension MacGatewayCloudDialogueTests {
    @MainActor
    private struct FileFixture {
        let id = UUID().uuidString
        let defaults: UserDefaults
        let directory: URL
        let connection = MacGatewayConnection(gatewayId: "file-gateway", name: "Cloud", addrs: ["fixture.example"],
                                              port: 443, fingerprint: "fixture", deviceId: "file-device", role: .cloud)

        init() {
            defaults = UserDefaults(suiteName: id)!
            directory = URL.temporaryDirectory.appending(path: id)
        }

        func store(client: MacGatewayClient) -> MacGatewayStore {
            let store = MacGatewayStore(defaults: defaults, dialogueDirectory: directory,
                                        loadToken: { _ in nil }, deleteToken: { _ in })
            store.configureForTesting(connection: connection, client: client)
            return store
        }

        func clean() {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: directory)
        }

        var legacy: MacGatewayCloudDialoguePersistedEnvelope {
            let event = MacGatewayCloudDialogueEvent(seq: 1, id: "e1", kind: .userMessage, role: "user",
                                                      text: "旧消息", topicId: "topic", workItemId: nil, outcome: nil, soulRevision: nil)
            return .init(gatewayId: connection.gatewayId, deviceId: connection.deviceId,
                         isCloudMainDialogueSelected: false, cursor: 1, events: [event], receipts: [:],
                         followups: [], progressByWorkItem: [:], submissions: [], conversationId: "original")
        }

        var offline: MacGatewayClient {
            MacGatewayClient(addrs: connection.addrs, port: 443, fingerprint: "fixture", token: "fixture",
                             transport: { _, _ in throw URLError(.notConnectedToInternet) })
        }
    }

    @Test @MainActor func fileMigrationPreservesLegacyAndDebouncesLatestEventCursorTogether() async throws {
        let fx = FileFixture()
        defer { fx.clean() }
        let original = try JSONEncoder().encode(fx.legacy)
        fx.defaults.set(original, forKey: MacGatewayEndpointRole.cloud.dialogueStorageKey)
        let store = fx.store(client: fx.offline)
        let files = try #require(store.dialogueFiles)
        #expect(try Data(contentsOf: files.snapshot.url) == original)
        #expect(fx.defaults.data(forKey: store.dialogueStorageKey) == nil)
        #expect(store.cloudDialogueEvents == fx.legacy.events)
        for seq in 2...5 {
            var event = fx.legacy.events[0]
            event.id = "e\(seq)"
            event.seq = Int64(seq)
            store.ingestCloudDialogueEventsPage(.init(items: [event], nextCursor: Int64(seq), soulRevision: nil),
                                                requestedAfter: Int64(seq - 1))
            store.persistCloudDialogueState()
        }
        #expect(try Data(contentsOf: files.snapshot.url) == original)
        await files.snapshot.pending?.value
        let restored = fx.store(client: fx.offline)
        #expect(restored.cloudDialogueCursor == 5)
        #expect(restored.cloudDialogueEvents == store.cloudDialogueEvents)
        store.persistCloudDialogueState()
        let pending = try #require(files.snapshot.pending)
        await store.unpair()
        await pending.value
        #expect(!FileManager.default.fileExists(atPath: files.snapshot.url.path))
        #expect(!FileManager.default.fileExists(atPath: files.journalURL.path))
    }

    @Test @MainActor func dialogueMigrationFailureRetainsReadableLegacyUntilRetry() throws {
        let fx = FileFixture()
        defer { fx.clean() }
        let legacy = try JSONEncoder().encode(fx.legacy)
        let key = MacGatewayEndpointRole.cloud.dialogueStorageKey
        fx.defaults.set(legacy, forKey: key)
        try Data().write(to: fx.directory)
        let blocked = fx.store(client: fx.offline)
        #expect(blocked.cloudDialogueEvents == fx.legacy.events)
        #expect(fx.defaults.data(forKey: key) == legacy)
        try FileManager.default.removeItem(at: fx.directory)
        let recovered = fx.store(client: fx.offline)
        let file = try #require(recovered.dialogueFiles?.snapshot.url)
        #expect(try Data(contentsOf: file) == legacy)
        #expect(fx.defaults.object(forKey: key) == nil)
    }

    @Test @MainActor func fileJournalSurvivesRelaunchBeforePOSTAndCheckpointSupersedesIt() async throws {
        let fx = FileFixture()
        defer { fx.clean() }
        let requestID = UUID().uuidString.lowercased()
        let receipt = MacGatewayCloudDialogueReceipt(eventId: "ev", requestId: requestID, topicId: "topic",
                                                      workItemIds: [], state: .received, replayed: false, soulRevision: nil)
        let journalURL = fx.directory.appending(path: "cloud/submissions.json")
        let reply = try JSONEncoder().encode(receipt)
        let client = MacGatewayClient(addrs: fx.connection.addrs, port: 443, fingerprint: "fixture", token: "fixture",
                                      transport: { request, _ in
            let url = try #require(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            guard request.httpMethod == "POST" else {
                return (Data(#"{"items":[],"nextCursor":0}"#.utf8), response)
            }
            let journal = try JSONDecoder().decode(MacGatewayCloudDialoguePersistedEnvelope.self, from: Data(contentsOf: journalURL))
            #expect(journal.submissions.map(\.requestId) == [requestID])
            #expect(journal.events.isEmpty)
            #expect(journal.cursor == 0)
            await MainActor.run {
                let recovered = fx.store(client: fx.offline)
                #expect(recovered.cloudDialogueSubmissions.first?.text == "durable follow-up")
                #expect(recovered.cloudDialogueFollowups.first?.workItemId == "work")
                #expect(recovered.cloudDialogueCursor == 1)
                #expect(recovered.cloudDialogueEvents == fx.legacy.events)
            }
            return (reply, response)
        })
        fx.defaults.set(try JSONEncoder().encode(fx.legacy), forKey: MacGatewayEndpointRole.cloud.dialogueStorageKey)
        let store = fx.store(client: client)
        let files = try #require(store.dialogueFiles)
        files.snapshot.delay = .seconds(60)
        let response = await store.sendCloudWorkItemInput(workItemId: "work", text: "durable follow-up", requestId: requestID)
        #expect(try response.get() == receipt)
        store.stopCloudDialoguePolling()
        let oldJournal = try Data(contentsOf: journalURL)
        files.snapshot.delay = .zero
        store.persistCloudDialogueState()
        await files.snapshot.pending?.value
        #expect(!FileManager.default.fileExists(atPath: journalURL.path))
        // Crash exactly after publishing the checkpoint and before removing its journal.
        try oldJournal.write(to: journalURL)
        let recovered = fx.store(client: fx.offline)
        #expect(recovered.cloudDialogueSubmissions.count == 1)
        #expect(recovered.cloudDialogueSubmissions.first?.receipt == receipt)
        #expect(recovered.cloudDialogueReceipts[requestID] == receipt)
    }

    @Test @MainActor func journalWriteFailureBlocksAllThreePOSTs() async throws {
        let fx = FileFixture()
        defer { fx.clean() }
        let client = MacGatewayClient(addrs: fx.connection.addrs, port: 443, fingerprint: "fixture", token: "fixture",
                                      transport: { _, _ in
            Issue.record("Unexpected transport call after a failed journal write")
            throw URLError(.notConnectedToInternet)
        })
        let store = fx.store(client: client)
        try Data().write(to: fx.directory)
        let results = [
            await store.sendCloudDialogueMessage(text: "message"),
            await store.sendCloudWorkItemInput(workItemId: "work", text: "follow-up"),
            await store.stopCloudWorkItem(workItemId: "work")
        ]
        for result in results {
            if case .success = result { Issue.record("POST succeeded without a durable intent") }
        }
        #expect(store.cloudDialogueSubmissions.isEmpty)
        #expect(store.cloudDialogueFollowups.isEmpty)
        #expect(store.cloudDialogueProgressByWorkItem.isEmpty)
        #expect(store.cloudDialogueLastError != nil)
    }

    @Test @MainActor func cloudComposerAutoTargetsSoleActiveWorkItemKeepsSelectionWhileLiveAndSupportsNewMessageSwitch() async throws {
        let suite = "CloudAutoTarget-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MacGatewayStore(defaults: defaults)
        var composer = ChatComposerLocalState()

        // 0 active work items -> new message mode
        #expect(store.activeCloudDialogueTargetWorkItemIds.isEmpty)
        #expect(ChatView.resolvedCloudDialogueTarget(composerState: composer, store: store) == nil)

        // Exactly 1 active work item -> defaults to follow-up target with display title
        store.cloudDialogueEvents.append(
            MacGatewayCloudDialogueEvent(
                seq: 1, id: "u-sole", kind: .userMessage, role: "user",
                text: "整理本周发布清单与风险项", topicId: "topic-sole", workItemId: "work:sole"
            )
        )
        store.cloudDialogueProgressByWorkItem["work:sole"] = .init(
            workItemId: "work:sole", topicId: "topic-sole",
            statusLine: "正在分析发布项", processEventCount: 1, lastEventSeq: 2, outcome: nil
        )
        // Provisional topic: keys, terminal items, and other-conversation unified delegations must not pollute active targets.
        store.cloudDialogueProgressByWorkItem["topic:provisional"] = .init(
            workItemId: "topic:provisional", topicId: "provisional",
            statusLine: "路由中", processEventCount: 1, lastEventSeq: 3, outcome: nil
        )
        store.cloudDialogueProgressByWorkItem["work:done"] = .init(
            workItemId: "work:done", topicId: "topic-done",
            statusLine: "已完成", processEventCount: 2, lastEventSeq: 4, outcome: .completed
        )
        store.cloudDialogueSubmissions.append(
            MacGatewayCloudDialoguePersistedSubmission(
                gatewayId: "gw", deviceId: "dev", kind: .mainMessage,
                requestId: UUID().uuidString.lowercased(), workItemId: "work:unified-other",
                text: "本机会话委派", receipt: nil, lastError: nil, updatedAt: Date(),
                conversationId: "local-conv-1", isUnifiedDelegation: true
            )
        )
        store.cloudDialogueProgressByWorkItem["work:unified-other"] = .init(
            workItemId: "work:unified-other", topicId: "topic-unified",
            statusLine: "执行中", processEventCount: 1, lastEventSeq: 5, outcome: nil,
            conversationId: "local-conv-1"
        )

        #expect(store.activeCloudDialogueTargetWorkItemIds == ["work:sole"])
        #expect(store.cloudDialogueWorkItemDisplayTitle(for: "work:sole") == "整理本周发布清单与风险项")
        let soleTarget = try #require(ChatView.resolvedCloudDialogueTarget(composerState: composer, store: store))
        #expect(soleTarget == .init(workItemId: "work:sole", isAutoSelected: true))

        // Sending a follow-up while the target remains live clears draft and keeps the selected target intact.
        var draft = "补上灰度回滚步骤"
        var selectedTarget: String? = soleTarget.workItemId
        let send1 = composer.beginCloudDialogueSubmit(text: draft, targetWorkItemId: selectedTarget)
        let receivedReceipt = MacGatewayCloudDialogueReceipt(
            eventId: "ev-f1", requestId: send1.requestId, topicId: "topic-sole",
            workItemIds: ["work:sole"], state: .received, replayed: false
        )
        composer.finishCloudDialogueSubmit(
            generation: send1.generation,
            submittedText: draft,
            submittedTargetWorkItemId: "work:sole",
            submittedFingerprint: send1.fingerprint,
            isSubmittedTargetStillActive: store.cloudDialogueWorkItemAcceptsInput("work:sole"),
            currentInputText: &draft,
            selectedWorkItemId: &selectedTarget,
            result: .success(receivedReceipt)
        )
        #expect(draft.isEmpty)
        #expect(selectedTarget == "work:sole", "Active follow-up target must stay selected after send succeeds")

        // One-tap "改为新消息" clears the selection and bypasses auto-targeting for this work item.
        store.selectedCloudDialogueWorkItemId = "work:sole"
        var storeSelected = store.selectedCloudDialogueWorkItemId
        composer.switchCloudDialogueToNewMessage(currentTargetWorkItemId: "work:sole", selectedWorkItemId: &storeSelected)
        store.selectedCloudDialogueWorkItemId = storeSelected
        #expect(store.selectedCloudDialogueWorkItemId == nil)
        #expect(ChatView.resolvedCloudDialogueTarget(composerState: composer, store: store) == nil)

        // When >= 2 active work items exist without explicit selection, never auto-target.
        composer.cloudDialogueBypassedAutoTargetWorkItemId = nil
        store.cloudDialogueProgressByWorkItem["work:second"] = .init(
            workItemId: "work:second", topicId: "topic-second",
            statusLine: "并行分析中", processEventCount: 1, lastEventSeq: 6, outcome: nil
        )
        #expect(store.activeCloudDialogueTargetWorkItemIds.count == 2)
        #expect(ChatView.resolvedCloudDialogueTarget(composerState: composer, store: store) == nil)

        // Explicit selection still wins when >= 2 active work items exist, and persists across live sends.
        store.selectedCloudDialogueWorkItemId = "work:second"
        let explicitTarget = try #require(ChatView.resolvedCloudDialogueTarget(composerState: composer, store: store))
        #expect(explicitTarget == .init(workItemId: "work:second", isAutoSelected: false))

        // When the earlier sole task ends and only a new sole task remains, auto-targeting engages again.
        store.selectedCloudDialogueWorkItemId = nil
        composer.cloudDialogueBypassedAutoTargetWorkItemId = "work:sole"
        store.cloudDialogueProgressByWorkItem["work:sole"]?.outcome = .completed
        #expect(store.activeCloudDialogueTargetWorkItemIds == ["work:second"])
        let reboundTarget = try #require(ChatView.resolvedCloudDialogueTarget(composerState: composer, store: store))
        #expect(reboundTarget == .init(workItemId: "work:second", isAutoSelected: true))

        // If a target finishes before the submit callback returns, selection clears cleanly.
        var closingDraft = "最后一句补充"
        var closingSelected: String? = "work:second"
        let send2 = composer.beginCloudDialogueSubmit(text: closingDraft, targetWorkItemId: closingSelected)
        store.cloudDialogueProgressByWorkItem["work:second"]?.outcome = .completed
        let receipt2 = MacGatewayCloudDialogueReceipt(
            eventId: "ev-f2", requestId: send2.requestId, topicId: "topic-second",
            workItemIds: ["work:second"], state: .consumed, replayed: false
        )
        composer.finishCloudDialogueSubmit(
            generation: send2.generation,
            submittedText: closingDraft,
            submittedTargetWorkItemId: "work:second",
            submittedFingerprint: send2.fingerprint,
            isSubmittedTargetStillActive: store.cloudDialogueWorkItemAcceptsInput("work:second"),
            currentInputText: &closingDraft,
            selectedWorkItemId: &closingSelected,
            result: .success(receipt2)
        )
        #expect(closingDraft.isEmpty)
        #expect(closingSelected == nil, "Target that became terminal during send must be cleared")
    }

    @Test @MainActor func cancelledFollowupReceiptPreservesDraftClearsTargetShowsNoticeAndIgnoresStaleCancelledResult() {
        var composer = ChatComposerLocalState()
        var draft = "把接口超时改成 30 秒"
        var target: String? = "work:ended-200"

        let attempt = composer.beginCloudDialogueSubmit(text: draft, targetWorkItemId: target)
        let cancelledReceipt = MacGatewayCloudDialogueReceipt(
            eventId: "ev-cancelled", requestId: attempt.requestId, topicId: "topic-ended",
            workItemIds: ["work:ended-200"], state: .cancelled, replayed: false
        )
        composer.finishCloudDialogueSubmit(
            generation: attempt.generation,
            submittedText: draft,
            submittedTargetWorkItemId: target,
            submittedFingerprint: attempt.fingerprint,
            isSubmittedTargetStillActive: true,
            currentInputText: &draft,
            selectedWorkItemId: &target,
            result: .success(cancelledReceipt)
        )

        #expect(draft == "把接口超时改成 30 秒", "HTTP 200 cancelled receipt must preserve the user's draft")
        #expect(target == nil, "Cancelled follow-up receipt must clear the stale target")
        #expect(!composer.isSubmittingCloudDialogue)
        #expect(composer.cloudDialogueErrorMessage?.contains("未被接收") == true)
        #expect(composer.cloudDialogueTaskNotice?.contains("草稿已保留") == true)
        #expect(
            composer.resolvedCloudDialogueTarget(
                explicitSelectedWorkItemId: target,
                activeWorkItemIds: ["work:ended-200"]
            ) == nil,
            "Rejected work item must not be immediately re-selected before polling settles it"
        )

        // Resending as a new message generates a fresh requestId.
        let retryAsNew = composer.beginCloudDialogueSubmit(text: draft, targetWorkItemId: nil)
        #expect(retryAsNew.requestId != attempt.requestId)

        // Stale cancelled receipt for an old target must not disturb a newly edited draft or newly chosen target.
        var freshComposer = ChatComposerLocalState()
        var liveDraft = "旧补充"
        var liveTarget: String? = "work:1"
        let staleSend = freshComposer.beginCloudDialogueSubmit(text: liveDraft, targetWorkItemId: liveTarget)
        liveDraft = "用户改写的新草稿"
        liveTarget = "work:2"
        let staleCancelled = MacGatewayCloudDialogueReceipt(
            eventId: "ev-stale-cancel", requestId: staleSend.requestId, topicId: "topic-1",
            workItemIds: ["work:1"], state: .cancelled, replayed: false
        )
        freshComposer.finishCloudDialogueSubmit(
            generation: staleSend.generation,
            submittedText: "旧补充",
            submittedTargetWorkItemId: "work:1",
            submittedFingerprint: staleSend.fingerprint,
            currentInputText: &liveDraft,
            selectedWorkItemId: &liveTarget,
            result: .success(staleCancelled)
        )
        #expect(liveDraft == "用户改写的新草稿")
        #expect(liveTarget == "work:2")
        #expect(freshComposer.cloudDialogueErrorMessage == nil)
        #expect(freshComposer.cloudDialogueTaskNotice == nil)
    }

    @Test @MainActor func cloudComposerStopButtonMatrixAndIdempotentStopTrigger() async throws {
        // Pure stop-mode visibility matrix
        #expect(ChatView.cloudComposerSendButtonIsStopMode(
            hasTrimmedInput: false, activeTargetWorkItemId: "work:1", isSubmittingCloudDialogue: false
        ))
        #expect(!ChatView.cloudComposerSendButtonIsStopMode(
            hasTrimmedInput: true, activeTargetWorkItemId: "work:1", isSubmittingCloudDialogue: false
        ))
        #expect(!ChatView.cloudComposerSendButtonIsStopMode(
            hasTrimmedInput: false, activeTargetWorkItemId: nil, isSubmittingCloudDialogue: false
        ))
        #expect(!ChatView.cloudComposerSendButtonIsStopMode(
            hasTrimmedInput: false, activeTargetWorkItemId: "   ", isSubmittingCloudDialogue: false
        ))
        #expect(!ChatView.cloudComposerSendButtonIsStopMode(
            hasTrimmedInput: false, activeTargetWorkItemId: "work:1", isSubmittingCloudDialogue: true
        ))

        let suite = "CloudComposerStop-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let connection = MacGatewayConnection(
            gatewayId: "gw-stop", name: "Amber Cloud", addrs: ["cloud.example"],
            port: 443, fingerprint: "fp-stop", deviceId: "dev-stop"
        )
        actor StopPathRecorder {
            private(set) var paths: [String] = []
            func append(_ path: String) { paths.append(path) }
        }
        let stopRecorder = StopPathRecorder()
        let client = MacGatewayClient(
            addrs: ["cloud.example"], port: 443, fingerprint: "fp-stop", token: "tok-stop",
            transport: { request, _ in
                let url = try #require(request.url)
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                if request.httpMethod == "POST", url.path.hasSuffix("/stop") {
                    await stopRecorder.append(url.path)
                    #expect(request.value(forHTTPHeaderField: "X-Amber-Dialogue-Version") == "1")
                    let body = try JSONDecoder().decode(MacGatewayCloudDialogueStopRequest.self, from: request.httpBody ?? Data())
                    let receipt = MacGatewayCloudDialogueReceipt(
                        eventId: "ev-stop", requestId: body.requestId, topicId: "topic-stop",
                        workItemIds: ["work:stop-1"], state: .received, replayed: false
                    )
                    return (try JSONEncoder().encode(receipt), response)
                }
                return (Data(#"{"items":[],"nextCursor":0}"#.utf8), response)
            }
        )
        let store = MacGatewayStore(defaults: defaults)
        store.configureForTesting(connection: connection, client: client)
        store.isCloudMainDialogueSelected = true
        defer { store.stopCloudDialoguePolling() }

        var composer = ChatComposerLocalState()

        // >= 2 active work items without explicit selection -> stop button hidden and trigger is a no-op
        store.cloudDialogueProgressByWorkItem["work:stop-1"] = .init(
            workItemId: "work:stop-1", topicId: "topic-stop",
            statusLine: "执行步骤 1", processEventCount: 1, lastEventSeq: 1, outcome: nil
        )
        store.cloudDialogueProgressByWorkItem["work:stop-2"] = .init(
            workItemId: "work:stop-2", topicId: "topic-stop-2",
            statusLine: "执行步骤 2", processEventCount: 1, lastEventSeq: 2, outcome: nil
        )
        #expect(ChatView.cloudComposerStopTargetWorkItemId(
            hasTrimmedInput: false, isSubmittingCloudDialogue: false, composerState: composer, store: store
        ) == nil)
        let multiStopResult = await ChatView.triggerCloudComposerStop(
            hasTrimmedInput: false, isSubmittingCloudDialogue: false, composerState: composer, store: store
        )
        #expect(multiStopResult == nil)
        #expect(await stopRecorder.paths.isEmpty)

        // Non-empty input with an explicit active target -> shows send button, not stop button
        store.selectedCloudDialogueWorkItemId = "work:stop-1"
        #expect(ChatView.cloudComposerStopTargetWorkItemId(
            hasTrimmedInput: true, isSubmittingCloudDialogue: false, composerState: composer, store: store
        ) == nil)

        // Switching to "改为新消息" on a sole active work item hides the stop button too
        store.cloudDialogueProgressByWorkItem["work:stop-2"]?.outcome = .completed
        store.selectedCloudDialogueWorkItemId = nil
        #expect(ChatView.cloudComposerStopTargetWorkItemId(
            hasTrimmedInput: false, isSubmittingCloudDialogue: false, composerState: composer, store: store
        ) == "work:stop-1")
        var selected = store.selectedCloudDialogueWorkItemId
        composer.switchCloudDialogueToNewMessage(currentTargetWorkItemId: "work:stop-1", selectedWorkItemId: &selected)
        #expect(ChatView.cloudComposerStopTargetWorkItemId(
            hasTrimmedInput: false, isSubmittingCloudDialogue: false, composerState: composer, store: store
        ) == nil)

        // Clear bypass -> sole active target re-engages stop button and invokes idempotent persisted stopCloudWorkItem
        composer.cloudDialogueBypassedAutoTargetWorkItemId = nil
        let stopResult = try #require(await ChatView.triggerCloudComposerStop(
            hasTrimmedInput: false, isSubmittingCloudDialogue: false, composerState: composer, store: store
        ))
        let stopReceipt = try stopResult.get()
        #expect(stopReceipt.workItemIds == ["work:stop-1"])
        #expect(await stopRecorder.paths == ["/v2/work-items/work:stop-1/stop"])
        #expect(store.cloudDialogueSubmissions.contains { $0.kind == .stopWorkItem && $0.workItemId == "work:stop-1" })
        #expect(store.cloudDialogueProgressByWorkItem["work:stop-1"]?.isStopRequested == true)
        #expect(store.cloudDialogueProgressByWorkItem["work:stop-1"]?.displaySingleLine == "已请求停止")
        #expect(ChatView.cloudComposerStopTargetWorkItemId(
            hasTrimmedInput: false, isSubmittingCloudDialogue: false, composerState: composer, store: store
        ) == nil, "Already stop-requested work item must leave stop mode immediately")
    }

    @Test @MainActor func changedQuoteGetsANewRequestIdAndLegacyFallbackPreservesMeaning() async throws {
        let first = MacGatewayMessageOriginRef(conversationId: "c", originLedgerId: "cloud-main", eventId: "1")
        var state = ChatComposerLocalState()
        let quoted = state.beginCloudDialogueSubmit(text: "same", targetWorkItemId: nil, reply: first)
        let retried = state.beginCloudDialogueSubmit(text: "same", targetWorkItemId: nil, reply: first)
        let unquoted = state.beginCloudDialogueSubmit(text: "same", targetWorkItemId: nil)
        #expect(quoted.requestId == retried.requestId)
        #expect(quoted.requestId != unquoted.requestId)

        let client = MacGatewayClient(addrs: ["cloud.example"], port: 443, fingerprint: "fp", token: "test",
            transport: { request, _ in
                let data = try #require(request.httpBody)
                let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                #expect(json["replyTo"] != nil, "Never retry by dropping the quote on a legacy server")
                let response = HTTPURLResponse(url: try #require(request.url), statusCode: 400, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"error":"invalid_request"}"#.utf8), response)
            })
        let request = MacGatewayCloudDialogueInputRequest(text: "same", conversationId: "c",
            replyTo: .init(conversationId: "c", originLedgerId: "cloud-main", eventId: "1"))
        await #expect(throws: MacGatewayError.self) { try await client.postDialogueMessage(request) }
        await #expect(throws: MacGatewayError.self) { try await client.postWorkItemInput(workItemId: "work", request) }
    }

    @Test @MainActor func anExistingLegacyCursorBackfillsOnlyInteractionState() async throws {
        let suite = "UpgradeInteractions-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacGatewayStore(defaults: defaults)
        let client = MacGatewayClient(addrs: ["cloud.example"], port: 443, fingerprint: "fp", token: "test",
            transport: { request, _ in
                let url = try #require(request.url)
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let history = items.contains(URLQueryItem(name: "after", value: "0"))
                let page = history
                    ? #"{"items":[{"seq":1,"id":"evicted","kind":"user_message"},{"seq":2,"id":"rx","kind":"message_reaction","target":{"conversationId":"c","originLedgerId":"cloud-main","eventId":"evicted"},"actor":"agent","emoji":"👍"}],"nextCursor":2}"#
                    : #"{"items":[],"nextCursor":2}"#
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                    headerFields: ["X-Amber-Dialogue-Features": "reply-ref-v1,reaction-v1"])!
                return (Data(page.utf8), response)
            })
        let connection = MacGatewayConnection(gatewayId: "gw", name: "Cloud", addrs: ["cloud.example"],
            port: 443, fingerprint: "fp", deviceId: "dev")
        store.configureForTesting(connection: connection, client: client)
        store.cloudDialogueCursor = 2
        _ = try await store.pollCloudDialogueEvents(reconcileSubmissions: false).get()
        let target = MacGatewayMessageOriginRef(conversationId: "c", originLedgerId: "cloud-main", eventId: "evicted")
        #expect(store.cloudDialogueReactionLedger.reactions(for: target)["agent"]?.emoji == "👍")
        #expect(store.cloudDialogueEvents.isEmpty)
        #expect(store.cloudDialogueAnimatedReactionKeys.isEmpty)
        #expect(store.cloudDialogueInteractionHistoryCursor == 2)
        store.persistCloudDialogueState(immediately: true)
        store.loadPersistedCloudDialogueState()
        #expect(store.cloudDialogueReactionLedger.reactions(for: target)["agent"]?.emoji == "👍")
        #expect(store.cloudDialogueInteractionHistoryCursor == 2)
    }

    @Test("M3 iOS cloud features negotiation, 3-ID quote reply, PUT /reaction 200+409 convergence, dual-ledger folding, and sidecar persistence")
    @MainActor
    func m3QuoteReactionNegotiationFoldingAndPersistence() async throws {
        let suiteName = "test.cloudDialogue.m3.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let connection = MacGatewayConnection(
            gatewayId: "gw-m3", name: "Amber Cloud", addrs: ["cloud.example"],
            port: 443, fingerprint: "fp-m3", deviceId: "dev-m3"
        )
        actor M3RequestRecorder {
            var postBodies: [Data] = []
            var putPaths: [String] = []
            var reactionAttempts = 0
            func recordPost(_ data: Data) { postBodies.append(data) }
            func recordPut(_ path: String) -> Int {
                putPaths.append(path)
                reactionAttempts += 1
                return reactionAttempts
            }
        }
        let recorder = M3RequestRecorder()
        let client = MacGatewayClient(
            addrs: ["cloud.example"], port: 443, fingerprint: "fp-m3", token: "tok-m3",
            transport: { request, _ in
                let url = try #require(request.url)
                #expect(request.value(forHTTPHeaderField: "X-Amber-Dialogue-Version") == "1")
                #expect(request.value(forHTTPHeaderField: "X-Amber-Dialogue-Features") == "reply-ref-v1,reaction-v1,attachments-v1")
                let headers = ["X-Amber-Dialogue-Features": "reaction-v1,reply-ref-v1"]
                if request.httpMethod == "POST", url.path == "/v2/dialogue/messages" {
                    let data = request.httpBody ?? Data()
                    await recorder.recordPost(data)
                    let receipt = MacGatewayCloudDialogueReceipt(
                        eventId: "evt-user-2", requestId: "req-q-1", topicId: "topic-m3",
                        workItemIds: [], state: .received, replayed: false,
                        conversationId: "conv-m3", originLedgerId: "cloud-main"
                    )
                    let resp = HTTPURLResponse(url: url, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: headers)!
                    return (try JSONEncoder().encode(receipt), resp)
                }
                if request.httpMethod == "PUT", url.path == "/v2/dialogue/messages/evt-a1/reaction" {
                    let attempt = await recorder.recordPut(url.path)
                    if attempt == 1 {
                        // Simulate 409 reaction_conflict returning authoritative current state
                        let conflictBody = """
                        {"error":"reaction_conflict","current":{"conversationId":"conv-m3","originLedgerId":"cloud-main","eventId":"evt-a1","actor":"user","emoji":"❤️","seq":15,"updatedAtMs":1760000000000,"unchanged":true}}
                        """
                        let resp = HTTPURLResponse(url: url, statusCode: 409, httpVersion: "HTTP/1.1", headerFields: headers)!
                        return (Data(conflictBody.utf8), resp)
                    } else {
                        // Withdraw returns 200 OK emoji=null
                        let okBody = """
                        {"conversationId":"conv-m3","originLedgerId":"cloud-main","eventId":"evt-a1","actor":"user","emoji":null,"seq":16,"updatedAtMs":1760000001000,"replayed":false,"unchanged":false,"reactionEventId":"reaction:user:evt-a1:w1"}
                        """
                        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
                        return (Data(okBody.utf8), resp)
                    }
                }
                let pageJSON = """
                {
                  "items": [
                    {"seq": 1, "id": "r-before-target", "kind": "message_reaction", "role": "system", "text": "", "topicId": "t1",
                     "conversationId": "conv-m3", "originLedgerId": "cloud-main",
                     "target": {"conversationId": "conv-m3", "originLedgerId": "cloud-main", "eventId": "evt-a1"},
                     "actor": "agent", "emoji": "🎉", "updatedAtMs": 1000},
                    {"seq": 2, "id": "r-before-target", "kind": "message_reaction", "role": "system", "text": "", "topicId": "t1",
                     "conversationId": "conv-m3", "originLedgerId": "mac-local",
                     "target": {"conversationId": "conv-m3", "originLedgerId": "mac-local", "eventId": "evt-a1"},
                     "actor": "agent", "emoji": "👍", "updatedAtMs": 1000},
                    {"seq": 3, "id": "evt-a1", "kind": "assistant_reply", "role": "assistant", "text": "云端回复", "topicId": "t1",
                     "conversationId": "conv-m3", "originLedgerId": "cloud-main"},
                    {"seq": 4, "id": "evt-a1", "kind": "assistant_reply", "role": "assistant", "text": "云端回复", "topicId": "t1",
                     "conversationId": "conv-m3", "originLedgerId": "mac-local"}
                  ],
                  "nextCursor": 4
                }
                """
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
                return (Data(pageJSON.utf8), resp)
            }
        )

        let store = MacGatewayStore(defaults: defaults)
        store.configureForTesting(connection: connection, client: client)
        store.cloudDialogueConversationId = "conv-m3"
        defer { store.stopCloudDialoguePolling() }

        // 1. Initial history poll negotiates features, folds reactions before target arrives, isolates dual ledgers,
        //    never creates reaction bubbles, and NEVER animates historical replay!
        let pollResult = await store.pollCloudDialogueEvents()
        _ = try pollResult.get()
        #expect(store.cloudDialogueFeatureSupport.replyRef == true)
        #expect(store.cloudDialogueFeatureSupport.reaction == true)
        #expect(store.cloudDialogueVisibleEvents.map(\.id) == ["evt-a1", "evt-a1"])
        let cloudEvent = try #require(store.cloudDialogueVisibleEvents.first)
        #expect(store.cloudReactions(for: cloudEvent)["agent"]?.emoji == "🎉")
        let macShadowEvent = try #require(store.cloudDialogueVisibleEvents.last)
        #expect(macShadowEvent.timelineOrigin != cloudEvent.timelineOrigin)
        #expect(store.cloudReactions(for: macShadowEvent)["agent"]?.emoji == "👍")
        #expect(store.cloudDialogueAnimatedReactionKeys.isEmpty, "History replay must NOT animate reactions")

        // 2. Quote reply sends ONLY 3 canonical IDs (never raw preview text)
        store.startCloudReply(to: cloudEvent)
        let pendingQuote = try #require(store.cloudDialoguePendingReplyTo)
        let sendRes = await store.sendCloudDialogueMessage(
            text: "同意这个方案",
            requestId: "req-q-1",
            conversationId: "conv-m3",
            replyTo: pendingQuote
        )
        _ = try sendRes.get()
        let rawPost = try #require(await recorder.postBodies.first)
        let postJSON = try #require(try JSONSerialization.jsonObject(with: rawPost) as? [String: Any])
        let wireReplyTo = try #require(postJSON["replyTo"] as? [String: Any])
        #expect(wireReplyTo["conversationId"] as? String == "conv-m3")
        #expect(wireReplyTo["originLedgerId"] as? String == "cloud-main")
        #expect(wireReplyTo["eventId"] as? String == "evt-a1")
        #expect(wireReplyTo["preview"] == nil, "Must NEVER upload quoted preview text to cloud")

        // 3. Local-only unmirrored quote is refused before cloud send
        let localQuote = MacGatewayCloudDialogueReplyTo(
            conversationId: "conv-m3", originLedgerId: "local:conv-m3", eventId: "local-msg-1",
            role: "user", preview: "本地未同步消息"
        )
        let localRefused = await store.sendCloudDialogueMessage(
            text: "带本地引用发云端",
            requestId: "req-q-local-refused",
            conversationId: "conv-m3",
            replyTo: localQuote
        )
        if case .success = localRefused {
            Issue.record("Local-only unmirrored quote must be rejected before cloud send")
        }

        // 4. PUT /reaction 409 converges to authoritative state (❤️ @ seq 15), then withdraw succeeds (nil @ seq 16)
        let conflictRes = try await store.setCloudMessageReaction(for: cloudEvent, emoji: "👍").get()
        #expect(conflictRes.conflict == true)
        #expect(store.cloudReactions(for: cloudEvent)["user"]?.emoji == "❤️")
        #expect(store.cloudReactions(for: cloudEvent)["user"]?.seq == 15)

        let withdrawRes = try await store.setCloudMessageReaction(for: cloudEvent, emoji: nil).get()
        #expect(withdrawRes.emoji == nil)
        #expect(store.cloudReactions(for: cloudEvent)["user"] == nil)

        // 5. IOSMessageInteractionStore sidecar persistence + markReplyTargetsUnavailable on delete
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("ios-m3-sidecar-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let sidecarURL = tmpDir.appendingPathComponent("message-interactions-v1.json")
        let sidecar1 = IOSMessageInteractionStore(fileURL: sidecarURL)
        let origin = MacGatewayMessageOriginRef(conversationId: "c1", originLedgerId: "local:c1", eventId: "m2")
        let localReply = MacGatewayCloudDialogueReplyTo(conversationId: "c1", originLedgerId: "local:c1", eventId: "m1", role: "user", preview: "原始问题")
        sidecar1.recordOriginAndReply(originRef: origin, replyTo: localReply, for: "m2", in: "c1")
        sidecar1.toggleLocalUserReaction(emoji: "👍", for: "m2", in: "c1")

        // Reload fresh instance simulating app restart
        let sidecar2 = IOSMessageInteractionStore(fileURL: sidecarURL)
        let restored = sidecar2.metadata(for: "m2", in: "c1")
        #expect(restored.originRef == origin)
        #expect(restored.replyTo?.preview == "原始问题")
        #expect(restored.reactions["user"]?.emoji == "👍")

        // Deleting m1 marks m2's quote unavailable and clears cached preview
        sidecar2.removeMessages(["m1"], in: "c1")
        let afterDelete = sidecar2.metadata(for: "m2", in: "c1")
        #expect(afterDelete.replyTo?.unavailable == true)
        #expect(afterDelete.replyTo?.preview == "")
    }
}

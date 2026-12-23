import Foundation
import Testing
@testable import iosApp

@Suite("Stage 2-B Unified Mac Handoff, Approvals & Share Sheet")
struct Stage2BUnifiedMacHandoffTests {
    private struct AlwaysPassBiometricAuth: MacGatewayBiometricAuthenticating {
        func verifyForegroundApproval(reason: String) async -> Bool { true }
    }

    private static func jsonResponse(url: URL, status: Int, json: String) -> (Data, URLResponse) {
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (Data(json.utf8), response)
    }

    @MainActor
    private func makeTestStore(
        suiteSuffix: String,
        role: MacGatewayEndpointRole = .cloud,
        transport: @escaping MacGatewayClient.Transport
    ) throws -> (store: MacGatewayStore, defaults: UserDefaults, suiteName: String) {
        let suiteName = "Stage2BTests.\(suiteSuffix).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let store = MacGatewayStore(
            defaults: defaults,
            biometricAuthenticator: AlwaysPassBiometricAuth(),
            isApplicationForeground: { true },
            endpointRole: role
        )
        let connection = MacGatewayConnection(
            gatewayId: "gw-stage2b",
            name: "Studio MacBook Pro",
            addrs: ["127.0.0.1"],
            port: 9443,
            fingerprint: "fp-stage2b",
            deviceId: "ios-stage2b"
        )
        let client = MacGatewayClient(
            addrs: connection.addrs,
            port: connection.port,
            fingerprint: connection.fingerprint,
            token: "tok-stage2b",
            transport: transport
        )
        store.configureForTesting(role: role, connection: connection, client: client)
        return (store, defaults, suiteName)
    }

    // MARK: - 1. Explicit Delegation Carries conversationId + Header & Never Silently Falls Back

    @Test @MainActor func explicitMacDelegationCarriesStableConversationIdAndNeverSilentlyFallsBackOnWeakNetwork() async throws {
        actor RequestRecorder {
            // The initial weak-network phase has no progress yet. Only the explicit
            // receipt lookup reveals the work item to the event stream.
            private(set) var receiptChecked = false
            func markReceiptChecked() { receiptChecked = true }
            var failMainPost = true
            var receivedHeaders: [String: String] = [:]
            var receivedBodies: [String] = []
            func shouldFail() -> Bool { failMainPost }
            func setFail(_ fail: Bool) { failMainPost = fail }
            func record(headers: [String: String], body: String) {
                receivedHeaders = headers
                receivedBodies.append(body)
            }
            func snapshot() -> ([String: String], [String]) { (receivedHeaders, receivedBodies) }
        }
        let recorder = RequestRecorder()
        let convId = "conv-unified-2b-01"
        let reqWeak = "550e8400-e29b-41d4-a716-446655440001"
        let reqCancel = "550e8400-e29b-41d4-a716-446655440002"

        let (store, defaults, suiteName) = try makeTestStore(suiteSuffix: "WeakNet") { request, _ in
            let url = request.url!
            let method = request.httpMethod ?? "GET"
            let path = url.path
            let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let headers = request.allHTTPHeaderFields ?? [:]

            if method == "POST", path == "/v2/dialogue/messages" {
                await recorder.record(headers: headers, body: body)
                if await recorder.shouldFail() {
                    throw URLError(.timedOut)
                }
            }
            if method == "GET", path == "/v2/dialogue/receipts/\(reqWeak)" {
                await recorder.markReceiptChecked()
                return Self.jsonResponse(
                    url: url,
                    status: 200,
                    json: """
                    {
                      "eventId": "evt-weak-1",
                      "requestId": "\(reqWeak)",
                      "topicId": "topic-weak-1",
                      "workItemIds": ["work:mac-weak-1"],
                      "state": "received",
                      "replayed": true,
                      "conversationId": "\(convId)"
                    }
                    """
                )
            }
            if method == "GET", path == "/v2/dialogue/events" {
                if !(await recorder.receiptChecked) {
                    return Self.jsonResponse(url: url, status: 200, json: #"{"items":[],"nextCursor":0}"#)
                }
                return Self.jsonResponse(
                    url: url,
                    status: 200,
                    json: """
                    {
                      "items": [
                        {
                          "seq": 1,
                          "id": "evt-weak-progress",
                          "kind": "process_event",
                          "role": "system",
                          "text": "正在 Mac 端编译测试",
                          "topicId": "topic-weak-1",
                          "workItemId": "work:mac-weak-1",
                          "conversationId": "\(convId)"
                        }
                      ],
                      "nextCursor": 1,
                      "conversationId": "\(convId)"
                    }
                    """
                )
            }
            return Self.jsonResponse(url: url, status: 404, json: #"{"error":"not_found"}"#)
        }
        defer {
            store.stopCloudDialoguePolling()
            defaults.removePersistentDomain(forName: suiteName)
        }

        // First send hits weak network timeout -> must NOT silently fall back; stays as unconfirmed Mac run.
        let weakResult = await store.delegateToMacInUnifiedTimeline(
            text: "在 Mac 上跑完整构建",
            conversationId: convId,
            requestId: reqWeak
        )
        if case .success = weakResult {
            Issue.record("Expected timeout failure on weak network")
        }

        let (headers, bodies) = await recorder.snapshot()
        #expect(headers["X-Amber-Dialogue-Version"] == "1")
        let firstBody = try #require(bodies.first)
        let firstJSON = try #require(JSONSerialization.jsonObject(with: Data(firstBody.utf8)) as? [String: Any])
        #expect(firstJSON["conversationId"] as? String == convId)
        #expect(firstJSON["requestId"] as? String == reqWeak)

        let unconfirmedRuns = store.unifiedMacDelegatedRuns(for: convId)
        #expect(unconfirmedRuns.count == 1)
        let weakRun = try #require(unconfirmedRuns.first)
        #expect(weakRun.requestId == reqWeak)
        #expect(!store.dismissUnifiedDelegatedRun(weakRun))
        #expect(weakRun.badge == .running)
        #expect(weakRun.isReceiptUnconfirmed == true)
        #expect(weakRun.conversationId == convId)

        // Explicit recovery action #1: Recheck status recovers receipt + progress on the same conversation.
        let recheckResult = await store.recheckPendingMacSubmission(requestId: reqWeak, workItemId: nil)
        store.stopCloudDialoguePolling()
        #expect((try? recheckResult.get()) != nil)
        let recoveredRuns = store.unifiedMacDelegatedRuns(for: convId)
        let recovered = try #require(recoveredRuns.first(where: { $0.workItemId == "work:mac-weak-1" }))
        #expect(await recorder.receiptChecked)
        #expect(recovered.requestId == reqWeak)
        #expect(recovered.badge == .running)
        #expect(recovered.isReceiptUnconfirmed == false)
        #expect(recovered.statusLine.contains("正在 Mac 端编译测试"))

        // Second weak-network send -> explicit cancel marks abandoned without local fallback.
        _ = await store.delegateToMacInUnifiedTimeline(
            text: "另一条弱网任务",
            conversationId: convId,
            requestId: reqCancel
        )
        let postsBeforeLookup = await recorder.snapshot().1.count
        _ = await store.recheckPendingMacSubmission(requestId: reqCancel, workItemId: nil)
        #expect(await recorder.snapshot().1.count == postsBeforeLookup)
        let cancelled = await store.cancelPendingMacSubmission(requestId: reqCancel, workItemId: nil)
        #expect(cancelled == true)
        let cancelledRun = try #require(store.unifiedMacDelegatedRuns(for: convId).first(where: { $0.requestId == reqCancel }))
        #expect(cancelledRun.badge == .trackingEnded)
        #expect(await store.cancelPendingMacSubmission(requestId: reqCancel, workItemId: nil))
        store.loadPersistedCloudDialogueState()
        #expect(store.unifiedMacDelegatedRuns(for: convId).first { $0.requestId == reqCancel }?.badge == .trackingEnded)
    }

    // MARK: - 2. Local B Unblocked While Mac A Runs + Source Annotations + Targeted Follow-Up

    @Test @MainActor func localChatRemainsUnblockedWhileMacRunsAndSourcesReturnToOriginalTimeline() async throws {
        actor FollowupCapture {
            var followupPath: String?
            var followupBody: String?
            var followupHeader: String?
            func record(path: String, body: String, header: String?) {
                followupPath = path
                followupBody = body
                followupHeader = header
            }
            func read() -> (String?, String?, String?) { (followupPath, followupBody, followupHeader) }
        }
        let capture = FollowupCapture()
        let convId = "conv-ab-parallel"
        let reqA = "550e8400-e29b-41d4-a716-446655440010"
        let reqFollow = "550e8400-e29b-41d4-a716-446655440011"

        let (store, defaults, suiteName) = try makeTestStore(suiteSuffix: "ParallelAB") { request, _ in
            let url = request.url!
            let method = request.httpMethod ?? "GET"
            let path = url.path
            let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""

            if method == "POST", path == "/v2/dialogue/messages" {
                return Self.jsonResponse(
                    url: url,
                    status: 202,
                    json: """
                    {
                      "eventId": "evt-mac-a-u",
                      "requestId": "\(reqA)",
                      "topicId": "topic-mac-a",
                      "workItemIds": ["work:mac-a"],
                      "state": "received",
                      "replayed": false,
                      "conversationId": "\(convId)"
                    }
                    """
                )
            }
            if method == "POST", path == "/v2/work-items/work:mac-a/inputs" {
                await capture.record(
                    path: path,
                    body: body,
                    header: request.value(forHTTPHeaderField: "X-Amber-Dialogue-Version")
                )
                return Self.jsonResponse(
                    url: url,
                    status: 202,
                    json: """
                    {
                      "eventId": "evt-mac-a-follow",
                      "requestId": "\(reqFollow)",
                      "topicId": "topic-mac-a",
                      "workItemIds": ["work:mac-a"],
                      "state": "received",
                      "replayed": false,
                      "conversationId": "\(convId)"
                    }
                    """
                )
            }
            if method == "GET", path == "/v2/dialogue/events" {
                return Self.jsonResponse(url: url, status: 200, json: #"{"items":[],"nextCursor":0}"#)
            }
            return Self.jsonResponse(url: url, status: 404, json: #"{"error":"not_found"}"#)
        }
        defer {
            store.stopCloudDialoguePolling()
            defaults.removePersistentDomain(forName: suiteName)
        }

        // Select Mac execution target in composer, submit Mac task A, and keep unified timeline active for local B.
        var composerState = ChatComposerLocalState()
        store.composerExecutionTarget = .mac
        let takenA = composerState.takeUnifiedRemoteTarget(executionTarget: store.composerExecutionTarget)
        #expect(takenA.role == .mac && !composerState.isSubmittingCloudDialogue)
        let receiptA = try await store.delegateToMacInUnifiedTimeline(
            text: "分析本地仓库日志",
            conversationId: convId,
            requestId: reqA,
            targetWorkItemId: takenA.workItemId
        ).get()
        store.stopCloudDialoguePolling()

        #expect(receiptA.workItemIds == ["work:mac-a"])
        #expect(store.composerExecutionTarget == .mac, "Direction 1 keeps remote target selected until user switches back to local")
        #expect(composerState.unifiedMacFollowupWorkItemId == nil, "Follow-up workItemId should remain clear after dispatching A")
        #expect(store.isCloudMainDialogueSelected == false, "Unified timeline delegation must not force parallel cloud host mode")

        // Simulate Mac A running while user chats B locally on the same conversation.
        let runningJSON = """
        {
          "items": [
            {
              "seq": 1,
              "id": "evt-a-proc",
              "kind": "process_event",
              "role": "system",
              "text": "正在扫描工作区日志",
              "topicId": "topic-mac-a",
              "workItemId": "work:mac-a",
              "conversationId": "\(convId)"
            }
          ],
          "nextCursor": 1,
          "conversationId": "\(convId)"
        }
        """
        store.ingestCloudDialogueEventsPage(
            try JSONDecoder().decode(MacGatewayCloudDialogueEventsPage.self, from: Data(runningJSON.utf8)),
            requestedAfter: 0
        )
        let runningRun = try #require(store.unifiedMacDelegatedRuns(for: convId).first(where: { $0.workItemId == "work:mac-a" }))
        #expect(runningRun.badge == .running)
        // Other conversations do not leak Mac A.
        #expect(store.unifiedMacDelegatedRuns(for: "conv-other-unrelated").isEmpty)

        // Mac A completes with sourceRefs + sourcePaths -> naturally returns to original conversation timeline.
        let doneJSON = """
        {
          "items": [
            {
              "seq": 2,
              "id": "evt-a-done",
              "kind": "task_result",
              "role": "assistant",
              "text": "日志分析完成：发现 2 处超时重试。",
              "topicId": "topic-mac-a",
              "workItemId": "work:mac-a",
              "outcome": "completed",
              "conversationId": "\(convId)",
              "sourceRefs": ["log://gateway#L42", "Sources/App.swift"],
              "sourcePaths": ["Sources/App.swift", "docs/report.md"]
            },
            {"seq":3,"id":"evt-sibling","kind":"task_result","role":"assistant","text":"另一项任务","topicId":"topic-mac-a","workItemId":"work:sibling","outcome":"completed","conversationId":"\(convId)","sourcePaths":["other.txt"]}
          ],
          "nextCursor": 3,
          "conversationId": "\(convId)"
        }
        """
        store.ingestCloudDialogueEventsPage(
            try JSONDecoder().decode(MacGatewayCloudDialogueEventsPage.self, from: Data(doneJSON.utf8)),
            requestedAfter: 1
        )
        let completedRun = try #require(store.unifiedMacDelegatedRuns(for: convId).first(where: { $0.workItemId == "work:mac-a" }))
        #expect(completedRun.badge == .completed)
        #expect(!completedRun.canFollowup)
        #expect(completedRun.resultText == "日志分析完成：发现 2 处超时重试。")
        #expect(completedRun.sourceAnnotations == ["log://gateway#L42", "Sources/App.swift", "docs/report.md"])

        // Targeted modification follow-up goes to /v2/work-items/{id}/inputs with stable conversationId.
        _ = try await store.delegateToMacInUnifiedTimeline(
            text: "把超时堆栈一并摘出来",
            conversationId: convId,
            requestId: reqFollow,
            targetWorkItemId: "work:mac-a"
        ).get()
        store.stopCloudDialoguePolling()
        let (path, body, header) = await capture.read()
        #expect(path == "/v2/work-items/work:mac-a/inputs")
        #expect(header == "1")
        let followBody = try #require(body)
        let followJSON = try #require(JSONSerialization.jsonObject(with: Data(followBody.utf8)) as? [String: Any])
        #expect(followJSON["conversationId"] as? String == convId)
        #expect(followJSON["text"] as? String == "把超时堆栈一并摘出来")
    }

    // MARK: - 3. Lock Screen Redline + Mac Local Approval Redline (requiresLocalApproval & HTTP 403)

    @Test func lockScreenAndL3ApprovalsNeverExposeApproveButton() {
        let l3Approval = AgentActivityApproval(
            requestId: "req-l3",
            title: "git push --force",
            allowsInlineApprove: true,
            riskLevel: .l3
        )
        #expect(l3Approval.allowsInlineApprove == false, "L3 risk must force allowsInlineApprove to false")
        #expect(
            AgentActivityInlineControlPolicy.controls(
                presentation: .waitingForUser(approval: l3Approval),
                isStale: false,
                hasConversation: true,
                isLockScreen: false
            ) == [.deny]
        )
        #expect(
            AgentActivityInlineControlPolicy.controls(
                presentation: .waitingForUser(approval: l3Approval),
                isStale: false,
                hasConversation: true,
                isLockScreen: true
            ) == [.deny]
        )

        // Even an L2 approval with allowsInlineApprove=true must NEVER expose approve on the lock screen.
        let l2Approval = AgentActivityApproval(
            requestId: "req-l2",
            title: "write_file README.md",
            allowsInlineApprove: true,
            riskLevel: .l2
        )
        #expect(
            AgentActivityInlineControlPolicy.controls(
                presentation: .waitingForUser(approval: l2Approval),
                isStale: false,
                hasConversation: true,
                isLockScreen: true
            ) == [.deny]
        )
    }

    @Test @MainActor func requiresLocalApprovalAndHttp403BlockRemoteApproveWhileAllowingReject() async throws {
        actor DecisionSpy {
            var decideRequests: [(toolCallId: String, allow: Bool)] = []
            func record(toolCallId: String, allow: Bool) { decideRequests.append((toolCallId, allow)) }
            func all() -> [(toolCallId: String, allow: Bool)] { decideRequests }
        }
        let spy = DecisionSpy()

        let (store, defaults, suiteName) = try makeTestStore(suiteSuffix: "LocalApprovalRedline", role: .mac) { request, _ in
            let url = request.url!
            let method = request.httpMethod ?? "GET"
            let path = url.path

            if method == "GET", path == "/v1/status" {
                return Self.jsonResponse(
                    url: url,
                    status: 200,
                    json: """
                    {
                      "gateway": {"id": "gw-stage2b", "name": "Studio MacBook Pro"},
                      "device": {"id": "ios-stage2b", "name": "iPhone", "pushRegistered": true},
                      "serverTime": 1793500000,
                      "sessions": [
                        {
                          "key": "amber:run-local-only",
                          "agent": "amber",
                          "subject": "修改系统权限",
                          "origin": "amber",
                          "state": "waiting",
                          "abnormal": false,
                          "monitored": true,
                          "updatedAt": 1793500000,
                          "pendingApproval": {
                            "toolCallId": "call-local-only",
                            "tool": "shell_exec",
                            "detail": "sudo chmod 600 /etc/hosts",
                            "highRisk": true,
                            "requiresLocalApproval": true,
                            "targetSummary": "修改系统 hosts 权限",
                            "targetDevice": "studio-01",
                            "diffPreview": "- rw-r--r-- /etc/hosts\\n+ rw------- /etc/hosts",
                            "riskLevel": "L3"
                          }
                        },
                        {
                          "key": "amber:run-403",
                          "agent": "amber",
                          "subject": "推送代码",
                          "origin": "amber",
                          "state": "waiting",
                          "abnormal": false,
                          "monitored": true,
                          "updatedAt": 1793500000,
                          "pendingApproval": {
                            "toolCallId": "call-403",
                            "tool": "git_push",
                            "detail": "git push origin main",
                            "highRisk": true,
                            "requiresLocalApproval": false,
                            "summary": "推送到受保护分支",
                            "diffPreview": "@@ -1,1 +1,2 @@\\n+release commit",
                            "riskLevel": "L3"
                          }
                        }
                      ]
                    }
                    """
                )
            }
            if method == "GET", path == "/v1/amber/board" {
                return Self.jsonResponse(url: url, status: 200, json: #"{"board":[]}"#)
            }
            if method == "GET", path == "/v1/amber/schedules" {
                return Self.jsonResponse(url: url, status: 200, json: #"{"schedules":[]}"#)
            }
            if method == "GET", path == "/v2/agents" {
                return Self.jsonResponse(url: url, status: 200, json: #"{"agents":[]}"#)
            }
            if method == "POST", path == "/v1/amber/decision" {
                let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                let callId = body["toolCallId"] as? String ?? ""
                let allow = body["allow"] as? Bool ?? false
                await spy.record(toolCallId: callId, allow: allow)
                if callId == "call-403", allow == true {
                    return Self.jsonResponse(url: url, status: 403, json: #"{"error":"requires_local_approval"}"#)
                }
                return Self.jsonResponse(url: url, status: 200, json: #"{"ok":true}"#)
            }
            return Self.jsonResponse(url: url, status: 404, json: #"{"error":"not_found"}"#)
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        await store.refresh()
        let fallback = MacGatewayStore.fallbackBoard(sessions: store.status?.sessions ?? [])
        let fallbackApproval = try #require(fallback.compactMap(\.approval).first { $0.toolCallId == "call-local-only" })
        #expect(fallbackApproval.requiresLocalApproval && fallbackApproval.targetDeviceName == "studio-01")
        let cards = store.activeMacApprovalCardItems()
        let localOnlyCard = try #require(cards.first(where: { $0.toolCallId == "call-local-only" }))
        #expect(localOnlyCard.requiresLocalApproval == true)
        #expect(localOnlyCard.riskTier == .l3)
        #expect(localOnlyCard.summary == "修改系统 hosts 权限")
        #expect(localOnlyCard.targetDeviceName == "studio-01")
        let workerApproval = try JSONDecoder().decode(MacGatewayBoardItem.Approval.self, from: Data(#"{"sessionKey":"amber:wi:work:mac-a:92196b26-b4b1-435f-95ca-2428a3bbbd66","toolCallId":"one","tool":"edit","targetSummary":"修改计划","targetDevice":"Mac mini"}"#.utf8))
        let workerCard = MacGatewayApprovalCardItem(approval: workerApproval, title: nil, fallbackDeviceName: "Mac")
        #expect(workerCard.workItemId == "work:mac-a")
        #expect(workerCard.summary == "修改计划" && workerCard.targetDeviceName == "Mac mini")
        #expect(localOnlyCard.workItemId == nil)
        #expect(localOnlyCard.effectivePreviewText?.contains("/etc/hosts") == true)

        // 1. requiresLocalApproval == true -> remote allow MUST fail closed locally without sending HTTP request.
        let allowedLocalOnly = await store.decide(
            sessionKey: "amber:run-local-only",
            toolCallId: "call-local-only",
            allow: true,
            source: .foregroundApp
        )
        #expect(store.endpointRole == .mac)
        #expect(allowedLocalOnly == false)
        #expect(store.notice?.isError == true)
        #expect(store.notice?.text == store.localized("该操作需在目标设备确认"))
        #expect(await spy.all().isEmpty, "Must not send remote approve when requiresLocalApproval == true")

        // Rejecting a local-only approval from iPhone is still permitted as safe stop-loss.
        let rejectedLocalOnly = await store.decide(
            sessionKey: "amber:run-local-only",
            toolCallId: "call-local-only",
            allow: false,
            source: .foregroundApp
        )
        #expect(rejectedLocalOnly == true)

        // 2. Server returns HTTP 403 -> iOS locks that callId to local-only and surfaces Mac approval warning.
        let allowed403 = await store.decide(
            sessionKey: "amber:run-403",
            toolCallId: "call-403",
            allow: true,
            source: .foregroundApp
        )
        #expect(allowed403 == false)
        #expect(store.notice?.text == "此高危操作请在 Mac 上批准")
        #expect(store.requiresLocalApprovalOnly(sessionKey: "amber:run-403", toolCallId: "call-403") == true)
        let upgradedCard = try #require(store.activeMacApprovalCardItems().first(where: { $0.toolCallId == "call-403" }))
        #expect(upgradedCard.requiresLocalApproval == true)

        // Subsequent approve attempt for call-403 is blocked locally without another network call.
        let countBeforeSecondAttempt = await spy.all().count
        let secondAttempt = await store.decide(
            sessionKey: "amber:run-403",
            toolCallId: "call-403",
            allow: true,
            source: .foregroundApp
        )
        #expect(secondAttempt == false)
        #expect(await spy.all().count == countBeforeSecondAttempt)
    }

    // MARK: - 4. outcomeUnknown Three Actions in Unified Timeline

    @Test @MainActor func outcomeUnknownSurfacesAndResolvesViaRecheckRetryAbandonInUnifiedTimeline() async throws {
        let convId = "conv-unknown-2b"
        let retryReqId = "550e8400-e29b-41d4-a716-446655440099"
        let (store, defaults, suiteName) = try makeTestStore(suiteSuffix: "UnifiedUnknown") { request, _ in
            let url = request.url!
            let method = request.httpMethod ?? "GET"
            let path = url.path

            if method == "GET", path == "/v2/dialogue/events" {
                return Self.jsonResponse(url: url, status: 200, json: #"{"items":[],"nextCursor":3}"#)
            }
            if method == "GET", path == "/v2/work-items/work:u-recheck" {
                return Self.jsonResponse(
                    url: url,
                    status: 200,
                    json: """
                    {
                      "workItem": {
                        "id": "work:u-recheck",
                        "agentId": "main",
                        "title": "核对任务",
                        "state": "COMPLETED",
                        "progress": "已确认执行完成",
                        "updatedAtMs": 1793500100000,
                        "conversationId": "\(convId)",
                        "outcomeUnknown": false
                      },
                      "brief": "核对构建",
                      "failure": null,
                      "sessionArchived": false,
                      "resultMarkdown": "核对后确认已完成",
                      "sourceRefs": ["commit:123"],
                      "sourcePaths": ["out.txt"],
                      "outcomeUnknown": false
                    }
                    """
                )
            }
            if method == "POST", path == "/v2/dialogue/messages" {
                return Self.jsonResponse(
                    url: url,
                    status: 202,
                    json: """
                    {
                      "eventId": "evt-u-retry",
                      "requestId": "\(retryReqId)",
                      "topicId": "topic-u-retry",
                      "workItemIds": ["work:u-retry-new"],
                      "state": "received",
                      "replayed": false,
                      "conversationId": "\(convId)"
                    }
                    """
                )
            }
            return Self.jsonResponse(url: url, status: 404, json: #"{"error":"not_found"}"#)
        }
        defer {
            store.stopCloudDialoguePolling()
            defaults.removePersistentDomain(forName: suiteName)
        }

        let pageJSON = """
        {
          "items": [
            {"seq":1,"id":"evt-u-prompt","kind":"user_message","role":"user","text":"重试同步","topicId":"topic-u2","workItemId":"work:u-retry","conversationId":"\(convId)"},
            {"seq":2,"id":"evt-u1","kind":"task_result","role":"assistant","text":"状态未知 1","topicId":"topic-u1","workItemId":"work:u-recheck","conversationId":"\(convId)","outcomeUnknown":true},
            {"seq":3,"id":"evt-u2","kind":"task_result","role":"assistant","text":"状态未知 2","topicId":"topic-u2","workItemId":"work:u-retry","conversationId":"\(convId)","outcomeUnknown":true},
            {"seq":4,"id":"evt-u3","kind":"process_event","role":"system","text":"状态未知 3","topicId":"topic-u3","workItemId":"work:u-abandon","conversationId":"\(convId)","outcomeUnknown":true}
          ],
          "nextCursor": 4,
          "conversationId": "\(convId)"
        }
        """
        store.ingestCloudDialogueEventsPage(
            try JSONDecoder().decode(MacGatewayCloudDialogueEventsPage.self, from: Data(pageJSON.utf8)),
            requestedAfter: 0
        )

        let initialRuns = store.unifiedMacDelegatedRuns(for: convId)
        #expect(initialRuns.filter(\.isOutcomeUnknown).count == 3)
        #expect(initialRuns.allSatisfy { $0.badge == .outcomeUnknown })

        // 1. Recheck
        _ = try await store.recheckOutcomeUnknownCloudWorkItem(workItemId: "work:u-recheck").get()
        let rechecked = try #require(store.unifiedMacDelegatedRuns(for: convId).first(where: { $0.workItemId == "work:u-recheck" }))
        #expect(rechecked.isOutcomeUnknown == false)
        #expect(rechecked.badge == .completed)
        #expect(rechecked.sourceAnnotations == ["commit:123", "out.txt"])
        #expect(rechecked.resultText?.contains("状态未知") != true)

        // 2. Retry after confirming not executed
        _ = try await store.retryOutcomeUnknownCloudWorkItem(workItemId: "work:u-retry", requestId: retryReqId).get()
        store.stopCloudDialoguePolling()
        let retried = try #require(store.unifiedMacDelegatedRuns(for: convId).first(where: { $0.workItemId == "work:u-retry" }))
        #expect(retried.isOutcomeUnknown == false)
        #expect(retried.badge == .retried && !retried.canFollowup)

        // 3. Abandon
        #expect(store.abandonOutcomeUnknownCloudWorkItem(workItemId: "work:u-abandon") == true)
        let abandoned = try #require(store.unifiedMacDelegatedRuns(for: convId).first(where: { $0.workItemId == "work:u-abandon" }))
        #expect(abandoned.isOutcomeUnknown == false)
        #expect(abandoned.badge == .trackingEnded)
    }

    // MARK: - 5. Share Sheet Prefill Routing

    @Test func shareSheetDeepLinkAndAppGroupHandoffStoreRoundTrip() throws {
        let scheme = "amber-test"
        let handoffId = "share-item-42"
        let url = try #require(IOSAppDeepLink.url(for: .shareInbox(handoffID: handoffId), scheme: scheme))
        #expect(url.absoluteString == "amber-test://share/share-item-42")
        #expect(IOSAppDeepLink.parse(url, expectedScheme: scheme) == .shareInbox(handoffID: handoffId))

        // Reject unsafe identifiers and query injections.
        #expect(IOSAppDeepLink.parse(try #require(URL(string: "amber-test://share/a%2Fb")), expectedScheme: scheme) == nil)
        #expect(IOSAppDeepLink.parse(try #require(URL(string: "amber-test://share/ok?text=inject")), expectedScheme: scheme) == nil)

        // Payload formatting deduplicates URL already inside text and preserves existing draft.
        let payload = AmberSharePayload(
            id: handoffId,
            title: "架构评审纪要",
            text: "请帮我总结这篇文档：https://example.com/spec",
            urlString: "https://example.com/spec"
        )
        let prefill = try #require(payload.formattedPrefillText)
        #expect(prefill == "架构评审纪要\n请帮我总结这篇文档：https://example.com/spec")
        #expect(AmberSharePayload.mergeIntoDraft(existingDraft: "", incoming: prefill) == prefill)
        #expect(
            AmberSharePayload.mergeIntoDraft(existingDraft: "先看这段：", incoming: prefill)
                == "先看这段：\n\n\(prefill)"
        )

        #expect(AmberSharePayload.mergeIntoDraft(existingDraft: "  code  \n", incoming: "url") == "  code  \n\n\nurl")

        // App Group store save + single-use consume + expiration.
        let suiteName = "Stage2BTests.ShareStore.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        defer { try? FileManager.default.removeItem(at: directory) }
        let publisher = AmberShareHandoffStore(directory: directory)
        let store = AmberShareHandoffStore(directory: directory, legacyDefaults: defaults)
        #expect(publisher.save(payload))
        let consumed = try #require(store.consume(id: handoffId))
        #expect(consumed.id == handoffId)
        #expect(consumed.formattedPrefillText == prefill)
        // Single-use: second consume returns nil.
        #expect(store.consume(id: handoffId) == nil)
        let legacyData = try JSONEncoder().encode([payload])
        defaults.set(legacyData, forKey: AmberShareHandoffStore.storageKey)
        #expect(store.consume(id: handoffId) == payload)
        #expect(store.consume(id: handoffId) == nil)

        // Fallback consumeLatestPending works when host openURL wasn't triggered.
        let fallbackPayload = AmberSharePayload(id: "share-fallback-1", urlString: "https://apple.com")
        #expect(publisher.save(fallbackPayload))
        let latest = try #require(store.consumeLatestPending())
        #expect(latest.id == "share-fallback-1")
        #expect(latest.formattedPrefillText == "https://apple.com")
    }

    // MARK: - 6. Bottom-Right Unified 3-Way Execution Target Pill Gesture Policy & Legacy Gateway 400 Fallback

    @Test func hostSwitcherPillRoutesSingleAndDualEndpointsWithoutContextMenu() {
        // Unpaired: both short tap and long press open multi-device settings.
        #expect(
            AmberHostSwitcherPillPolicy.resolveShortTap(current: .local, cloudPaired: false, macPaired: false)
                == .openMultiDeviceSettings(tab: .cloud)
        )
        #expect(
            AmberHostSwitcherPillPolicy.resolveLongPress(current: .local, cloudPaired: false, macPaired: false)
                == .openMultiDeviceSettings(tab: .cloud)
        )

        // Single remote (Cloud only): short tap toggles 本机 ⇄ 云端.
        #expect(
            AmberHostSwitcherPillPolicy.resolveShortTap(current: .local, cloudPaired: true, macPaired: false)
                == .selectExecutionTarget(.cloud)
        )
        #expect(
            AmberHostSwitcherPillPolicy.resolveShortTap(current: .cloud, cloudPaired: true, macPaired: false)
                == .selectExecutionTarget(.local)
        )

        // Single remote (Mac only): short tap toggles 本机 ⇄ Mac; long press opens Mac tab.
        #expect(
            AmberHostSwitcherPillPolicy.resolveShortTap(current: .local, cloudPaired: false, macPaired: true)
                == .selectExecutionTarget(.mac)
        )
        #expect(
            AmberHostSwitcherPillPolicy.resolveShortTap(current: .mac, cloudPaired: false, macPaired: true)
                == .selectExecutionTarget(.local)
        )
        #expect(
            AmberHostSwitcherPillPolicy.resolveLongPress(current: .local, cloudPaired: false, macPaired: true)
                == .openMultiDeviceSettings(tab: .mac)
        )

        // Dual paired (Cloud + Mac): deterministic cycle 本机 → 云端 → Mac → 本机.
        #expect(
            AmberHostSwitcherPillPolicy.resolveShortTap(current: .local, cloudPaired: true, macPaired: true)
                == .selectExecutionTarget(.cloud)
        )
        #expect(
            AmberHostSwitcherPillPolicy.resolveShortTap(current: .cloud, cloudPaired: true, macPaired: true)
                == .selectExecutionTarget(.mac)
        )
        #expect(
            AmberHostSwitcherPillPolicy.resolveShortTap(current: .mac, cloudPaired: true, macPaired: true)
                == .selectExecutionTarget(.local)
        )
        // Inside explicit cloud main dialogue: short tap returns to unified main timeline.
        #expect(
            AmberHostSwitcherPillPolicy.resolveShortTap(
                current: .local,
                cloudPaired: true,
                macPaired: true,
                isInCloudMainDialogue: true
            ) == .exitCloudMainDialogue
        )
    }

    @Test @MainActor func legacyGateway400InvalidRequestRetriesSameRequestIdWithoutConversationId() async throws {
        struct RecordedBody: Sendable {
            let requestId: String?
            let conversationId: String?
        }
        actor BodyRecorder {
            var bodies: [RecordedBody] = []
            func append(_ body: RecordedBody) { bodies.append(body) }
            func all() -> [RecordedBody] { bodies }
        }
        let recorder = BodyRecorder()
        let reqId = "550e8400-e29b-41d4-a716-446655440777"
        let convId = "conv-legacy-compat"

        let (store, defaults, suiteName) = try makeTestStore(suiteSuffix: "Legacy400Fallback") { request, _ in
            let url = request.url!
            let path = url.path
            if request.httpMethod == "POST", path == "/v2/dialogue/messages" {
                let json = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]) ?? [:]
                let recorded = RecordedBody(
                    requestId: json["requestId"] as? String,
                    conversationId: json["conversationId"] as? String
                )
                await recorder.append(recorded)
                if recorded.conversationId != nil {
                    return Self.jsonResponse(url: url, status: 400, json: #"{"error":"invalid_request"}"#)
                }
                return Self.jsonResponse(
                    url: url,
                    status: 202,
                    json: """
                    {
                      "eventId": "evt-legacy-1",
                      "requestId": "\(reqId)",
                      "topicId": "topic-legacy-1",
                      "workItemIds": ["work:legacy-1"],
                      "state": "received",
                      "replayed": false
                    }
                    """
                )
            }
            if request.httpMethod == "GET", path == "/v2/dialogue/events" {
                return Self.jsonResponse(url: url, status: 200, json: #"{"items":[],"nextCursor":0}"#)
            }
            return Self.jsonResponse(url: url, status: 404, json: #"{"error":"not_found"}"#)
        }
        defer {
            store.stopCloudDialoguePolling()
            defaults.removePersistentDomain(forName: suiteName)
        }

        let receipt = try await store.delegateToMacInUnifiedTimeline(
            text: "兼容旧版网关发送",
            conversationId: convId,
            requestId: reqId
        ).get()
        store.stopCloudDialoguePolling()

        #expect(receipt.requestId == reqId)
        #expect(receipt.workItemIds == ["work:legacy-1"])
        let recorded = await recorder.all()
        #expect(recorded.count == 2)
        #expect(recorded[0].requestId == reqId)
        #expect(recorded[0].conversationId == convId)
        #expect(recorded[1].requestId == reqId)
        #expect(recorded[1].conversationId == nil)
    }

    // MARK: - 7. Dismissed Terminal Cloud/Mac Cards Persist & Survive Polling / ID Transitions

    @Test @MainActor func dismissedFailedCloudCardStaysHiddenAcrossPollingIdTransitionsAndColdReload() async throws {
        actor PollState {
            var pollCount = 0
            func nextPoll() -> Int {
                pollCount += 1
                return pollCount
            }
        }
        let pollState = PollState()
        let convId = "conv-dismiss-persist"
        let reqFailSub = "550e8400-e29b-41d4-a716-446655440901"
        let reqFresh = "550e8400-e29b-41d4-a716-446655440903"

        let transport: MacGatewayClient.Transport = { request, _ in
            let url = request.url!
            let path = url.path
            if request.httpMethod == "POST", path == "/v2/dialogue/messages" {
                let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]) ?? [:]
                let reqId = body["requestId"] as? String ?? ""
                if reqId == reqFailSub {
                    return Self.jsonResponse(
                        url: url,
                        status: 202,
                        json: """
                        {
                          "eventId": "evt-fail-sub",
                          "requestId": "\(reqFailSub)",
                          "topicId": "topic-fail-sub",
                          "workItemIds": [],
                          "state": "received",
                          "replayed": false,
                          "conversationId": "\(convId)"
                        }
                        """
                    )
                }
                if reqId == reqFresh {
                    return Self.jsonResponse(
                        url: url,
                        status: 202,
                        json: """
                        {
                          "eventId": "evt-fresh-sub",
                          "requestId": "\(reqFresh)",
                          "topicId": "topic-fresh",
                          "workItemIds": ["work:fresh-1"],
                          "state": "received",
                          "replayed": false,
                          "conversationId": "\(convId)"
                        }
                        """
                    )
                }
            }
            if request.httpMethod == "GET", path == "/v2/dialogue/events" {
                let step = await pollState.nextPoll()
                if step == 1 {
                    // Upgrades reqFailSub from `cloud-sub:<reqFailSub>` (directReply failure) to `cloud-work:work:fail-sub-1`
                    // AND upgrades `cloud-work:topic:topic-fail-provisional` to `cloud-work:work:fail-provisional-1`.
                    return Self.jsonResponse(
                        url: url,
                        status: 200,
                        json: """
                        {
                          "items": [
                            {
                              "seq": 10,
                              "id": "evt-fail-sub-upgrade",
                              "kind": "task_result",
                              "role": "assistant",
                              "text": "云端执行失败：上游超时",
                              "topicId": "topic-fail-sub",
                              "workItemId": "work:fail-sub-1",
                              "outcome": "failed",
                              "causedByRequestId": "\(reqFailSub)",
                              "conversationId": "\(convId)"
                            },
                            {
                              "seq": 11,
                              "id": "evt-fail-topic-upgrade",
                              "kind": "task_result",
                              "role": "assistant",
                              "text": "云端执行失败：节点断开",
                              "topicId": "topic-fail-provisional",
                              "workItemId": "work:fail-provisional-1",
                              "outcome": "failed",
                              "conversationId": "\(convId)"
                            }
                          ],
                          "nextCursor": 11,
                          "conversationId": "\(convId)"
                        }
                        """
                    )
                }
                return Self.jsonResponse(url: url, status: 200, json: #"{"items":[],"nextCursor":11}"#)
            }
            return Self.jsonResponse(url: url, status: 404, json: #"{"error":"not_found"}"#)
        }

        let (store, defaults, suiteName) = try makeTestStore(suiteSuffix: "DismissFailedPersist", transport: transport)
        defer {
            store.stopCloudDialoguePolling()
            defaults.removePersistentDomain(forName: suiteName)
        }

        // 1. Send a delegation whose receipt initially has no workItemIds, then receives a failed directReply
        //    so it renders as `cloud-sub:<reqFailSub>` with badge `.failed`.
        _ = try await store.delegateInUnifiedTimeline(
            to: .cloud,
            text: "帮我在云端跑构建",
            conversationId: convId,
            requestId: reqFailSub
        ).get()
        store.stopCloudDialoguePolling()

        let initialEventsJSON = """
        {
          "items": [
            {
              "seq": 1,
              "id": "evt-direct-fail",
              "kind": "assistant_reply",
              "role": "assistant",
              "text": "云端执行失败：上游超时",
              "topicId": "topic-fail-sub",
              "outcome": "failed",
              "causedByRequestId": "\(reqFailSub)",
              "conversationId": "\(convId)"
            },
            {
              "seq": 2,
              "id": "evt-provisional-fail",
              "kind": "task_result",
              "role": "assistant",
              "text": "云端执行失败：节点断开",
              "topicId": "topic-fail-provisional",
              "outcome": "failed",
              "conversationId": "\(convId)"
            },
            {
              "seq": 3,
              "id": "evt-still-running",
              "kind": "process_event",
              "role": "system",
              "text": "正在执行中…",
              "topicId": "topic-running",
              "workItemId": "work:active-1",
              "conversationId": "\(convId)"
            }
          ],
          "nextCursor": 3,
          "conversationId": "\(convId)"
        }
        """
        store.ingestCloudDialogueEventsPage(
            try JSONDecoder().decode(MacGatewayCloudDialogueEventsPage.self, from: Data(initialEventsJSON.utf8)),
            requestedAfter: 0
        )
        store.persistCloudDialogueState(immediately: true)

        let beforeDismiss = store.allUnifiedDelegatedRuns(for: convId)
        let subFailedRun = try #require(beforeDismiss.first(where: { $0.id == "cloud-sub:\(reqFailSub)" }))
        let topicFailedRun = try #require(beforeDismiss.first(where: { $0.id == "cloud-work:topic:topic-fail-provisional" }))
        let runningRun = try #require(beforeDismiss.first(where: { $0.workItemId == "work:active-1" }))

        #expect(subFailedRun.badge == .failed && subFailedRun.canDismissCard)
        #expect(topicFailedRun.badge == .failed && topicFailedRun.canDismissCard)
        #expect(runningRun.badge == .running && !runningRun.canDismissCard)

        // Active / non-terminal cards MUST reject dismissal.
        #expect(store.dismissUnifiedDelegatedRun(runningRun) == false)

        // Dismiss both terminal failed cards.
        #expect(store.dismissUnifiedDelegatedRun(subFailedRun) == true)
        #expect(store.dismissUnifiedDelegatedRun(topicFailedRun) == true)

        let afterDismiss = store.allUnifiedDelegatedRuns(for: convId)
        #expect(afterDismiss.map(\.workItemId) == ["work:active-1"])

        // 2. Poll receives upgraded task_result events (`sub:` -> `work:fail-sub-1`, and `topic:` -> `work:fail-provisional-1`).
        //    Neither dismissed card may resurrect.
        _ = try await store.pollCloudDialogueEvents(reconcileSubmissions: false).get()
        let afterPoll = store.allUnifiedDelegatedRuns(for: convId)
        #expect(afterPoll.map(\.workItemId) == ["work:active-1"])
        #expect(!afterPoll.contains(where: { $0.requestId == reqFailSub || $0.workItemId == "work:fail-sub-1" }))
        #expect(!afterPoll.contains(where: { $0.workItemId == "work:fail-provisional-1" }))

        // 3. Cold reload: fresh MacGatewayStore backed by the same UserDefaults restores dismissed state.
        let reloadedStore = MacGatewayStore(
            defaults: defaults,
            biometricAuthenticator: AlwaysPassBiometricAuth(),
            isApplicationForeground: { true }
        )
        let reloadedConnection = try #require(store.connection)
        let reloadedClient = MacGatewayClient(
            addrs: reloadedConnection.addrs,
            port: reloadedConnection.port,
            fingerprint: reloadedConnection.fingerprint,
            token: "tok-stage2b",
            transport: transport
        )
        reloadedStore.configureForTesting(connection: reloadedConnection, client: reloadedClient)
        defer { reloadedStore.stopCloudDialoguePolling() }

        let afterReload = reloadedStore.allUnifiedDelegatedRuns(for: convId)
        #expect(afterReload.map(\.workItemId) == ["work:active-1"])
        #expect(!afterReload.contains(where: { $0.requestId == reqFailSub || $0.workItemId == "work:fail-sub-1" }))
        #expect(!afterReload.contains(where: { $0.workItemId == "work:fail-provisional-1" }))

        // 4. A brand-new delegation in the same conversation still appears normally.
        _ = try await reloadedStore.delegateInUnifiedTimeline(
            to: .cloud,
            text: "重新发起一个新任务",
            conversationId: convId,
            requestId: reqFresh
        ).get()
        reloadedStore.stopCloudDialoguePolling()

        let withFreshRun = reloadedStore.allUnifiedDelegatedRuns(for: convId)
        #expect(withFreshRun.contains(where: { $0.requestId == reqFresh && $0.workItemId == "work:fresh-1" }))
        #expect(!withFreshRun.contains(where: { $0.requestId == reqFailSub || $0.workItemId == "work:fail-sub-1" }))
        #expect(!withFreshRun.contains(where: { $0.workItemId == "work:fail-provisional-1" }))
    }

    @Test @MainActor func dismissingOneWorkItemKeepsItsSiblingVisibleWhenItFinishes() async throws {
        let conversationId = "conv-dismiss-batch"
        let requestId = "550e8400-e29b-41d4-a716-446655440904"
        let transport: MacGatewayClient.Transport = { request, _ in
            let url = try #require(request.url)
            if request.httpMethod == "POST", url.path == "/v2/dialogue/messages" {
                return Self.jsonResponse(url: url, status: 202, json: """
                    {"eventId":"batch-input","requestId":"\(requestId)","topicId":"batch-topic",
                     "workItemIds":["work:a","work:b"],"state":"received","replayed":false}
                    """)
            }
            return Self.jsonResponse(url: url, status: 404, json: #"{"error":"not_found"}"#)
        }
        let (store, defaults, suiteName) = try makeTestStore(suiteSuffix: "DismissBatch", transport: transport)
        defer {
            store.stopCloudDialoguePolling()
            defaults.removePersistentDomain(forName: suiteName)
        }
        _ = try await store.delegateInUnifiedTimeline(
            to: .cloud, text: "并行执行两个任务", conversationId: conversationId, requestId: requestId
        ).get()
        store.stopCloudDialoguePolling()

        for (index, workItemId) in ["work:a", "work:b"].enumerated() {
            let seq = index + 1
            let json = """
                {"items":[{"seq":\(seq),"id":"result:\(workItemId)","kind":"task_result","role":"assistant",
                 "text":"失败","topicId":"batch-topic","workItemId":"\(workItemId)","outcome":"failed",
                 "causedByRequestId":"\(requestId)","conversationId":"\(conversationId)"}],"nextCursor":\(seq)}
                """
            let page = try JSONDecoder().decode(MacGatewayCloudDialogueEventsPage.self, from: Data(json.utf8))
            store.ingestCloudDialogueEventsPage(page, requestedAfter: Int64(index))
            if index == 0 {
                let first = try #require(store.allUnifiedDelegatedRuns(for: conversationId).first { $0.workItemId == workItemId })
                #expect(store.dismissUnifiedDelegatedRun(first))
            }
        }
        #expect(store.allUnifiedDelegatedRuns(for: conversationId).map(\.workItemId) == ["work:b"])
    }

    @Test @MainActor func dismissedMacSlotCardPersistsPerSlotAndBoundedPruningPreservesReferencedKeys() async throws {
        let convId = "conv-dismiss-mac-slot"
        let transport: MacGatewayClient.Transport = { request, _ in
            let url = request.url!
            if request.httpMethod == "GET", url.path == "/v2/dialogue/events" {
                return Self.jsonResponse(url: url, status: 200, json: #"{"items":[],"nextCursor":1}"#)
            }
            return Self.jsonResponse(url: url, status: 404, json: #"{"error":"not_found"}"#)
        }
        let (store, defaults, suiteName) = try makeTestStore(suiteSuffix: "DismissMacSlot", transport: transport)
        defer {
            store.stopCloudDialoguePolling()
            store.macSlot?.stopCloudDialoguePolling()
            defaults.removePersistentDomain(forName: suiteName)
        }

        let macConnection = MacGatewayConnection(
            gatewayId: "gw-mac-slot",
            name: "Office Mac Studio",
            addrs: ["127.0.0.1"],
            port: 9444,
            fingerprint: "fp-mac-slot",
            deviceId: "ios-mac-slot",
            role: .mac
        )
        let macClient = MacGatewayClient(
            addrs: macConnection.addrs,
            port: macConnection.port,
            fingerprint: macConnection.fingerprint,
            token: "tok-mac-slot",
            transport: transport
        )
        store.configureForTesting(role: .mac, connection: macConnection, client: macClient)

        let macFailedJSON = """
        {
          "items": [
            {
              "seq": 1,
              "id": "evt-mac-fail-1",
              "kind": "task_result",
              "role": "assistant",
              "text": "Mac 执行失败：命令退出码 1",
              "topicId": "topic-mac-1",
              "workItemId": "work:mac-fail-1",
              "outcome": "failed",
              "conversationId": "\(convId)"
            }
          ],
          "nextCursor": 1,
          "conversationId": "\(convId)"
        }
        """
        let macSlot = store.slot(for: .mac)
        macSlot.ingestCloudDialogueEventsPage(
            try JSONDecoder().decode(MacGatewayCloudDialogueEventsPage.self, from: Data(macFailedJSON.utf8)),
            requestedAfter: 0
        )
        macSlot.persistCloudDialogueState(immediately: true)

        let macRun = try #require(store.allUnifiedDelegatedRuns(for: convId).first(where: { $0.endpointRole == .mac }))
        #expect(macRun.id == "mac-work:work:mac-fail-1" && macRun.canDismissCard)

        // Dismiss via the root store; dismissal must route to & persist on macSlot.
        #expect(store.dismissUnifiedDelegatedRun(macRun) == true)
        #expect(store.allUnifiedDelegatedRuns(for: convId).isEmpty)

        let reloadedStore = MacGatewayStore(
            defaults: defaults,
            biometricAuthenticator: AlwaysPassBiometricAuth(),
            isApplicationForeground: { true }
        )
        reloadedStore.configureForTesting(role: .mac, connection: macConnection, client: macClient)
        defer { reloadedStore.macSlot?.stopCloudDialoguePolling() }
        #expect(reloadedStore.allUnifiedDelegatedRuns(for: convId).isEmpty)

        // Verify bounded cleanup keeps active-reference dismissed keys while trimming stale unreferenced keys.
        let referencedProgress = MacGatewayCloudDialogueWorkItemProgress(
            workItemId: "work:still-present",
            topicId: "topic-present",
            statusLine: "失败",
            processEventCount: 1,
            lastEventSeq: 1,
            outcome: .failed
        )
        let staleKeys = (0..<300).map { "cloud-work:work:stale-\($0)" }
        let bounded = MacGatewayStore.boundedDismissedUnifiedRunIds(
            ["cloud-work:work:still-present"] + staleKeys,
            submissions: [],
            progressByWorkItem: ["work:still-present": referencedProgress],
            events: [],
            maxCount: 32
        )
        #expect(bounded.count == 32)
        #expect(bounded.contains("cloud-work:work:still-present"))
        #expect(bounded.last == "cloud-work:work:stale-299")
    }

    @Test func unifiedTimelineAssistantNameFormatsSourceAndSplitsStandaloneApprovals() {
        #expect(ChatAgentName.displayLabel(base: "赵匡胤", sourceSuffix: nil) == "赵匡胤")
        #expect(ChatAgentName.displayLabel(base: "赵匡胤", sourceSuffix: MacGatewayEndpointRole.cloud.assistantSourceSuffix) == "赵匡胤·云端")
        #expect(ChatAgentName.displayLabel(base: "赵匡胤", sourceSuffix: MacGatewayEndpointRole.mac.assistantSourceSuffix) == "赵匡胤·Mac")
        #expect(ChatAgentName.displayLabel(base: "   ", sourceSuffix: MacGatewayEndpointRole.cloud.assistantSourceSuffix) == "\(AgentSoulStore.defaultDisplayName)·云端")

        let attachedApproval = MacGatewayApprovalCardItem(
            sessionKey: "s1",
            toolCallId: "tc-attached",
            tool: "write_file",
            summary: "修改配置",
            detail: nil,
            diffPreview: nil,
            targetDeviceName: "Mac",
            highRisk: false,
            requiresLocalApproval: false,
            riskLevel: nil,
            workItemId: "work:1",
            conversationId: "conv-1",
            endpointRole: .mac
        )
        let standaloneApproval = MacGatewayApprovalCardItem(
            sessionKey: "s2",
            toolCallId: "tc-standalone",
            tool: "run_shell",
            summary: "独立待审批",
            detail: nil,
            diffPreview: nil,
            targetDeviceName: "云端",
            highRisk: false,
            requiresLocalApproval: false,
            riskLevel: nil,
            workItemId: nil,
            conversationId: "conv-1",
            endpointRole: .cloud
        )
        let run = MacDelegatedTimelineRun(
            id: "mac-work:work:1",
            endpointRole: .mac,
            endpointName: "Mac",
            requestId: "req-1",
            workItemId: "work:1",
            conversationId: "conv-1",
            promptText: "帮我改一下配置",
            badge: .awaitingMacApproval,
            statusLine: "等待审批",
            resultText: nil,
            sourceAnnotations: [],
            isReceiptUnconfirmed: false,
            isOutcomeUnknown: false,
            pendingApproval: attachedApproval,
            lastError: nil,
            isBusy: false,
            canFollowup: true,
            canStop: true,
            sortSeq: 1
        )

        let projection = UnifiedDelegatedTimelineProjection.make(
            runs: [run],
            approvals: [attachedApproval, standaloneApproval]
        )
        #expect(projection.runs.count == 1)
        #expect(projection.standalone.map(\.id) == [standaloneApproval.id])
    }

    @Test @MainActor func unifiedDelegatedRunsStayChronologicalOldestFirstAcrossDirectRepliesAndInflightSubmissions() async throws {
        let convId = "conv-order-chronological"
        let reqFirst = "550e8400-e29b-41d4-a716-446655441001"
        let reqSecond = "550e8400-e29b-41d4-a716-446655441002"
        let transport: MacGatewayClient.Transport = { request, _ in
            let url = try #require(request.url)
            if request.httpMethod == "POST", url.path == "/v2/dialogue/messages" {
                let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
                if body.contains(reqFirst) {
                    return Self.jsonResponse(url: url, status: 202, json: """
                        {"eventId":"evt-in-1","requestId":"\(reqFirst)","topicId":"topic-1",
                         "workItemIds":[],"state":"received","replayed":false}
                        """)
                }
                if body.contains(reqSecond) {
                    return Self.jsonResponse(url: url, status: 202, json: """
                        {"eventId":"evt-in-2","requestId":"\(reqSecond)","topicId":"topic-2",
                         "workItemIds":[],"state":"received","replayed":false}
                        """)
                }
            }
            return Self.jsonResponse(url: url, status: 200, json: #"{"items":[],"nextCursor":0}"#)
        }
        let (store, defaults, suiteName) = try makeTestStore(suiteSuffix: "ChronologicalOrder", transport: transport)
        defer {
            store.stopCloudDialoguePolling()
            defaults.removePersistentDomain(forName: suiteName)
        }

        // 1. Both inflight (no server events yet): first sent must stay above second sent.
        _ = try await store.delegateInUnifiedTimeline(
            to: .cloud, text: "大宋的白月光", conversationId: convId, requestId: reqFirst
        ).get()
        store.stopCloudDialoguePolling()
        _ = try await store.delegateInUnifiedTimeline(
            to: .cloud, text: "我是说，大宋的白月光是你赵匡胤", conversationId: convId, requestId: reqSecond
        ).get()
        store.stopCloudDialoguePolling()

        let bothInflight = store.allUnifiedDelegatedRuns(for: convId)
        #expect(bothInflight.map(\.promptText) == ["大宋的白月光", "我是说，大宋的白月光是你赵匡胤"])

        // 2. First completes via directReply (seq 10) while second is still inflight awaiting progress.
        let directReplyJSON = """
        {
          "items": [
            {
              "seq": 10,
              "id": "evt-reply-1",
              "kind": "assistant_reply",
              "role": "assistant",
              "text": "论国事，俺的白月光是燕云十六州。",
              "topicId": "topic-1",
              "outcome": "completed",
              "causedByRequestId": "\(reqFirst)",
              "causedByInputId": "evt-in-1",
              "conversationId": "\(convId)"
            }
          ],
          "nextCursor": 10,
          "conversationId": "\(convId)"
        }
        """
        store.ingestCloudDialogueEventsPage(
            try JSONDecoder().decode(MacGatewayCloudDialogueEventsPage.self, from: Data(directReplyJSON.utf8)),
            requestedAfter: 0
        )

        let firstDoneSecondInflight = store.allUnifiedDelegatedRuns(for: convId)
        #expect(firstDoneSecondInflight.map(\.promptText) == ["大宋的白月光", "我是说，大宋的白月光是你赵匡胤"])
        #expect(firstDoneSecondInflight.first?.badge == .completed)
        #expect(firstDoneSecondInflight.last?.badge == .running)

        // 3. Second later progresses as a workItem (seq 12): older directReply (seq 10) still stays above it.
        let secondProgressJSON = """
        {
          "items": [
            {
              "seq": 12,
              "id": "evt-work-2",
              "kind": "process_event",
              "role": "system",
              "text": "云端正在思考…",
              "topicId": "topic-2",
              "workItemId": "work:second-2",
              "causedByRequestId": "\(reqSecond)",
              "conversationId": "\(convId)"
            }
          ],
          "nextCursor": 12,
          "conversationId": "\(convId)"
        }
        """
        store.ingestCloudDialogueEventsPage(
            try JSONDecoder().decode(MacGatewayCloudDialogueEventsPage.self, from: Data(secondProgressJSON.utf8)),
            requestedAfter: 10
        )

        let firstDoneSecondWorkItem = store.allUnifiedDelegatedRuns(for: convId)
        #expect(firstDoneSecondWorkItem.map(\.promptText) == ["大宋的白月光", "我是说，大宋的白月光是你赵匡胤"])
    }

    @Test func composerModelDisplayLabelFollowsSelectedExecutionTarget() {
        // Cloud target displays cloud model or loading/unconfigured label, never local model.
        #expect(
            ChatView.composerModelDisplayLabel(
                isCloudTarget: true, isMacTarget: false,
                cloudModelId: "gpt-5.4-cloud", cloudLoading: false,
                macModelId: nil, localModelId: "local-gpt-4o"
            ) == "gpt-5.4-cloud"
        )
        #expect(
            ChatView.composerModelDisplayLabel(
                isCloudTarget: true, isMacTarget: false,
                cloudModelId: nil, cloudLoading: true,
                macModelId: nil, localModelId: "local-gpt-4o"
            ) == "云端模型…"
        )
        #expect(
            ChatView.composerModelDisplayLabel(
                isCloudTarget: true, isMacTarget: false,
                cloudModelId: "  ", cloudLoading: false,
                macModelId: nil, localModelId: "local-gpt-4o"
            ) == "未配置云端模型"
        )
        // Mac target displays Mac model if available or neutral label, never local model.
        #expect(
            ChatView.composerModelDisplayLabel(
                isCloudTarget: false, isMacTarget: true,
                cloudModelId: "gpt-5.4-cloud", cloudLoading: false,
                macModelId: nil, localModelId: "local-gpt-4o"
            ) == "Mac 端模型"
        )
        // Local target retains local model id.
        #expect(
            ChatView.composerModelDisplayLabel(
                isCloudTarget: false, isMacTarget: false,
                cloudModelId: "gpt-5.4-cloud", cloudLoading: false,
                macModelId: nil, localModelId: "local-gpt-4o"
            ) == "local-gpt-4o"
        )
    }
}

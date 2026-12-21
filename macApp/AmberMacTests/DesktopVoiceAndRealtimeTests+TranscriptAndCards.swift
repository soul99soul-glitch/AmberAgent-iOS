import AVFoundation
import Foundation
import XCTest
@testable import AmberMac

extension DesktopVoiceAndRealtimeTests {
    // MARK: - 10. Realtime Transcript Incremental Merge Reproduction (Distinct/Empty Item IDs & Mismatched turn.done ID)

    func testRealtimeIncrementalUserTranscriptDeltasMergeIntoSingleMessage() async throws {
        let settings = makeSettings()
        let conversation = DesktopConversation(title: "转写增量合并复现")
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conversation]),
            provider: StubTextProvider(),
            initialConversations: [conversation]
        )
        let convID = try XCTUnwrap(workspace.selectedID)
        let sync = try captureChatSyncQueue(workspace)
        func queued(_ message: DesktopMessage) -> Bool {
            sync.defaults.dictionary(forKey: sync.syncKey("chat.pending"))?[message.id.uuidString.lowercased()] != nil
        }
        let creds = CodexRealtimeCredentials(accessToken: "tok", accountId: "acct", providerId: DesktopCodexVoiceAuthSlot.providerId)
        let okResponse = HTTPURLResponse(
            url: CodexRealtimeWireProtocol.makeCreateCallURL(),
            statusCode: 201,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://chatgpt.com/backend-api/codex/realtime/calls/rtc_mac_merge"]
        )!
        let ws = FakeWebSocketConnection()
        let client = CodexRealtimeSignalingClient(
            credentialProvider: StubCredentialProvider(result: .success(creds)),
            httpTransport: StubHTTPTransport(responses: [(Data("v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n".utf8), okResponse)]),
            webSocketConnector: ScriptedWebSocketConnector(outcomes: [.success(ws)])
        )
        let controlled = ControlledDelegationExecutor()
        let transport = DesktopCodexRealtimeVoiceTransport(
            signalingClient: client,
            peerEngine: StubPeerEngine(),
            delegationExecutor: controlled,
            instructions: "测试"
        )
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(),
            speechPlayer: DesktopSpeechPlayer(settings: settings, backend: StubSpeechBackend()),
            transportFactory: { transport }
        )

        await session.startCall(workspace: workspace)
        XCTAssertEqual(session.phase, .listening)

        // Case A: Per-character input_transcript.added with distinct/missing item IDs + turn.done with different turn ID & empty transcript.
        ws.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"u_1","text":"我"}}"#)
        ws.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"u_2","text":"到"}}"#)
        ws.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"u_3","text":"家"}}"#)
        ws.pushIncoming(#"{"type":"input_transcript.added","text":"了"}"#)
        for _ in 0..<50 where session.liveUserTranscript.count < 4 {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(session.liveUserTranscript, "我到家了")

        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"turn_u_final","role":"user","transcript":""}}"#)
        for _ in 0..<50 {
            let users = (workspace.conversations.first(where: { $0.id == convID })?.messages ?? []).filter { $0.role == .user }
            if !users.isEmpty { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let userAfterTurn1 = (workspace.conversations.first(where: { $0.id == convID })?.messages ?? []).filter { $0.role == .user }
        XCTAssertEqual(userAfterTurn1.map(\.text), ["我到家了"])

        // Case B: Distinct item IDs on output_transcript.added + turn.done(assistant) with mismatched turn ID & empty transcript.
        ws.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"a_1","text":"欢迎"}}"#)
        ws.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"a_2","text":"回家"}}"#)
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"turn_a_final","role":"assistant","transcript":""}}"#)
        for _ in 0..<50 {
            let assistants = (workspace.conversations.first(where: { $0.id == convID })?.messages ?? []).filter { $0.role == .assistant }
            if !assistants.isEmpty { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let assistantAfterTurn1 = (workspace.conversations.first(where: { $0.id == convID })?.messages ?? []).filter { $0.role == .assistant }
        XCTAssertEqual(assistantAfterTurn1.map(\.text), ["欢迎回家"])
        XCTAssertTrue((userAfterTurn1 + assistantAfterTurn1).allSatisfy { $0.createdAt != nil && queued($0) })

        // Case C: Delegation starts mid-deltas (distinct item IDs), then turn.done(user) arrives with different turn ID -> must update in-place, no duplicate!
        ws.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"u_10","text":"查一下"}}"#)
        ws.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"u_11","text":"日程"}}"#)
        ws.pushIncoming(#"{"type":"delegation.created","item":{"id":"del_merge_1","type":"delegation","target":"client","content":[{"type":"input_text","text":"查一下日程"}]}}"#)
        for _ in 0..<50 where !controlled.isWaiting {
            try await Task.sleep(for: .milliseconds(15))
        }
        let provisional = try XCTUnwrap(workspace.selectedConversation?.messages.last { $0.isProvisionalVoiceTranscript })
        XCTAssertFalse(queued(provisional))
        XCTAssertNil(DesktopChatSyncMessage.upload(provisional, botID: nil, name: "Mac"))
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"turn_u_del","role":"user","transcript":"查一下日程"}}"#)
        try await Task.sleep(for: .milliseconds(40))
        let usersAfterDelegation = (workspace.conversations.first(where: { $0.id == convID })?.messages ?? []).filter { $0.role == .user && !$0.isHiddenFromTimeline }
        XCTAssertEqual(usersAfterDelegation.map(\.text), ["我到家了", "查一下日程"])
        let final = try XCTUnwrap(usersAfterDelegation.last)
        XCTAssertEqual(final.id, provisional.id)
        XCTAssertFalse(final.isProvisionalVoiceTranscript)
        XCTAssertTrue(queued(final))

        controlled.complete(with: CodexRealtimeDelegationOutcome(text: "今天无会议。", producedVisibleTimelineReply: false))
        session.endCall()

        // Case D: Unfinished deltas when hanging up flush as 1 single merged user message, never N 1-char bubbles.
        let ws2 = FakeWebSocketConnection()
        let client2 = CodexRealtimeSignalingClient(
            credentialProvider: StubCredentialProvider(result: .success(creds)),
            httpTransport: StubHTTPTransport(responses: [(Data("v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n".utf8), okResponse)]),
            webSocketConnector: ScriptedWebSocketConnector(outcomes: [.success(ws2)])
        )
        let transport2 = DesktopCodexRealtimeVoiceTransport(
            signalingClient: client2,
            peerEngine: StubPeerEngine(),
            delegationExecutor: ControlledDelegationExecutor(),
            instructions: "测试"
        )
        let conv2 = DesktopConversation(title: "挂断合并测试")
        let workspace2 = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conv2]),
            provider: StubTextProvider(),
            initialConversations: [conv2]
        )
        let conv2ID = try XCTUnwrap(workspace2.selectedID)
        let session2 = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(),
            speechPlayer: DesktopSpeechPlayer(settings: settings, backend: StubSpeechBackend()),
            transportFactory: { transport2 }
        )
        await session2.startCall(workspace: workspace2)
        // No user.done arrives for this exchange; the next input must start a fresh turn.
        ws2.pushIncoming(#"{"type":"input_transcript.added","text":"到家"}"#)
        ws2.pushIncoming(#"{"type":"turn.done","turn":{"id":"again_a1","role":"assistant","transcript":"欢迎回来"}}"#)
        for (idx, ch) in ["进", "屋", "了", "好", "再", "见"].enumerated() {
            ws2.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"frag_\#(idx)","text":"\#(ch)"}}"#)
        }
        for _ in 0..<50 where session2.liveUserTranscript != "进屋了好再见" {
            try await Task.sleep(for: .milliseconds(15))
        }
        session2.endCall()
        let flushedUsers = (workspace2.conversations.first(where: { $0.id == conv2ID })?.messages ?? []).filter { $0.role == .user }
        XCTAssertEqual(flushedUsers.map(\.text), ["到家", "进屋了好再见"])
    }

    // MARK: - 11. Voice Call Card Roll-up, Delegation Reply Bubble, Detail Entries, Context & Reconnect

    func testMacAndIOSCallCardsShareMetadataAndLegacyMacCardsStillOpen() throws {
        func card(kind: String, previewKey: String, speakerKey: String) throws -> DesktopMessage {
            let preview = try JSONSerialization.data(withJSONObject: [[speakerKey: "user", "text": "你好"]])
            let metadata = ["amber.voice_call_id": "shared-call", "amber.voice_call_kind": kind,
                            "amber.voice_call_duration_seconds": "12", "amber.voice_call_turn_count": "1",
                            previewKey: String(decoding: preview, as: UTF8.self)]
            let json = try JSONSerialization.data(withJSONObject: ["parts": [["type": "text", "metadata": metadata]]])
            return DesktopMessage(role: .assistant, text: "📞 语音通话 · 00:12", canonicalJSON: String(decoding: json, as: UTF8.self))
        }

        let ios = try card(kind: "summary_card", previewKey: "amber.voice_call_preview_lines", speakerKey: "speaker")
        let legacy = try card(kind: "summary", previewKey: "amber.voice_call_preview", speakerKey: "role")
        let summary = try XCTUnwrap(ios.voiceCallSummary)
        XCTAssertEqual(legacy.voiceCallSummary, summary)
        XCTAssertEqual(summary.digest.digestStatus, .idle)
        XCTAssertEqual(summary.digest.heading, "语音通话")
        XCTAssertEqual(summary.previewLines, [DesktopVoiceCallPreviewLine(role: .user, text: "你好")])
        let written = DesktopMessage.voiceCallSummaryMessage(summary: summary)
        let data = Data(try XCTUnwrap(written.canonicalJSON).utf8)
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let parts = try XCTUnwrap(root["parts"] as? [[String: Any]])
        let metadata = try XCTUnwrap(parts.first?["metadata"] as? [String: String])
        XCTAssertEqual(metadata["amber.voice_call_kind"], "summary_card")
        let preview = Data(try XCTUnwrap(metadata["amber.voice_call_preview_lines"]).utf8)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: preview) as? [[String: String]], [["speaker": "user", "text": "你好"]])
    }

    func testReplacingCanonicalJSONUpdatesVoiceCallVisibility() throws {
        var message = DesktopMessage(role: .assistant, text: "你好")
        message.markVoiceCallTranscript(callID: "call-a")
        XCTAssertEqual(message.voiceCallTranscriptID, "call-a")
        let saved = try JSONEncoder().encode(message)
        message = try JSONDecoder().decode(DesktopMessage.self, from: saved)
        XCTAssertEqual(message.voiceCallTranscriptID, "call-a")
        message.canonicalJSON = #"{"parts":[{"type":"text","text":"amber.voice_call_id"}]}"#
        XCTAssertFalse(message.isVoiceCallTranscript)
        message.canonicalJSON = nil
        XCTAssertNil(message.voiceCallSummary)
    }

    func testVoiceCallCardRollsUpMultiTurnTranscriptsPreservesDelegationAndContext() async throws {
        let settings = makeSettings()
        var config = try XCTUnwrap(settings.selectedProvider)
        config.modelID = "voice-test"
        try settings.saveProvider(config, apiKey: "test-key")
        let minutesProvider = StubTextProvider()
        minutesProvider.response = "# 确认后台进程运行情况\n检查已完成。\n- 后台进程均正常。"
        let legacyUser = DesktopMessage(role: .user, text: "历史旧气泡保持不动")
        let conversation = DesktopConversation(title: "通话卡片验收", messages: [legacyUser])
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conversation]),
            provider: minutesProvider,
            initialConversations: [conversation]
        )
        let convID = try XCTUnwrap(workspace.selectedID)
        let creds = CodexRealtimeCredentials(accessToken: "tok", accountId: "acct", providerId: DesktopCodexVoiceAuthSlot.providerId)
        let okResponse = HTTPURLResponse(
            url: CodexRealtimeWireProtocol.makeCreateCallURL(),
            statusCode: 201,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://chatgpt.com/backend-api/codex/realtime/calls/rtc_mac_card_1"]
        )!
        let ws = FakeWebSocketConnection()
        let client = CodexRealtimeSignalingClient(
            credentialProvider: StubCredentialProvider(result: .success(creds)),
            httpTransport: StubHTTPTransport(responses: [(Data("v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n".utf8), okResponse)]),
            webSocketConnector: ScriptedWebSocketConnector(outcomes: [.success(ws)])
        )
        let controlled = ControlledDelegationExecutor()
        let transport = DesktopCodexRealtimeVoiceTransport(
            signalingClient: client,
            peerEngine: StubPeerEngine(),
            delegationExecutor: controlled,
            instructions: "测试"
        )
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(),
            speechPlayer: DesktopSpeechPlayer(settings: settings, backend: StubSpeechBackend()),
            transportFactory: { transport }
        )

        await session.startCall(workspace: workspace)
        session.elapsedSeconds = 85

        // Turn 1: Ordinary spoken exchange (long text to verify preview truncation vs full detail)
        let longTurn1User = "我刚到家准备整理一下今天开会记下来的五个重点事项，另外晚上还想顺便确认一下明早的航班时间"
        ws.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"c1_u1","text":"我刚到家"}}"#)
        ws.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"a1","text":"欢迎回家"}}"#)
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"c1_ta1","role":"assistant","transcript":"欢迎回家，你想先整理哪一项？"}}"#)
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"c1_tu1","role":"user","transcript":"\#(longTurn1User)"}}"#)

        // Turn 2: Delegation producing a formal visible main-brain reply bubble
        ws.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"c1_u2","text":"帮我查下终端状态"}}"#)
        ws.pushIncoming(#"{"type":"delegation.created","item":{"id":"del_card_1","type":"delegation","target":"client","content":[{"type":"input_text","text":"查看终端状态"}]}}"#)
        for _ in 0..<50 where !controlled.isWaiting {
            try await Task.sleep(for: .milliseconds(15))
        }
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"c1_tu2","role":"user","transcript":"帮我查下终端状态"}}"#)
        // Simulate main-brain formal reply bubble (NOT tagged as voice transcript)
        if let idx = workspace.conversations.firstIndex(where: { $0.id == convID }) {
            var hiddenTrigger = DesktopMessage(role: .user, text: "查看终端状态")
            try hiddenTrigger.markVoiceDelegation(itemId: "del_card_1")
            let formalReply = DesktopMessage(role: .assistant, text: "【主脑正式回复】所有后台进程运行正常。")
            workspace.conversations[idx].messages.append(hiddenTrigger)
            workspace.conversations[idx].messages.append(formalReply)
        }
        controlled.complete(with: CodexRealtimeDelegationOutcome(text: "所有后台进程运行正常。", producedVisibleTimelineReply: true))
        for _ in 0..<50 where session.phase != .listening {
            try await Task.sleep(for: .milliseconds(15))
        }
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"c1_sum","role":"assistant","transcript":"看过了，后台都正常。"}}"#)

        // Turn 3: Final spoken exchange
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"c1_tu3","role":"user","transcript":"好，那先挂了再见"}}"#)
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"c1_ta3","role":"assistant","transcript":"好的，早点休息，拜拜！"}}"#)
        for _ in 0..<50 {
            let msgs = workspace.conversations.first(where: { $0.id == convID })?.messages ?? []
            if msgs.contains(where: { $0.text == "好的，早点休息，拜拜！" }) { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        session.endCall()

        let storedMessages = workspace.conversations.first(where: { $0.id == convID })?.messages ?? []
        let projectedRows = DesktopTranscriptTurnGrouping.projectRows(messages: storedMessages, hidesToolCalls: false).map(\.element)

        // Timeline must contain: legacy bubble + formal main-brain reply bubble + exactly 1 voice call card.
        // Spoken turns must NOT appear as flat bubbles.
        XCTAssertEqual(projectedRows.count, 3)
        XCTAssertEqual(projectedRows[0].text, "历史旧气泡保持不动")
        XCTAssertEqual(projectedRows[1].text, "【主脑正式回复】所有后台进程运行正常。")
        XCTAssertFalse(projectedRows[1].isVoiceCallSummary)
        XCTAssertFalse(projectedRows[1].isVoiceCallTranscript)

        let cardSummary = try XCTUnwrap(projectedRows[2].voiceCallSummary)
        XCTAssertEqual(cardSummary.digest.digestStatus, .generating)
        for _ in 0..<100 where workspace.selectedConversation?.messages.last?.voiceCallSummary?.digest.digestStatus == .generating {
            try await Task.sleep(for: .milliseconds(10))
        }
        let finished = try XCTUnwrap(workspace.selectedConversation?.messages.last)
        XCTAssertEqual(finished.id, projectedRows[2].id)
        XCTAssertEqual(finished.voiceCallSummary?.digest.digestStatus, .ready)
        XCTAssertEqual(finished.voiceCallSummary?.digest.keyPoints, ["后台进程均正常。"])
        XCTAssertEqual(cardSummary.durationSeconds, 85)
        XCTAssertEqual(cardSummary.turnCount, 3)
        XCTAssertEqual(cardSummary.previewLines.count, 2)
        XCTAssertEqual(cardSummary.previewLines[0].role, .user)
        XCTAssertTrue(cardSummary.previewLines[0].text.count <= 72)
        XCTAssertEqual(cardSummary.previewLines[1].role, .assistant)
        XCTAssertEqual(cardSummary.previewLines[1].text, "欢迎回家，你想先整理哪一项？")

        // Detail entries contain ALL spoken lines across all 3 turns in chronological order with full untruncated text.
        let detailEntries = DesktopVoiceCallCardModel.transcriptEntries(forCallID: cardSummary.callID, in: storedMessages)
        XCTAssertEqual(detailEntries.map(\.role), [.user, .assistant, .user, .assistant, .user, .assistant])
        XCTAssertEqual(detailEntries.map(\.text), [
            longTurn1User,
            "欢迎回家，你想先整理哪一项？",
            "帮我查下终端状态",
            "看过了，后台都正常。",
            "好，那先挂了再见",
            "好的，早点休息，拜拜！"
        ])

        // Follow-up text conversation context must still include spoken transcripts and omit synthetic summary marker.
        let followupHistory = storedMessages + [DesktopMessage(role: .user, text: "刚才我电话里说的第一件事是什么？")]
        let llmMessages = try workspace.requestMessages(
            followupHistory,
            conversationID: convID,
            configuration: try XCTUnwrap(settings.selectedProvider)
        )
        XCTAssertTrue(llmMessages.contains { $0.role == .user && $0.text == longTurn1User })
        XCTAssertTrue(llmMessages.contains { $0.role == .assistant && $0.text == "看过了，后台都正常。" })
        XCTAssertTrue(llmMessages.contains { $0.role == .assistant && $0.text == "好的，早点休息，拜拜！" })
        XCTAssertFalse(llmMessages.contains { $0.isVoiceCallSummary })

        let nextCallInitialItems = DesktopCodexRealtimePromptBuilder.buildInitialItems(from: storedMessages)
        XCTAssertTrue(nextCallInitialItems.contains { $0.text == "好，那先挂了再见" })
        XCTAssertFalse(nextCallInitialItems.contains { $0.text.contains("语音通话 ·") })
    }

    func testVoiceCallReconnectMergesIntoSameSummaryCard() async throws {
        let settings = makeSettings()
        let conversation = DesktopConversation(title: "断线重连同卡测试")
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conversation]),
            provider: StubTextProvider(),
            initialConversations: [conversation]
        )
        let convID = try XCTUnwrap(workspace.selectedID)
        let creds = CodexRealtimeCredentials(accessToken: "tok", accountId: "acct", providerId: DesktopCodexVoiceAuthSlot.providerId)
        let okResponse = HTTPURLResponse(
            url: CodexRealtimeWireProtocol.makeCreateCallURL(),
            statusCode: 201,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://chatgpt.com/backend-api/codex/realtime/calls/rtc_mac_reconn"]
        )!

        let wsQueue = [FakeWebSocketConnection(), FakeWebSocketConnection()]
        let peerQueue = [StubPeerEngine(), StubPeerEngine()]
        var createdIdx = 0

        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(),
            speechPlayer: DesktopSpeechPlayer(settings: settings, backend: StubSpeechBackend()),
            transportFactory: {
                let idx = createdIdx
                createdIdx += 1
                let client = CodexRealtimeSignalingClient(
                    credentialProvider: StubCredentialProvider(result: .success(creds)),
                    httpTransport: StubHTTPTransport(responses: [(Data("v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n".utf8), okResponse)]),
                    webSocketConnector: ScriptedWebSocketConnector(outcomes: [.success(wsQueue[idx])])
                )
                return DesktopCodexRealtimeVoiceTransport(
                    signalingClient: client,
                    peerEngine: peerQueue[idx],
                    delegationExecutor: ControlledDelegationExecutor(),
                    instructions: "测试"
                )
            }
        )

        // First leg of call
        await session.startCall(workspace: workspace)
        session.elapsedSeconds = 20
        wsQueue[0].pushIncoming(#"{"type":"turn.done","turn":{"id":"r1_u1","role":"user","transcript":"断线前第一句"}}"#)
        wsQueue[0].pushIncoming(#"{"type":"turn.done","turn":{"id":"r1_a1","role":"assistant","transcript":"收到第一句"}}"#)
        for _ in 0..<50 {
            let msgs = workspace.conversations.first(where: { $0.id == convID })?.messages ?? []
            if msgs.contains(where: { $0.text == "收到第一句" }) { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        // Unexpected disconnect
        peerQueue[0].onConnectionLost?("网络连接已断开")
        XCTAssertEqual(session.phase, .failed)
        let disconnectedRows = DesktopTranscriptTurnGrouping.projectRows(
            messages: workspace.selectedConversation?.messages ?? [], hidesToolCalls: false
        )
        let disconnectedCard = try XCTUnwrap(disconnectedRows.first?.element.voiceCallSummary)

        // Reconnect via retryLastCall() -> must keep the same callID and single summary card
        await session.retryLastCall()
        XCTAssertEqual(session.phase, .listening)
        XCTAssertEqual(session.activeCallID, disconnectedCard.callID)
        XCTAssertTrue(DesktopTranscriptTurnGrouping.projectRows(
            messages: workspace.selectedConversation?.messages ?? [], hidesToolCalls: false,
            activeVoiceCallID: session.activeCallID
        ).isEmpty)
        session.elapsedSeconds += 15
        wsQueue[1].pushIncoming(#"{"type":"turn.done","turn":{"id":"r2_u2","role":"user","transcript":"重连后第二句"}}"#)
        wsQueue[1].pushIncoming(#"{"type":"turn.done","turn":{"id":"r2_a2","role":"assistant","transcript":"收到第二句"}}"#)
        for _ in 0..<50 {
            let msgs = workspace.conversations.first(where: { $0.id == convID })?.messages ?? []
            if msgs.contains(where: { $0.text == "收到第二句" }) { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        session.endCall()

        let stored = workspace.conversations.first(where: { $0.id == convID })?.messages ?? []
        let projected = DesktopTranscriptTurnGrouping.projectRows(messages: stored, hidesToolCalls: false).map(\.element)
        let cards = projected.compactMap(\.voiceCallSummary)
        XCTAssertEqual(cards.count, 1, "Reconnected call must roll up into a single call card")
        let card = try XCTUnwrap(cards.first)
        XCTAssertEqual(card.durationSeconds, 35)
        XCTAssertEqual(card.turnCount, 2)

        let entries = DesktopVoiceCallCardModel.transcriptEntries(forCallID: card.callID, in: stored)
        XCTAssertEqual(entries.map(\.text), ["断线前第一句", "收到第一句", "重连后第二句", "收到第二句"])
    }

    #if !AMBER_MAC_PREVIEW
    func testVoiceCallTranscriptsAndSummaryCardSurviveKMPReload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = DesktopKMPConversationStorage(directory: directory)
        let callID = "call-kmp-roundtrip-1"

        let conversation = DesktopConversation(title: "KMP 通话卡片持久化")
        let savedInitial = try await storage.save(conversation)
        let workspace = DesktopWorkspace(
            settings: makeSettings(),
            storage: storage,
            provider: StubTextProvider(),
            initialConversations: [savedInitial]
        )
        let u1 = workspace.appendRealtimeVoiceTranscriptMessage(role: .user, text: "帮我", callID: callID, in: savedInitial.id)
        workspace.updateRealtimeVoiceTranscriptMessage(id: try XCTUnwrap(u1), text: "帮我记一下明天九点开会", in: savedInitial.id)
        workspace.appendRealtimeVoiceTranscriptMessage(role: .assistant, text: "好的，已经记下了。", callID: callID, in: savedInitial.id)
        workspace.appendVoiceCallSummaryMarker(callID: callID, durationSeconds: 42, turnCount: 1, in: savedInitial.id)
        await workspace.persistence?.value

        let loaded = try await DesktopKMPConversationStorage(directory: directory).load(savedInitial.id)
        let reloaded = try XCTUnwrap(loaded)
        let rows = DesktopTranscriptTurnGrouping.projectRows(messages: reloaded.messages, hidesToolCalls: false).map(\.element)
        XCTAssertEqual(rows.count, 1)
        let summary = try XCTUnwrap(rows.first?.voiceCallSummary)
        XCTAssertEqual(summary.callID, callID)
        XCTAssertEqual(summary.durationSeconds, 42)
        XCTAssertEqual(summary.turnCount, 1)
        XCTAssertEqual(summary.previewLines.map(\.text), ["帮我记一下明天九点开会", "好的，已经记下了。"])

        let entries = DesktopVoiceCallCardModel.transcriptEntries(forCallID: callID, in: reloaded.messages)
        XCTAssertEqual(entries.map(\.role), [.user, .assistant])
        XCTAssertEqual(entries.map(\.text), ["帮我记一下明天九点开会", "好的，已经记下了。"])
    }
    #endif
}

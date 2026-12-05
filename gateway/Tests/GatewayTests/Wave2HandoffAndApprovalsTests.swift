import XCTest
@testable import GatewayCore

final class Wave2HandoffAndApprovalsTests: XCTestCase {
    func testHandoffStoreIsolationTtlAndDeleteAuthorization() throws {
        var nowMs: Int64 = 1_765_000_000_000
        let store = HandoffStore(clockMs: { nowMs }, maxItems: 32, ttlSeconds: 900)

        let createRes = store.create(
            sourceDeviceId: "ios-1",
            sourceDeviceName: "iPhone 18",
            sourcePlatform: "ios",
            request: HandoffCreateRequest(
                conversationId: "conv-42",
                host: "mac",
                title: "继续写文档",
                summary: "在手机上列好了提纲，切到 Mac 继续写正文",
                recentMessages: [
                    HandoffRecentMessage(role: "user", text: "帮我整理发布说明"),
                    HandoffRecentMessage(role: "assistant", text: "已列出 3 个章节"),
                ],
                targetDeviceId: "mac-1"
            )
        )

        guard case .created(let item) = createRes else {
            return XCTFail("Expected created handoff item, got \(createRes)")
        }
        XCTAssertEqual(item.sourceDeviceId, "ios-1")
        XCTAssertEqual(item.expiresAtMs, nowMs + 900_000)
        XCTAssertEqual(item.recentMessages.count, 2)

        // Target Mac sees it
        let macList = store.listLatestForTarget(deviceId: "mac-1", platform: "macos", sinceMs: 0)
        XCTAssertEqual(macList.items.map(\.id), [item.id])

        // Unrelated Android device cannot see or delete it
        let androidList = store.listLatestForTarget(deviceId: "android-1", platform: "android", sinceMs: 0)
        XCTAssertTrue(androidList.items.isEmpty)
        XCTAssertFalse(store.delete(id: item.id, deviceId: "android-1", platform: "android"))

        // Target Mac can delete it
        XCTAssertTrue(store.delete(id: item.id, deviceId: "mac-1", platform: "macos"))
        XCTAssertTrue(store.listLatestForTarget(deviceId: "mac-1", platform: "macos", sinceMs: 0).items.isEmpty)

        // Broadcast handoff expires after 900s TTL
        guard case .created(let broadcast) = store.create(
            sourceDeviceId: "ios-1",
            sourceDeviceName: "iPhone 18",
            sourcePlatform: "ios",
            request: HandoffCreateRequest(host: "cloud", summary: "广播接力")
        ) else {
            return XCTFail("Expected broadcast handoff")
        }
        XCTAssertEqual(store.listLatestForTarget(deviceId: "mac-1", platform: "macos").items.map(\.id), [broadcast.id])
        XCTAssertTrue(store.listLatestForTarget(deviceId: "ios-1", platform: "ios").items.isEmpty)

        nowMs += 900_000
        XCTAssertTrue(store.listLatestForTarget(deviceId: "mac-1", platform: "macos").items.isEmpty)
    }

    func testAmberControlApprovalsActionRoundTrip() throws {
        let req = AmberControl.Request(
            action: .resolveApproval,
            deviceName: "iPhone 18",
            deviceId: "ios-1",
            rawBody: #"{"decision":"approve"}"#,
            approvalId: "apr_test_123"
        )
        let data = try GatewayJSON.encoder().encode(req)
        let decoded = try GatewayJSON.decoder().decode(AmberControl.Request.self, from: data)
        XCTAssertEqual(decoded.action, .resolveApproval)
        XCTAssertEqual(decoded.approvalId, "apr_test_123")
        XCTAssertEqual(decoded.rawBody, #"{"decision":"approve"}"#)
    }

    func testHandoffContinuityPacketRedactionBoundsAndLegacyCompatibility() throws {
        let nowMs: Int64 = 1_796_400_000_000
        let store = HandoffStore(clockMs: { nowMs })

        // Legacy payload without `continuity` still decodes cleanly
        let legacyJSON = #"{"host":"mac","summary":"旧版接力摘要","recentMessages":[{"role":"user","text":"继续"}]}"#
        let legacyReq = try JSONDecoder().decode(HandoffCreateRequest.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacyReq.continuity)
        let cloudPacket = #"{"toolSummaries":[{"toolName":"test","status":"completed","summary":"ok"}]}"#
        let compatiblePacket = try JSONDecoder().decode(HandoffContinuityPacket.self, from: Data(cloudPacket.utf8))
        XCTAssertEqual(compatiblePacket.toolSummaries.first?.timestampMs, 0)
        let checkpointJSON = #"{"continuity":{"mode":"passive_checkpoint","whatJustHappened":"continue","topicTitle":"topic"}}"#
        let checkpoint = try JSONDecoder().decode(DeviceSessionCheckpointPutRequest.self, from: Data(checkpointJSON.utf8))
        let checkpoints = DeviceCheckpointStore(clockMs: { nowMs })
        guard case .saved(let stored) = checkpoints.upsert(deviceId: "ios-1", deviceName: "iPhone", platform: "ios", request: checkpoint) else {
            return XCTFail("Expected checkpoint with omitted summary to succeed")
        }
        XCTAssertEqual(stored.summary, "continue")
        XCTAssertEqual(stored.title, "topic")
        guard case .created(let legacyItem) = store.create(
            sourceDeviceId: "ios-1",
            sourceDeviceName: "iPhone",
            sourcePlatform: "ios",
            request: legacyReq
        ) else {
            return XCTFail("Expected legacy handoff to succeed")
        }
        XCTAssertNil(legacyItem.continuity)

        // Rich continuity packet with secrets and oversized arrays gets redacted and bounded
        let tools = (0..<8).map { i in
            HandoffToolSummary(toolName: "tool_\(i)", status: "completed", summary: "Bearer secretToken1234567890 ok", timestampMs: nowMs + Int64(i))
        }
        let artifacts = (0..<8).map { i in
            HandoffArtifactRef(id: "art_\(i)", kind: "file", title: "Report \(i)", relayId: "rly_\(i)", mimeType: "text/plain", previewText: "sk-proj-abcdefghijklmnop1234")
        }
        let memories = (0..<8).map { "memory \($0) api_key=supersecretvalue999" }
        let loops = (0..<7).map { "loop \($0)" }
        let longText = String(repeating: "a", count: 750)
        let richReq = HandoffCreateRequest(
            conversationId: "conv-rich",
            host: "mac",
            title: "Plan A 连续性",
            summary: "正在推进跨端连续性开发",
            recentMessages: (0..<10).map { HandoffRecentMessage(role: $0 % 2 == 0 ? "user" : "assistant", text: "msg \($0)") },
            targetDeviceId: "mac-1",
            continuity: HandoffContinuityPacket(
                mode: "explicit_handoff",
                topicTitle: "Plan A",
                whatJustHappened: longText,
                toolSummaries: tools,
                artifactRefs: artifacts,
                workingMemories: memories,
                openLoops: loops,
                memoryRev: 42,
                soulRev: 7,
                activeTaskStatus: "running",
                activeTaskLabel: "执行单元测试"
            )
        )
        let encoded = try JSONEncoder().encode(richReq)
        let decodedReq = try JSONDecoder().decode(HandoffCreateRequest.self, from: encoded)
        guard case .created(let richItem) = store.create(
            sourceDeviceId: "ios-1",
            sourceDeviceName: "iPhone",
            sourcePlatform: "ios",
            request: decodedReq
        ) else {
            return XCTFail("Expected rich handoff to succeed")
        }
        let packet = try XCTUnwrap(richItem.continuity)
        XCTAssertEqual(richItem.recentMessages.count, 10)
        XCTAssertEqual(packet.mode, "explicit_handoff")
        XCTAssertEqual(packet.whatJustHappened.count, 600)
        XCTAssertEqual(packet.toolSummaries.count, 6)
        XCTAssertFalse(packet.toolSummaries[0].summary.contains("secretToken1234567890"))
        XCTAssertEqual(packet.artifactRefs.count, 6)
        XCTAssertFalse((packet.artifactRefs[0].previewText ?? "").contains("sk-proj-"))
        XCTAssertEqual(packet.workingMemories.count, 6)
        XCTAssertFalse(packet.workingMemories[0].contains("supersecretvalue999"))
        XCTAssertEqual(packet.openLoops.count, 5)
        XCTAssertEqual(packet.memoryRev, 42)
        XCTAssertEqual(packet.soulRev, 7)
        XCTAssertEqual(packet.activeTaskStatus, "running")
        XCTAssertEqual(packet.activeTaskLabel, "执行单元测试")
    }

    func testDeviceCheckpointStoreLatestPerDeviceTtlAndExclusion() throws {
        var nowMs: Int64 = 1_796_400_000_000
        let store = DeviceCheckpointStore(clockMs: { nowMs })

        let req1 = DeviceSessionCheckpointPutRequest(
            conversationId: "conv-1",
            title: "第一轮",
            summary: "刚完成需求分析",
            recentMessages: (0..<8).map { HandoffRecentMessage(role: "user", text: "m\($0)") },
            continuity: HandoffContinuityPacket(
                mode: "passive_checkpoint",
                topicTitle: "第一轮",
                whatJustHappened: "分析了协议",
                activeTaskStatus: "idle"
            )
        )
        guard case .saved(let cp1) = store.upsert(deviceId: "mac-1", deviceName: "MacBook", platform: "macos", request: req1) else {
            return XCTFail("Expected checkpoint saved")
        }
        XCTAssertEqual(cp1.recentMessages.count, 6)
        XCTAssertEqual(cp1.expiresAtMs, nowMs + 1_800_000)

        // Second upsert for same device replaces previous snapshot
        nowMs += 5_000
        let req2 = DeviceSessionCheckpointPutRequest(
            conversationId: "conv-2",
            title: "第二轮",
            summary: "正在运行编译",
            continuity: HandoffContinuityPacket(mode: "passive_checkpoint", whatJustHappened: "编译中", activeTaskStatus: "running", activeTaskLabel: "swift test")
        )
        guard case .saved(let cp2) = store.upsert(deviceId: "mac-1", deviceName: "MacBook", platform: "macos", request: req2) else {
            return XCTFail("Expected second checkpoint saved")
        }
        XCTAssertEqual(cp2.conversationId, "conv-2")

        // Self is excluded, peer sees only latest 1
        XCTAssertTrue(store.listOthers(excludingDeviceId: "mac-1").checkpoints.isEmpty)
        let forPhone = store.listOthers(excludingDeviceId: "ios-1")
        XCTAssertEqual(forPhone.checkpoints.count, 1)
        XCTAssertEqual(forPhone.checkpoints.first?.title, "第二轮")
        XCTAssertEqual(forPhone.checkpoints.first?.continuity?.activeTaskStatus, "running")

        // Expires after 30 minutes
        nowMs += 1_800_000
        XCTAssertTrue(store.listOthers(excludingDeviceId: "ios-1").checkpoints.isEmpty)
    }

    func testDeviceEventHubLongPollWakeupAndSSEFormat() async throws {
        let nowMs: Int64 = 1_796_400_000_000
        let hub = DeviceEventHub(clockMs: { nowMs })

        let waitTask = Task {
            await hub.waitForEvents(deviceId: "mac-1", platform: "macos", sinceSeq: 0, waitSeconds: 5)
        }
        try await Task.sleep(for: .milliseconds(60))

        let published = hub.publish(
            type: DeviceEventType.handoffCreated,
            sourceDeviceId: "ios-1",
            sourceDeviceName: "iPhone",
            sourcePlatform: "ios",
            targetDeviceId: "mac-1",
            entityId: "hnd_123",
            payload: ["summary": .string("请继续写文档")]
        )

        let resp = await waitTask.value
        XCTAssertEqual(resp.latestSeq, published.seq)
        XCTAssertEqual(resp.events.count, 1)
        XCTAssertEqual(resp.events.first?.type, DeviceEventType.handoffCreated)
        XCTAssertEqual(resp.events.first?.entityId, "hnd_123")
        XCTAssertEqual(resp.events.first?.payload?["summary"]?.stringValue, "请继续写文档")

        // SSE formatting includes id, event, and JSON data line
        let sseText = String(decoding: DeviceEventHub.formatSSE(resp), as: UTF8.self)
        XCTAssertTrue(sseText.contains("id: \(published.seq)\n"))
        XCTAssertTrue(sseText.contains("event: handoff.created\n"))
        XCTAssertTrue(sseText.contains("data: "))

        // Sender does not receive its own broadcast
        let restarted = DeviceEventHub(clockMs: { nowMs })
        let reset = await restarted.waitForEvents(deviceId: "mac-1", platform: "macos", sinceSeq: published.seq, waitSeconds: 1)
        XCTAssertEqual(reset.latestSeq, 0)
        XCTAssertEqual(String(decoding: DeviceEventHub.formatSSE(reset), as: UTF8.self), ": ping\n\n")

        let selfPoll = hub.poll(deviceId: "ios-1", platform: "ios", sinceSeq: 0)
        XCTAssertTrue(selfPoll.events.isEmpty)
        XCTAssertEqual(selfPoll.latestSeq, published.seq)
    }
}

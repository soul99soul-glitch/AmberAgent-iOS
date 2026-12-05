import XCTest
@testable import iosApp
@preconcurrency import Shared

@MainActor
final class IOSRealtimeContinuityAndTopBarDockTests: XCTestCase {
    func testContinuityStorePersistsRendersBoundedBlockAndConsumesOnce() {
        let suiteName = "test.continuity.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = IOSCrossDeviceContinuityStore(defaults: defaults)
        let convId = "conv-abc-123"
        let packet = IOSHandoffContinuityPacket(
            mode: "explicit_handoff",
            topicTitle: "优化顶栏动效",
            whatJustHappened: "刚在 Mac 完成协议对齐 <script>",
            toolSummaries: [
                IOSHandoffToolSummary(toolName: "xcodebuild", status: "completed", summary: "构建成功", timestampMs: 100)
            ],
            artifactRefs: [
                IOSHandoffArtifactRef(id: "a1", kind: "file", title: "ChatTopBarTrailingDock.swift", previewText: "40pt glass")
            ],
            workingMemories: ["偏好原生液态玻璃"],
            openLoops: ["验证深色主题对比度"],
            memoryRev: 9,
            soulRev: 3,
            activeTaskStatus: "running",
            activeTaskLabel: "运行单测"
        )
        let ctx = PendingCrossDeviceContinuityContext(
            sourceDeviceName: "MacBook Pro",
            sourcePlatform: "macos",
            topicTitle: "优化顶栏动效",
            summary: "刚完成协议对齐",
            recentMessages: [
                IOSHandoffRecentMessage(role: "user", text: "帮我改成 40pt 圆钮"),
                IOSHandoffRecentMessage(role: "assistant", text: "已经按三档配色重构好了")
            ],
            continuity: packet,
            createdAtMs: 1_766_000_000_000,
            consumed: false
        )

        store.save(ctx, for: convId)
        let pending = store.pending(for: convId)
        XCTAssertNotNil(pending)

        let block = pending!.renderSystemContextBlock()
        XCTAssertTrue(block.hasPrefix("<cross-device-continuity>"))
        XCTAssertTrue(block.hasSuffix("</cross-device-continuity>"))
        XCTAssertTrue(block.contains("MacBook Pro"))
        XCTAssertTrue(block.contains("&lt;script&gt;"))
        XCTAssertTrue(block.contains("xcodebuild"))
        XCTAssertTrue(block.contains("偏好原生液态玻璃"))
        XCTAssertTrue(block.contains("验证深色主题对比度"))

        var newer = ctx
        newer.summary = "下一次接续"
        store.save(newer, for: convId)
        store.markConsumed(ctx, for: convId)
        XCTAssertEqual(store.pending(for: convId), newer)
        store.markConsumed(newer, for: convId)
        XCTAssertNil(store.pending(for: convId))
        store.save(newer, for: convId)
        XCTAssertNil(store.pending(for: convId), "Replaying the same handoff must not arm another turn")
    }

    func testContinuityAssemblerBuildsStructuredPacketAndCapsRecentMessages() {
        let now = chatNowLocalDateTime()
        let messages: [UIMessage] = (1...14).map { idx in
            UIMessage(
                id: KotlinUuid.companion.random(),
                role: idx % 2 == 1 ? .user : .assistant,
                parts: [UIMessagePart.Text(text: "第 \(idx) 轮对话内容", metadata: nil)],
                annotations: [],
                createdAt: now,
                finishedAt: now,
                modelId: nil,
                usage: nil,
                translation: nil
            )
        }
        let assembled = IOSCrossDeviceContinuityAssembler.assemble(
            messages: messages,
            title: "跨端测试话题",
            mode: "explicit_handoff",
            pendingTask: "继续检查 iOS 模拟器测试",
            activeTaskStatus: "idle",
            memoryRecords: [],
            openTodos: ["核对 Mac 协议"],
            memoryRev: 5,
            soulRev: 2
        )
        XCTAssertNotNil(assembled)
        XCTAssertEqual(assembled?.recentMessages.count, 10)
        XCTAssertEqual(assembled?.continuity.mode, "explicit_handoff")
        XCTAssertEqual(assembled?.continuity.memoryRev, 5)
        XCTAssertEqual(assembled?.continuity.soulRev, 2)
        XCTAssertTrue(assembled?.continuity.whatJustHappened.contains("第 13 轮对话内容") == true)
        XCTAssertTrue(assembled?.continuity.openLoops.contains("继续检查 iOS 模拟器测试") == true)
        XCTAssertTrue(assembled?.continuity.openLoops.contains("核对 Mac 协议") == true)
    }

    func testFreshCheckpointWithinThreeMinutesSurfacesAsContinuityCandidate() {
        let now = Date(timeIntervalSince1970: 1_766_200_000)
        let nowMs = Int64(now.timeIntervalSince1970 * 1_000)
        let fresh = IOSDeviceSessionCheckpoint(
            deviceId: "mac-1",
            deviceName: "Studio Mac",
            platform: "macos",
            title: "性能排查",
            summary: "正在分析火焰图",
            continuity: IOSHandoffContinuityPacket(
                mode: "passive_checkpoint",
                topicTitle: "性能排查",
                whatJustHappened: "正在分析火焰图",
                activeTaskStatus: "running"
            ),
            updatedAtMs: nowMs - 60_000,
            expiresAtMs: nowMs + 1_740_000
        )
        let stale = IOSDeviceSessionCheckpoint(
            deviceId: "mac-2",
            deviceName: "Old Mac",
            platform: "macos",
            title: "旧任务",
            summary: "很久以前",
            updatedAtMs: nowMs - 240_000,
            expiresAtMs: nowMs + 1_500_000
        )

        let freshCandidate = ChatTopBarDynamicSignalController.resolveContinuityCandidate(
            handoffs: [],
            checkpoints: [fresh],
            relays: [],
            capabilities: [],
            dismissedIDs: [],
            now: now
        )
        XCTAssertEqual(freshCandidate?.sourceDeviceName, "Studio Mac")
        XCTAssertEqual(freshCandidate?.deviceSymbolName, "laptopcomputer")
        XCTAssertEqual(freshCandidate?.isRemoteRunning, true)

        let staleCandidate = ChatTopBarDynamicSignalController.resolveContinuityCandidate(
            handoffs: [],
            checkpoints: [stale],
            relays: [],
            capabilities: [],
            dismissedIDs: [],
            now: now
        )
        XCTAssertNil(staleCandidate)
    }

    func testVoiceCallOver20SecondsProducesAmberWhisperCandidate() {
        let registry = VoiceCallRuntimeRegistry()
        registry.recordCompletedCall(durationSeconds: 15, conversationId: "c1")
        XCTAssertNil(registry.lastCompletedRecapCandidate)

        registry.recordCompletedCall(durationSeconds: 32, conversationId: "c1")
        XCTAssertNotNil(registry.lastCompletedRecapCandidate)

        let whisper = ChatTopBarDynamicSignalController.resolveWhisperCandidate(
            proactiveWhispers: [],
            notices: [],
            voiceRecap: registry.lastCompletedRecapCandidate,
            dismissedIDs: []
        )
        XCTAssertNotNil(whisper)
        XCTAssertTrue(whisper?.title.contains("纪要") == true)
    }
}

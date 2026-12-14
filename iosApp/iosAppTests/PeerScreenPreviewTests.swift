import UIKit
import XCTest
@testable import iosApp

final class PeerScreenPreviewTests: XCTestCase {

    private func makeValidJPEG(width: Int = 360, height: Int = 640) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let img = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return img.jpegData(compressionQuality: 0.65) ?? Data()
    }

    // MARK: - §6 Layout & Docking Geometry

    func testMiniWindowRespectsDefaultWidth45PercentCapAndAutoCollapsesWhenTight() {
        let portraitRect = CGRect(x: 0, y: 56, width: 393, height: 680)
        let computed = PeerScreenPreviewLayout.miniWindowSize(availableRect: portraitRect, frameAspectRatio: 9.0 / 16.0)
        XCTAssertFalse(computed.mustCollapse)
        XCTAssertEqual(computed.size.width, 144)
        XCTAssertLessThanOrEqual(computed.size.height, portraitRect.height * 0.45 + 0.5)

        // Keyboard up / tight landscape available rect -> scales down or auto-collapses
        let keyboardTightRect = CGRect(x: 0, y: 56, width: 393, height: 220)
        let tight = PeerScreenPreviewLayout.miniWindowSize(availableRect: keyboardTightRect, frameAspectRatio: 9.0 / 16.0)
        XCTAssertTrue(tight.mustCollapse)

        // Expanded stays inside available rect with 12 pt margins
        let expanded = PeerScreenPreviewLayout.expandedWindowSize(availableRect: portraitRect, frameAspectRatio: 9.0 / 16.0)
        XCTAssertLessThanOrEqual(expanded.width, portraitRect.width - 24)
        XCTAssertLessThanOrEqual(expanded.height, portraitRect.height - 24)

        // Dragging to left half snaps to leading edge + 12 pt; right half snaps to trailing edge - 12 pt
        let snapLeft = PeerScreenPreviewLayout.snappedOrigin(
            proposedCenter: CGPoint(x: 100, y: 300),
            windowSize: computed.size,
            availableRect: portraitRect
        )
        XCTAssertEqual(snapLeft.edge, .leading)
        XCTAssertEqual(snapLeft.origin.x, 12)

        let snapRight = PeerScreenPreviewLayout.snappedOrigin(
            proposedCenter: CGPoint(x: 320, y: 300),
            windowSize: computed.size,
            availableRect: portraitRect
        )
        XCTAssertEqual(snapRight.edge, .trailing)
        XCTAssertEqual(snapRight.origin.x, portraitRect.maxX - 12 - computed.size.width)
    }

    // MARK: - §6 Controller Lifecycle: Subscribe, Slow-Consumer Coalescing, Collapse, Stop, Switch Conversation

    @MainActor
    func testControllerSubscribeFrameAckCoalescingCollapseStopAndConversationSwitch() async throws {
        actor ControlRecorder {
            var sentFrames: [PeerDirectTextFrame] = []
            var stopCommands: [(deviceId: String, runId: String, convId: String)] = []
            var stopShouldSucceed = true
            func recordFrame(_ f: PeerDirectTextFrame) { sentFrames.append(f) }
            func recordStop(_ d: String, _ r: String, _ c: String) -> Bool {
                stopCommands.append((d, r, c))
                return stopShouldSucceed
            }
            func setStopResult(_ ok: Bool) { stopShouldSucceed = ok }
        }
        let recorder = ControlRecorder()
        let controller = PeerScreenPreviewController()
        controller.configureHandlers(
            sendControlFrame: { _, frame in await recorder.recordFrame(frame) },
            sendStopRunCommand: { d, r, c in await recorder.recordStop(d, r, c) },
            isPeerReadyWithScreen: { _ in true }
        )

        controller.updateVisibility(conversationId: "conv-1", isChatTabVisible: true, isAppForeground: true)
        await controller.attachRemoteRun(
            conversationId: "conv-1",
            targetDeviceId: "phone-b",
            targetDeviceName: "Xiaomi",
            runId: "remote-vd-1",
            invocationId: "11111111-1111-4111-8111-111111111111",
            peerSupportsScreen: true
        )

        let activeStreamId = try XCTUnwrap(controller.binding?.streamId)
        let framesAfterAttach = await recorder.sentFrames
        XCTAssertEqual(framesAfterAttach.count, 1)
        if case .screenSubscribe(let sub) = framesAfterAttach[0] {
            XCTAssertEqual(sub.streamId, activeStreamId)
            XCTAssertEqual(sub.runId, "remote-vd-1")
            XCTAssertEqual(sub.maxEdgePx, 960)
            XCTAssertEqual(sub.maxFps, 10)
        } else {
            XCTFail("Expected screen.subscribe")
        }

        // Push 100 rapid frames (simulating slow consumer): every frame is either presented or dropped & acked
        let jpeg = makeValidJPEG(width: 360, height: 640)
        for seq in UInt32(1)...UInt32(100) {
            controller.handleInboundBinaryFrame(
                PeerDirectBinaryFrame(
                    kind: .screenFrame,
                    id: activeStreamId,
                    seq: seq,
                    value: UInt64(seq * 16),
                    width: 360,
                    height: 640,
                    payload: jpeg
                ),
                fromPeer: "phone-b"
            )
        }
        // Stale streamId frame must be ignored
        controller.handleInboundBinaryFrame(
            PeerDirectBinaryFrame(
                kind: .screenFrame,
                id: "99999999-9999-4999-8999-999999999999",
                seq: 1,
                value: 1,
                width: 360,
                height: 640,
                payload: jpeg
            ),
            fromPeer: "phone-b"
        )

        // Wait briefly for background JPEG decode to finish
        for _ in 0..<40 {
            if controller.hasReceivedFirstFrame && controller.frameBuffer.latestSeq == 100 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(controller.hasReceivedFirstFrame)
        XCTAssertEqual(controller.displayMode, .floating)
        XCTAssertNotNil(controller.frameBuffer.latestImage)
        XCTAssertEqual(controller.frameBuffer.latestSeq, 100)

        // Collapse to capsule -> clears image buffer & sends unsubscribe(hidden)
        controller.collapseToCapsule()
        XCTAssertEqual(controller.displayMode, .collapsedCapsule)
        XCTAssertNil(controller.frameBuffer.latestImage)
        try await Task.sleep(for: .milliseconds(40))
        let sentAfterCollapse = await recorder.sentFrames
        XCTAssertTrue(sentAfterCollapse.contains(.screenUnsubscribe(PeerDirectScreenUnsubscribeFrame(streamId: activeStreamId, reason: .hidden))))

        controller.updateVisibility(conversationId: "conv-2", isChatTabVisible: true, isAppForeground: true)
        XCTAssertFalse(controller.isVisible)
        controller.updateVisibility(conversationId: "conv-1", isChatTabVisible: true, isAppForeground: true)
        XCTAssertTrue(controller.isVisible)

        // Restore from capsule -> issues fresh streamId
        controller.restoreFromCapsule()
        let restoredStreamId = try XCTUnwrap(controller.binding?.streamId)
        XCTAssertNotEqual(restoredStreamId, activeStreamId)
        XCTAssertFalse(controller.isVisible)
        XCTAssertEqual(controller.displayMode, .floating)

        // Switching to another conversation clears image and sends hidden WITHOUT stopping remote run
        controller.updateVisibility(conversationId: "conv-2", isChatTabVisible: true, isAppForeground: true)
        XCTAssertEqual(controller.displayMode, .hidden)
        XCTAssertNil(controller.frameBuffer.latestImage)
        let stopCountAfterSwitch = await recorder.stopCommands.count
        XCTAssertEqual(stopCountAfterSwitch, 0)

        // Returning to conv-1 restores subscription
        controller.updateVisibility(conversationId: "conv-1", isChatTabVisible: true, isAppForeground: true)
        try await Task.sleep(for: .milliseconds(40))
        let preStopStreamId = try XCTUnwrap(controller.binding?.streamId)

        // Stop failure retains recheck banner with §6 wording
        await recorder.setStopResult(false)
        controller.stopRemoteControl()
        for _ in 0..<30 {
            if !controller.isStopping && controller.stopFailureMessage != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(controller.stopFailureMessage, "画面已关闭，尚未确认对方停止")
        let stops1 = await recorder.stopCommands
        XCTAssertEqual(stops1.count, 1)
        XCTAssertEqual(stops1[0].runId, "remote-vd-1")

        // Retry stop succeeds -> removes binding completely
        await recorder.setStopResult(true)
        controller.stopRemoteControl()
        for _ in 0..<30 {
            if controller.binding == nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(controller.binding)
        XCTAssertEqual(controller.displayMode, .hidden)
        let allSent = await recorder.sentFrames
        XCTAssertTrue(allSent.contains(.screenUnsubscribe(PeerDirectScreenUnsubscribeFrame(streamId: preStopStreamId, reason: .stop))))
    }
}

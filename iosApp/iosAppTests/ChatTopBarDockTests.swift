import SwiftUI
import UIKit
import XCTest
@testable import iosApp

@MainActor
final class ChatTopBarDockTests: XCTestCase {
    func testIdleSignalsResolveToHiddenZeroPixels() {
        let state = ChatTopBarDockState.resolve(signals: ChatTopBarDockSignals())
        XCTAssertEqual(state, .hidden)
        XCTAssertTrue(state.isHidden)
    }

    func testSevenStatePriorityOrderStrictlyEnforced() {
        let approval = IOSPendingApprovalItem(
            id: "appr-1",
            kind: "tool_approval",
            toolCallId: "tc-1",
            toolName: "send_email",
            detail: "发送邮件",
            highRisk: false,
            riskLevel: "L2",
            requiresLocalApproval: false,
            createdAtMs: 1_000
        )
        let continuity = ChatTopBarContinuityCandidate(
            id: "handoff:h1",
            sourceDeviceId: "mac-1",
            sourceDeviceName: "MacBook Pro",
            sourcePlatform: "macos",
            title: "排查性能",
            whatJustHappened: "刚抓完快照",
            artifactCount: 1,
            memoryCount: 2,
            toolCount: 1,
            isRemoteRunning: true,
            supportsRemoteScreen: true,
            source: .checkpoint(
                IOSDeviceSessionCheckpoint(
                    deviceId: "mac-1",
                    deviceName: "MacBook Pro",
                    platform: "macos",
                    summary: "刚抓完快照",
                    updatedAtMs: 1_000,
                    expiresAtMs: 9_999_999_999_999
                )
            )
        )
        let dewdrop = ChatTopBarDewdropKind.screenshot(id: "shot-1")
        let whisper = ChatTopBarWhisperCandidate(
            id: "whisper:w1",
            title: "15 分钟后开会",
            summary: "准备会议材料",
            sourceLabel: "主动提醒",
            source: .voiceCallRecap(id: "voice-1", durationSeconds: 45, conversationId: nil)
        )
        let artifact = ChatTopBarOffscreenArtifact(
            id: "artifact:a1",
            title: "分析报告.html",
            source: ConversationArtifactIndex.Source(messageID: "m1", turn: 2, toolCallID: nil)
        )

        var signals = ChatTopBarDockSignals(
            pendingCrossDeviceApproval: approval,
            offscreenAskUserID: "question-1",
            isTakeoverActiveOutsideLiveControl: true,
            activeTakeoverLabel: "急停本机代操作",
            recoverableFailureID: "err-1",
            recoverableFailureReason: "触发限流",
            hasRetriedFailure: false,
            continuityCandidate: continuity,
            dewdrop: dewdrop,
            isUserTyping: false,
            whisperCandidate: whisper,
            offscreenArtifact: artifact
        )

        // 1. L1 Approval wins over all
        if case .approval(let id, _, let isCrossDevice, _) = ChatTopBarDockState.resolve(signals: signals) {
            XCTAssertEqual(id, "approval:appr-1")
            XCTAssertTrue(isCrossDevice)
        } else {
            XCTFail("Expected L1 cross-device approval")
        }

        // 2. Offscreen local ask_user wins when no cross-device approval
        signals.pendingCrossDeviceApproval = nil
        if case .approval(let id, _, let isCrossDevice, _) = ChatTopBarDockState.resolve(signals: signals) {
            XCTAssertEqual(id, "approval:ask_user:question-1")
            XCTAssertFalse(isCrossDevice)
        } else {
            XCTFail("Expected L1 local ask_user approval")
        }

        // 3. L1 Emergency Stop wins over Retry & L2/L3
        signals.offscreenAskUserID = nil
        if case .emergencyStop = ChatTopBarDockState.resolve(signals: signals) {
            // ok
        } else {
            XCTFail("Expected L1 emergency stop")
        }

        // 4. L1 Recoverable Retry wins over L2/L3
        signals.isTakeoverActiveOutsideLiveControl = false
        if case .retry(let id, _) = ChatTopBarDockState.resolve(signals: signals) {
            XCTAssertEqual(id, "retry:err-1")
        } else {
            XCTFail("Expected L1 retry")
        }

        // 5. L2 Cross-Device Continuity wins once failure already retried
        signals.hasRetriedFailure = true
        XCTAssertEqual(ChatTopBarDockState.resolve(signals: signals), .crossDeviceContinuity(continuity))

        // 6. L2 Dewdrop wins when continuity dismissed, and disappears while typing
        signals.continuityCandidate = nil
        XCTAssertEqual(ChatTopBarDockState.resolve(signals: signals), .dewdrop(dewdrop))
        signals.isUserTyping = true
        XCTAssertEqual(ChatTopBarDockState.resolve(signals: signals), .whisper(whisper))

        // 7. L3 Offscreen artifact wins when whisper dismissed
        signals.whisperCandidate = nil
        XCTAssertEqual(ChatTopBarDockState.resolve(signals: signals), .offscreenArtifact(artifact))

        // 8. Swipe-up dismissal hides cleanly to .hidden
        XCTAssertEqual(
            ChatTopBarDockState.resolve(signals: signals, dismissedIDs: [artifact.id]),
            .hidden
        )
    }

    func testRecoverableFailureClassificationCoversAuth429Network() {
        XCTAssertNotNil(ChatTopBarDynamicSignalController.recoverableFailureReason(from: "HTTP 429 Too Many Requests"))
        XCTAssertNotNil(ChatTopBarDynamicSignalController.recoverableFailureReason(from: "401 Unauthorized: invalid API key"))
        XCTAssertNotNil(ChatTopBarDynamicSignalController.recoverableFailureReason(from: "Network request timed out"))
        XCTAssertNil(ChatTopBarDynamicSignalController.recoverableFailureReason(from: "JSON schema validation failed"))
    }

    func testTrailingDockMaintainsSquareCircularGeometryAndMinHitTargetAcrossStates() {
        let continuity = ChatTopBarContinuityCandidate(
            id: "handoff:h-geom",
            sourceDeviceId: "mac-1",
            sourceDeviceName: "MacBook Pro",
            sourcePlatform: "macos",
            title: "几何验证",
            whatJustHappened: "正在运行",
            artifactCount: 0,
            memoryCount: 0,
            toolCount: 0,
            isRemoteRunning: true,
            supportsRemoteScreen: false,
            source: .checkpoint(
                IOSDeviceSessionCheckpoint(
                    deviceId: "mac-1",
                    deviceName: "MacBook Pro",
                    platform: "macos",
                    summary: "正在运行",
                    updatedAtMs: 1_000,
                    expiresAtMs: 9_999_999_999_999
                )
            )
        )
        let states: [ChatTopBarDockState] = [
            .approval(id: "appr-geom", label: "待确认", isCrossDevice: true, notice: nil),
            .crossDeviceContinuity(continuity),
            .dewdrop(.clipboard(changeCount: 7, isURL: false)),
            .dewdrop(.screenshot(id: "shot-geom"))
        ]
        for state in states {
            let dock = ChatTopBarTrailingDock(
                state: state,
                onTap: {},
                onDismiss: { _ in },
                onNewConversation: {}
            )
            let host = UIHostingController(rootView: dock)
            host.view.frame = CGRect(x: 0, y: 0, width: 120, height: 120)
            let fitting = host.sizeThatFits(in: CGSize(width: 120, height: 120))
            XCTAssertGreaterThanOrEqual(fitting.width, 44, "Hit target width must remain >= 44pt for \(state)")
            XCTAssertGreaterThanOrEqual(fitting.height, 44, "Hit target height must remain >= 44pt for \(state)")
            XCTAssertEqual(fitting.width, fitting.height, accuracy: 0.5, "Trailing dock button must remain a circle (square bounds), not an oval, for \(state)")
        }
    }
}

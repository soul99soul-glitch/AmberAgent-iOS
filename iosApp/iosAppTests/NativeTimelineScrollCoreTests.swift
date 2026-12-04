import CoreGraphics
import SwiftUI
import UIKit
import XCTest
@testable import iosApp

final class NativeTimelineScrollCoreTests: XCTestCase {
    @MainActor
    private final class ResolverState: ObservableObject {
        @Published var canAttach: Bool
        @Published var revision = 0
        let driver = NativeTimelineScrollDriver()
        var resolutionCount = 0

        init(canAttach: Bool) {
            self.canAttach = canAttach
        }
    }

    private struct ResolverFixture: View {
        @ObservedObject var state: ResolverState

        var body: some View {
            let canAttach = state.canAttach
            let _ = state.revision
            ScrollView {
                Color.clear.frame(height: 1_200)
                    .background {
                        NativeTimelineScrollViewResolver(
                            onResolve: { scrollView in
                                state.resolutionCount += 1
                                guard canAttach else { return }
                                state.driver.attach(scrollView)
                            },
                            onMetricsChanged: {}
                        )
                    }
            }
        }
    }

    @MainActor
    func testResolverAttachesWhenSurfaceBecomesVisibleAfterResolution() async throws {
        let state = ResolverState(canAttach: false)
        try await withResolvedScrollView(state: state) { host in
            XCTAssertGreaterThan(state.resolutionCount, 0)
            XCTAssertFalse(state.driver.isAttached)

            state.canAttach = true
            await settleResolver(host)

            XCTAssertTrue(state.driver.isAttached, "已解析视图后仍须用最新可见状态挂载 driver")
        }
    }

    @MainActor
    func testResolverReattachesAfterDriverInvalidation() async throws {
        let state = ResolverState(canAttach: true)
        try await withResolvedScrollView(state: state) { host in
            XCTAssertTrue(state.driver.isAttached)
            state.driver.invalidate()
            XCTAssertFalse(state.driver.isAttached)

            state.revision += 1
            await settleResolver(host)

            XCTAssertTrue(state.driver.isAttached, "保留 UIKit 视图时 driver 失效后必须可以重新挂载")
        }
    }

    @MainActor
    private func withResolvedScrollView(
        state: ResolverState,
        body: (UIHostingController<ResolverFixture>) async -> Void
    ) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let host = UIHostingController(rootView: ResolverFixture(state: state))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            state.driver.invalidate()
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        await settleResolver(host)
        await body(host)
    }

    @MainActor
    private func settleResolver(_ host: UIHostingController<ResolverFixture>) async {
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(16))
            host.view.layoutIfNeeded()
        }
    }

    private final class InteractionReportingScrollView: UIScrollView {
        var reportsTracking = false
        var reportsDragging = false
        var reportsDecelerating = false

        override var isTracking: Bool { reportsTracking }
        override var isDragging: Bool { reportsDragging }
        override var isDecelerating: Bool { reportsDecelerating }
    }

    private final class NonConvergingScrollView: UIScrollView {
        override func setContentOffset(_ contentOffset: CGPoint, animated: Bool) {
            super.setContentOffset(CGPoint(x: 0, y: 0), animated: false)
        }
    }

    private final class LayoutCountingScrollView: UIScrollView {
        var layoutIfNeededCallCount = 0

        override func layoutIfNeeded() {
            layoutIfNeededCallCount += 1
            super.layoutIfNeeded()
        }
    }

    private func geometry(
        offsetY: CGFloat = 0,
        contentHeight: CGFloat = 1_200,
        viewportHeight: CGFloat = 800,
        adjustedInsetTop: CGFloat = 0,
        adjustedInsetBottom: CGFloat = 120,
        distanceToBottom: CGFloat = 0,
        userInteracting: Bool = false
    ) -> NativeTimelineScrollGeometry {
        NativeTimelineScrollGeometry(
            offsetY: offsetY,
            contentHeight: contentHeight,
            viewportHeight: viewportHeight,
            adjustedInsetTop: adjustedInsetTop,
            adjustedInsetBottom: adjustedInsetBottom,
            distanceToBottom: distanceToBottom,
            userInteracting: userInteracting
        )
    }

    @MainActor
    func testAttachOnlyConnectsScrollViewWithoutChangingPositionOrFollowState() {
        let driver = NativeTimelineScrollDriver()
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scrollView.contentSize = CGSize(width: 390, height: 1_400)
        scrollView.contentOffset = CGPoint(x: 0, y: 220)

        driver.attach(scrollView)

        XCTAssertEqual(scrollView.contentOffset.y, 220, accuracy: 0.5)
        XCTAssertFalse(driver.isFollowingBottomOrKeyboardFocus)
    }

    @MainActor
    func testReplacingAttachedScrollViewDropsMotionStateWithoutMovingReplacement() {
        let driver = NativeTimelineScrollDriver()
        let first = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        first.contentSize = CGSize(width: 390, height: 1_400)
        driver.attach(first)
        driver.submit(.explicitBottom(source: .button, animated: false, keyboardToken: nil))
        XCTAssertTrue(driver.isFollowingBottomOrKeyboardFocus)

        let replacement = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        replacement.contentSize = CGSize(width: 390, height: 1_800)
        replacement.contentOffset = CGPoint(x: 0, y: 240)
        let didAttach = driver.attach(replacement)

        XCTAssertTrue(didAttach)
        XCTAssertEqual(replacement.contentOffset.y, 240, accuracy: 0.5)
        XCTAssertFalse(driver.isFollowingBottomOrKeyboardFocus)
    }

    @MainActor
    func testDisablingAutomaticFollowStopsLayoutGrowthFromAdvancingOffset() {
        let driver = NativeTimelineScrollDriver()
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scrollView.contentSize = CGSize(width: 390, height: 1_400)
        driver.attach(scrollView)
        driver.submit(.explicitBottom(source: .button, animated: false, keyboardToken: nil))
        XCTAssertEqual(scrollView.contentOffset.y, 600, accuracy: 0.5)

        driver.setAutomaticFollowEnabled(false)
        scrollView.contentSize = CGSize(width: 390, height: 1_800)
        driver.handleLayoutMetricsChanged()

        XCTAssertEqual(scrollView.contentOffset.y, 600, accuracy: 0.5)
        XCTAssertFalse(driver.isFollowingBottomOrKeyboardFocus)
    }

    @MainActor
    func testDisabledAutomaticFollowDoesNotReplayBottomAfterFallback() {
        var shouldReplayBottom: Bool?
        let driver = NativeTimelineScrollDriver()
        driver.onFallback = { _, replayBottom in
            shouldReplayBottom = replayBottom
        }
        driver.setAutomaticFollowEnabled(false)

        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scrollView.contentSize = CGSize(width: 390, height: 1_400)
        driver.attach(scrollView)
        driver.submit(.explicitBottom(source: .button, animated: false, keyboardToken: nil))

        scrollView.contentOffset.x = 12
        driver.handleLayoutMetricsChanged()
        scrollView.contentOffset.x = 12
        driver.handleLayoutMetricsChanged()

        XCTAssertEqual(shouldReplayBottom, false)
    }

    @MainActor
    func testTerminalSettleFollowsLateLayoutThenReleasesBottomOwnership() async {
        let driver = NativeTimelineScrollDriver()
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scrollView.contentSize = CGSize(width: 390, height: 1_400)
        driver.attach(scrollView)
        driver.submit(.explicitBottom(source: .button, animated: false, keyboardToken: nil))

        driver.submit(.generationTerminated)
        XCTAssertTrue(driver.isFollowingBottomOrKeyboardFocus)

        try? await Task.sleep(for: .milliseconds(100))
        scrollView.contentSize = CGSize(width: 390, height: 1_700)
        driver.handleLayoutMetricsChanged()
        XCTAssertTrue(driver.isFollowingBottomOrKeyboardFocus)

        // 晚到增长改为基础 τ 缓动追入后，收敛需要 ~5τ（≈0.3s）+ 观察器
        // 唤醒延迟；旧瞬时钉底一帧收敛故曾是 450ms。交还契约不变，仅放宽等待。
        try? await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(scrollView.contentOffset.y, 900, accuracy: 2)
        XCTAssertFalse(
            driver.isFollowingBottomOrKeyboardFocus,
            "终态晚到布局收敛后必须交还滚动所有权"
        )

        // UIKit can report a new layout before SwiftUI refreshes its pin preference.
        driver.setLayoutBottomPinEnabled(true)
        scrollView.contentOffset.y = 520
        scrollView.contentSize.height += 300
        driver.handleLayoutMetricsChanged()
        XCTAssertEqual(scrollView.contentOffset.y, 520, accuracy: 0.5)
    }

    func testGenerationTerminalRebasesFinalHeightAndBecomesIdleAfterQuietInterval() {
        let following = NativeTimelineScrollState.followingBottom(
            virtualOffset: 700,
            target: 700,
            lastFollowRequestAt: 1
        )
        let terminal = NativeTimelineScrollCore.reduce(
            state: following,
            intent: .generationTerminated,
            geometry: geometry(offsetY: 520, contentHeight: 1_200, distanceToBottom: 0),
            now: 2
        )

        XCTAssertEqual(
            terminal.state,
            .settlingAfterTerminal(virtualOffset: 520, target: 520, lastLayoutAt: 2)
        )
        XCTAssertEqual(terminal.actions, [.startFrameDriver])

        let settled = NativeTimelineScrollCore.tick(
            state: terminal.state,
            geometry: geometry(offsetY: 520, contentHeight: 1_200, distanceToBottom: 0),
            now: 2 + NativeTimelineScrollCore.idleStopInterval + 0.01,
            dt: 1.0 / 120.0
        )
        XCTAssertEqual(settled.state, .idle)
        XCTAssertEqual(settled.actions, [.stopFrameDriver])
    }

    /// 终态收锚契约：晚到布局改变 bottomTarget 时，必须一拍钉住新底，
    /// 不允许指数缓动的中间值（缓动拖出的"再滑一段"就是完成后的不流畅感）。
    func testTerminalSettleSnapsToLateBottomTargetWithoutEasing() {
        let terminal = NativeTimelineScrollState.settlingAfterTerminal(
            virtualOffset: 520,
            target: 520,
            lastLayoutAt: 2
        )
        // 终态布局落地：内容收缩，bottomTarget 520 → 320（contentHeight 1000）。
        let ticked = NativeTimelineScrollCore.tick(
            state: terminal,
            geometry: geometry(offsetY: 520, contentHeight: 1_000, distanceToBottom: 200),
            now: 2 + 1.0 / 120.0,
            dt: 1.0 / 120.0
        )
        XCTAssertEqual(ticked.actions, [.writeOffsetY(320)], "终态收锚必须一拍贴底")
        XCTAssertEqual(
            ticked.state,
            .settlingAfterTerminal(
                virtualOffset: 320,
                target: 320,
                lastLayoutAt: 2 + 1.0 / 120.0
            )
        )

        // 目标稳定后静默期满交还所有权，不再有额外写入。
        let settled = NativeTimelineScrollCore.tick(
            state: ticked.state,
            geometry: geometry(offsetY: 320, contentHeight: 1_000, distanceToBottom: 0),
            now: 2 + 1.0 / 120.0 + NativeTimelineScrollCore.idleStopInterval + 0.01,
            dt: 1.0 / 120.0
        )
        XCTAssertEqual(settled.state, .idle)
        XCTAssertEqual(settled.actions, [.stopFrameDriver])
    }

    func testGenerationTerminalDoesNotTakeBottomFromPausedUser() {
        let result = NativeTimelineScrollCore.reduce(
            state: .pausedForUser,
            intent: .generationTerminated,
            geometry: geometry(offsetY: 520, distanceToBottom: 0),
            now: 2
        )

        XCTAssertEqual(result.state, .pausedForUser)
        XCTAssertEqual(result.actions, [])
    }

    func testUserDragEndedResumesFollowingOnlyAtBottom() {
        let cases: [(isAtBottom: Bool, expected: NativeTimelineScrollState)] = [
            (false, .pausedForUser),
            (true, .followingBottom(virtualOffset: 520, target: 520, lastFollowRequestAt: 9)),
        ]

        for testCase in cases {
            let result = NativeTimelineScrollCore.reduce(
                state: .pausedForUser,
                intent: .userDragEnded(isAtBottom: testCase.isAtBottom),
                geometry: geometry(offsetY: 520, distanceToBottom: testCase.isAtBottom ? 0 : 200),
                now: 9
            )

            XCTAssertEqual(result.state, testCase.expected)
            XCTAssertEqual(result.actions, [])
        }
    }

    @MainActor
    func testInvalidateAndReattachPreservesExistingHistoryPosition() {
        let driver = NativeTimelineScrollDriver()
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scrollView.contentSize = CGSize(width: 390, height: 1_400)
        driver.attach(scrollView)
        driver.submit(.explicitBottom(source: .button, animated: false, keyboardToken: nil))
        driver.submit(.userDragBegan)
        scrollView.contentOffset = CGPoint(x: 0, y: 180)

        driver.invalidate()
        driver.attach(scrollView)

        XCTAssertEqual(scrollView.contentOffset.y, 180, accuracy: 0.5)
        XCTAssertFalse(driver.isFollowingBottomOrKeyboardFocus)
    }

    func testReturnToBottomPolicyUsesLiveNativeDistanceInsteadOfStaleCachedGeometry() {
        XCTAssertFalse(
            NativeTimelineScrollReturnPolicy.returnedToBottom(
                liveDistanceToBottom: 400,
                cachedNearBottom: true,
                threshold: 96
            )
        )
        XCTAssertTrue(
            NativeTimelineScrollReturnPolicy.returnedToBottom(
                liveDistanceToBottom: 24,
                cachedNearBottom: false,
                threshold: 96
            )
        )
        XCTAssertTrue(
            NativeTimelineScrollReturnPolicy.returnedToBottom(
                liveDistanceToBottom: nil,
                cachedNearBottom: true,
                threshold: 96
            )
        )
    }

    func testMessageAnchorWaitsForTheOwningConversationAndConsumesOnce() {
        let anchor = ChatMessageAnchor(
            conversationID: "conversation-a",
            messageID: "message-image",
            toolCallID: "tool-image"
        )

        XCTAssertNil(NativeTimelineMessageAnchorPolicy.targetEntryID(
            request: anchor,
            consumed: nil,
            currentConversationID: "conversation-b",
            availableMessageIDs: ["message-image"],
            availableImageToolCallIDsByMessageID: ["message-image": ["tool-image"]]
        ))
        XCTAssertNil(NativeTimelineMessageAnchorPolicy.targetEntryID(
            request: anchor,
            consumed: nil,
            currentConversationID: "conversation-a",
            availableMessageIDs: [],
            availableImageToolCallIDsByMessageID: ["message-image": ["tool-image"]]
        ))
        XCTAssertNil(NativeTimelineMessageAnchorPolicy.targetEntryID(
            request: anchor,
            consumed: nil,
            currentConversationID: "conversation-a",
            availableMessageIDs: ["message-image"],
            availableImageToolCallIDsByMessageID: [:]
        ))
        XCTAssertEqual(NativeTimelineMessageAnchorPolicy.targetEntryID(
            request: anchor,
            consumed: nil,
            currentConversationID: "conversation-a",
            availableMessageIDs: ["message-image"],
            availableImageToolCallIDsByMessageID: ["message-image": ["tool-image"]]
        ), ChatImageGenerationAnchorTarget.id(messageID: "message-image", toolCallID: "tool-image"))
        XCTAssertNil(NativeTimelineMessageAnchorPolicy.targetEntryID(
            request: anchor,
            consumed: anchor,
            currentConversationID: "conversation-a",
            availableMessageIDs: ["message-image"],
            availableImageToolCallIDsByMessageID: ["message-image": ["tool-image"]]
        ))

        XCTAssertFalse(NativeTimelineMessageAnchorPolicy.canSchedule(
            nativeDriverActive: false,
            fallbackActive: false
        ))
        XCTAssertTrue(NativeTimelineMessageAnchorPolicy.canSchedule(
            nativeDriverActive: true,
            fallbackActive: false
        ))
        XCTAssertTrue(NativeTimelineMessageAnchorPolicy.canSchedule(
            nativeDriverActive: false,
            fallbackActive: true
        ))
    }

    func testRegularToolAnchorUsesOwningMessageWhenCallIDIsReusedByImage() {
        let anchor = ChatMessageAnchor(
            conversationID: "conversation-a",
            messageID: "message-write",
            toolCallID: "call_0"
        )
        let toolIDs = [
            "message-write": Set(["call_0"]),
            "message-image": Set(["call_0"])
        ]
        let imageIDs = ["message-image": Set(["call_0"])]

        XCTAssertEqual(NativeTimelineMessageAnchorPolicy.targetEntryID(
            request: anchor,
            consumed: nil,
            currentConversationID: "conversation-a",
            availableMessageIDs: ["message-write", "message-image"],
            availableImageToolCallIDsByMessageID: imageIDs,
            availableToolCallIDsByMessageID: toolIDs
        ), ChatToolCallAnchorTarget.id(messageID: "message-write", toolCallID: "call_0"))
    }

    func testImageToolAnchorUsesOwningMessageWhenCallIDIsReusedByRegularTool() {
        let anchor = ChatMessageAnchor(
            conversationID: "conversation-a",
            messageID: "message-image",
            toolCallID: "call_0"
        )
        let toolIDs = [
            "message-write": Set(["call_0"]),
            "message-image": Set(["call_0"])
        ]
        let imageIDs = ["message-image": Set(["call_0"])]

        XCTAssertEqual(NativeTimelineMessageAnchorPolicy.targetEntryID(
            request: anchor,
            consumed: nil,
            currentConversationID: "conversation-a",
            availableMessageIDs: ["message-write", "message-image"],
            availableImageToolCallIDsByMessageID: imageIDs,
            availableToolCallIDsByMessageID: toolIDs
        ), ChatImageGenerationAnchorTarget.id(messageID: "message-image", toolCallID: "call_0"))
    }

    @MainActor
    func testTrackingPhaseBeginsUserDragBeforeUIKitFlagsCatchUp() {
        XCTAssertTrue(
            NativeChatTimelineView.shouldBeginNativeUserDrag(
                phase: .tracking,
                isUIKitUserInteracting: false
            )
        )
        XCTAssertFalse(
            NativeChatTimelineView.shouldBeginNativeUserDrag(
                phase: .interacting,
                isUIKitUserInteracting: false
            ),
            "程序化滚动可能报告 interacting，但没有 UIKit 手势时不能暂停跟随"
        )
        XCTAssertTrue(
            NativeChatTimelineView.shouldBeginNativeUserDrag(
                phase: .interacting,
                isUIKitUserInteracting: true
            )
        )
    }

    @MainActor
    func testDriverClampsHorizontalOffsetDriftWithoutFallingBack() {
        var fallbackReason: NativeTimelineScrollFallbackReason?
        var shouldReplayBottom: Bool?
        let driver = NativeTimelineScrollDriver()
        driver.onFallback = { reason, replayBottom in
            fallbackReason = reason
            shouldReplayBottom = replayBottom
        }
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scrollView.contentSize = CGSize(width: 390, height: 1_400)
        scrollView.contentOffset = CGPoint(x: 4, y: 0)

        driver.attach(scrollView)

        XCTAssertNil(fallbackReason)
        XCTAssertNil(shouldReplayBottom)
        XCTAssertEqual(scrollView.contentOffset.x, 0, accuracy: 0.5)
    }

    @MainActor
    func testDriverFallsBackOnRepeatedHorizontalOffsetDrift() {
        var fallbackReason: NativeTimelineScrollFallbackReason?
        var shouldReplayBottom: Bool?
        let driver = NativeTimelineScrollDriver()
        driver.onFallback = { reason, replayBottom in
            fallbackReason = reason
            shouldReplayBottom = replayBottom
        }
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scrollView.contentSize = CGSize(width: 390, height: 1_400)
        scrollView.contentOffset = CGPoint(x: 4, y: 0)

        driver.attach(scrollView)
        driver.submit(.explicitBottom(source: .button, animated: false, keyboardToken: nil))
        scrollView.contentOffset.x = 4
        driver.handleLayoutMetricsChanged()

        XCTAssertEqual(fallbackReason, .horizontalOffsetDrift)
        XCTAssertEqual(shouldReplayBottom, true)
        XCTAssertFalse(driver.isAttached)
    }

    @MainActor
    func testDriverKeepsFollowingAfterHorizontalOffsetClamp() {
        var fallbackReason: NativeTimelineScrollFallbackReason?
        let driver = NativeTimelineScrollDriver()
        driver.onFallback = { reason, _ in
            fallbackReason = reason
        }
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scrollView.contentSize = CGSize(width: 390, height: 1_400)
        driver.attach(scrollView)
        driver.submit(.explicitBottom(source: .button, animated: false, keyboardToken: nil))
        scrollView.contentOffset.x = 4

        driver.handleLayoutMetricsChanged()

        XCTAssertNil(fallbackReason)
        XCTAssertTrue(driver.isFollowingBottomOrKeyboardFocus)
        XCTAssertEqual(scrollView.contentOffset.x, 0, accuracy: 0.5)
    }

    @MainActor
    func testDriverKeepsKeyboardFocusAfterHorizontalOffsetClamp() {
        var fallbackReason: NativeTimelineScrollFallbackReason?
        let driver = NativeTimelineScrollDriver()
        driver.onFallback = { reason, _ in
            fallbackReason = reason
        }
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scrollView.contentSize = CGSize(width: 390, height: 1_400)
        driver.attach(scrollView)
        driver.submit(.explicitBottom(source: .composerFocus, animated: false, keyboardToken: nil))
        scrollView.contentOffset.x = 4

        driver.handleLayoutMetricsChanged()

        XCTAssertNil(fallbackReason)
        XCTAssertTrue(driver.isFollowingBottomOrKeyboardFocus)
        XCTAssertEqual(scrollView.contentOffset.x, 0, accuracy: 0.5)
    }

    @MainActor
    func testDriverClampsHorizontalOffsetEvenWhileUserIsInteracting() {
        var fallbackReason: NativeTimelineScrollFallbackReason?
        let driver = NativeTimelineScrollDriver()
        driver.onFallback = { reason, _ in
            fallbackReason = reason
        }
        let scrollView = InteractionReportingScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scrollView.contentSize = CGSize(width: 390, height: 1_400)
        driver.attach(scrollView)
        scrollView.reportsDragging = true
        scrollView.contentOffset.x = 4

        driver.handleLayoutMetricsChanged()

        XCTAssertNil(fallbackReason)
        XCTAssertEqual(scrollView.contentOffset.x, 0, accuracy: 0.5)
    }

    @MainActor
    func testPendingBottomConvergenceDoesNotPullDuringUserDrag() async {
        let driver = NativeTimelineScrollDriver()
        let scrollView = InteractionReportingScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scrollView.contentSize = CGSize(width: 390, height: 1_400)
        driver.attach(scrollView)

        driver.submit(.explicitBottom(source: .button, animated: false, keyboardToken: nil))
        scrollView.contentOffset = CGPoint(x: 0, y: 260)
        scrollView.reportsDragging = true

        await Task.yield()
        await Task.yield()

        XCTAssertEqual(scrollView.contentOffset.y, 260)
    }

    @MainActor
    func testBottomConvergenceExhaustionKeepsNativeDriverAsOwner() async {
        var fallbackReason: NativeTimelineScrollFallbackReason?
        let driver = NativeTimelineScrollDriver()
        driver.onFallback = { reason, _ in fallbackReason = reason }
        let scrollView = NonConvergingScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scrollView.contentSize = CGSize(width: 390, height: 1_400)
        driver.attach(scrollView)

        driver.submit(.explicitBottom(source: .button, animated: false, keyboardToken: nil))
        for _ in 0..<12 {
            await Task.yield()
        }

        XCTAssertNil(fallbackReason)
        XCTAssertTrue(driver.isAttached)
        XCTAssertTrue(driver.isFollowingBottomOrKeyboardFocus)
    }

    @MainActor
    func testObservedMetricsChangeDoesNotForceASecondScrollLayoutPass() {
        let driver = NativeTimelineScrollDriver()
        let scrollView = LayoutCountingScrollView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 800)
        )
        scrollView.contentSize = CGSize(width: 390, height: 1_400)
        driver.attach(scrollView)
        scrollView.layoutIfNeededCallCount = 0

        driver.handleLayoutMetricsChanged()

        XCTAssertEqual(scrollView.layoutIfNeededCallCount, 0)
    }

    @MainActor
    func testResolverMetricsIgnorePureContentOffsetChanges() {
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scrollView.contentSize = CGSize(width: 390, height: 1_400)
        let initial = NativeTimelineScrollViewResolver.Coordinator.Metrics(scrollView)

        scrollView.contentOffset.y = 240

        XCTAssertEqual(
            NativeTimelineScrollViewResolver.Coordinator.Metrics(scrollView),
            initial
        )
    }

    @MainActor
    func testStreamGrowthDuringKeyboardFocusKeepsConvergenceAlive() async {
        let driver = NativeTimelineScrollDriver()
        let scrollView = InteractionReportingScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scrollView.contentSize = CGSize(width: 390, height: 1_400)
        driver.attach(scrollView)

        driver.submit(.explicitBottom(source: .composerFocus, animated: false, keyboardToken: nil))
        driver.submit(.streamContentGrew())
        scrollView.contentOffset = CGPoint(x: 0, y: 260)

        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(scrollView.contentOffset.y, 600, accuracy: 0.5)
    }

    @MainActor
    func testDriverDoesNotReattachAfterFallback() {
        let driver = NativeTimelineScrollDriver()
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scrollView.contentSize = CGSize(width: 390, height: 1_400)
        scrollView.contentOffset = CGPoint(x: 4, y: 0)
        driver.attach(scrollView)
        scrollView.contentOffset = .zero

        driver.attach(scrollView)

        XCTAssertEqual(scrollView.contentOffset, .zero)
    }

    func testComposerFocusPreservesHistoryPauseAndDoesNotPullToBottom() {
        let result = NativeTimelineScrollCore.reduce(
            state: .pausedForUser,
            intent: .explicitBottom(source: .composerFocus, animated: false, keyboardToken: 7),
            geometry: geometry(offsetY: 120, distanceToBottom: 600),
            now: 10
        )

        XCTAssertEqual(result.state, .pausedForUser)
        XCTAssertEqual(result.actions, [])
    }

    func testComposerFocusWhenFollowingBottomRequestsBottomImmediately() {
        let following = NativeTimelineScrollState.followingBottom(
            virtualOffset: 520,
            target: 520,
            lastFollowRequestAt: 8
        )
        let result = NativeTimelineScrollCore.reduce(
            state: following,
            intent: .explicitBottom(source: .composerFocus, animated: false, keyboardToken: 7),
            geometry: geometry(offsetY: 520, distanceToBottom: 0),
            now: 10
        )

        XCTAssertEqual(
            result.state,
            .keyboardFocus(NativeTimelineKeyboardFocusTransaction(token: 7, stableFrames: 0))
        )
        XCTAssertEqual(
            result.actions,
            [.stopFrameDriver, .requestBottomAnchor(animated: false, source: .composerFocus)]
        )
    }

    func testComposerFocusDoesNotOverrideActiveUserInteraction() {
        let result = NativeTimelineScrollCore.reduce(
            state: .pausedForUser,
            intent: .explicitBottom(source: .composerFocus, animated: false, keyboardToken: 9),
            geometry: geometry(offsetY: 120, distanceToBottom: 600, userInteracting: true),
            now: 10
        )

        XCTAssertEqual(result.state, .pausedForUser)
        XCTAssertEqual(result.actions, [])
    }

    func testButtonBottomOverridesActiveUserInteraction() {
        let result = NativeTimelineScrollCore.reduce(
            state: .pausedForUser,
            intent: .explicitBottom(source: .button, animated: true, keyboardToken: nil),
            geometry: geometry(offsetY: 120, distanceToBottom: 600, userInteracting: true),
            now: 10
        )

        XCTAssertEqual(
            result.state,
            .followingBottom(virtualOffset: 120, target: 520, lastFollowRequestAt: 10)
        )
        XCTAssertEqual(
            result.actions,
            [.requestBottomAnchor(animated: true, source: .button)]
        )
    }

    func testBottomTargetUsesOnlyUIKitAdjustedInset() {
        let geo = geometry(
            contentHeight: 1_600,
            viewportHeight: 800,
            adjustedInsetBottom: 80
        )

        XCTAssertEqual(geo.effectiveBottomInset, 80)
        XCTAssertEqual(geo.bottomTarget, 880)
    }

    @MainActor
    func testExplicitBottomNeverScrollsPastUIKitBottomIntoBlankSpace() {
        let driver = NativeTimelineScrollDriver()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        let viewController = UIViewController()
        window.rootViewController = viewController
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let scrollView = UIScrollView(frame: viewController.view.bounds)
        viewController.view.addSubview(scrollView)
        scrollView.contentSize = CGSize(width: 390, height: 1_600)
        scrollView.contentInset.bottom = 80
        driver.attach(scrollView)
        driver.submit(.explicitBottom(source: .composerFocus, animated: false, keyboardToken: nil))

        XCTAssertEqual(
            scrollView.contentOffset.y,
            880,
            accuracy: 0.5,
            "SwiftUI safe-area and keyboard layout already define the viewport; native follow must not expose blank space."
        )
    }

    func testUserDragBeganCancelsFollowingAndPausesProgrammaticScroll() {
        let following = NativeTimelineScrollState.followingBottom(
            virtualOffset: 400,
            target: 520,
            lastFollowRequestAt: 1
        )

        let result = NativeTimelineScrollCore.reduce(
            state: following,
            intent: .userDragBegan,
            geometry: geometry(offsetY: 400, distanceToBottom: 120),
            now: 2
        )

        XCTAssertEqual(result.state, .pausedForUser)
        XCTAssertEqual(result.actions, [.stopFrameDriver])
    }

    func testStreamGrowthIsIgnoredWhilePausedForUser() {
        let result = NativeTimelineScrollCore.reduce(
            state: .pausedForUser,
            intent: .streamContentGrew(),
            geometry: geometry(offsetY: 200, distanceToBottom: 500),
            now: 2
        )

        XCTAssertEqual(result.state, .pausedForUser)
        XCTAssertEqual(result.actions, [])
    }

    func testStreamGrowthAtBottomDefersPinningToLayoutAnchorFromIdle() {
        let result = NativeTimelineScrollCore.reduce(
            state: .idle,
            intent: .streamContentGrew(),
            geometry: geometry(offsetY: 520, distanceToBottom: 0),
            now: 2
        )

        // 流式增长直接钉底：虚拟偏移与目标同为底部，不保留落后于内容的旧偏移。
        XCTAssertEqual(
            result.state,
            .followingBottom(virtualOffset: 520, target: 520, lastFollowRequestAt: 2)
        )
        // 流式贴底交给 SwiftUI 布局阶段的 .sizeChanges 锚点；driver 不写 offset，避免双机制争夺。
        XCTAssertEqual(result.actions, [])
    }

    func testStreamGrowthNearBottomDefersPinningToLayoutAnchorFromIdle() {
        let result = NativeTimelineScrollCore.reduce(
            state: .idle,
            intent: .streamContentGrew(),
            geometry: geometry(offsetY: 500, distanceToBottom: NativeTimelineScrollCore.resumeEpsilon - 1),
            now: 2
        )

        // 近底接管同样一步贴到底目标，不再用弹簧逐帧追一段。
        XCTAssertEqual(
            result.state,
            .followingBottom(virtualOffset: 520, target: 520, lastFollowRequestAt: 2)
        )
        // 流式贴底交给 SwiftUI 布局阶段的 .sizeChanges 锚点；driver 不写 offset，避免双机制争夺。
        XCTAssertEqual(result.actions, [])
    }

    func testRepeatedStreamGrowthClampsTargetMonotonically() {
        let following = NativeTimelineScrollState.followingBottom(
            virtualOffset: 500,
            target: 700,
            lastFollowRequestAt: 1
        )

        let dipped = NativeTimelineScrollCore.reduce(
            state: following,
            intent: .streamContentGrew(),
            geometry: geometry(offsetY: 500, contentHeight: 1_000),
            now: 2
        )
        // 目标不允许回退（保持单调）；而虚拟偏移会就地贴上当前底目标。
        XCTAssertEqual(
            dipped.state,
            .followingBottom(virtualOffset: 700, target: 700, lastFollowRequestAt: 2)
        )

        let grown = NativeTimelineScrollCore.reduce(
            state: dipped.state,
            intent: .streamContentGrew(),
            geometry: geometry(offsetY: 500, contentHeight: 1_600),
            now: 3
        )
        XCTAssertEqual(
            grown.state,
            .followingBottom(virtualOffset: 920, target: 920, lastFollowRequestAt: 3)
        )
    }

    func testViewportChangeRebasesFollowingTargetAfterKeyboardDismissal() {
        let state = NativeTimelineScrollState.followingBottom(
            virtualOffset: 1_172,
            target: 1_172,
            lastFollowRequestAt: 1
        )

        let result = NativeTimelineScrollCore.reduce(
            state: state,
            intent: .viewportChanged,
            geometry: geometry(
                offsetY: 880,
                contentHeight: 1_600,
                viewportHeight: 800,
                adjustedInsetBottom: 80,
                distanceToBottom: 0
            ),
            now: 2
        )

        XCTAssertEqual(
            result.state,
            .followingBottom(virtualOffset: 880, target: 880, lastFollowRequestAt: 2)
        )
        XCTAssertEqual(result.actions, [])
    }

    func testViewportChangeUsesFrameDriverInsteadOfRestartingBottomAnimation() {
        let result = NativeTimelineScrollCore.reduce(
            state: .keyboardFocus(NativeTimelineKeyboardFocusTransaction(token: 1, stableFrames: 0)),
            intent: .viewportChanged,
            geometry: geometry(
                offsetY: 880,
                contentHeight: 1_600,
                viewportHeight: 500,
                adjustedInsetBottom: 80,
                distanceToBottom: 300
            ),
            now: 2
        )

        XCTAssertEqual(
            result.state,
            .followingBottom(virtualOffset: 880, target: 1_180, lastFollowRequestAt: 2)
        )
        XCTAssertEqual(result.actions, [.startFrameDriver])
    }

    func testViewportChangeDuringUserInteractionPausesInsteadOfPulling() {
        let state = NativeTimelineScrollState.followingBottom(
            virtualOffset: 880,
            target: 880,
            lastFollowRequestAt: 1
        )

        let result = NativeTimelineScrollCore.reduce(
            state: state,
            intent: .viewportChanged,
            geometry: geometry(
                offsetY: 700,
                contentHeight: 1_600,
                viewportHeight: 500,
                adjustedInsetBottom: 80,
                distanceToBottom: 480,
                userInteracting: true
            ),
            now: 2
        )

        XCTAssertEqual(result.state, .pausedForUser)
        XCTAssertEqual(result.actions, [.stopFrameDriver])
    }

    func testKeyboardFocusCompletesOnTokenedBottomLayoutFrame() {
        let result = NativeTimelineScrollCore.reduce(
            state: .keyboardFocus(NativeTimelineKeyboardFocusTransaction(token: 7, stableFrames: 0)),
            intent: .layoutSettled(token: 7),
            geometry: geometry(offsetY: 520, distanceToBottom: 0),
            now: 3
        )

        XCTAssertEqual(
            result.state,
            .followingBottom(virtualOffset: 520, target: 520, lastFollowRequestAt: 3)
        )
        XCTAssertEqual(result.actions, [.markKeyboardFocusComplete])
    }

    func testKeyboardFocusNotAtBottomRequestsAnotherBottomAnchorPass() {
        let result = NativeTimelineScrollCore.reduce(
            state: .keyboardFocus(NativeTimelineKeyboardFocusTransaction(token: 7, stableFrames: 1)),
            intent: .layoutSettled(token: 7),
            geometry: geometry(offsetY: 300, distanceToBottom: 18),
            now: 4
        )

        XCTAssertEqual(
            result.state,
            .keyboardFocus(NativeTimelineKeyboardFocusTransaction(token: 7, stableFrames: 0))
        )
        XCTAssertEqual(result.actions, [])
    }

    func testKeyboardFocusIgnoresStaleLayoutSettledToken() {
        let state = NativeTimelineScrollState.keyboardFocus(
            NativeTimelineKeyboardFocusTransaction(token: 7, stableFrames: 1)
        )

        let result = NativeTimelineScrollCore.reduce(
            state: state,
            intent: .layoutSettled(token: 6),
            geometry: geometry(offsetY: 520, distanceToBottom: 0),
            now: 4
        )

        XCTAssertEqual(result.state, state)
        XCTAssertEqual(result.actions, [])
    }

    func testLayoutMetricsGrowthRefreshesFollowingBottomTarget() {
        let following = NativeTimelineScrollState.followingBottom(
            virtualOffset: 520,
            target: 520,
            lastFollowRequestAt: 1
        )

        let result = NativeTimelineScrollCore.reduce(
            state: following,
            intent: .layoutSettled(token: nil),
            geometry: geometry(offsetY: 520, contentHeight: 1_360, distanceToBottom: 40),
            now: 4
        )

        XCTAssertEqual(
            result.state,
            .followingBottom(virtualOffset: 520, target: 680, lastFollowRequestAt: 4)
        )
        XCTAssertEqual(result.actions, [.startFrameDriver])
    }

    func testLayoutMetricsSettledDoesNotResumePausedHistoryPosition() {
        let result = NativeTimelineScrollCore.reduce(
            state: .pausedForUser,
            intent: .layoutSettled(token: nil),
            geometry: geometry(offsetY: 200, contentHeight: 1_360, distanceToBottom: 480),
            now: 4
        )

        XCTAssertEqual(result.state, .pausedForUser)
        XCTAssertEqual(result.actions, [])
    }

    func testTokenedLayoutSettledDoesNotRefreshFollowingBottom() {
        let following = NativeTimelineScrollState.followingBottom(
            virtualOffset: 520,
            target: 520,
            lastFollowRequestAt: 1
        )

        let result = NativeTimelineScrollCore.reduce(
            state: following,
            intent: .layoutSettled(token: 7),
            geometry: geometry(offsetY: 520, contentHeight: 1_360, distanceToBottom: 40),
            now: 4
        )

        XCTAssertEqual(result.state, following)
        XCTAssertEqual(result.actions, [])
    }

    func testTickForwardAdoptsExternalOffsetAndNeverWritesBackward() {
        let following = NativeTimelineScrollState.followingBottom(
            virtualOffset: 400,
            target: 800,
            lastFollowRequestAt: 1
        )

        let result = NativeTimelineScrollCore.tick(
            state: following,
            geometry: geometry(offsetY: 650, contentHeight: 1_480),
            now: 2,
            dt: 1.0 / 120.0
        )

        guard case let .followingBottom(virtualOffset, target, _, _, _) = result.state else {
            return XCTFail("expected followingBottom")
        }
        XCTAssertEqual(target, 800)
        XCTAssertGreaterThan(virtualOffset, 650)
        guard case let .writeOffsetY(offsetY) = result.actions.first else {
            return XCTFail("expected writeOffsetY")
        }
        XCTAssertGreaterThan(offsetY, 650)
    }

    func testSettledFollowingStopsFrameDriverButKeepsBottomOwnership() {
        let following = NativeTimelineScrollState.followingBottom(
            virtualOffset: 520,
            target: 520,
            lastFollowRequestAt: 1
        )

        let result = NativeTimelineScrollCore.tick(
            state: following,
            geometry: geometry(offsetY: 520, distanceToBottom: 0),
            now: 2,
            dt: 1.0 / 120.0
        )

        XCTAssertEqual(
            result.state,
            .followingBottom(virtualOffset: 520, target: 520, lastFollowRequestAt: 2)
        )
        XCTAssertEqual(result.actions, [.writeOffsetY(520), .stopFrameDriver])
    }

    func testStreamGrowthDefersPinningAfterSettledFollowingStopped() {
        let following = NativeTimelineScrollState.followingBottom(
            virtualOffset: 520,
            target: 520,
            lastFollowRequestAt: 1
        )

        let result = NativeTimelineScrollCore.reduce(
            state: following,
            intent: .streamContentGrew(),
            geometry: geometry(offsetY: 520, contentHeight: 1_360, distanceToBottom: 40),
            now: 3
        )

        // 帧驱动已停后再次流式：直接钉到新的底部目标，不再重启弹簧追随。
        XCTAssertEqual(
            result.state,
            .followingBottom(virtualOffset: 680, target: 680, lastFollowRequestAt: 3)
        )
        // 流式贴底交给 SwiftUI 布局阶段的 .sizeChanges 锚点；driver 不写 offset，避免双机制争夺。
        XCTAssertEqual(result.actions, [])
    }

    // MARK: - 终态排空滞后允许度（lagAllowance）

    /// 流式拍携带的 allowance 仍进入跟随状态，但偏移已与底目标对齐。
    func testStreamGrowthCarriesLagAllowanceIntoFollowingState() {
        let following = NativeTimelineScrollState.followingBottom(
            virtualOffset: 500,
            target: 700,
            lastFollowRequestAt: 1
        )

        let result = NativeTimelineScrollCore.reduce(
            state: following,
            intent: .streamContentGrew(lagAllowance: 0.25),
            geometry: geometry(offsetY: 500, contentHeight: 1_600),
            now: 2
        )

        XCTAssertEqual(
            result.state,
            .followingBottom(virtualOffset: 920, target: 920, lastFollowRequestAt: 2, lagAllowance: 0.25)
        )
    }

    /// τ_eff = τ × allowance：同一帧的闭合比例按公式连续缩放，无离散跳变。
    func testLagAllowanceTightensTauContinuously() {
        let following = NativeTimelineScrollState.followingBottom(
            virtualOffset: 500,
            target: 800,
            lastFollowRequestAt: 1,
            lagAllowance: 0.25
        )
        let dt = 1.0 / 120.0

        let result = NativeTimelineScrollCore.tick(
            state: following,
            geometry: geometry(offsetY: 500, contentHeight: 1_480),
            now: 2,
            dt: dt
        )

        guard case let .writeOffsetY(offsetY) = result.actions.first else {
            return XCTFail("expected writeOffsetY")
        }
        let tauEff = NativeTimelineScrollCore.tau * 0.25
        let expected = NativeTimelineScrollCore.springStep(
            from: 500, velocity: 0, target: 800, tau: tauEff, dt: dt
        ).position
        XCTAssertEqual(offsetY, expected, accuracy: 0.5)
        let untightened = NativeTimelineScrollCore.springStep(
            from: 500, velocity: 0, target: 800, tau: NativeTimelineScrollCore.tau, dt: dt
        ).position
        XCTAssertGreaterThan(offsetY, untightened + 1, "allowance 收紧后同一帧必须闭合得更多")
    }

    /// allowance 越界读数钳制：≤0 用下限（保持严格小于 1 的每帧闭合率），
    /// ≥1 与流式期完全一致。
    func testLagAllowanceClampedToMinimumAndOne() {
        let dt = 1.0 / 120.0
        func tickedVirtual(_ allowance: CGFloat) -> CGFloat {
            let result = NativeTimelineScrollCore.tick(
                state: .followingBottom(
                    virtualOffset: 500,
                    target: 800,
                    lastFollowRequestAt: 1,
                    lagAllowance: allowance
                ),
                geometry: geometry(offsetY: 500, contentHeight: 1_480),
                now: 2,
                dt: dt
            )
            guard case let .writeOffsetY(offsetY) = result.actions.first else {
                XCTFail("expected writeOffsetY")
                return 0
            }
            return offsetY
        }

        XCTAssertEqual(
            tickedVirtual(0),
            tickedVirtual(NativeTimelineScrollCore.minimumLagAllowance),
            accuracy: 0.001
        )
        XCTAssertEqual(tickedVirtual(5), tickedVirtual(1), accuracy: 0.001)
        // 下限 τ_eff 仍保持指数形态：单帧不瞬时贴底，残余交给终态钉底收口。
        XCTAssertLessThan(tickedVirtual(NativeTimelineScrollCore.minimumLagAllowance), 799)
    }

    /// 端到端时序契约：排空尾拍 allowance 收紧后，滞后在流式段内清零，
    /// generationTerminated 的钉底不再产生任何位移写入——完成零跳变。
    func testTightenedAllowanceConvergesBeforeTerminalPin() {
        let almostThere = NativeTimelineScrollState.followingBottom(
            virtualOffset: 500,
            target: 520,
            lastFollowRequestAt: 1,
            lagAllowance: NativeTimelineScrollCore.minimumLagAllowance
        )

        // 二阶跟随从静止起步需要两帧闭合（一阶是一帧）；排空期仍在终态前清零。
        let firstTick = NativeTimelineScrollCore.tick(
            state: almostThere,
            geometry: geometry(offsetY: 500, contentHeight: 1_200),
            now: 2,
            dt: 1.0 / 60.0
        )
        guard case let .followingBottom(firstVirtual, _, _, _, _) = firstTick.state else {
            return XCTFail("expected followingBottom")
        }
        let ticked = NativeTimelineScrollCore.tick(
            state: firstTick.state,
            geometry: geometry(offsetY: firstVirtual, contentHeight: 1_200),
            now: 2 + 1.0 / 60.0,
            dt: 1.0 / 60.0
        )
        guard case let .followingBottom(virtualOffset, _, _, _, _) = ticked.state else {
            return XCTFail("expected followingBottom")
        }
        XCTAssertLessThan(520 - virtualOffset, NativeTimelineScrollCore.arrivalEpsilon)

        let terminal = NativeTimelineScrollCore.reduce(
            state: ticked.state,
            intent: .generationTerminated,
            geometry: geometry(offsetY: virtualOffset, contentHeight: 1_200, distanceToBottom: 0),
            now: 3
        )
        let settledTick = NativeTimelineScrollCore.tick(
            state: terminal.state,
            geometry: geometry(offsetY: virtualOffset, contentHeight: 1_200, distanceToBottom: 0),
            now: 3 + 1.0 / 120.0,
            dt: 1.0 / 120.0
        )
        let writeActions = settledTick.actions.filter {
            if case .writeOffsetY = $0 { return true }
            return false
        }
        XCTAssertTrue(
            writeActions.isEmpty,
            "滞后已在排空期清零，终态收锚首拍不得再写入位移：\(settledTick.actions)"
        )
    }

    /// 终态收锚的方向语义：晚到的「增长」（最后一拍文本布局延迟落地）以基础
    /// τ 缓动追入（书写的延续，非跳变）；「收缩」（推理卡收起）保持瞬时钉底
    /// （既有契约，防"再滑一段"复发）。
    func testTerminalSettleEasesLateGrowthButSnapsShrink() {
        let settling = NativeTimelineScrollState.settlingAfterTerminal(
            virtualOffset: 520,
            target: 520,
            lastLayoutAt: 2
        )
        let dt = 1.0 / 120.0

        // 晚到增长：底部 520 → 570（contentHeight 1_250）。
        let grown = NativeTimelineScrollCore.tick(
            state: settling,
            geometry: geometry(offsetY: 520, contentHeight: 1_250, distanceToBottom: 50),
            now: 2 + dt,
            dt: dt
        )
        guard case let .writeOffsetY(grownOffset) = grown.actions.first else {
            return XCTFail("expected writeOffsetY for late growth")
        }
        let alpha = 1 - exp(-dt / NativeTimelineScrollCore.tau)
        XCTAssertEqual(
            grownOffset,
            520 + 50 * alpha,
            accuracy: 0.5,
            "晚到增长必须按基础 τ 的指数闭合追入，不得一帧钉死"
        )

        // 收缩：底部 520 → 320（contentHeight 1_000），瞬时钉底。
        let shrunk = NativeTimelineScrollCore.tick(
            state: settling,
            geometry: geometry(offsetY: 520, contentHeight: 1_000, distanceToBottom: 200),
            now: 2 + dt,
            dt: dt
        )
        XCTAssertEqual(
            shrunk.actions,
            [.writeOffsetY(320)],
            "收缩方向保持瞬时钉底（推理卡收起 ramp 已是连续高度源）"
        )
    }

    // MARK: - 轻点误伤恢复 & 磁吸回底

    @MainActor
    func testAccidentalTapRestoresFollowOnlyForTrueTapsDuringGeneration() {
        XCTAssertTrue(NativeChatTimelineView.shouldRestoreFollowAfterAccidentalTap(
            wasFollowingAtTouchDown: true,
            dragPhaseOccurred: false,
            generationActive: true
        ))
        XCTAssertFalse(NativeChatTimelineView.shouldRestoreFollowAfterAccidentalTap(
            wasFollowingAtTouchDown: true,
            dragPhaseOccurred: true,
            generationActive: true
        ), "真实拖拽（出现过 dragging 相位）交给静止判定，不在此恢复"
        )
        XCTAssertFalse(NativeChatTimelineView.shouldRestoreFollowAfterAccidentalTap(
            wasFollowingAtTouchDown: false,
            dragPhaseOccurred: false,
            generationActive: true
        ), "按下前本就在读历史（非跟随），轻点不得改变语义"
        )
        XCTAssertFalse(NativeChatTimelineView.shouldRestoreFollowAfterAccidentalTap(
            wasFollowingAtTouchDown: true,
            dragPhaseOccurred: false,
            generationActive: false
        ), "生成已结束无跟随可恢复"
        )
    }

    func testMagneticSnapPredictsLandingPointContinuously() {
        XCTAssertTrue(NativeTimelineMagneticBottomPolicy.shouldSnap(
            releaseVelocityY: -800,
            distanceToBottom: 200
        ), "预测行程 200pt 恰好落底，命中容差"
        )
        XCTAssertFalse(NativeTimelineMagneticBottomPolicy.shouldSnap(
            releaseVelocityY: -200,
            distanceToBottom: 200
        ), "弱甩预测落点距底 150pt，等静止判定"
        )
        XCTAssertFalse(NativeTimelineMagneticBottomPolicy.shouldSnap(
            releaseVelocityY: 300,
            distanceToBottom: 10
        ), "向下甩（远离底部）不吸"
        )
        XCTAssertTrue(NativeTimelineMagneticBottomPolicy.shouldSnap(
            releaseVelocityY: -400,
            distanceToBottom: 30
        ), "近底轻甩预测过冲，直接接管"
        )
    }

    @MainActor
    func testKeyboardViewportShrinkSynchronizesBottomWhenAtBottomAndPreservesHistoryWhenPaused() {
        let driver = NativeTimelineScrollDriver()
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scrollView.contentSize = CGSize(width: 390, height: 1_600)
        scrollView.contentOffset = CGPoint(x: 0, y: 800)
        driver.attach(scrollView)

        // 1) 在底部时键盘弹起（可用高度 800 -> 464）：同步跟到底部新目标 1136。
        driver.handleKeyboardWillChangeFrame(duration: 0.25, curveRaw: 7)
        scrollView.frame = CGRect(x: 0, y: 0, width: 390, height: 464)
        driver.handleLayoutMetricsChanged()
        XCTAssertEqual(scrollView.contentOffset.y, 1_136, accuracy: 0.5)

        // 2) 在底部时键盘收起（可用高度 464 -> 800）：同步回锚到 800。
        driver.handleKeyboardWillChangeFrame(duration: 0.25, curveRaw: 7)
        scrollView.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        driver.handleLayoutMetricsChanged()
        XCTAssertEqual(scrollView.contentOffset.y, 800, accuracy: 0.5)

        // 3) 用户上滑浏览历史后（pausedForUser, offsetY = 240）：键盘弹起不得拉回底部。
        driver.submit(.userDragBegan)
        scrollView.contentOffset = CGPoint(x: 0, y: 240)
        driver.submit(.userDragEnded(isAtBottom: false))
        driver.handleKeyboardWillChangeFrame(duration: 0.25, curveRaw: 7)
        scrollView.frame = CGRect(x: 0, y: 0, width: 390, height: 464)
        driver.handleLayoutMetricsChanged()
        XCTAssertEqual(scrollView.contentOffset.y, 240, accuracy: 0.5)
    }

    @MainActor
    func testTapDismissPolicyAllowsPlainTextAndBlankAreaWhilePreservingLinksControlsAndSelection() {
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        let contentView = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scrollView.addSubview(contentView)

        let button = UIButton(frame: CGRect(x: 16, y: 16, width: 100, height: 44))
        contentView.addSubview(button)

        let textView = UITextView(frame: CGRect(x: 16, y: 80, width: 320, height: 120))
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        let attributed = NSMutableAttributedString(string: "普通正文段落 ")
        let linkStart = attributed.length
        attributed.append(NSAttributedString(
            string: "https://example.com",
            attributes: [.link: URL(string: "https://example.com")!]
        ))
        let linkRange = NSRange(location: linkStart, length: attributed.length - linkStart)
        textView.attributedText = attributed
        textView.layoutIfNeeded()
        contentView.addSubview(textView)

        // 空白区域点击 -> 允许收起键盘
        XCTAssertTrue(
            NativeTimelineTapDismissPolicy.shouldAllowTapToDismiss(
                in: scrollView,
                hitView: contentView,
                locationInHitView: CGPoint(x: 200, y: 500)
            )
        )

        // 按钮控件点击 -> 不触发收起键盘
        XCTAssertFalse(
            NativeTimelineTapDismissPolicy.shouldAllowTapToDismiss(
                in: scrollView,
                hitView: button,
                locationInHitView: CGPoint(x: 20, y: 20)
            )
        )

        // 普通消息文本点击 -> 允许收起键盘
        let plainGlyphIndex = textView.layoutManager.glyphIndexForCharacter(at: 1)
        let plainRect = textView.layoutManager.boundingRect(
            forGlyphRange: NSRange(location: plainGlyphIndex, length: 1),
            in: textView.textContainer
        )
        let plainPoint = CGPoint(
            x: plainRect.midX + textView.textContainerInset.left,
            y: plainRect.midY + textView.textContainerInset.top
        )
        XCTAssertTrue(
            NativeTimelineTapDismissPolicy.shouldAllowTapToDismiss(
                in: scrollView,
                hitView: textView,
                locationInHitView: plainPoint
            )
        )

        // 链接文本点击 -> 不拦截链接，不触发收起键盘
        let linkGlyphRange = textView.layoutManager.glyphRange(
            forCharacterRange: linkRange,
            actualCharacterRange: nil
        )
        let linkRect = textView.layoutManager.boundingRect(
            forGlyphRange: linkGlyphRange,
            in: textView.textContainer
        )
        let linkPoint = CGPoint(
            x: linkRect.midX + textView.textContainerInset.left,
            y: linkRect.midY + textView.textContainerInset.top
        )
        XCTAssertFalse(
            NativeTimelineTapDismissPolicy.shouldAllowTapToDismiss(
                in: scrollView,
                hitView: textView,
                locationInHitView: linkPoint
            )
        )

        // 存在活动文本选区时点击 -> 不打断选词复制
        textView.selectedRange = NSRange(location: 0, length: 2)
        XCTAssertFalse(
            NativeTimelineTapDismissPolicy.shouldAllowTapToDismiss(
                in: scrollView,
                hitView: textView,
                locationInHitView: plainPoint
            )
        )
    }
}

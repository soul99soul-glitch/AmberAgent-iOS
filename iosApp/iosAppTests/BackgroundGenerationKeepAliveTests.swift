import BackgroundTasks
import UIKit
import XCTest
@testable import iosApp

/// 机制层的红绿门禁。短窗与两条可选长腿都靠闭包注入替身验证，不需要真机——
/// 唯一测不到的是 `adopt`（`BGContinuedProcessingTask` 无法构造），
/// 那一段只能靠设备验证。音频腿在测试里用 spy，不真正开 AVAudioSession。
@MainActor
final class BackgroundGenerationKeepAliveTests: XCTestCase {
    /// 记录机制层对系统的每一次调用，并留出手动触发到期的入口。
    @MainActor
    private final class SystemSpy {
        var begunNames: [String] = []
        var endedTaskIds: [UIBackgroundTaskIdentifier] = []
        var submittedRequests: [BGContinuedProcessingTaskRequest] = []
        var cancelledIdentifiers: [String] = []
        var registeredIdentifiers: [String] = []
        var events: [String] = []
        /// 按 begin 顺序保存的到期回调，测试用它模拟 30 秒到点。
        var expirationHandlers: [() -> Void] = []

        var nextTaskId: Int = 1
        var refusesUIKitTask = false
        var registrationResult = true
        var submitError: Error?
        /// Fail the first N submit attempts, then succeed.
        var remainingSubmitFailures: Int = 0
        var onSubmitAttemptFinished: (() -> Void)?
        let audio = AudioSpy()
        let location = LocationSpy()

        func makeKeepAlive(
            systemSubmitRetryDelayNanoseconds: UInt64 = 1_500_000_000,
            isApplicationForeground: @escaping () -> Bool = { true },
            isAudioKeepAliveEnabled: @escaping () -> Bool = { false },
            idleReleaseGraceNanoseconds: UInt64 = 60_000_000_000,
            now: @escaping () -> Date = Date.init,
            livenessHeartbeatMaxIdle: TimeInterval = 180
        ) -> BackgroundGenerationKeepAlive {
            BackgroundGenerationKeepAlive(
                beginBackgroundTask: { [self] name, expiration in
                    begunNames.append(name)
                    events.append("begin")
                    expirationHandlers.append(expiration)
                    if refusesUIKitTask { return .invalid }
                    let identifier = UIBackgroundTaskIdentifier(rawValue: nextTaskId)
                    nextTaskId += 1
                    return identifier
                },
                endBackgroundTask: { [self] identifier in
                    endedTaskIds.append(identifier)
                    events.append("end")
                },
                submitTaskRequest: { [self] request in
                    defer { onSubmitAttemptFinished?() }
                    if remainingSubmitFailures > 0 {
                        remainingSubmitFailures -= 1
                        events.append("submit-fail")
                        throw SubmitFailure()
                    }
                    if let submitError {
                        events.append("submit-fail")
                        throw submitError
                    }
                    events.append("submit")
                    submittedRequests.append(request)
                },
                cancelTaskRequest: { [self] identifier in
                    cancelledIdentifiers.append(identifier)
                },
                registerLaunchHandler: { [self] identifier, _ in
                    registeredIdentifiers.append(identifier)
                    return registrationResult
                },
                systemSubmitRetryDelayNanoseconds: systemSubmitRetryDelayNanoseconds,
                isApplicationForeground: isApplicationForeground,
                audioKeepAlive: audio,
                locationKeepAlive: location,
                isAudioKeepAliveEnabled: isAudioKeepAliveEnabled,
                idleReleaseGraceNanoseconds: idleReleaseGraceNanoseconds,
                now: now,
                livenessHeartbeatMaxIdle: livenessHeartbeatMaxIdle
            )
        }
    }

    @MainActor
    private final class AudioSpy: BackgroundAudioKeepAliveControlling {
        var isActive = false
        /// Models the real implementation's async window: true from `start()`
        /// until the (simulated) attempt resolves via `completeStart`.
        var isStarting = false
        var isStartingOrActive: Bool { isStarting || isActive }
        var startSucceeds = true
        /// When false, `start()` only enters the "starting" state instead of
        /// resolving synchronously — the test drives the outcome later via
        /// `completeStart`, mirroring `BackgroundAudioKeepAlive`'s real
        /// dispatch-then-verify recovery.
        var startsSynchronously = true
        var startCount = 0
        var stopCount = 0

        func start() {
            startCount += 1
            if startsSynchronously {
                isActive = startSucceeds
            } else {
                isStarting = true
            }
        }

        func stop() {
            stopCount += 1
            isActive = false
            isStarting = false
        }

        /// Test-only: resolve a `startsSynchronously == false` attempt.
        func completeStart(success: Bool) {
            isStarting = false
            isActive = success
        }
    }

    @MainActor
    private final class LocationSpy: BackgroundLocationKeepAliveControlling {
        var isActive = false
        var setNeededCalls: [Bool] = []
        func setNeeded(_ needed: Bool) {
            setNeededCalls.append(needed)
        }
    }

    private struct SubmitFailure: Error {}

    // MARK: - liveness heartbeat

    func testLivenessHeartbeatAdvancesIndeterminateProgressBetweenWorkReports() {
        let spy = SystemSpy()
        var clock = Date(timeIntervalSince1970: 0)
        let keepAlive = spy.makeKeepAlive(now: { clock }, livenessHeartbeatMaxIdle: 60)
        keepAlive.begin("phone", title: "Amber", subtitle: "")
        keepAlive.updateProgress("phone", completed: 0, total: -1)

        clock += 30
        XCTAssertTrue(keepAlive.livenessHeartbeatTick("phone"))
        clock += 25
        XCTAssertTrue(keepAlive.livenessHeartbeatTick("phone"))
        XCTAssertEqual(keepAlive.reportedProgress(for: "phone"), 2)

        // A phase report without a new count is still evidence of work.
        keepAlive.updateProgress("phone", completed: 0, total: -1)
        XCTAssertEqual(keepAlive.reportedProgress(for: "phone"), 2)
        clock += 50
        XCTAssertTrue(keepAlive.livenessHeartbeatTick("phone"))
        XCTAssertEqual(keepAlive.reportedProgress(for: "phone"), 3)
    }

    func testHeartbeatLeasesReportADeterminateGrowingTotalToTheSystem() {
        XCTAssertEqual(BackgroundGenerationKeepAlive.systemTotal(total: -1, completed: 7, heartbeat: true), 107)
        XCTAssertEqual(BackgroundGenerationKeepAlive.systemTotal(total: -1, completed: 7, heartbeat: false), -1,
                       "other indeterminate leases keep their semantics")
        XCTAssertEqual(BackgroundGenerationKeepAlive.systemTotal(total: 4, completed: 2, heartbeat: true), 4)
        XCTAssertNil(BackgroundGenerationKeepAlive.systemTotal(total: nil, completed: 0, heartbeat: true))
    }

    func testLivenessHeartbeatPausesWhileIdleAndResumesOnRealWork() {
        let spy = SystemSpy()
        var clock = Date(timeIntervalSince1970: 0)
        let keepAlive = spy.makeKeepAlive(now: { clock }, livenessHeartbeatMaxIdle: 60)
        keepAlive.begin("phone", title: "Amber", subtitle: "")
        keepAlive.updateProgress("phone", completed: 0, total: -1)

        clock += 61
        XCTAssertTrue(keepAlive.livenessHeartbeatTick("phone"), "idle pauses beats but keeps the loop")
        XCTAssertEqual(keepAlive.reportedProgress(for: "phone"), 0)
        XCTAssertTrue(keepAlive.holdsLease("phone"), "idle leaves expiry to the system, not to us")

        // E.g. the user hands control back after a long takeover.
        keepAlive.updateProgress("phone", completed: 0)
        clock += 10
        XCTAssertTrue(keepAlive.livenessHeartbeatTick("phone"))
        XCTAssertEqual(keepAlive.reportedProgress(for: "phone"), 1)
    }

    func testFailedTransferRestoresLivenessHeartbeat() {
        let spy = SystemSpy()
        var clock = Date(timeIntervalSince1970: 0)
        let keepAlive = spy.makeKeepAlive(now: { clock })
        keepAlive.begin("phone", title: "Amber", subtitle: "")
        keepAlive.updateProgress("phone", completed: 2, total: -1)
        keepAlive.enableLivenessHeartbeat("phone")

        XCTAssertFalse(keepAlive.transfer("phone") { false })
        XCTAssertTrue(keepAlive.hasLivenessHeartbeat("phone"))
        clock += 10
        XCTAssertTrue(keepAlive.livenessHeartbeatTick("phone"))
        XCTAssertEqual(keepAlive.reportedProgress(for: "phone"), 3)
        // The restored lease keeps the flag, so a second failed transfer restores it again.
        XCTAssertFalse(keepAlive.transfer("phone") { false })
        XCTAssertTrue(keepAlive.hasLivenessHeartbeat("phone"))

        keepAlive.end("phone")
        XCTAssertFalse(keepAlive.hasLivenessHeartbeat("phone"))
    }

    func testLivenessHeartbeatStopsAfterLeaseEnds() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()
        keepAlive.begin("phone", title: "Amber", subtitle: "")
        keepAlive.enableLivenessHeartbeat("phone")
        XCTAssertTrue(keepAlive.hasLivenessHeartbeat("phone"))
        keepAlive.end("phone")
        XCTAssertFalse(keepAlive.hasLivenessHeartbeat("phone"))
        XCTAssertFalse(keepAlive.livenessHeartbeatTick("phone"))
        XCTAssertNil(keepAlive.reportedProgress(for: "phone"))
    }

    // MARK: - begin

    func testBeginTakesUITaskAndSubmitsQueuedRequest() throws {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()

        keepAlive.begin("run-1", title: "Amber 正在生成", subtitle: "GPT")

        XCTAssertEqual(spy.begunNames, ["AmberGeneration-run-1"])
        let request = try XCTUnwrap(spy.submittedRequests.first)
        XCTAssertEqual(spy.submittedRequests.count, 1)
        XCTAssertEqual(request.identifier, keepAlive.identifier(for: "run-1"))
        XCTAssertEqual(spy.registeredIdentifiers, [request.identifier])
        XCTAssertEqual(request.title, "Amber 正在生成")
        XCTAssertEqual(request.subtitle, "GPT")
        // 系统暂时没有资源时要继续排队，不能把尚未接管当成业务失败。
        XCTAssertEqual(request.strategy, .queue)
        XCTAssertTrue(keepAlive.holdsLease("run-1"))
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .submitted)
    }

    func testBeginWhileBackgroundedKeepsOnlyUIKitLease() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive(isApplicationForeground: { false })

        keepAlive.begin("run-1", title: "t", subtitle: "s")

        XCTAssertEqual(spy.begunNames, ["AmberGeneration-run-1"])
        XCTAssertTrue(spy.registeredIdentifiers.isEmpty)
        XCTAssertTrue(spy.submittedRequests.isEmpty)
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .uiOnly)
    }

    func testBeginCanSkipSystemTaskWhileKeepingUIKitLease() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()

        keepAlive.begin(
            "novel-run",
            title: "Amber 小说创作中",
            subtitle: "后台生成",
            submitSystemTask: false
        )

        XCTAssertEqual(spy.begunNames, ["AmberGeneration-novel-run"])
        XCTAssertTrue(spy.registeredIdentifiers.isEmpty)
        XCTAssertTrue(spy.submittedRequests.isEmpty)
        XCTAssertTrue(keepAlive.holdsLease("novel-run"))
        XCTAssertEqual(keepAlive.executionAssertion(for: "novel-run"), .uiOnly)
    }

    func testInvalidUIKitTaskWithoutSystemSubmissionOwnsNoExecution() {
        let keepAlive = BackgroundGenerationKeepAlive(
            beginBackgroundTask: { _, _ in .invalid },
            endBackgroundTask: { _ in },
            submitTaskRequest: { _ in },
            cancelTaskRequest: { _ in },
            registerLaunchHandler: { _, _ in true },
            audioKeepAlive: NoOpBackgroundAudioKeepAlive(),
            isAudioKeepAliveEnabled: { false }
        )

        keepAlive.begin("run-invalid", title: "t", subtitle: "s", submitSystemTask: false)

        XCTAssertTrue(keepAlive.holdsLease("run-invalid"))
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-invalid"), .none)
    }

    func testPromoteSystemTaskSubmitsAfterDeferredBegin() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()

        keepAlive.begin(
            "novel-run",
            title: "Amber 小说创作中",
            subtitle: "准备生成",
            submitSystemTask: false
        )
        XCTAssertTrue(spy.submittedRequests.isEmpty)

        keepAlive.promoteSystemTaskIfNeeded("novel-run", subtitle: "正在生成正文")

        XCTAssertEqual(spy.submittedRequests.count, 1)
        XCTAssertEqual(spy.submittedRequests.first?.subtitle, "正在生成正文")
        XCTAssertTrue(keepAlive.holdsLease("novel-run"))
        XCTAssertEqual(keepAlive.executionAssertion(for: "novel-run"), .submitted)

        // Idempotent: do not queue a second system request for the same lease.
        keepAlive.promoteSystemTaskIfNeeded("novel-run", subtitle: "再次 promote")
        XCTAssertEqual(spy.submittedRequests.count, 1)
    }

    func testIdentifierStaysInsidePermittedNamespace() {
        let keepAlive = SystemSpy().makeKeepAlive()

        // Info.plist 只放行 `<bundle>.keepalive.*`，越界会被 register 拒掉。
        let identifier = keepAlive.identifier(for: "run/1 :: 议会")

        // 硬编码期望值，不要拿实现里那套谓词再算一遍——那样断言恒真，
        // 测的是标准库不是这段代码。CJK 也必须被换掉：`isLetter` 对它是 true。
        XCTAssertEqual(
            identifier,
            "\(Bundle.main.bundleIdentifier ?? "app.amber.ios").keepalive.run-1------"
        )
    }

    func testBeginIsIdempotentForSameLease() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()

        keepAlive.begin("run-1", title: "t", subtitle: "s")
        keepAlive.begin("run-1", title: "t", subtitle: "s")

        XCTAssertEqual(spy.begunNames.count, 1)
        XCTAssertEqual(spy.submittedRequests.count, 1)
    }

    func testSubmitFailureSchedulesOneRetryThenSucceeds() async {
        let spy = SystemSpy()
        spy.remainingSubmitFailures = 1
        let keepAlive = spy.makeKeepAlive(systemSubmitRetryDelayNanoseconds: 20_000_000)

        keepAlive.begin("run-1", title: "Amber 正在生成", subtitle: "GPT")
        XCTAssertEqual(spy.events, ["begin", "submit-fail"])
        XCTAssertTrue(spy.submittedRequests.isEmpty)
        XCTAssertTrue(keepAlive.holdsLease("run-1"))

        let retryFinished = expectation(description: "The scheduled resubmission finishes")
        spy.onSubmitAttemptFinished = { retryFinished.fulfill() }
        await fulfillment(of: [retryFinished], timeout: 5)

        XCTAssertEqual(spy.events, ["begin", "submit-fail", "submit"])
        XCTAssertEqual(spy.submittedRequests.count, 1)
        XCTAssertTrue(keepAlive.holdsLease("run-1"))
    }

    func testSubmitFailureRetryDoesNotLoopForever() async {
        let spy = SystemSpy()
        // Always fail: first submit + exactly one scheduled retry.
        spy.submitError = SubmitFailure()
        let keepAlive = spy.makeKeepAlive(systemSubmitRetryDelayNanoseconds: 20_000_000)
        let retryFinished = expectation(description: "The scheduled submit retry finishes")
        let unexpectedRetry = expectation(description: "No further submit retries occur")
        unexpectedRetry.isInverted = true
        var submitAttempts = 0
        spy.onSubmitAttemptFinished = {
            submitAttempts += 1
            if submitAttempts == 2 {
                retryFinished.fulfill()
            } else if submitAttempts == 3 {
                unexpectedRetry.fulfill()
            }
        }

        keepAlive.begin("run-1", title: "t", subtitle: "s")
        await fulfillment(of: [retryFinished], timeout: 5)
        // Observe five retry intervals after the actual retry, even if its task started late.
        await fulfillment(of: [unexpectedRetry], timeout: 0.1)

        XCTAssertTrue(keepAlive.holdsLease("run-1"))
        XCTAssertTrue(spy.submittedRequests.isEmpty)
        XCTAssertEqual(spy.begunNames.count, 1)
        XCTAssertEqual(spy.events.filter { $0 == "submit-fail" }.count, 2)
    }

    func testSubmitFailureDoesNotRetryAfterAppMovesToBackground() async {
        let spy = SystemSpy()
        spy.remainingSubmitFailures = 1
        var isForeground = true
        let keepAlive = spy.makeKeepAlive(
            systemSubmitRetryDelayNanoseconds: 20_000_000,
            isApplicationForeground: { isForeground }
        )

        keepAlive.begin("run-1", title: "t", subtitle: "s")
        isForeground = false
        try? await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(spy.events, ["begin", "submit-fail"])
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .uiOnly)
    }

    func testAbandonSystemAssertionCancelsPendingRetryWithoutDroppingUIKitLease() async {
        let spy = SystemSpy()
        spy.remainingSubmitFailures = 1
        let keepAlive = spy.makeKeepAlive(systemSubmitRetryDelayNanoseconds: 50_000_000)

        keepAlive.begin("run-1", title: "t", subtitle: "s")
        XCTAssertEqual(spy.events, ["begin", "submit-fail"])

        keepAlive.abandonSystemAssertion("run-1")
        XCTAssertTrue(keepAlive.holdsLease("run-1"))
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .uiOnly)
        XCTAssertEqual(spy.cancelledIdentifiers, [keepAlive.identifier(for: "run-1")])

        try? await Task.sleep(nanoseconds: 120_000_000)
        // No second submit after abandon.
        XCTAssertEqual(spy.events.filter { $0 == "submit" }.count, 0)
        XCTAssertEqual(spy.events.filter { $0 == "submit-fail" }.count, 1)
    }

    func testTransferReleasesGenericLeaseBeforeStartingDedicatedRequest() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()
        keepAlive.begin("run-1", title: "t", subtitle: "s")

        let didStart = keepAlive.transfer("run-1") {
            spy.events.append("dedicated-submit")
            return true
        }

        XCTAssertTrue(didStart)
        XCTAssertFalse(keepAlive.holdsLease("run-1"))
        XCTAssertFalse(keepAlive.holdsLease(keepAlive.handoffBridgeLeaseId(for: "run-1")))
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .none)
        XCTAssertEqual(
            spy.events,
            ["begin", "submit", "begin", "end", "dedicated-submit", "end"]
        )
    }

    func testTransferRestoresGenericLeaseWhenDedicatedRequestFails() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()
        keepAlive.begin("run-1", title: "t", subtitle: "s")

        let didStart = keepAlive.transfer("run-1") {
            spy.events.append("dedicated-submit")
            return false
        }

        XCTAssertFalse(didStart)
        XCTAssertTrue(keepAlive.holdsLease("run-1"))
        XCTAssertFalse(keepAlive.holdsLease(keepAlive.handoffBridgeLeaseId(for: "run-1")))
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .submitted)
        XCTAssertEqual(
            spy.events,
            ["begin", "submit", "begin", "end", "dedicated-submit", "begin", "submit", "end"]
        )
    }

    func testTransferKeepsAudioAliveUntilDedicatedLeaseBegins() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive(
            isApplicationForeground: { false },
            isAudioKeepAliveEnabled: { true }
        )
        keepAlive.begin("run-1", title: "t", subtitle: "s", allowsAudioLeg: true)
        XCTAssertTrue(spy.audio.isActive)

        var audioDuringStart = false
        let dedicatedId = "chat-bg-run-1"
        let didStart = keepAlive.transfer("run-1") {
            audioDuringStart = spy.audio.isActive
            keepAlive.begin(
                dedicatedId,
                title: "t",
                subtitle: "s",
                submitSystemTask: false,
                allowsAudioLeg: true
            )
            spy.events.append("dedicated-submit")
            return true
        }

        XCTAssertTrue(didStart)
        XCTAssertTrue(audioDuringStart)
        XCTAssertTrue(spy.audio.isActive)
        XCTAssertFalse(keepAlive.holdsLease("run-1"))
        XCTAssertFalse(keepAlive.holdsLease(keepAlive.handoffBridgeLeaseId(for: "run-1")))
        XCTAssertTrue(keepAlive.holdsLease(dedicatedId))
        XCTAssertEqual(keepAlive.executionAssertion(for: dedicatedId), .uiOnly)
    }

    func testConcurrentLeasesAreTrackedIndependently() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()

        keepAlive.begin("run-1", title: "t", subtitle: "s")
        keepAlive.begin("run-2", title: "t", subtitle: "s")
        XCTAssertEqual(keepAlive.activeLeaseIds, ["run-1", "run-2"])

        keepAlive.end("run-1")
        XCTAssertEqual(keepAlive.activeLeaseIds, ["run-2"])
        XCTAssertFalse(keepAlive.holdsLease("run-1"))
        XCTAssertTrue(keepAlive.holdsLease("run-2"))
    }

    // MARK: - end

    func testEndReleasesUITaskAndDropsLease() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()

        keepAlive.begin("run-1", title: "t", subtitle: "s")
        keepAlive.end("run-1")

        XCTAssertEqual(spy.endedTaskIds.count, 1)
        XCTAssertFalse(keepAlive.holdsLease("run-1"))
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .none)
    }

    func testEndCancelsTheSubmittedRequest() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()

        keepAlive.begin("run-1", title: "t", subtitle: "s")
        XCTAssertTrue(spy.cancelledIdentifiers.isEmpty)
        keepAlive.end("run-1")

        // 已提交但尚未接管的请求也要撤；否则系统可能在业务早已结束后才调度到。
        XCTAssertEqual(spy.cancelledIdentifiers, [keepAlive.identifier(for: "run-1")])
    }

    func testQueuedPhoneRequestRetainsOnlyItsLiveUIKitWindowUntilAdoption() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()
        keepAlive.begin("phone", title: "Amber", subtitle: "", submitSystemTask: false, allowsAudioLeg: true)
        keepAlive.enableLivenessHeartbeat("phone")
        keepAlive.promoteSystemTaskIfNeeded("phone")
        XCTAssertEqual(keepAlive.executionAssertion(for: "phone"), .submitted)
        XCTAssertTrue(keepAlive.hasValidExecutionAssertion, "Returning during launch must not interrupt phone control")

        spy.expirationHandlers.first?()
        XCTAssertFalse(keepAlive.hasValidExecutionAssertion, "A queued request alone cannot protect the run")
        XCTAssertTrue(spy.cancelledIdentifiers.isEmpty)
        keepAlive.end("phone")
    }

    func testUITaskExpirationKeepsQueuedRequestForSystemAdoption() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()
        var expired = 0

        keepAlive.begin("run-1", title: "t", subtitle: "s") { expired += 1 }
        spy.expirationHandlers.first?()

        XCTAssertTrue(spy.cancelledIdentifiers.isEmpty)
        XCTAssertEqual(expired, 0)
        XCTAssertTrue(keepAlive.holdsLease("run-1"))
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .submitted)
        XCTAssertEqual(spy.endedTaskIds.count, 1)
    }

    func testEndIsIdempotent() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()

        keepAlive.begin("run-1", title: "t", subtitle: "s")
        keepAlive.end("run-1")
        keepAlive.end("run-1")
        keepAlive.end("never-started")

        XCTAssertEqual(spy.endedTaskIds.count, 1)
    }

    func testEndDoesNotFireOnExpire() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()
        var expired = 0

        keepAlive.begin("run-1", title: "t", subtitle: "s") { expired += 1 }
        keepAlive.end("run-1")

        // 正常跑完不是失去执行权，触发交接就会白白重跑一遍。
        XCTAssertEqual(expired, 0)
    }

    // MARK: - 短腿到期

    func testUITaskExpirationBeforeAdoptionDropsLeaseAndNotifiesOwner() {
        let spy = SystemSpy()
        spy.submitError = SubmitFailure()
        let keepAlive = spy.makeKeepAlive(isAudioKeepAliveEnabled: { false })
        var expired = 0
        var heldInsideCallback: Bool?

        keepAlive.begin("run-1", title: "t", subtitle: "s") {
            expired += 1
            heldInsideCallback = keepAlive.holdsLease("run-1")
        }
        spy.expirationHandlers.first?()

        XCTAssertEqual(expired, 1)
        XCTAssertFalse(keepAlive.holdsLease("run-1"))
        // 回调里必须已经读不到租约，否则上层的交接会被自己短路掉，两边都不干活。
        XCTAssertEqual(heldInsideCallback, false)
        XCTAssertEqual(spy.endedTaskIds.count, 1)
    }

    func testUITaskExpirationAfterEndIsInert() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()
        var expired = 0

        keepAlive.begin("run-1", title: "t", subtitle: "s") { expired += 1 }
        keepAlive.end("run-1")
        spy.expirationHandlers.first?()

        XCTAssertEqual(expired, 0)
        XCTAssertEqual(spy.endedTaskIds.count, 1)
    }

    // MARK: - 降级路径

    func testNoAssertionWhenAlreadyInBackgroundDoesNotNeedAnotherNotification() async {
        let spy = SystemSpy()
        spy.refusesUIKitTask = true
        let keepAlive = spy.makeKeepAlive(isApplicationForeground: { false })
        let expired = expectation(description: "No short window and cannot submit")
        keepAlive.begin("missing", title: "Amber", subtitle: "", onExpire: { expired.fulfill() })
        await fulfillment(of: [expired], timeout: 1)
        XCTAssertFalse(keepAlive.holdsLease("missing"))
        XCTAssertTrue(spy.submittedRequests.isEmpty)
    }

    func testBackgroundSubmissionFailureWithoutUIKitNotifiesOwnerOnlyOnce() {
        let spy = SystemSpy()
        spy.refusesUIKitTask = true
        spy.submitError = SubmitFailure()
        var foreground = true
        let keepAlive = spy.makeKeepAlive(isApplicationForeground: { foreground })
        var expirations = 0
        keepAlive.begin("lost", title: "Amber", subtitle: "", onExpire: { expirations += 1 })
        keepAlive.expireUncoveredFailedSubmissions()
        XCTAssertEqual(expirations, 0)
        foreground = false
        keepAlive.expireUncoveredFailedSubmissions()
        keepAlive.expireUncoveredFailedSubmissions()
        spy.expirationHandlers.first?()
        XCTAssertEqual(expirations, 1)
        XCTAssertFalse(keepAlive.holdsLease("lost"))
    }

    func testSubmitFailureKeepsLeaseSoUITaskStillCovers() {
        let spy = SystemSpy()
        spy.submitError = SubmitFailure()
        let keepAlive = spy.makeKeepAlive()

        keepAlive.begin("run-1", title: "t", subtitle: "s")

        // BG 任务提交失败只是退化成 30 秒，不该连短腿一起丢掉。
        XCTAssertTrue(keepAlive.holdsLease("run-1"))
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .uiOnly)
        XCTAssertEqual(spy.begunNames.count, 1)
        XCTAssertTrue(spy.endedTaskIds.isEmpty)
    }

    func testRegistrationRefusalStillKeepsLease() {
        let spy = SystemSpy()
        spy.registrationResult = false
        let keepAlive = spy.makeKeepAlive()

        keepAlive.begin("run-1", title: "t", subtitle: "s")

        // Continued Processing 的通配符只负责 Info.plist 放行；运行时注册必须
        // 使用本轮具体 identifier。注册失败后若仍 submit，真机会抛 Objective-C
        // exception，Swift do/catch 接不住并直接 SIGABRT。
        XCTAssertEqual(spy.registeredIdentifiers, [keepAlive.identifier(for: "run-1")])
        XCTAssertTrue(spy.submittedRequests.isEmpty)
        // 注册被拒只丢长窗口，短腿还在，不能连租约一起丢。
        XCTAssertTrue(keepAlive.holdsLease("run-1"))
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .uiOnly)
        XCTAssertEqual(spy.begunNames.count, 1)
    }

    func testEachConcreteIdentifierRegistersBeforeSubmission() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()

        keepAlive.begin("run-1", title: "t", subtitle: "s")
        keepAlive.end("run-1")
        keepAlive.begin("run-2", title: "t", subtitle: "s")

        let expectedIdentifiers = [
            keepAlive.identifier(for: "run-1"),
            keepAlive.identifier(for: "run-2")
        ]
        XCTAssertEqual(spy.registeredIdentifiers, expectedIdentifiers)
        XCTAssertEqual(spy.submittedRequests.map { $0.identifier }, expectedIdentifiers)
    }

    func testReusingLeaseIdentifierDoesNotRegisterHandlerTwice() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()

        keepAlive.begin("run-1", title: "t", subtitle: "s")
        keepAlive.end("run-1")
        keepAlive.begin("run-1", title: "t", subtitle: "s")

        XCTAssertEqual(spy.registeredIdentifiers, [keepAlive.identifier(for: "run-1")])
        XCTAssertEqual(spy.submittedRequests.count, 2)
    }

    // MARK: - 诊断

    func testSnapshotDetailReportsLeaseCounts() {
        let spy = SystemSpy()
        var isForeground = false
        let keepAlive = spy.makeKeepAlive(
            isApplicationForeground: { isForeground },
            isAudioKeepAliveEnabled: { true }
        )

        XCTAssertEqual(keepAlive.snapshotDetail, "keepAlive=0 adopted=0 audio=0 location=0")
        keepAlive.begin("run-1", title: "t", subtitle: "s", allowsAudioLeg: true)
        XCTAssertEqual(keepAlive.snapshotDetail, "keepAlive=1 adopted=0 audio=1 location=0")
        isForeground = true
        keepAlive.end("run-1")
        XCTAssertEqual(keepAlive.snapshotDetail, "keepAlive=0 adopted=0 audio=0 location=0")
    }

    // MARK: - 音频腿

    func testBeginStartsAudioAndEndStopsIt() {
        let spy = SystemSpy()
        var isForeground = true
        let keepAlive = spy.makeKeepAlive(
            isApplicationForeground: { isForeground },
            isAudioKeepAliveEnabled: { true }
        )

        keepAlive.begin("run-1", title: "t", subtitle: "s", allowsAudioLeg: true)
        XCTAssertTrue(spy.audio.isActive, "前台生成时预热静默音频，避免后台冷启动")
        XCTAssertEqual(spy.audio.startCount, 1)
        // 音频会被其他 App 打断，系统任务与它并存，不再让位。
        XCTAssertEqual(spy.submittedRequests.count, 1)
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .submitted)

        isForeground = false
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertTrue(spy.audio.isActive)
        XCTAssertEqual(spy.audio.startCount, 1)

        isForeground = true
        keepAlive.end("run-1")
        XCTAssertFalse(spy.audio.isActive)
        XCTAssertEqual(spy.audio.stopCount, 1)
    }

    func testSecondLeaseKeepsAudioUntilLastEnd() {
        let spy = SystemSpy()
        var isForeground = false
        let keepAlive = spy.makeKeepAlive(
            isApplicationForeground: { isForeground },
            isAudioKeepAliveEnabled: { true }
        )

        keepAlive.begin("run-1", title: "t", subtitle: "s", allowsAudioLeg: true)
        keepAlive.begin("run-2", title: "t", subtitle: "s", allowsAudioLeg: true)
        keepAlive.end("run-1")

        XCTAssertTrue(spy.audio.isActive)
        XCTAssertTrue(keepAlive.holdsLease("run-2"))

        isForeground = true
        keepAlive.end("run-2")
        XCTAssertFalse(spy.audio.isActive)
    }

    func testDisabledAudioDoesNotStart() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive(isAudioKeepAliveEnabled: { false })

        keepAlive.begin("run-1", title: "t", subtitle: "s", allowsAudioLeg: true)

        XCTAssertFalse(spy.audio.isActive)
        XCTAssertEqual(spy.audio.startCount, 0)
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .submitted)
    }

    func testAudioStartFailureFallsBackToQueuedSystemTask() {
        let spy = SystemSpy()
        spy.audio.startSucceeds = false
        var isForeground = true
        let keepAlive = spy.makeKeepAlive(
            isApplicationForeground: { isForeground },
            isAudioKeepAliveEnabled: { true }
        )

        keepAlive.begin("run-1", title: "t", subtitle: "s", allowsAudioLeg: true)
        isForeground = false
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)

        XCTAssertEqual(spy.audio.startCount, 2, "前台预热未成功时，退后台仍有一次启动机会")
        XCTAssertFalse(spy.audio.isActive)
        XCTAssertEqual(spy.submittedRequests.count, 1)
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .submitted)
    }

    func testUITaskExpirationRearmsStoppedAudioInsteadOfKillingRun() {
        let spy = SystemSpy()
        spy.submitError = SubmitFailure()
        let keepAlive = spy.makeKeepAlive(
            isApplicationForeground: { false },
            isAudioKeepAliveEnabled: { true }
        )
        var expired = 0

        keepAlive.begin("run-1", title: "t", subtitle: "s", onExpire: { expired += 1 }, allowsAudioLeg: true)
        spy.audio.isActive = false
        spy.expirationHandlers.first?()

        XCTAssertEqual(expired, 0)
        XCTAssertEqual(spy.audio.startCount, 2)
        XCTAssertTrue(keepAlive.holdsLease("run-1"))
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .audio)
        XCTAssertTrue(spy.audio.isActive)
        XCTAssertEqual(spy.endedTaskIds.count, 1)
    }

    func testUITaskExpirationWithoutAudioStillNotifiesOwner() {
        let spy = SystemSpy()
        spy.submitError = SubmitFailure()
        let keepAlive = spy.makeKeepAlive(isAudioKeepAliveEnabled: { false })
        var expired = 0
        var heldInsideCallback: Bool?

        keepAlive.begin("run-1", title: "t", subtitle: "s") {
            expired += 1
            heldInsideCallback = keepAlive.holdsLease("run-1")
        }
        spy.expirationHandlers.first?()

        XCTAssertEqual(expired, 1)
        XCTAssertFalse(keepAlive.holdsLease("run-1"))
        XCTAssertEqual(heldInsideCallback, false)
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .none)
    }

    func testDisablingAudioExpiresAudioOnlyLeases() {
        let spy = SystemSpy()
        spy.submitError = SubmitFailure()
        var audioEnabled = true
        var isForeground = true
        let keepAlive = spy.makeKeepAlive(
            isApplicationForeground: { isForeground },
            isAudioKeepAliveEnabled: { audioEnabled }
        )
        var expired = 0

        keepAlive.begin("run-1", title: "t", subtitle: "s", onExpire: { expired += 1 }, allowsAudioLeg: true)
        isForeground = false
        spy.expirationHandlers.first?()
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .audio)

        audioEnabled = false
        keepAlive.refreshAudioKeepAlive()

        XCTAssertEqual(expired, 1)
        XCTAssertFalse(keepAlive.holdsLease("run-1"))
        XCTAssertFalse(spy.audio.isActive)
    }

    /// 2026-10-02 真机：音频腿在前台已起来时系统任务被压下，后台音频被其他 App
    /// 打断后无腿可用，生图 SSE 断成 -1005。启动中同样要提交。
    func testBeginSubmitsSystemTaskWhileAudioIsStarting() {
        let spy = SystemSpy()
        spy.audio.startsSynchronously = false
        var isForeground = true
        let keepAlive = spy.makeKeepAlive(
            isApplicationForeground: { isForeground },
            isAudioKeepAliveEnabled: { true }
        )

        keepAlive.begin("run-1", title: "t", subtitle: "s", allowsAudioLeg: true)
        isForeground = false
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)

        XCTAssertTrue(spy.audio.isStarting)
        XCTAssertEqual(spy.submittedRequests.count, 1)
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .submitted)
    }

    func testAudioBecomingActiveDoesNotRetireSystemTask() async {
        let spy = SystemSpy()
        spy.audio.startsSynchronously = false
        let keepAlive = spy.makeKeepAlive(isAudioKeepAliveEnabled: { true })

        keepAlive.begin("run-1", title: "t", subtitle: "s", allowsAudioLeg: true)
        spy.audio.completeStart(success: true)
        NotificationCenter.default.post(name: .amberBackgroundAudioKeepAliveChanged, object: nil)
        try? await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(spy.submittedRequests.count, 1)
        XCTAssertFalse(spy.cancelledIdentifiers.contains(keepAlive.identifier(for: "run-1")))
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .submitted)
    }

    /// 2026-10-02 真机：后台 15 秒定位腿报 active 后，系统任务被撤，进程随即
    /// 挂起，生图 SSE 回前台时报 -1005。定位腿撑不住进程，不能替代系统任务。
    func testActiveLocationDoesNotRetireSystemTask() async {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive()

        keepAlive.begin("run-1", title: "t", subtitle: "s")
        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .submitted)

        spy.location.isActive = true
        NotificationCenter.default.post(name: .amberBackgroundLocationKeepAliveChanged, object: nil)
        try? await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(keepAlive.executionAssertion(for: "run-1"), .submitted)
        XCTAssertFalse(spy.cancelledIdentifiers.contains(keepAlive.identifier(for: "run-1")))
    }

    func testAudioKeepAlivePreferenceHonorsBuildDefaultOverrideAndRequiresBackgroundMode() {
        let defaults = UserDefaults(suiteName: "amber.audioKeepAlive.\(UUID().uuidString)")!
        XCTAssertFalse(
            BackgroundGenerationKeepAlive.isAudioKeepAlivePreferenceEnabled(
                defaults: defaults,
                backgroundModes: ["audio", "processing"],
                experimentalBuild: false
            )
        )
        XCTAssertTrue(
            BackgroundGenerationKeepAlive.isAudioKeepAlivePreferenceEnabled(
                defaults: defaults,
                backgroundModes: ["audio", "processing"],
                experimentalBuild: true
            )
        )
        defaults.set(true, forKey: IOSExecutionPreferenceKeys.audioKeepAlive)
        XCTAssertFalse(
            BackgroundGenerationKeepAlive.isAudioKeepAlivePreferenceEnabled(
                defaults: defaults,
                backgroundModes: ["processing"],
                experimentalBuild: true
            )
        )
        XCTAssertFalse(
            BackgroundGenerationKeepAlive.isAudioKeepAlivePreferenceEnabled(
                defaults: defaults,
                backgroundModes: ["audio", "processing"],
                experimentalBuild: false
            )
        )
        defaults.set(false, forKey: IOSExecutionPreferenceKeys.audioKeepAlive)
        XCTAssertFalse(
            BackgroundGenerationKeepAlive.isAudioKeepAlivePreferenceEnabled(
                defaults: defaults,
                backgroundModes: ["audio", "processing"],
                experimentalBuild: true
            )
        )
    }

    // MARK: - P1-3: 音频/位置腿准入收窄 (E1-E4)

    func testE1DefaultBeginDoesNotStartAudioOrRequestLocationEvenWhenPrefEnabled() {
        let spy = SystemSpy()
        let keepAlive = spy.makeKeepAlive(
            isApplicationForeground: { false },
            isAudioKeepAliveEnabled: { true }
        )

        keepAlive.begin("run-default", title: "t", subtitle: "s")

        XCTAssertFalse(spy.audio.isActive)
        XCTAssertEqual(spy.audio.startCount, 0)
        XCTAssertFalse(spy.location.setNeededCalls.contains(true))
    }

    func testE2EnableLivenessHeartbeatStartsAudioAndReleasesAfterGracePeriod() async {
        let spy = SystemSpy()
        var foreground = false
        let keepAlive = spy.makeKeepAlive(
            isApplicationForeground: { foreground },
            isAudioKeepAliveEnabled: { true },
            idleReleaseGraceNanoseconds: 40_000_000
        )

        keepAlive.begin("phone", title: "Amber", subtitle: "Control")
        XCTAssertFalse(spy.audio.isActive)
        XCTAssertFalse(spy.location.setNeededCalls.contains(true))

        keepAlive.enableLivenessHeartbeat("phone")
        XCTAssertTrue(spy.audio.isActive)
        XCTAssertEqual(spy.location.setNeededCalls.last, true)

        foreground = false
        keepAlive.end("phone")
        // 后台 idle grace window 内先不断开音频/位置。
        XCTAssertTrue(spy.audio.isActive)
        XCTAssertEqual(spy.location.setNeededCalls.last, true)

        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(spy.audio.isActive)
        XCTAssertEqual(spy.location.setNeededCalls.last, false)
    }

    func testE3AllowsAudioLegHonorsPrefAndExpireAudioOnlyLeasesIgnoresIneligible() {
        let enabledSpy = SystemSpy()
        enabledSpy.submitError = SubmitFailure()
        var audioEnabled = true
        let enabledKeepAlive = enabledSpy.makeKeepAlive(
            isApplicationForeground: { false },
            isAudioKeepAliveEnabled: { audioEnabled }
        )
        var eligibleExpired = 0
        var ineligibleExpired = 0

        enabledKeepAlive.begin("eligible", title: "t", subtitle: "s", onExpire: {
            eligibleExpired += 1
        }, allowsAudioLeg: true)
        XCTAssertTrue(enabledSpy.audio.isActive)
        XCTAssertEqual(enabledSpy.location.setNeededCalls.last, true)

        enabledKeepAlive.begin("ineligible", title: "t", subtitle: "s") {
            ineligibleExpired += 1
        }
        // Eligible lease expiring short window holds by audio; ineligible must not be hijacked by audio.
        enabledSpy.expirationHandlers[0]()
        XCTAssertEqual(eligibleExpired, 0)
        XCTAssertEqual(enabledKeepAlive.executionAssertion(for: "eligible"), .audio)

        enabledSpy.expirationHandlers[1]()
        XCTAssertEqual(ineligibleExpired, 1)
        XCTAssertFalse(enabledKeepAlive.holdsLease("ineligible"))

        audioEnabled = false
        enabledKeepAlive.refreshAudioKeepAlive()
        XCTAssertEqual(eligibleExpired, 1)
        XCTAssertFalse(enabledKeepAlive.holdsLease("eligible"))

        let disabledSpy = SystemSpy()
        let disabledKeepAlive = disabledSpy.makeKeepAlive(isAudioKeepAliveEnabled: { false })
        disabledKeepAlive.begin("eligible-off", title: "t", subtitle: "s", allowsAudioLeg: true)
        XCTAssertFalse(disabledSpy.audio.isActive)
        XCTAssertEqual(disabledSpy.audio.startCount, 0)
    }

    func testE4WithoutAudioBackgroundModeNeverStartsAudioEvenIfStoredTrue() {
        let defaults = UserDefaults(suiteName: "amber.e4.\(UUID().uuidString)")!
        defaults.set(true, forKey: IOSExecutionPreferenceKeys.audioKeepAlive)
        XCTAssertFalse(
            BackgroundGenerationKeepAlive.isAudioKeepAlivePreferenceEnabled(
                defaults: defaults,
                backgroundModes: ["processing"],
                experimentalBuild: true
            )
        )
    }

    func testHasValidExecutionAssertionExcludesSubmittedAndNoneZombieLeases() {
        let spy = SystemSpy()
        var isForeground = true
        let keepAlive = spy.makeKeepAlive(
            isApplicationForeground: { isForeground },
            isAudioKeepAliveEnabled: { true }
        )

        XCTAssertFalse(keepAlive.hasValidExecutionAssertion)

        // 1. 仅排队未接管的 .submitted 租约不能算有效保活断言
        keepAlive.begin("submitted-only", title: "t", subtitle: "s", submitSystemTask: true, allowsAudioLeg: false)
        XCTAssertEqual(keepAlive.executionAssertion(for: "submitted-only"), .submitted)
        XCTAssertFalse(keepAlive.activeLeaseIds.isEmpty)
        XCTAssertFalse(keepAlive.hasValidExecutionAssertion)
        keepAlive.end("submitted-only")

        // 2. .uiOnly 短窗存活期间为有效断言；短窗到期且无音频腿后失效
        let invalidUISpy = BackgroundGenerationKeepAlive(
            beginBackgroundTask: { _, _ in .invalid },
            endBackgroundTask: { _ in },
            submitTaskRequest: { _ in },
            cancelTaskRequest: { _ in },
            registerLaunchHandler: { _, _ in true },
            audioKeepAlive: NoOpBackgroundAudioKeepAlive(),
            isAudioKeepAliveEnabled: { false }
        )
        invalidUISpy.begin("zombie-none", title: "t", subtitle: "s", submitSystemTask: false, allowsAudioLeg: false)
        XCTAssertEqual(invalidUISpy.executionAssertion(for: "zombie-none"), .none)
        XCTAssertFalse(invalidUISpy.activeLeaseIds.isEmpty)
        XCTAssertFalse(invalidUISpy.hasValidExecutionAssertion)

        // 3. 正常无横幅聊天租约（submitSystemTask: false + allowsAudioLeg: true）：前台预热，退后台后 UIKit 短窗与音频腿均为有效断言
        let submittedBeforeSilentChat = spy.submittedRequests.count
        keepAlive.begin("silent-chat", title: "Amber", subtitle: "GPT", submitSystemTask: false, allowsAudioLeg: true)
        XCTAssertEqual(spy.submittedRequests.count, submittedBeforeSilentChat)
        XCTAssertTrue(spy.audio.isActive)
        XCTAssertEqual(spy.audio.startCount, 1)
        isForeground = false
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertTrue(spy.audio.isActive)
        XCTAssertEqual(keepAlive.executionAssertion(for: "silent-chat"), .uiOnly)
        XCTAssertTrue(keepAlive.hasValidExecutionAssertion)

        spy.expirationHandlers.last?()
        XCTAssertEqual(keepAlive.executionAssertion(for: "silent-chat"), .audio)
        XCTAssertTrue(keepAlive.hasValidExecutionAssertion)

        keepAlive.end("silent-chat")
        XCTAssertFalse(keepAlive.hasValidExecutionAssertion)
    }
}

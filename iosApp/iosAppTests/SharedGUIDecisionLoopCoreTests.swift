import XCTest
#if os(macOS)
@testable import AmberMac
#else
@testable import iosApp
#endif

final class SharedGUIDecisionLoopCoreTests: XCTestCase {
    private typealias Batch = SharedGUIDecisionLoopCore

    private func batch(style: IOSJevAPIStyle = .systemone, done: Double? = nil, canvas: Bool = false) throws -> Batch {
        try Batch(candidates: ["e1": "Open"], minimumConfidence: 0.7, doneThreshold: done,
                  style: style, sparseCanvas: canvas)
    }

    private func answers(next: String = "e1", confidence: Double? = 0.7,
                         progress: String = "advancing", blocker: String = "none") -> [IOSJevAnswer] {
        [
            IOSJevAnswer(id: "next", type: "choice", choice: next, confidence: confidence),
            IOSJevAnswer(id: "progress", type: "choice", choice: progress, confidence: 0.8),
            IOSJevAnswer(id: "blocker", type: "choice", choice: blocker)
        ]
    }

    func testFittedBatchUsesOneRequestAndRejectsPartialClientResult() async throws {
        let batch = try batch()
        let transport = JevStubTransport { _ in
            (jevMixedPayload(noul: [:], choice: ["next": "e1", "progress": "unknown", "blocker": "none"]),
             jevResponse(200))
        }
        let input = IOSJevClient.RequestInput(endpoint: IOSJevSettings.productionEndpoint, apiKey: "test",
                                              model: "jev-latest", state: "", questions: batch.questions)
        var policy = IOSJevPolicy()
        policy.maxStateBytes = 4096
        policy.maxRequestBytes = 2048
        let request = try IOSJevClient.fitRequest(input, policy: policy) { String(repeating: "x", count: $0) }
        XCTAssertLessThanOrEqual(request.body.count, policy.maxRequestBytes)
        let result = try await IOSJevClient(transport: transport).decide(request, policy: policy, deadlineMs: 1000)
        XCTAssertEqual(transport.calls, 1)
        XCTAssertEqual(transport.lastBody, request.body)
        XCTAssertEqual(result.answers.map(\.id), ["next", "blocker"])
        XCTAssertEqual(batch.parse(result.answers).action, .handback(.invalidAnswer))
        XCTAssertThrowsError(try IOSJevClient.fitRequest(input, policy: policy) { _ in nil })
    }

    func testRejectsMissingDuplicateInvalidOrUnknownAnswers() throws {
        let batch = try batch()
        XCTAssertEqual(batch.questions.map(\.id), ["next", "progress", "blocker"])
        for index in answers().indices {
            var missing = answers()
            missing.remove(at: index)
            XCTAssertEqual(batch.parse(missing).action, .handback(.invalidAnswer))
        }
        var wrongType = answers()
        wrongType[2].type = "noul"
        for invalid in [wrongType, answers() + answers(), answers(next: "e2"),
                        answers(progress: "none"), answers(blocker: "yes")] {
            XCTAssertEqual(batch.parse(invalid).action, .handback(.invalidAnswer))
        }
        XCTAssertThrowsError(try Batch(candidates: ["wait": "Open"], minimumConfidence: 0.5, style: .systemone))
    }

    func testConfidenceIsRequiredFiniteAndInclusive() throws {
        let batch = try batch()
        XCTAssertEqual(batch.parse(answers()).action, .select("e1"))
        XCTAssertEqual(batch.parse(answers(confidence: 0.699)).action, .handback(.lowConfidence))
        for confidence: Double? in [nil, .nan, .infinity, -0.01, 1.01] {
            XCTAssertEqual(batch.parse(answers(confidence: confidence)).action, .handback(.invalidAnswer))
        }
        XCTAssertThrowsError(try Batch(candidates: [:], minimumConfidence: .nan, style: .systemone))
    }

    func testReservedOptionsAndBlockersNeverSelect() throws {
        let batch = try batch()
        XCTAssertEqual(batch.parse(answers(next: "wait")).action, .wait)
        XCTAssertEqual(batch.parse(answers(next: "needs_image")).action, .needsImage)
        XCTAssertEqual(batch.parse(answers(next: "needs_text")).action, .needsText)
        XCTAssertEqual(batch.parse(answers(next: "handback")).action, .handback(.handback))
        XCTAssertEqual(batch.parse(answers(progress: "blocked")).action, .handback(.blocked))
        for blocker in Batch.Blocker.allCases where blocker != .none {
            let decision = batch.parse(answers(blocker: blocker.rawValue))
            XCTAssertEqual(decision.action, .handback(.blocked))
            XCTAssertEqual(decision.blocker, blocker)
        }
    }

    func testCompletionRequiresEvidenceAndBoxIsOptionalAndTypeSafeOnly() throws {
        let batch = try batch(done: 0.9, canvas: true)
        XCTAssertEqual(batch.questions.map(\.type), ["choice", "choice", "choice", "noul", "box"])
        let done = IOSJevAnswer(id: "done", type: "noul", noul: 0.9)
        XCTAssertEqual(batch.parse(answers()).action, .handback(.invalidAnswer))
        XCTAssertEqual(batch.parse(answers() + [done]).action, .verifyDone)
        XCTAssertEqual(batch.parse(answers(blocker: "login") + [done]).action, .handback(.blocked))
        let box = IOSJevBox(top: 0, bottom: 1, left: 0, right: 0.5)
        let boxed = batch.parse(answers() + [done, IOSJevAnswer(id: "target_box", type: "box", box: box)])
        XCTAssertEqual(boxed.targetBox, box)
        XCTAssertEqual(boxed.action, .verifyDone)
        for style in IOSJevAPIStyle.allCases where style != .systemone {
            XCTAssertFalse(try self.batch(style: style, canvas: true).questions.contains { $0.type == "box" })
        }
    }

    func testScrollingProgressBreaksCyclesAndLowNoveltyMustBeConsecutiveAndSameDirection() {
        var guardrail = DeterministicLoopWatchdog(screenFingerprint: "A")
        for screen in ["B", "A", "A", "A", "A", "A", "A"] {
            XCTAssertNil(guardrail.record(screenFingerprint: screen, actionKey: "down", kind: .scroll,
                                         newVisibleTextRatio: 0.15, progress: .stalled))
        }
        for (key, ratio) in [("down", 0.04), ("up", 0.04), ("up", 0.05), ("up", 0.049)] {
            XCTAssertNil(guardrail.record(screenFingerprint: key + String(ratio), actionKey: key,
                                         kind: .scroll, newVisibleTextRatio: ratio))
        }
        XCTAssertEqual(guardrail.record(screenFingerprint: "end", actionKey: "up", kind: .scroll,
                                        newVisibleTextRatio: 0), .scrollEnd)
    }

    func testLoadingGraceIsLimitedAndDoesNotBlacklistPendingClick() {
        var watchdog = DeterministicLoopWatchdog(screenFingerprint: "A")
        for _ in 0..<2 {
            XCTAssertNil(watchdog.record(screenFingerprint: "A", actionKey: "open", kind: .click, isLoading: true))
        }
        XCTAssertFalse(watchdog.isIneffective(screenFingerprint: "A", actionKey: "open"))
        for _ in 0..<2 {
            XCTAssertNil(watchdog.record(screenFingerprint: "A", actionKey: "wait", kind: .wait, isLoading: true))
        }
        XCTAssertEqual(watchdog.record(screenFingerprint: "A", actionKey: "wait", kind: .wait, isLoading: true),
                       .screenUnchanged)
    }

    func testOscillationRequiresRecurrenceWithoutNewEvidence() {
        for path in [["B"], ["B", "C"], ["B", "B", "C"]] {
            var watchdog = DeterministicLoopWatchdog(screenFingerprint: "A")
            for screen in path {
                XCTAssertNil(watchdog.record(screenFingerprint: screen, actionKey: "go", kind: .other))
            }
            XCTAssertEqual(watchdog.record(screenFingerprint: "A", actionKey: "back", kind: .click), .oscillation)
        }
        var watchdog = DeterministicLoopWatchdog(screenFingerprint: "A")
        XCTAssertNil(watchdog.record(screenFingerprint: "B", actionKey: "go", kind: .other))
        XCTAssertNil(watchdog.record(screenFingerprint: "A", actionKey: "slot", kind: .type, hasEvidenceProgress: true))
        XCTAssertNil(watchdog.record(screenFingerprint: "B", actionKey: "go", kind: .other))
    }

    func testFailedClickAndPageBudgetSurviveCorrectionUntilEvidenceChanges() {
        var watchdog = DeterministicLoopWatchdog(screenFingerprint: "A")
        XCTAssertNil(watchdog.record(screenFingerprint: "A", actionKey: "open", kind: .click))
        XCTAssertTrue(watchdog.isIneffective(screenFingerprint: "A", actionKey: "open"))
        XCTAssertFalse(watchdog.isIneffective(screenFingerprint: "B", actionKey: "open"))
        XCTAssertFalse(watchdog.isIneffective(screenFingerprint: "A", actionKey: "other"))
        XCTAssertNil(watchdog.record(screenFingerprint: "A", actionKey: "wait", kind: .wait))
        XCTAssertEqual(watchdog.record(screenFingerprint: "A", actionKey: "wait", kind: .wait), .screenUnchanged)
        XCTAssertNil(watchdog.beginCorrection())
        XCTAssertTrue(watchdog.isIneffective(screenFingerprint: "A", actionKey: "open"))
        for _ in 0..<2 {
            XCTAssertNil(watchdog.record(screenFingerprint: "A", actionKey: "other", kind: .other))
        }
        XCTAssertEqual(watchdog.record(screenFingerprint: "A", actionKey: "other", kind: .other), .sameScreenBudget)
        XCTAssertNil(watchdog.beginCorrection())
        XCTAssertEqual(watchdog.beginCorrection(), .correctionLimit)
        XCTAssertNil(watchdog.record(screenFingerprint: "A", actionKey: "slot", kind: .type, hasEvidenceProgress: true))
        XCTAssertEqual(watchdog.corrections, 0)
        XCTAssertFalse(watchdog.isIneffective(screenFingerprint: "A", actionKey: "open"))
    }

    func testScrollBreaksNonScrollBudgetEvenWithoutEnoughNewTextForProgress() {
        var watchdog = DeterministicLoopWatchdog(screenFingerprint: "A")
        for _ in 0..<2 {
            XCTAssertNil(watchdog.record(screenFingerprint: "A", actionKey: "wait", kind: .wait))
        }
        XCTAssertEqual(watchdog.record(screenFingerprint: "A", actionKey: "down", kind: .scroll,
                                       newVisibleTextRatio: 0.1), .screenUnchanged)
        XCTAssertNil(watchdog.beginCorrection())
        for _ in 0..<2 {
            XCTAssertNil(watchdog.record(screenFingerprint: "A", actionKey: "wait", kind: .wait))
        }
        XCTAssertEqual(watchdog.record(screenFingerprint: "A", actionKey: "wait", kind: .wait), .screenUnchanged)
        XCTAssertNil(watchdog.beginCorrection())
        XCTAssertNil(watchdog.record(screenFingerprint: "A", actionKey: "wait", kind: .wait))
    }

    func testDecisionStallRequiresThreeConsecutiveSignals() {
        var watchdog = DeterministicLoopWatchdog(screenFingerprint: "A")
        XCTAssertNil(watchdog.record(screenFingerprint: "B", actionKey: "go", kind: .click, progress: .stalled))
        XCTAssertNil(watchdog.record(screenFingerprint: "C", actionKey: "go", kind: .click,
                                     progress: .offTrack, progressConfidence: 0.2))
        for screen in ["D", "E"] {
            XCTAssertNil(watchdog.record(screenFingerprint: screen, actionKey: "go", kind: .click, progress: .stalled))
        }
        XCTAssertEqual(watchdog.record(screenFingerprint: "F", actionKey: "go", kind: .click,
                                       progress: .offTrack, progressConfidence: 0.9), .decisionStalled)
    }

    func testMetricsAggregateCountsBeforeCalculatingShares() throws {
        var metrics = GUILoopMetrics()
        XCTAssertEqual(metrics.runShare, 0)
        XCTAssertEqual(metrics.decisionStepShare, 0)
        XCTAssertEqual(metrics.handbacksPer10Steps, 0)
        metrics.merge(GUILoopMetrics(observeMs: 2, decideMs: 3, actMs: 4, settleMs: 5, llmTurns: 1,
                                     decisionRequests: 4, decisionAppliedSteps: 3, totalSteps: 3, runCalls: 1,
                                     handbackReasonCodes: [.screenUnchanged]))
        metrics.merge(GUILoopMetrics(observeMs: 3, localDeterministicSteps: 2, totalSteps: 2, actCalls: 3))
        XCTAssertEqual(metrics.observeMs, 5)
        XCTAssertEqual(metrics.runShare, 0.25)
        XCTAssertEqual(metrics.decisionStepShare, 0.6)
        XCTAssertEqual(metrics.handbacksPer10Steps, 2)
        let data = try JSONEncoder().encode(metrics)
        XCTAssertEqual(try JSONDecoder().decode(GUILoopMetrics.self, from: data), metrics)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("screen_unchanged"))
    }
}

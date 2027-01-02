import XCTest
@testable import AmberMac

@MainActor final class DesktopAutonomyContactGateTests: XCTestCase {
    private typealias Gate = DesktopAutonomyContactGate

    private final class Receiver: DesktopAutonomyContactChannel {
        enum Reply { case confirmed, missing, wrongID, failure }
        var reply = Reply.confirmed
        var calls: [(id: String, owner: UUID, body: String)] = []

        func send(id: String, owner: UUID, body: String) throws -> String? {
            calls.append((id, owner, body))
            switch reply {
            case .confirmed: return id
            case .missing: return nil
            case .wrongID: return "another-receipt"
            case .failure: throw CocoaError(.fileWriteUnknown)
            }
        }
    }

    private let scope = Gate.Scope(identityId: "primary", owner: UUID(), policyVersion: 3, contextVersion: "v1")
    private let receiver = Receiver()
    private var ledger = Gate.Ledger()
    private var writes = 0
    private var failWrite: Int?
    private var calendar: Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = TimeZone(secondsFromGMT: 0)!
        return result
    }

    private func attempt(
        _ topic: String = "Reading list", sources: Set<String> = ["history:1", "memory:2"],
        hour: Int = 10, minute: Int = 0, day: Int = 1, enabled: Bool? = true,
        newEvidence: Bool = true, declined: Bool = false, resolved: Bool = false,
        currentScope: Gate.Scope? = nil, limit: Int = 2, permitted: Bool = true,
        suggestion: Gate.Frequency = .init(), decision: Gate.Decision = .send()
    ) throws -> Gate.Outcome {
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 1, day: day,
                                                                   hour: hour, minute: minute)))
        let candidate = Gate.Candidate(scope: scope, topic: topic, sourceIDs: sources, body: "Private text")
        return try Gate.attempt(candidate, now: now, calendar: calendar, channel: receiver, recheck: {
            var review = Gate.Review(scope: currentScope ?? scope, ledger: ledger,
                                     privacyAndApprovalSatisfied: permitted, hasNewEvidence: newEvidence,
                                     declined: declined, resolved: resolved,
                                     quietHours: .init(start: "23:00", end: "08:00"),
                                     userLimits: .init(cooldown: 1800, dailyLimit: limit),
                                     suggestedFrequency: suggestion, decision: decision)
            if let enabled { review.allowContact = enabled }
            return review
        }, save: { next in
            writes += 1
            if writes == failWrite { throw CocoaError(.fileWriteUnknown) }
            let data = try JSONEncoder().encode(next)
            let json = String(decoding: data, as: UTF8.self)
            for marker in ["Private text", "Reading list", "history:1", "memory:2"] {
                XCTAssertFalse(json.contains(marker))
            }
            // Reload from persisted bytes on every attempt, without a real workspace or service.
            ledger = try JSONDecoder().decode(Gate.Ledger.self, from: data)
        })
    }

    func testDefaultAndExplicitOffDoNotTouchReceiverOrLedger() throws {
        XCTAssertEqual(try attempt(enabled: nil), .forLater)
        XCTAssertEqual(try attempt(enabled: false), .forLater)
        XCTAssertEqual(receiver.calls.count, 0)
        XCTAssertEqual(writes, 0)
    }

    func testNormalizedTopicAndSameSourcesAreDeliveredOnceAcrossDays() throws {
        XCTAssertEqual(try attempt(), .sent)
        XCTAssertEqual(try attempt("  READING  list\n", sources: ["memory:2", "history:1"], day: 2), .alreadySent)
        XCTAssertEqual(receiver.calls.count, 1)
        XCTAssertEqual(receiver.calls.first?.owner, scope.owner)
        XCTAssertEqual(receiver.calls.first?.body, "Private text")
        XCTAssertEqual(try attempt(sources: ["history:3"], day: 2), .sent)
    }

    func testCitationSubsetsCannotRepeatConfirmedOrUnknownAttempts() throws {
        for unknown in [false, true] {
            let topic = unknown ? "Unknown" : "Confirmed"
            receiver.reply = unknown ? .missing : .confirmed
            XCTAssertEqual(try attempt(topic, sources: ["a", "b"], hour: unknown ? 12 : 10),
                           unknown ? .unknown : .sent)
            let count = receiver.calls.count
            XCTAssertEqual(try attempt(topic, sources: ["a"], day: 2), .suppressed)
            XCTAssertEqual(try attempt(topic, sources: ["idea:topic"], day: 2), .suppressed)
            XCTAssertEqual(receiver.calls.count, count)
        }
    }

    func testMissingReceiptNeverRetriesAndConsumesCapacity() throws {
        receiver.reply = .missing
        XCTAssertEqual(try attempt(), .unknown)
        receiver.reply = .confirmed
        XCTAssertEqual(try attempt("Other", hour: 11, limit: 1), .forLater)
        XCTAssertEqual(try attempt(day: 2), .unknown)
        XCTAssertEqual(receiver.calls.count, 1)
    }

    func testWrongReceiptAndChannelErrorStayUnknown() throws {
        receiver.reply = .wrongID
        XCTAssertEqual(try attempt(), .unknown)
        receiver.reply = .failure
        XCTAssertEqual(try attempt("Other", hour: 11), .unknown)
        receiver.reply = .confirmed
        XCTAssertEqual(try attempt(day: 2), .unknown)
        XCTAssertEqual(try attempt("Other", day: 2), .unknown)
        XCTAssertEqual(receiver.calls.count, 2)
    }

    func testQuietHoursSpanMidnightAndEndAtEight() throws {
        XCTAssertEqual(try attempt(hour: 23), .forLater)
        XCTAssertEqual(try attempt(hour: 7, minute: 59, day: 2), .forLater)
        XCTAssertTrue(receiver.calls.isEmpty)
        XCTAssertEqual(try attempt(hour: 8, day: 2), .sent)
    }

    func testCooldownAndDailyLimitApplyAcrossTopics() throws {
        XCTAssertEqual(try attempt(), .sent)
        XCTAssertEqual(try attempt("Other", minute: 29), .forLater)
        XCTAssertEqual(try attempt("Other", minute: 30), .sent)
        XCTAssertEqual(try attempt("Third", hour: 13), .forLater)
        XCTAssertEqual(receiver.calls.count, 2)
        XCTAssertEqual(try attempt("Third", day: 2), .sent)
    }

    func testSamePreferenceAllowsChangingMindWithoutMakingAnExceptionPermanent() throws {
        let preference = Gate.Frequency(cooldown: 7200, dailyLimit: 1)
        XCTAssertEqual(try attempt(limit: 4, suggestion: preference), .sent)
        XCTAssertEqual(try attempt("Weather", hour: 11, limit: 4, suggestion: preference,
                                   decision: .forLater), .forLater)
        XCTAssertEqual(receiver.calls.count, 1)
        let reason = "The venue just closed before departure."
        XCTAssertEqual(try attempt("Venue", hour: 11, limit: 4, suggestion: preference,
                                   decision: .send(reason: reason)), .sent)
        let id = try XCTUnwrap(receiver.calls.last?.id)
        XCTAssertEqual(ledger.attempts[id]?.exceptionReason, reason)
        XCTAssertEqual(try attempt("Weather", hour: 15, limit: 4, suggestion: preference), .forLater)
        XCTAssertEqual(receiver.calls.count, 2)
        XCTAssertEqual(preference, Gate.Frequency(cooldown: 7200, dailyLimit: 1))
    }

    func testExceedingSuggestedCooldownNeedsAnExplanation() throws {
        let suggestion = Gate.Frequency(cooldown: 7200)
        XCTAssertEqual(try attempt(suggestion: suggestion), .sent)
        XCTAssertEqual(try attempt("Other", hour: 11, suggestion: suggestion,
                                   decision: .send(reason: "  ")), .forLater)
        XCTAssertEqual(try attempt("Other", hour: 11, suggestion: suggestion,
                                   decision: .send(reason: "The start time changed.")), .sent)
        XCTAssertEqual(receiver.calls.count, 2)
    }

    func testExplanationCannotOverrideUserLimitsOrOtherHardRestrictions() throws {
        let choice = Gate.Decision.send(reason: "New context.")
        XCTAssertEqual(try attempt(), .sent)
        XCTAssertEqual(try attempt("Other", minute: 5, decision: choice), .forLater)
        XCTAssertEqual(try attempt("Other", hour: 11, limit: 1, decision: choice), .forLater)
        XCTAssertEqual(try attempt("Other", hour: 23, decision: choice), .forLater)
        XCTAssertEqual(try attempt("Other", hour: 12, enabled: false, decision: choice), .forLater)
        XCTAssertEqual(try attempt("Other", hour: 12, permitted: false, decision: choice), .suppressed)
        XCTAssertEqual(try attempt("Other", hour: 12, newEvidence: false, decision: choice), .suppressed)
        XCTAssertEqual(try attempt("Other", hour: 12, declined: true, decision: choice), .suppressed)
        XCTAssertEqual(receiver.calls.count, 1)
    }

    func testDeclineMutesTopicEvenWithFreshSources() throws {
        XCTAssertEqual(try attempt(), .sent)
        XCTAssertEqual(try attempt(hour: 11, declined: true), .suppressed)
        XCTAssertEqual(try attempt("Reading LIST", sources: ["history:4"], day: 2), .suppressed)
        XCTAssertEqual(receiver.calls.count, 1)
    }

    func testDirectFeedbackCanMuteBeforeAnyAttempt() throws {
        try ledger.mute(identityId: scope.identityId, topic: "Reading list")
        XCTAssertEqual(try attempt(), .suppressed)
        XCTAssertTrue(receiver.calls.isEmpty)
    }

    func testResolvedMissingEvidenceOrDeclineSuppressesContact() throws {
        XCTAssertEqual(try attempt(resolved: true), .suppressed)
        XCTAssertEqual(try attempt(newEvidence: false), .suppressed)
        XCTAssertEqual(try attempt(sources: []), .suppressed)
        XCTAssertEqual(try attempt(declined: true), .suppressed)
        XCTAssertTrue(receiver.calls.isEmpty)
    }

    func testRecheckRejectsReboundOwnerRevokedPolicyAndChangedContext() throws {
        for current in [
            Gate.Scope(identityId: "other", owner: scope.owner, policyVersion: 3, contextVersion: "v1"),
            Gate.Scope(identityId: "primary", owner: UUID(), policyVersion: 3, contextVersion: "v1"),
            Gate.Scope(identityId: "primary", owner: scope.owner, policyVersion: 4, contextVersion: "v1"),
            Gate.Scope(identityId: "primary", owner: scope.owner, policyVersion: 3, contextVersion: "v2")
        ] {
            XCTAssertEqual(try attempt(currentScope: current), .suppressed)
        }
        XCTAssertTrue(receiver.calls.isEmpty)
        XCTAssertEqual(writes, 0)
    }

    func testFailedReservationDoesNotCallReceiver() {
        failWrite = 1
        XCTAssertThrowsError(try attempt())
        XCTAssertTrue(receiver.calls.isEmpty)
    }

    func testLostConfirmationWriteLeavesDurableUnknown() throws {
        failWrite = 2
        XCTAssertThrowsError(try attempt())
        XCTAssertEqual(try attempt(day: 2), .unknown)
        XCTAssertEqual(receiver.calls.count, 1)
    }
}

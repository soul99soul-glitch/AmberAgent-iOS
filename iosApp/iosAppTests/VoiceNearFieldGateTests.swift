import XCTest
@testable import iosApp

final class VoiceNearFieldGateTests: XCTestCase {
    private func tone(_ amplitude: Float, rate: Int = 16_000) -> [Float] {
        (0..<(rate / 50)).map { amplitude * sin(Float($0) * 2 * .pi * 200 / Float(rate)) }
    }

    func testWeakTVAndLoudNonVoiceRemainSilent() {
        var gate = VoiceNearFieldGate()
        for _ in 0..<100 {
            var frame = tone(0.012)
            gate.filter(&frame, sampleRate: 16_000)
            XCTAssertEqual(frame, [Float](repeating: 0, count: 320))
        }
        let noise = [Int16](repeating: 8000, count: 320).withUnsafeBytes { Data($0) }
        XCTAssertEqual(gate.filterPCM16k(noise), Data(count: 640))
    }

    func testPreRollAndTailKeepExactFrameClock() {
        for rate in [16_000, 24_000, 48_000] {
            var gate = VoiceNearFieldGate()
            let soft = tone(0.006, rate: rate)
            let near = tone(0.09, rate: rate)
            func send(_ input: [Float]) -> [Float] {
                var frame = input
                gate.filter(&frame, sampleRate: Double(rate))
                return frame
            }
            for _ in 0..<5 { XCTAssertTrue(send(soft).allSatisfy { $0 == 0 }) }
            XCTAssertEqual(send(near), soft)
            for _ in 0..<4 { XCTAssertEqual(send(soft), soft) }
            XCTAssertEqual(send(soft), near)
            for _ in 0..<21 { XCTAssertEqual(send(soft), soft) }
            XCTAssertTrue(send(soft).allSatisfy { $0 == 0 })
        }
    }

    func testReleaseDrainsOnlyOpenSpeechOnce() {
        var gate = VoiceNearFieldGate()
        var weak = tone(0.004)
        gate.filter(&weak, sampleRate: 16_000)
        XCTAssertTrue(gate.finish().isEmpty)
        let near = tone(0.1)
        var frame = near
        gate.filter(&frame, sampleRate: 16_000)
        XCTAssertEqual(Array(gate.finish().suffix(near.count)), near)
        XCTAssertTrue(gate.finish().isEmpty)
    }

    func testResetDiscardsPreRollAndHangover() {
        var gate = VoiceNearFieldGate()
        var near = tone(0.1)
        gate.filter(&near, sampleRate: 16_000)
        gate.reset()
        let fresh = tone(0.08)
        for index in 0..<6 {
            var frame = fresh
            gate.filter(&frame, sampleRate: 16_000)
            if index < 5 { XCTAssertTrue(frame.allSatisfy { $0 == 0 }) }
            else { XCTAssertEqual(frame, fresh) }
        }
    }

    @MainActor
    func testMuteAndRouteChangesInvalidateQueuedAudio() async throws {
        let capture = VoiceCaptureStream()
        let tap = capture.reset(mode: .nearFieldGate, replacingTap: true)
        let stale = try XCTUnwrap(capture.ticket(for: tap))
        capture.submit(stale) { _, _ in { XCTFail("old audio delivered") } }
        capture.reset(muted: true)
        XCTAssertNil(capture.ticket(for: tap))
        capture.reset(muted: false)
        let next = capture.reset(mode: .agcOff, replacingTap: true)
        XCTAssertNil(capture.ticket(for: tap))
        let current = try XCTUnwrap(capture.ticket(for: next))
        let delivered = expectation(description: "new capture delivered")
        capture.submit(current) { _, gated in
            XCTAssertFalse(gated)
            return { delivered.fulfill() }
        }
        await fulfillment(of: [delivered], timeout: 1)
    }

    @MainActor
    func testFinishPressStopsAdmissionBeforeDrainingAcceptedFrame() async throws {
        let stream = VoiceCaptureStream()
        let tap = stream.reset(mode: .nearFieldGate, replacingTap: true)
        let ticket = try XCTUnwrap(stream.ticket(for: tap))
        let near = tone(0.1)
        let done = expectation(description: "press completed")
        stream.submit(ticket) { filter, _ in
            var frame = near
            filter.gate.filter(&frame, sampleRate: 16_000)
            return nil
        }
        stream.finishPress { tail in
            XCTAssertEqual(Array(tail.suffix(near.count)), near)
            done.fulfill()
        }
        XCTAssertNil(stream.ticket(for: tap))
        await fulfillment(of: [done], timeout: 1)
    }

    func testGainRestoresOriginalAcrossRouteAndModeChanges() {
        for original in [false, true] {
            var policy = VoiceGainPolicy()
            XCTAssertNil(policy.target(mode: .off, processing: true, current: original))
            XCTAssertNil(policy.target(mode: .nearFieldGate, processing: false, current: false))
            XCTAssertEqual(policy.target(mode: .agcOff, processing: true, current: original), false)
            XCTAssertEqual(policy.target(mode: .nearFieldGate, processing: true, current: true), false)
            XCTAssertEqual(policy.target(mode: .off, processing: true, current: false), original)
            XCTAssertNil(policy.target(mode: .off, processing: true, current: original))
        }
    }
}

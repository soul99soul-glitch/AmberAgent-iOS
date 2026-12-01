import XCTest
import Shared
@testable import iosApp

@MainActor final class AppleMatchedReplayBenchTests: ChatNativeTimelineReplayTestCase {
    func testLongConversation() throws {
        let fixture = makeFixture()
        defer { fixture.tearDown() }
        fixture.model.followGeneration = false
        let messages = longConversation(turns: 180)
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        fixture.model.messages = messages
        fixture.model.send(.initialLoad)
        XCTAssertTrue(pumpUntil(timeout: 8) { fixture.model.latestViewport.isContentScrollable })
        pump(seconds: 0.8)
        let loaded = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let scroll = try XCTUnwrap(fixture.scrollView)
        for fraction in [0.12, 0.68, 0.36, 1.0] {
            let maximum = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
            scroll.setContentOffset(CGPoint(x: 0, y: maximum * fraction), animated: false)
            pump(seconds: 0.25)
        }
        let scrolled = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let id = KotlinUuid.companion.random()
        var text = "整理中的回放。\n\n"
        fixture.model.messages.append(makeAssistantMessage(id: id, text: text, finished: false))
        fixture.model.isGenerationActive = true
        fixture.model.send(.streamDelta)
        for i in 1...30 {
            text += "第 \(i) 项检查对话，保持历史和当前回复同步。\n\n"
            fixture.model.messages[messages.count] = makeAssistantMessage(id: id, text: text, finished: false)
            fixture.model.send(.streamDelta)
            pump(seconds: 0.04)
        }
        pump(seconds: 0.4)
        let streamed = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let mem = try XCTUnwrap(ChatReplayMemoryProbe.read())
        print("APPLEBENCH iOS loadCPUms=\(Double(loaded-start)/1e6) scrollCPUms=\(Double(scrolled-loaded)/1e6) streamCPUms=\(Double(streamed-scrolled)/1e6) footprint=\(mem.footprint) peak=\(mem.lifetimePeakFootprint)")
        XCTAssertEqual(fixture.model.messages.last?.toText(), text)
    }
}

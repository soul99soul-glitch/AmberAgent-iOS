import AppKit
import SwiftUI
import XCTest
@testable import AmberMac

@MainActor final class AppleMatchedReplayBenchTests: XCTestCase {
    private struct TranscriptHost: View {
        let workspace: DesktopWorkspace
        var body: some View {
            if let conversation = workspace.selectedConversation {
                DesktopTranscript(conversation: conversation, workspace: workspace, focusRequest: nil)
            }
        }
    }
    private func pump(_ interval: TimeInterval) {
        let end = Date().addingTimeInterval(interval)
        while Date() < end { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.008)) }
    }
    private func findScroll(_ view: NSView) -> NSScrollView? {
        if let scrollView = view as? NSScrollView { return scrollView }
        for child in view.subviews { if let found = findScroll(child) { return found } }
        return nil
    }
    func testLongConversation() throws {
        let workspace = DesktopWorkspace.uiFixture()
        let prose = String(repeating: "按顺序验证本地对话、滚动和回复，保留整段内容。", count: 12)
        let messages = (0..<360).map { i -> DesktopMessage in
            let text = "\(i) \(prose)"
            let role: DesktopMessageRole = i.isMultiple(of: 2) ? .user : .assistant
            let canonical = "{\"role\":\"\(role.rawValue)\",\"parts\":[{\"type\":\"text\",\"text\":\"\(text)\"}]}"
            return DesktopMessage(role: role, text: text, canonicalJSON: canonical, parts: [.text(text)])
        }
        let conversation = DesktopConversation(messages: messages)
        workspace.conversations = [conversation]
        workspace.selectedID = conversation.id
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let host = NSHostingView(rootView: TranscriptHost(workspace: workspace))
        let window = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 760, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        pump(1)
        let loaded = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let scroll = try XCTUnwrap(findScroll(host))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(document.bounds.height, scroll.contentView.bounds.height)
        for fraction in [0.12, 0.68, 0.36, 1.0] {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: (document.bounds.height - scroll.contentView.bounds.height) * fraction))
            scroll.reflectScrolledClipView(scroll.contentView)
            pump(0.25)
        }
        let scrolled = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for i in 0..<30 {
            workspace.conversations[0].messages[messages.count-1].state = .streaming
            workspace.conversations[0].messages[messages.count-1].text += "第 \(i) 项检查对话。"
            pump(0.04)
        }
        pump(0.4)
        let streamed = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        var stats = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &stats) { p in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        XCTAssertEqual(status, 0)
        print("APPLEBENCH mac loadCPUms=\(Double(loaded-start)/1e6) scrollCPUms=\(Double(scrolled-loaded)/1e6) streamCPUms=\(Double(streamed-scrolled)/1e6) footprint=\(stats.ri_phys_footprint) peak=\(stats.ri_lifetime_max_phys_footprint)")
        XCTAssertTrue(workspace.selectedConversation?.messages.last?.text.hasSuffix("第 29 项检查对话。") == true)
    }
}

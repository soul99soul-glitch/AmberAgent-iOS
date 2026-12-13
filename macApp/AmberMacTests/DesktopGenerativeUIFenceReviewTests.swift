import XCTest
@testable import AmberMac

final class DesktopGenerativeUIFenceReviewTests: XCTestCase {
    func testToolFlushHoldsIncompleteFenceAndKeepsLegacyPreviewActive() {
        let open = "先给结论\r\n```show-widget"
        for suffix in ["", "\r"] {
            let source = open + suffix
            let decision = DesktopSegmentedMarkdownCommitPolicy.evaluate(
                in: source, isStreaming: true, flushTextImmediately: true
            )
            XCTAssertFalse(DesktopSegmentedMarkdownCommitPolicy.slicedPrefix(
                of: source, utf16Count: decision.committedUTF16Count
            ).contains("show-widget"))
            XCTAssertNil(decision.activeGenUIFence)
        }
        let source = open + "\r\n{\"title\":\"可视化\""
        let decision = DesktopSegmentedMarkdownCommitPolicy.evaluate(
            in: source, isStreaming: true, flushTextImmediately: true
        )
        XCTAssertEqual(decision.committedUTF16Count, source.utf16.count)
        XCTAssertEqual(decision.activeGenUIFence?.streamsInlinePreview, true)
        XCTAssertTrue(IOSGenerativeWidgetParser.parse(source, streaming: true).contains {
            if case .loading = $0 { return true }
            return false
        })
    }

    func testGenUIClosureResumesProseWithoutRawJSONAndNestedExamplesStayLiteral() {
        let json = #"{"v":2,"op":"open","fallback":"摘要"}"#
        let closed = "先给结论 🎯\r\n~~~~genui\r\n\(json)\r\n~~~~\r\n"
        let source = closed + "# 后续正文\r\n最后一段"
        let prefix = DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: source, isStreaming: true)
        let display = GenUISegmentedFenceFilter.displayText(prefix, streaming: true)
        XCTAssertTrue(display.contains("后续正文"))
        XCTAssertFalse(display.contains(json))
        XCTAssertFalse(display.contains("最后一段"))
        let terminal = GenUISegmentedFenceFilter.displayText(source, streaming: false)
        XCTAssertTrue(terminal.hasSuffix("最后一段"))
        XCTAssertFalse(terminal.contains(json))

        for nested in [
            "- 示例\n  ```show-widget\n  \(json)\n",
            "<div>\n```show-widget\n\(json)\n",
            "````markdown\n```show-widget\n\(json)\n"
        ] {
            let decision = DesktopSegmentedMarkdownCommitPolicy.evaluate(in: nested, isStreaming: true)
            XCTAssertNil(decision.activeGenUIFence)
        }
    }
}

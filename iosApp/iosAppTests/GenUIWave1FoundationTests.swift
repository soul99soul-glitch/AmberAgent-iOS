import SwiftUI
import XCTest
@testable import iosApp

@MainActor
final class GenUIWave1FoundationTests: XCTestCase {
    // MARK: - 1. iOS Segmented Mode Whitelisted GenUI Fence Passthrough

    func testSegmentedScannerPassesThroughWhitelistedGenUIFencesBeforeClose() {
        ChatSegmentedMarkdownCommitPolicy.resetScannerPoolForTesting()

        let chunks = [
            "先给你结论 🎯。\r\n",
            "```show-",
            "widget\r\n",
            "{\"title\":\"架构\",\"widget_code\":\"<svg width=\\\"100%\\\" viewBox=\\\"0 0 680 180\\\"><rect",
            " x=\\\"24\\\" y=\\\"24\\\" width=\\\"100\\\" height=\\\"50\\\"/></svg>\"}\r\n",
            "``",
            "`\r\n后续未完结的补充说明"
        ]

        var scanner = ChatSegmentedMarkdownCommitScanner()
        var accumulated = ""

        // Chunk 0: prose before fence stays buffered under whole-bubble policy
        accumulated += chunks[0]
        XCTAssertEqual(scanner.committedUTF16Count(in: accumulated, isStreaming: true), 0)

        // Chunk 1: cross-chunk split opening tag ```show- must NOT trigger
        accumulated += chunks[1]
        XCTAssertEqual(scanner.committedUTF16Count(in: accumulated, isStreaming: true), 0)
        XCTAssertNil(scanner.activeGenUIFence)

        // Chunk 2: completed opening line ```show-widget\r\n immediately commits prefix + opening line
        accumulated += chunks[2]
        let afterOpenCount = scanner.committedUTF16Count(in: accumulated, isStreaming: true)
        XCTAssertEqual(afterOpenCount, accumulated.utf16.count)
        XCTAssertEqual(scanner.activeGenUIFence?.tag, .showWidget)

        // Chunk 3: live single-line JSON SVG streams through immediately before closing fence
        accumulated += chunks[3]
        let liveSVGCount = scanner.committedUTF16Count(in: accumulated, isStreaming: true)
        XCTAssertEqual(liveSVGCount, accumulated.utf16.count)
        let livePrefix = ChatStreamingRevealTiming.slicedPrefix(of: accumulated, utf16Count: liveSVGCount)
        let liveSegments = IOSGenerativeWidgetParser.parse(livePrefix, streaming: true)
        XCTAssertTrue(liveSegments.contains { segment in
            switch segment {
            case .widget, .loading: return true
            case .text: return false
            }
        }, "Segmented live prefix should immediately produce widget preview before closing fence")

        // Chunk 4 + Chunk 5: partial closing backticks `` are held back
        accumulated += chunks[4]
        let beforeCloseTicksCount = scanner.committedUTF16Count(in: accumulated, isStreaming: true)
        accumulated += chunks[5]
        let heldCloseTicksCount = scanner.committedUTF16Count(in: accumulated, isStreaming: true)
        XCTAssertEqual(heldCloseTicksCount, beforeCloseTicksCount, "Partial closing ticks must be held")

        // Chunk 6: closing fence consumed once, trailing unfinished prose stays buffered
        accumulated += chunks[6]
        let afterCloseCount = scanner.committedUTF16Count(in: accumulated, isStreaming: true)
        let afterClosePrefix = ChatStreamingRevealTiming.slicedPrefix(of: accumulated, utf16Count: afterCloseCount)
        XCTAssertTrue(afterClosePrefix.hasSuffix("```"))
        XCTAssertFalse(afterClosePrefix.contains("后续未完结的补充说明"))
        XCTAssertNil(scanner.activeGenUIFence)

        // Scanner and legacy full-scan reference must match identically
        XCTAssertEqual(
            afterCloseCount,
            ChatSegmentedMarkdownCommitPolicy.legacyFullScanCommittedUTF16CountForTesting(
                in: accumulated,
                isStreaming: true
            )
        )

        // Stream completion flushes 100% of remaining text
        XCTAssertEqual(
            scanner.committedUTF16Count(in: accumulated, isStreaming: false),
            accumulated.utf16.count
        )
    }

    func testSegmentedScannerIsolatesGenUIV2FenceAndBlocksOrdinaryOrNestedFences() {
        // 1. `genui` v2 JSONL commits preceding prose and never flushes raw fence as prose
        let genUIStream = "预算总计 1820 元。\n```genui\n{\"v\":2,\"op\":\"open\",\"mode\":\"native\",\"fallback\":\"共 1820 元\"}\n"
        var genUIScanner = ChatSegmentedMarkdownCommitScanner()
        let genUICount = genUIScanner.committedUTF16Count(in: genUIStream, isStreaming: true)
        XCTAssertEqual(
            ChatStreamingRevealTiming.slicedPrefix(of: genUIStream, utf16Count: genUICount),
            "预算总计 1820 元。"
        )
        XCTAssertEqual(genUIScanner.activeGenUIFence?.tag, .genui)
        XCTAssertTrue(genUIScanner.hasIsolatedGenUIFence)
        XCTAssertEqual(
            genUICount,
            ChatSegmentedMarkdownCommitPolicy.legacyFullScanCommittedUTF16CountForTesting(in: genUIStream, isStreaming: true)
        )

        // 2. Ordinary code blocks (swift, json, html) stay invisible before close
        for lang in ["swift", "json", "html", "svg", "show-widget extra"] {
            let sample = "前文\n```\(lang)\n{\"key\":\"value\"}\n"
            var scanner = ChatSegmentedMarkdownCommitScanner()
            XCTAssertEqual(scanner.committedUTF16Count(in: sample, isStreaming: true), 0, "Fence \(lang) must not passthrough")
            XCTAssertNil(scanner.activeGenUIFence)
        }

        // 3. Nested show-widget inside 4-backtick markdown or tilde fence must never trigger
        let nestedBackticks = "说明\n````markdown\n```show-widget\n{\"title\":\"demo\"}\n```\n"
        var nestedScanner = ChatSegmentedMarkdownCommitScanner()
        XCTAssertEqual(nestedScanner.committedUTF16Count(in: nestedBackticks, isStreaming: true), 0)
        XCTAssertNil(nestedScanner.activeGenUIFence)

        let nestedTildes = "说明\n~~~\n```task-ui\n{\"version\":1}\n```\n"
        var tildeScanner = ChatSegmentedMarkdownCommitScanner()
        XCTAssertEqual(tildeScanner.committedUTF16Count(in: nestedTildes, isStreaming: true), 0)
        XCTAssertNil(tildeScanner.activeGenUIFence)

        // 4. Math block, 4-space indented fence, and inline backtick span must never trigger
        let insideMath = "公式\n$$\n```show-widget\n{\"title\":\"math\"}\n"
        XCTAssertEqual(ChatSegmentedMarkdownCommitPolicy.committedUTF16Count(in: insideMath, isStreaming: true), 0)

        let indented = "前文\n    ```show-widget\n    {\"title\":\"indented\"}\n"
        XCTAssertEqual(ChatSegmentedMarkdownCommitPolicy.committedUTF16Count(in: indented, isStreaming: true), 0)

        let inlineBackticks = "行内 ```show-widget``` 不是开栏\n后续"
        XCTAssertEqual(ChatSegmentedMarkdownCommitPolicy.committedUTF16Count(in: inlineBackticks, isStreaming: true), 0)

        // 5. Prefix rewrite resets scanner cleanly
        var rewriteScanner = ChatSegmentedMarkdownCommitScanner()
        let first = "A\n```task-ui\n{\"version\":1"
        XCTAssertEqual(rewriteScanner.committedUTF16Count(in: first, isStreaming: true), first.utf16.count)
        let rewritten = "改写后的普通正文\n```swift\nlet a = 1\n"
        let rewrittenCount = rewriteScanner.committedUTF16Count(in: rewritten, isStreaming: true, previouslyCommittedUTF16Count: 0)
        XCTAssertTrue(rewriteScanner.didReset)
        XCTAssertEqual(rewrittenCount, 0)
    }

    func testClosedGenUIResumesSegmentedProseAndTerminalNeverProjectsJSONL() {
        let opening = "先给结论 🎯\r\n~~~genui\r\n"
        let json = #"{"v":2,"op":"open","fallback":"可读摘要"}"#
        let closed = opening + json + "\r\n~~~\r\n"
        let text = closed + "围栏后的结论\r\n<amber-split/>\r\n最后一段"
        var scanner = ChatSegmentedMarkdownCommitScanner()
        _ = scanner.committedUTF16Count(in: opening + json, isStreaming: true)
        XCTAssertTrue(scanner.hasIsolatedGenUIFence)
        let count = scanner.committedUTF16Count(in: text, isStreaming: true)
        XCTAssertFalse(scanner.hasIsolatedGenUIFence)
        let prefix = ChatStreamingRevealTiming.slicedPrefix(of: text, utf16Count: count)
        let live = GenUISegmentedFenceFilter.displayText(prefix, streaming: true)
        XCTAssertTrue(live.contains("围栏后的结论"))
        XCTAssertFalse(live.contains(json))
        XCTAssertFalse(live.contains("最后一段"))
        for terminal in [text, opening + json, String(closed.dropLast())] {
            let display = GenUISegmentedFenceFilter.displayText(terminal, streaming: false)
            XCTAssertTrue(display.contains("界面暂不可用。"))
            XCTAssertFalse(display.contains(json))
        }
        XCTAssertTrue(GenUISegmentedFenceFilter.displayText(text, streaming: false).hasSuffix("最后一段"))
    }

    func testNestedFencesStayExamplesAndLegacyTildesReachBothParsers() {
        let svg = #"{"widget_code":"<svg viewBox=\"0 0 100 100\"><text>abcdefghijklmnopqrstuvwxyz</text></svg>"}"#
        for example in [
            "- 示例\n  ```show-widget\n  \(svg)\n  ```\n",
            "<div>\n```show-widget\n\(svg)\n```\n</div>\n",
            "````markdown\n```show-widget\n\(svg)\n```\n````"
        ] {
            let parsed = IOSGenerativeWidgetParser.parse(example, streaming: false)
            XCTAssertEqual(parsed.count, 1)
            guard case .text(_, let displayed) = parsed.first else {
                return XCTFail("A nested code example became a widget")
            }
            XCTAssertEqual(displayed, example)
        }
        let svgFence = "~~~~show-widget\r\n\(svg)\r\n"
        var scanner = ChatSegmentedMarkdownCommitScanner()
        XCTAssertEqual(scanner.committedUTF16Count(in: svgFence + "~~~", isStreaming: true), svgFence.utf16.count)
        XCTAssertEqual(scanner.activeGenUIFence?.runLength, 4)
        XCTAssertTrue(IOSGenerativeWidgetParser.parse(svgFence, streaming: true).contains {
            if case .widget = $0 { return true }
            return false
        })
        let taskFence = "~~~~task-ui\r\n{\"version\":1"
        XCTAssertTrue(IOSIntelligentUIProtocol.parse(taskFence, isStreaming: true).contains {
            if case .loading = $0 { return true }
            return false
        })
        var preview = IOSIntelligentUIStreamingPreviewScanner()
        preview.update(with: taskFence + ",\"kind\":\"decision\",\"goal\":\"选择预算\"")
        XCTAssertEqual(preview.preview?.goal, "选择预算")
    }

    // MARK: - 2. Historical Stable Row Dirty Invalidation (Zero Neighbor / Global Fallout)

    private final class AccordionDraft: ObservableObject {
        @Published var values: [String: String] = [:]
    }

    private struct HistoricalAccordion: View {
        let rowID: String
        let component: IOSIntelligentUIComponent
        let tracksInvalidation: Bool
        @ObservedObject var draft: AccordionDraft

        var body: some View {
            ChatTimelineRowLayout(messageID: rowID, tracksRowInvalidation: tracksInvalidation) {
                IOSIntelligentUIComponentView(
                    component: component, draftValues: $draft.values, isEnabled: true,
                    onSubmit: {}, onReset: {}
                )
                .environment(\.markdownLayoutInvalidationID, rowID)
            }
        }
    }

    func testRestoredAccordionGrowsItsHistoricalRowWithoutDirtyingItsNeighbor() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let rowID = UUID().uuidString
        let neighborID = UUID().uuidString
        let accordion = IOSIntelligentUIComponent(
            id: "details",
            kind: .accordion,
            children: [.init(id: "panel", kind: .body, title: "详细内容", text: "保存的展开正文")],
            fieldID: "expanded"
        )
        let draft = AccordionDraft()
        let control = AccordionDraft()
        let root = VStack(alignment: .leading, spacing: 0) {
            ChatTimelineChunkLayout(chunkID: "accordion-history", orderedMessageIDs: [rowID]) {
                HistoricalAccordion(rowID: rowID, component: accordion, tracksInvalidation: true, draft: draft)
            }
            HistoricalAccordion(rowID: neighborID, component: accordion, tracksInvalidation: false, draft: control)
            Spacer(minLength: 0)
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 340, height: 600)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        window.rootViewController = UIHostingController(rootView: root)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
            ChatTimelineRowLayoutInvalidation.placedRowBounds[rowID] = nil
            ChatTimelineRowLayoutInvalidation.placedRowBounds[neighborID] = nil
        }

        func height(of id: String, greaterThan minimum: CGFloat = 0) async throws -> CGFloat {
            let deadline = Date().addingTimeInterval(1)
            repeat {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                if let height = ChatTimelineRowLayoutInvalidation.placedRowBounds[id]?.height,
                   height > minimum { return height }
            } while Date() < deadline
            return try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedRowBounds[id]?.height)
        }

        let collapsed = try await height(of: rowID)
        let collapsedControl = try await height(of: neighborID)
        let initialRow = ChatTimelineRowLayoutInvalidation.rowGenerationForTesting(rowID)
        let initialNeighbor = ChatTimelineRowLayoutInvalidation.rowGenerationForTesting(neighborID)
        let initialGlobal = ChatTimelineRowLayoutInvalidation.unscopedGenerationForTesting()
        let value = IOSIntelligentUIComponentValues.encodeSelection(["panel"])
        draft.values["expanded"] = value
        let restored = try await height(of: rowID, greaterThan: collapsed + 8)
        XCTAssertGreaterThan(restored, collapsed + 8, "Cached row must measure the restored content")
        XCTAssertGreaterThan(ChatTimelineRowLayoutInvalidation.rowGenerationForTesting(rowID), initialRow)
        XCTAssertFalse(ChatTimelineRowLayoutInvalidation.remeasuresOnChildUpdate(neighborID))
        XCTAssertEqual(ChatTimelineRowLayoutInvalidation.rowGenerationForTesting(neighborID), initialNeighbor)
        XCTAssertEqual(ChatTimelineRowLayoutInvalidation.unscopedGenerationForTesting(), initialGlobal)
        control.values["expanded"] = value
        let restoredControl = try await height(of: neighborID, greaterThan: collapsedControl + 8)
        XCTAssertGreaterThan(restoredControl, collapsedControl + 8, "Uncached control must measure the restored content")
    }

    func testGenerativeWidgetAndIntelligentUIDirtyInvalidationOnlyTargetsOwningRow() {
        let targetRowID = "genui-wave1-target-\(UUID().uuidString)"
        let neighborRowID = "genui-wave1-neighbor-\(UUID().uuidString)"
        let otherChunkRowID = "genui-wave1-other-chunk-\(UUID().uuidString)"

        let targetGenBefore = ChatTimelineRowLayoutInvalidation.rowGenerationForTesting(targetRowID)
        let neighborGenBefore = ChatTimelineRowLayoutInvalidation.rowGenerationForTesting(neighborRowID)
        let unscopedBefore = ChatTimelineRowLayoutInvalidation.unscopedGenerationForTesting()
        let targetTokenBefore = ChatTimelineRowLayoutInvalidation.currentToken(for: targetRowID, layoutSignature: 42)
        let neighborTokenBefore = ChatTimelineRowLayoutInvalidation.currentToken(for: neighborRowID, layoutSignature: 99)
        let otherChunkTokenBefore = ChatTimelineRowLayoutInvalidation.currentChunkToken(
            orderedMessageIDs: [otherChunkRowID],
            layoutSignature: 7
        )

        // 1. Widget height growth marks ONLY targetRowID dirty before mutating measured height
        var height: CGFloat = 96
        let changed = IOSGenerativeWidgetCard.applyMeasuredHeightChange(
            current: &height,
            next: 280,
            layoutInvalidationID: targetRowID
        )
        XCTAssertTrue(changed)
        XCTAssertEqual(height, 280)
        XCTAssertEqual(ChatTimelineRowLayoutInvalidation.rowGenerationForTesting(targetRowID), targetGenBefore + 1)
        XCTAssertEqual(ChatTimelineRowLayoutInvalidation.rowGenerationForTesting(neighborRowID), neighborGenBefore)
        XCTAssertEqual(ChatTimelineRowLayoutInvalidation.unscopedGenerationForTesting(), unscopedBefore)
        XCTAssertNotEqual(ChatTimelineRowLayoutInvalidation.currentToken(for: targetRowID, layoutSignature: 42), targetTokenBefore)
        XCTAssertEqual(ChatTimelineRowLayoutInvalidation.currentToken(for: neighborRowID, layoutSignature: 99), neighborTokenBefore)
        XCTAssertEqual(
            ChatTimelineRowLayoutInvalidation.currentChunkToken(orderedMessageIDs: [otherChunkRowID], layoutSignature: 7),
            otherChunkTokenBefore
        )

        // Sub-0.5pt jitter does not spuriously invalidate
        let ignoredJitter = IOSGenerativeWidgetCard.applyMeasuredHeightChange(
            current: &height,
            next: 280.2,
            layoutInvalidationID: targetRowID
        )
        XCTAssertFalse(ignoredJitter)
        XCTAssertEqual(ChatTimelineRowLayoutInvalidation.rowGenerationForTesting(targetRowID), targetGenBefore + 1)

        // 2. IntelligentUI tab/accordion/study mutation marks ONLY targetRowID dirty
        markIntelligentUIRowDirty(targetRowID)
        XCTAssertEqual(ChatTimelineRowLayoutInvalidation.rowGenerationForTesting(targetRowID), targetGenBefore + 2)
        XCTAssertEqual(ChatTimelineRowLayoutInvalidation.rowGenerationForTesting(neighborRowID), neighborGenBefore)
        XCTAssertEqual(ChatTimelineRowLayoutInvalidation.unscopedGenerationForTesting(), unscopedBefore)

        // 3. Streaming graphHostContainedID sentinel and nil/empty ID never touch unscopedGeneration or neighbors
        _ = IOSGenerativeWidgetCard.applyMeasuredHeightChange(
            current: &height,
            next: 340,
            layoutInvalidationID: ChatTimelineRowLayoutInvalidation.graphHostContainedID
        )
        _ = IOSGenerativeWidgetCard.applyMeasuredHeightChange(
            current: &height,
            next: 360,
            layoutInvalidationID: nil
        )
        markIntelligentUIRowDirty(ChatTimelineRowLayoutInvalidation.graphHostContainedID)
        markIntelligentUIRowDirty(nil)
        markIntelligentUIRowDirty("")

        XCTAssertEqual(ChatTimelineRowLayoutInvalidation.unscopedGenerationForTesting(), unscopedBefore)
        XCTAssertEqual(ChatTimelineRowLayoutInvalidation.rowGenerationForTesting(neighborRowID), neighborGenBefore)
    }
}

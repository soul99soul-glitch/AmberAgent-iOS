import Combine
import SwiftUI
import XCTest
@testable import SwiftStreamingMarkdown
@testable import iosApp

@MainActor
final class ChatStreamingTableLayoutTests: XCTestCase {
    private final class Stream: ObservableObject {
        @Published var text = ""
        @Published var fontPointSize: CGFloat = 17
        @Published var isStreaming = true
    }

    private struct Fixture: View {
        @ObservedObject var stream: Stream
        var body: some View {
            ChatAssistantMarkdownView(markdown: stream.text, isStreaming: true)
                .frame(width: 361)
                .fixedSize(horizontal: false, vertical: true)
                .padding(16)
                .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    func testNativeContainerKeepsTableMountedThroughTailGrowthAndCompletion() async throws {
        struct Combined: View {
            @ObservedObject var stream: Stream
            var body: some View {
                NativeStreamingMarkdownContainerView(
                    text: stream.text, config: .default, liveStreaming: stream.isStreaming,
                    renderCacheNamespace: nil
                )
                .frame(width: 340)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        let stream = Stream()
        stream.text = "| A | B |\n| --- | --- |\n| 1 | [link](https://example.com) |\n"
        let (host, window) = try makeHostedWindow(Combined(stream: stream))
        defer { HostedFixture(host: host, window: window).tearDown() }
        await settleLiveTable(in: host)
        let table = try XCTUnwrap(scrollView(in: host.view))
        let initial = table.frame.height
        stream.text += "| 2 | 追加行 |\n\n表后第一句"
        await settleLiveTable(in: host)
        XCTAssertTrue(table === scrollView(in: host.view))
        XCTAssertGreaterThan(table.frame.height, initial)
        let grown = table.frame.height
        stream.text += String(repeating: "继续补充。", count: 30)
        await settleLiveTable(in: host)
        let proposal = CGSize(width: 340, height: 1200)
        let measured = host.sizeThatFits(in: proposal).height
        XCTAssertGreaterThan(measured, grown + 40)
        stream.isStreaming = false
        await settleLiveTable(in: host)
        XCTAssertTrue(table === scrollView(in: host.view))
        XCTAssertEqual(table.frame.height, grown, accuracy: 0.5)
        XCTAssertEqual(host.sizeThatFits(in: proposal).height, measured, accuracy: 1)
    }

    func testGrowingTableDoesNotShrinkOrReplaceDisplayedTable() async throws {
        let stream = Stream()
        let host = UIHostingController(rootView: Fixture(stream: stream))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let text = """
        | 方案 | 说明 |
        | --- | --- |
        | A | 简短 |
        | 逐渐变长的方案名称 | 说明文字不断增加，足够长时需要换行显示，已经显示的表格应当保持稳定。 |
        | B | 最后一行 |
        """
        var previous: UIScrollView?
        var heights: [CGFloat] = []
        let characters = Array(text)
        for end in stride(from: 24, through: characters.count + 3, by: 4) {
            stream.text = String(characters.prefix(min(end, characters.count)))
            for _ in 0..<3 {
                try await Task.sleep(for: .milliseconds(16))
                host.view.layoutIfNeeded()
                if let table = scrollView(in: host.view) {
                    if let previous { XCTAssertTrue(previous === table, "追加文本不应重建表格") }
                    previous = table
                    heights.append(table.frame.height)
                } else if previous != nil {
                    XCTFail("已经显示的表格不能在增量解析期间退回纯文本")
                }
            }
        }
        XCTAssertGreaterThan(heights.count, 5)
        for (before, after) in zip(heights, heights.dropFirst()) {
            XCTAssertGreaterThanOrEqual(after + 0.5, before, "追加表格内容时旧表格不应收缩")
        }
    }

    private func scrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView, !(scroll is UITextView) { return scroll }
        return view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }

    func testStreamingLastRowGrowthRemeasuresWithoutAddingRows() async throws {
        let stream = Stream()
        let prefix = "| 方案 | 说明 |\n| --- | --- |\n| A | 短"
        stream.text = prefix
        let (host, window) = try makeHostedWindow(Fixture(stream: stream))
        defer { HostedFixture(host: host, window: window).tearDown() }
        await settleLiveTable(in: host)
        let originalTable = try XCTUnwrap(scrollView(in: host.view))
        let originalHeight = originalTable.frame.height

        stream.text = prefix + String(repeating: "逐渐追加的说明需要换行显示。", count: 12) + " |"
        await settleLiveTable(in: host)

        let expectedStream = Stream()
        expectedStream.text = stream.text
        let (expectedHost, expectedWindow) = try makeHostedWindow(Fixture(stream: expectedStream))
        defer { HostedFixture(host: expectedHost, window: expectedWindow).tearDown() }
        await settleLiveTable(in: expectedHost)
        let grownTable = try XCTUnwrap(scrollView(in: host.view))
        let expectedTable = try XCTUnwrap(scrollView(in: expectedHost.view))

        XCTAssertTrue(originalTable === grownTable, "同一表格尾行增长应复用表格视图")
        XCTAssertGreaterThan(grownTable.frame.height, originalHeight + 20, "尾行追加长文本必须增加行高")
        XCTAssertEqual(grownTable.contentSize.width, expectedTable.contentSize.width, accuracy: 0.5)
        XCTAssertEqual(grownTable.frame.height, expectedTable.frame.height, accuracy: 0.5,
                       "同一行增量增长后的布局必须等于直接渲染最终文本")
    }

    private struct TableFontFixture: View {
        @ObservedObject var stream: Stream

        private func styled(_ text: String) -> NSMutableAttributedString {
            NSMutableAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: stream.fontPointSize)])
        }

        var body: some View {
            TableView(headings: [styled("方案"), styled("说明")], rows: [[styled("A"), styled(stream.text)]])
                .frame(width: 361)
                .fixedSize(horizontal: false, vertical: true)
                .padding(16)
                .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    func testTableRemeasuresWhenCellFontChanges() async throws {
        let stream = Stream()
        stream.text = "一段需要跟随字号设置重新测量行高的说明文字。"
        let (host, window) = try makeHostedWindow(TableFontFixture(stream: stream))
        defer { HostedFixture(host: host, window: window).tearDown() }
        await settleLiveTable(in: host)
        let originalTable = try XCTUnwrap(scrollView(in: host.view))
        let originalHeight = originalTable.frame.height

        stream.fontPointSize = 32
        await settleLiveTable(in: host)

        let expectedStream = Stream()
        expectedStream.text = stream.text
        expectedStream.fontPointSize = stream.fontPointSize
        let (expectedHost, expectedWindow) = try makeHostedWindow(TableFontFixture(stream: expectedStream))
        defer { HostedFixture(host: expectedHost, window: expectedWindow).tearDown() }
        await settleLiveTable(in: expectedHost)
        let resizedTable = try XCTUnwrap(scrollView(in: host.view))
        let expectedTable = try XCTUnwrap(scrollView(in: expectedHost.view))

        XCTAssertTrue(originalTable === resizedTable, "字号变化不应通过重建表格掩盖缓存失效")
        XCTAssertGreaterThan(resizedTable.frame.height, originalHeight + 10)
        XCTAssertEqual(resizedTable.contentSize.width, expectedTable.contentSize.width, accuracy: 0.5)
        XCTAssertEqual(resizedTable.frame.height, expectedTable.frame.height, accuracy: 0.5)
    }

    private func settleLiveTable(in host: UIHostingController<AnyView>) async {
        // Live table parsing and its text entrance have separate throttles.
        for _ in 0..<24 {
            try? await Task.sleep(for: .milliseconds(16))
            host.view.layoutIfNeeded()
        }
    }

    // MARK: - Measure cache vs. full-measure equivalence

    /// `AmberTableLayout.updateCache` reuses measurements only while the content
    /// fingerprint is unchanged; a table grown character by character must land
    /// on exactly the layout of the finished markdown rendered once
    /// (`AmberMarkdownView`, the historical-message table renderer). Row heights
    /// are recovered from each row's bottom hairline overlay: its y is the
    /// cumulative row height, so equal sequences prove equal heights row by row.
    func testTableMeasureCacheMatchesFullMeasureRowByRow() async throws {
        let table = """
        | 方案 | 说明 | 状态 |
        | --- | --- | --- |
        | A | 简短 | ok |
        | 逐渐变长的方案名称用于测试列宽变化 | 这一列的说明文字足够长，需要在渲染时换行显示，用来验证列宽变化后同列其它单元格是否也被正确重新测量 | pending |
        | B | 最后一行 | done |
        | C | 追加的新行，验证增量测量的末尾追加场景 | live |
        """

        let incremental = try await growIncrementally(table)
        defer { incremental.tearDown() }
        let full = try await renderOnce(table)
        defer { full.tearDown() }

        let incrementalTable = try XCTUnwrap(scrollView(in: incremental.host.view), "增量渲染必须产出表格")
        let fullTable = try XCTUnwrap(scrollView(in: full.host.view), "全量渲染必须产出表格")

        XCTAssertEqual(
            incrementalTable.contentSize.width, fullTable.contentSize.width, accuracy: 0.5,
            "增量测量得到的表格总宽度（列宽之和）必须与全量测量一致"
        )
        XCTAssertEqual(
            incrementalTable.contentSize.height, fullTable.contentSize.height, accuracy: 0.5,
            "增量测量得到的表格总高度（行高之和）必须与全量测量一致"
        )

        let incrementalHairlines = rowHairlineYPositions(in: incremental.host.view)
        let fullHairlines = rowHairlineYPositions(in: full.host.view)
        XCTAssertFalse(fullHairlines.isEmpty, "测试夹具应至少产生一条行分隔线")
        XCTAssertEqual(incrementalHairlines.count, fullHairlines.count, "行分隔线数量应一致（行数、列数一致）")
        for (incrementalY, fullY) in zip(incrementalHairlines, fullHairlines) {
            XCTAssertEqual(incrementalY, fullY, accuracy: 0.5, "逐行行高（分隔线累计位置）必须与全量测量逐一相等")
        }
    }

    private struct StableFixture: View {
        @ObservedObject var stream: Stream
        var body: some View {
            AmberMarkdownView(markdown: stream.text)
                .frame(width: 361)
                .fixedSize(horizontal: false, vertical: true)
                .padding(16)
                .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    private struct HostedFixture {
        let host: UIHostingController<AnyView>
        let window: UIWindow
        @MainActor func tearDown() {
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    @MainActor
    private func makeHostedWindow(_ view: some View) throws -> (host: UIHostingController<AnyView>, window: UIWindow) {
        let host = UIHostingController(rootView: AnyView(view))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 1200)
        window.rootViewController = host
        window.makeKeyAndVisible()
        return (host, window)
    }

    private func growIncrementally(_ table: String) async throws -> HostedFixture {
        let stream = Stream()
        let (host, window) = try makeHostedWindow(StableFixture(stream: stream))
        let characters = Array(table)
        for end in stride(from: 24, through: characters.count, by: 4) {
            stream.text = String(characters.prefix(min(end, characters.count)))
            for _ in 0..<2 {
                try await Task.sleep(for: .milliseconds(8))
                host.view.layoutIfNeeded()
            }
        }
        stream.text = table
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(16))
            host.view.layoutIfNeeded()
        }
        return HostedFixture(host: host, window: window)
    }

    private func renderOnce(_ table: String) async throws -> HostedFixture {
        let (host, window) = try makeHostedWindow(
            AmberMarkdownView(markdown: table)
                .frame(width: 361)
                .fixedSize(horizontal: false, vertical: true)
                .padding(16)
                .frame(maxHeight: .infinity, alignment: .top)
        )
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(16))
            host.view.layoutIfNeeded()
        }
        return HostedFixture(host: host, window: window)
    }

    /// Bottom-hairline row separators (`renderTableCell`'s
    /// `.overlay(alignment: .bottom) { Rectangle()...frame(height: 0.5) }`) are
    /// the only 0.5pt-tall painted rects in this fixture. SwiftUI composites
    /// plain shape fills as `CALayer`s rather than individual `UIView`s, so this
    /// walks the layer tree (not `subviews`) filtering by bounds height, and
    /// recovers every row boundary's y position in window space.
    private func rowHairlineYPositions(in root: UIView) -> [CGFloat] {
        guard let window = root.window else { return [] }
        var matches: [CGFloat] = []
        func walk(_ layer: CALayer) {
            if (0.3...0.7).contains(layer.bounds.height), layer.bounds.width > 4 {
                let converted = layer.convert(layer.bounds, to: window.layer)
                matches.append(converted.minY)
            }
            for sublayer in layer.sublayers ?? [] { walk(sublayer) }
        }
        walk(root.layer)
        return matches.sorted()
    }

    // MARK: - Track A: UIKit Table Visual/Interaction/Lazy-Serialization & Incremental Parser Regression

    func testLazyTableMarkdownFormattingAndZeroEagerSerialization() async throws {
        let markdown = """
        | 维度 | 说明 |
        | --- | --- |
        | 符号 | 支持 `a \\| b` 与 **加粗** |
        | 链接 | 查看 [文档](https://example.com) |
        | 公式 | \\(x+1\\) |
        | 引用 | [9F742443](https://example.com?citationMarker=9F742443&citationTitle=Source&citationA11yValue=Source) |
        """
        let parsed = await MarkdownParserImpl().parse(text: markdown)
        let doc = await RenderableDocument(document: parsed, config: .default)
        guard case let .table(_, headers, rows, rawMarkdown) = try XCTUnwrap(doc.renderables.first) else {
            return XCTFail("Expected .table renderable")
        }
        XCTAssertTrue(rawMarkdown.isEmpty, "Table+.convert 不应在每个流式 delta 急切序列化整表 rawMarkdown")

        let formatted = TableView.formatMarkdownTable(headings: headers, rows: rows)
        XCTAssertTrue(formatted.contains("| 维度 | 说明 |"))
        XCTAssertTrue(formatted.contains("| --- | --- |"))
        XCTAssertTrue(formatted.contains("a \\| b"))
        XCTAssertTrue(formatted.contains("查看 [文档](https://example.com)"))
        XCTAssertTrue(formatted.contains("`a \\| b`"))
        XCTAssertTrue(formatted.contains("**加粗**"))
        XCTAssertTrue(formatted.contains("$x+1$"))
        XCTAssertTrue(formatted.contains("[9F742443](https://example.com?citationMarker=9F742443"))
        XCTAssertFalse(formatted.contains("\u{FFFC}"))
    }

    func testMissingCellsAndAttachmentTapsStayInsideTable() throws {
        let url = "https://example.com?citationMarker=9F742443&citationTitle=Source&citationA11yValue=Source"
        let data = try XCTUnwrap(CitationCoder.default.decode(linkDestination: url))
        let citation = try XCTUnwrap(InlineCitationAttachment(citationData: data, citationConfig: .default))
        let text = NSMutableAttributedString(attachment: citation)
        text.append(NSAttributedString(string: "来源", attributes: [.link: data.url]))
        let view = MarkdownTableUIView(frame: .zero)
        let snapshot = MarkdownTableUIView.Snapshot(
            headings: [AttributedString("A"), AttributedString("B")],
            rows: [[RowContent(text)], []], columnMaxWidths: [:], config: .default,
            dynamicTypeSize: .large, shouldAnimate: false, usesLayerBackedAnimation: false,
            controller: nil, onOpenURL: { _ in }, onToggleExpand: nil
        )
        let size = view.apply(snapshot: snapshot, availableWidth: 240, suppressIntrinsicInvalidation: true)
        XCTAssertGreaterThan(size.height, 0)
        func paragraph(_ node: UIView) -> ParagraphUIView? {
            if let text = node as? ParagraphUIView { return text }
            return node.subviews.lazy.compactMap { paragraph($0) }.first
        }
        let attachmentCell = try XCTUnwrap(paragraph(view))
        XCTAssertFalse(view.acceptsGridTap(from: attachmentCell))
        let child = UIView()
        attachmentCell.addSubview(child)
        XCTAssertFalse(view.acceptsGridTap(from: child))
        XCTAssertTrue(view.acceptsGridTap(from: view.scrollView))
    }

    func testUIKitTableDynamicTypeAndDarkLightColorSchemeRemeasureWithoutRebuilding() async throws {
        final class StyleState: ObservableObject {
            @Published var dynamicTypeSize: DynamicTypeSize = .large
            @Published var colorScheme: ColorScheme = .light
        }
        struct StyleFixture: View {
            @ObservedObject var state: StyleState
            let markdown: String
            var body: some View {
                ChatAssistantMarkdownView(markdown: markdown, isStreaming: false)
                    .environment(\.dynamicTypeSize, state.dynamicTypeSize)
                    .preferredColorScheme(state.colorScheme)
                    .frame(width: 361)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(16)
                    .frame(maxHeight: .infinity, alignment: .top)
            }
        }

        let markdown = """
        | 指标 | 说明 | 链接 |
        | --- | --- | --- |
        | **延时** | `p95` 与 *主线程* 帧预算对照说明文字 | [详情](https://example.com/perf) |
        | **渲染** | 原生 UIKit 网格线与动态主题配色校验 | [指南](https://example.com/guide) |
        """
        let state = StyleState()
        let (host, window) = try makeHostedWindow(StyleFixture(state: state, markdown: markdown))
        defer { HostedFixture(host: host, window: window).tearDown() }
        await settleLiveTable(in: host)

        let initialScroll = try XCTUnwrap(scrollView(in: host.view))
        let initialHeight = initialScroll.frame.height
        XCTAssertGreaterThan(initialHeight, 40)

        // Switch to Dark Mode + larger Dynamic Type
        state.colorScheme = .dark
        state.dynamicTypeSize = .accessibility2
        await settleLiveTable(in: host)

        let updatedScroll = try XCTUnwrap(scrollView(in: host.view))
        XCTAssertTrue(initialScroll === updatedScroll, "主题与字号变化应复用原 UIKit 表格容器")
        XCTAssertGreaterThanOrEqual(updatedScroll.frame.height, initialHeight)

        // Compare against fresh dark + accessibility2 table
        let expectedState = StyleState()
        expectedState.colorScheme = .dark
        expectedState.dynamicTypeSize = .accessibility2
        let (expectedHost, expectedWindow) = try makeHostedWindow(StyleFixture(state: expectedState, markdown: markdown))
        defer { HostedFixture(host: expectedHost, window: expectedWindow).tearDown() }
        await settleLiveTable(in: expectedHost)
        let expectedScroll = try XCTUnwrap(scrollView(in: expectedHost.view))
        XCTAssertEqual(updatedScroll.frame.height, expectedScroll.frame.height, accuracy: 1.0)
        XCTAssertEqual(updatedScroll.contentSize.width, expectedScroll.contentSize.width, accuracy: 1.0)
    }

    func testIncrementalBlockParserMatchesFullParseAcrossTableGrowthAndTermination() {
        let steps: [String] = [
            "前导段落。\n\n| 列A | 列B |\n| --- | --- |\n",
            "前导段落。\n\n| 列A | 列B |\n| --- | --- |\n| 1 | 半截",
            "前导段落。\n\n| 列A | 列B |\n| --- | --- |\n| 1 | 完整行 |\n",
            "前导段落。\n\n| 列A | 列B |\n| --- | --- |\n| 1 | 完整行 |\n| 2 | 第二行 |\n",
            "前导段落。\n\n| 列A | 列B |\n| --- | --- |\n| 1 | 完整行 |\n| 2 | 第二行 |\n\n表格结束后的新正文。\n",
            "前导段落。\n\n| 列A | 列B |\n| --- | --- |\n| 1 | 完整行 |\n| 2 | 第二行 |\n\n表格结束后的新正文。\n\n| 二表A | 二表B |\n| --- | --- |\n| x | y |\n"
        ]
        for includePartial in [false, true] {
            let incremental = ChatStreamingMarkdownBlockParserTestSupport.incrementalBlocksSequence(
                steps: steps,
                includeTrailingPartialTableRow: includePartial
            )
            for (idx, step) in steps.enumerated() {
                let full = ChatStreamingMarkdownBlockParser.blocks(
                    in: step,
                    includeTrailingPartialTableRow: includePartial
                )
                XCTAssertEqual(
                    incremental[idx],
                    full,
                    "增量分块解析第 \(idx) 步 (includePartial=\(includePartial)) 必须与全量解析完全一致"
                )
            }
        }
    }

}

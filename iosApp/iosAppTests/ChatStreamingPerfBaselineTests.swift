import XCTest
import SwiftUI
import Shared
@testable import SwiftStreamingMarkdown
@testable import iosApp

/// 长内容流式性能回归契约。
///
/// 以绝对阈值拦截真实回归，并打印 `[PERF]` 指标供修复前后对账。
/// 本文件属于默认 `iosAppTests` target。
///
/// 指标口径:主线程 CPU 时间(`CLOCK_THREAD_CPUTIME_ID`),
/// 排除 Task.detached 解析线程和 runloop 空转睡眠——这正是掉帧的预算来源
/// (120Hz 帧预算 ≈ 8.3ms 主线程时间)。
@MainActor
final class ChatStreamingPerfBaselineTests: XCTestCase {

    // MARK: - Fixture

    /// 约 32KB 的混合 Markdown(标题/段落/列表/表格/代码块,不含 widget 标记),
    /// 模拟一条超长 assistant 回复。CJK 为主,贴近真实会话。
    private static func longMarkdown(targetUTF16: Int) -> String {
        let section = """
        ## 分层架构与机制推演

        这一节讨论**流式渲染**的分层职责:缓冲层负责把 provider chunk 平滑释放,\
        渲染层做增量解析与 partial 容错,滚动层维护三态机,视觉层负责逐词淡入。\
        每一层只有单一所有者,症状必须归层后自底向上修复,拒绝补丁叠加。

        - 缓冲层:`AsyncStream` FIFO,48ms flush,只在必要点取 snapshot
        - 渲染层:块级冻结,前缀块稳定,只有尾块重解析
        - 滚动层:`scrollTo(id:)` 单一定位形态,24ms 合并
        - 视觉层:CADisplayLink glyph fade,不参与 SwiftUI 事务

        | 层 | 职责 | 所有者 | 复杂度 |
        |----|------|--------|--------|
        | L1 | 缓冲与节流 | 协调器 | O(delta) |
        | L2 | 增量解析 | 控制器 | O(尾块) |
        | L3 | 滚动跟随 | 列表 | O(1) |
        | L4 | 动画视觉 | vendor | O(可见) |

        ```swift
        func follow(_ geometry: Geometry) {
            guard mode == .followingBottom else { return }
            anchor(.bottom)
        }
        ```

        > 引用:读代码只产生嫌疑,运行时证据才能定罪。参数需要魔法数才收敛,\
        说明坐标系已经错了。

        """
        var out = ""
        var index = 0
        while out.utf16.count < targetUTF16 {
            index += 1
            out += "\n# 第 \(index) 章\n\n" + section
        }
        return out
    }

    private static func mainThreadCPUNanos() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    }

    // MARK: - 端到端:真实流式气泡的每 delta 主线程成本

    private final class StreamModel: ObservableObject {
        @Published var markdown: String = ""
        let messageID = KotlinUuid.companion.random()
        let createdAt = chatNowLocalDateTime()

        var message: UIMessage {
            UIMessage(
                id: messageID,
                role: MessageRole.assistant,
                parts: [UIMessagePart.Text(text: markdown, metadata: nil)],
                annotations: [],
                createdAt: createdAt,
                finishedAt: nil,
                modelId: nil,
                usage: nil,
                translation: nil
            )
        }
    }

    private struct StreamingBubbleHarness: View {
        @ObservedObject var model: StreamModel
        let workspaceStore: IOSWorkspaceStore

        var body: some View {
            content
        }

        private var content: some View {
            ScrollView {
                MessageBubbleView(
                    message: model.message,
                    messageIndex: 0,
                    isGenerating: true,
                    isLastMessage: true,
                    hasEverStreamed: true,
                    liveMarkdownRenderingEnabled: true,
                    frozenMarkdownSnapshot: nil
                )
                .environment(workspaceStore)
                .padding(.horizontal, ChatLayout.contentHorizontalInset)
            }
            .frame(width: 393, height: 852)
        }
    }

    /// 每 delta 之间泵 30ms wall-clock，让节流解析的发布/布局
    /// 成本落进测量窗。指标 = 主线程 CPU 每 delta 平均毫秒数。
    func testPerf_endToEnd_streamingBubbleDeltas() {
        let table24 = runStreamingHarness(base: Self.longMarkdown(targetUTF16: 24_000))
        // 宽松回归门:当前基线约 76-82ms，保留 2× 以上机器余量，但必须拦住
        // config 失效时已复现的约 317ms 旧回归。
        XCTAssertLessThan(table24, 200)
    }

    /// Track A 专项分层基准：
    /// 1) 独立 `ChatStreamingBlockMarkdownView`（24KB 含 38 张表 + 60 轮尾块追加）
    /// 2) 独立 `TableView` / `MarkdownTableUIView`（80 行大表逐行增至 120 行）
    /// 3) `ChatStreamingMarkdownBlockParser.parseIncremental` vs 全量 `blocks(in:)`
    func testPerf_trackA_tableAndBlockPrefixIsolation() throws {
        // 1. Standalone ChatStreamingBlockMarkdownView (24KB with 38 tables + 60 tail deltas)
        let base24KB = Self.longMarkdown(targetUTF16: 24_000)
        let blockModel = StreamModel()
        blockModel.markdown = base24KB
        let config = SwiftStreamingMarkdown.MarkdownRenderConfig.default
            .withShouldAnimateText(value: true)
            .withCoalescesAdjacentTextBlocks(value: true)

        struct BlockOnlyHarness: View {
            @ObservedObject var model: StreamModel
            let config: SwiftStreamingMarkdown.MarkdownRenderConfig
            var body: some View {
                ScrollView {
                    ChatStreamingBlockMarkdownView(
                        text: model.markdown,
                        config: config,
                        liveStreaming: true,
                        renderCacheNamespace: "track-a-block-only"
                    )
                    .padding(.horizontal, 16)
                }
                .frame(width: 393, height: 852)
            }
        }

        let blockHost = UIHostingController(rootView: BlockOnlyHarness(model: blockModel, config: config))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let blockWindow = UIWindow(windowScene: scene)
        blockWindow.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        blockWindow.rootViewController = blockHost
        blockWindow.makeKeyAndVisible()
        blockWindow.layoutIfNeeded()
        pump(seconds: 1.5)

        MarkdownTablePerfProbe.reset()
        ChatFrozenPrefixPerfProbe.reset()
        let blockDeltas = 60
        let blockStart = Self.mainThreadCPUNanos()
        for _ in 0..<blockDeltas {
            blockModel.markdown += "接着上一句继续补充:机制层的所有权在任一时刻只能有一个写入者,"
            pump(seconds: 0.03)
        }
        pump(seconds: 0.4)
        let blockElapsedMs = Double(Self.mainThreadCPUNanos() - blockStart) / 1_000_000
        let blockPerDeltaMs = blockElapsedMs / Double(blockDeltas)
        print(String(
            format: "[PERF-TRACK-A] blockMarkdown24KB deltas=%d total=%.1fms per-delta=%.2fms | listBody=%d prefixBody=%d tableFull=%d",
            blockDeltas, blockElapsedMs, blockPerDeltaMs,
            ChatFrozenPrefixPerfProbe.listBodyCount,
            ChatFrozenPrefixPerfProbe.prefixBodyCount,
            MarkdownTablePerfProbe.fullApplyCount
        ))
        blockWindow.isHidden = true
        blockWindow.rootViewController = nil

        XCTAssertEqual(ChatFrozenPrefixPerfProbe.listBodyCount, 0, "尾块追加期间外层块列表容器必须 0 次重求值")
        XCTAssertEqual(ChatFrozenPrefixPerfProbe.prefixBodyCount, 0, "冻结前缀块在尾块追加期间必须 0 次重求值")
        XCTAssertEqual(MarkdownTablePerfProbe.fullApplyCount, 0, "历史 38 张表格在尾块追加期间必须 0 次重测")

        // 1b. Tail-only baseline (0 frozen prefix blocks, identical 60 tail deltas) to isolate
        // frozen-prefix overhead vs single trailing block cost.
        let tailOnlyBase = """
        ```swift
        func follow(_ geometry: Geometry) {
            guard mode == .followingBottom else { return }
            anchor(.bottom)
        }
        ```

        > 引用:读代码只产生嫌疑,运行时证据才能定罪。参数需要魔法数才收敛,说明坐标系已经错了。

        """
        let tailOnlyModel = StreamModel()
        tailOnlyModel.markdown = tailOnlyBase
        let tailHost = UIHostingController(rootView: BlockOnlyHarness(model: tailOnlyModel, config: config))
        let tailWindow = UIWindow(windowScene: scene)
        tailWindow.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        tailWindow.rootViewController = tailHost
        tailWindow.makeKeyAndVisible()
        tailWindow.layoutIfNeeded()
        pump(seconds: 0.8)
        let tailOnlyStart = Self.mainThreadCPUNanos()
        for _ in 0..<blockDeltas {
            tailOnlyModel.markdown += "接着上一句继续补充:机制层的所有权在任一时刻只能有一个写入者,"
            pump(seconds: 0.03)
        }
        pump(seconds: 0.4)
        let tailOnlyPerDeltaMs = Double(Self.mainThreadCPUNanos() - tailOnlyStart) / 1_000_000 / Double(blockDeltas)
        let prefixOverheadPerDeltaMs = max(0, blockPerDeltaMs - tailOnlyPerDeltaMs)
        print(String(
            format: "[PERF-TRACK-A] tailOnly=%.2fms/delta vs with76FrozenBlocks=%.2fms/delta -> 76BlockPrefixOverhead=%.2fms/delta",
            tailOnlyPerDeltaMs, blockPerDeltaMs, prefixOverheadPerDeltaMs
        ))
        tailWindow.isHidden = true
        tailWindow.rootViewController = nil
        XCTAssertLessThan(prefixOverheadPerDeltaMs, 10.0, "76 块冻结前缀（含 38 张表）对每 delta 的额外开销应保持低位")

        // 2. Standalone 80 -> 120 row growing MarkdownTableUIView CPU cost per appended row
        let tableStream = TableGrowthModel()
        let headers = ["序号", "流式表格内容", "状态"].map {
            NSMutableAttributedString(string: $0, attributes: [.font: config.tableStyle.textFonts.bold ?? config.tableStyle.textFonts.normal])
        }
        var initialRows: [[RowContent]] = []
        initialRows.reserveCapacity(120)
        for i in 0..<80 {
            initialRows.append([
                RowContent(NSMutableAttributedString(string: "\(i)", attributes: [.font: config.tableStyle.textFonts.normal])),
                RowContent(NSMutableAttributedString(string: "已稳定的长表格内容，用于验证追加行时主线程的增量测量成本", attributes: [.font: config.tableStyle.textFonts.normal])),
                RowContent(NSMutableAttributedString(string: "stable", attributes: [.font: config.tableStyle.textFonts.normal]))
            ])
        }
        tableStream.headings = headers.map { AttributedString($0) }
        tableStream.rows = initialRows

        struct GrowingTableHarness: View {
            @ObservedObject var model: TableGrowthModel
            let config: SwiftStreamingMarkdown.MarkdownRenderConfig
            var body: some View {
                TableView(headings: model.headings, rows: model.rows)
                    .environment(\.markdownConfig, config)
                    .environment(\.markdownUsesLayerBackedTableAnimation, true)
                    .frame(width: 361)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxHeight: .infinity, alignment: .top)
            }
        }

        let tableHost = UIHostingController(rootView: GrowingTableHarness(model: tableStream, config: config))
        let tableWindow = UIWindow(windowScene: scene)
        tableWindow.frame = CGRect(x: 0, y: 0, width: 393, height: 4000)
        tableWindow.rootViewController = tableHost
        tableWindow.makeKeyAndVisible()
        tableWindow.layoutIfNeeded()
        pump(seconds: 0.2)

        let appendRows = 40
        let tableStart = Self.mainThreadCPUNanos()
        for i in 80..<(80 + appendRows) {
            tableStream.rows.append([
                RowContent(NSMutableAttributedString(string: "\(i)", attributes: [.font: config.tableStyle.textFonts.normal])),
                RowContent(NSMutableAttributedString(string: "新追加的第 \(i) 行流式表格内容，保留完整行级扫光入场动画与网格线", attributes: [.font: config.tableStyle.textFonts.normal])),
                RowContent(NSMutableAttributedString(string: "live", attributes: [.font: config.tableStyle.textFonts.normal]))
            ])
            tableHost.view.setNeedsLayout()
            tableHost.view.layoutIfNeeded()
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.002))
        }
        let tableTotalMs = Double(Self.mainThreadCPUNanos() - tableStart) / 1_000_000
        let tablePerRowMs = tableTotalMs / Double(appendRows)
        print(String(
            format: "[PERF-TRACK-A] growingTable80to120 appends=%d total=%.2fms per-row=%.3fms",
            appendRows, tableTotalMs, tablePerRowMs
        ))
        tableWindow.isHidden = true
        tableWindow.rootViewController = nil
        XCTAssertLessThan(tablePerRowMs, 4.0, "80→120 行原生 UIKit 表格单行增量追加应低于 4ms/row")

        // 3. Incremental vs full BlockParser on 24KB + growing 80-row trailing table
        var growingTableDoc = base24KB + "\n| 序号 | 指标 | 状态 |\n| --- | --- | --- |\n"
        var steps: [String] = []
        steps.reserveCapacity(80)
        for row in 0..<80 {
            growingTableDoc += "| \(row) | 增量分块解析校验第 \(row) 行内容 | ok |\n"
            steps.append(growingTableDoc)
        }
        let fullParseStart = Self.mainThreadCPUNanos()
        var fullFinalBlocks: [ChatStreamingMarkdownBlock] = []
        for step in steps {
            fullFinalBlocks = ChatStreamingMarkdownBlockParser.blocks(
                in: step,
                includeTrailingPartialTableRow: false
            )
        }
        let fullParseMs = Double(Self.mainThreadCPUNanos() - fullParseStart) / 1_000_000

        let incParseStart = Self.mainThreadCPUNanos()
        let incOutputs = ChatStreamingMarkdownBlockParserTestSupport.incrementalBlocksSequence(
            steps: steps,
            includeTrailingPartialTableRow: false
        )
        let incParseMs = Double(Self.mainThreadCPUNanos() - incParseStart) / 1_000_000
        let parserSpeedup = fullParseMs / max(0.01, incParseMs)
        print(String(
            format: "[PERF-TRACK-A] blockParser80Rows full=%.2fms incremental=%.2fms speedup=%.1fx",
            fullParseMs, incParseMs, parserSpeedup
        ))
        XCTAssertEqual(incOutputs.last, fullFinalBlocks, "增量分块解析最终输出必须与全量解析 100% 字节等价")
        XCTAssertGreaterThan(parserSpeedup, 5.0, "80 行尾部增长表格增量分块解析应显著快于全量重扫")
    }

    private final class TableGrowthModel: ObservableObject {
        @Published var headings: [AttributedString] = []
        @Published var rows: [[RowContent]] = []
    }

    // MARK: - Wave 5 轨 3：8,000 字 / 200 行分段与实时流式对比基准

    private static func eightThousandChar200LineMarkdown() -> String {
        var lines: [String] = []
        lines.reserveCapacity(260)
        for section in 1...50 {
            lines.append("## 第 \(section) 节：流式渲染与增量解析边界")
            lines.append("")
            lines.append("这一段详细记录第 \(section) 节的正文内容，包含**加粗关键词**、行内 `code_token` 以及自然中文长句，用于构建 8000 字 200 行以上的真实长回复压力基准。")
            lines.append("继续补充第二行自然叙述：在主线程 120Hz 帧预算（8.3ms）下，增量状态机与前缀块冻结应当把单次 delta 的主线程解析与测高成本压到亚毫秒级。")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    /// 8,000 字 / 200 行分段提交：对比旧 O(L²) 全量扫描 vs 新 O(Δ) 增量状态机。
    func testPerf_8000Char_200Line_segmentedCommit_incrementalVsLegacyFullScan() {
        let fullText = Self.eightThousandChar200LineMarkdown()
        XCTAssertGreaterThanOrEqual(fullText.count, 8_000)
        XCTAssertGreaterThanOrEqual(fullText.split(separator: "\n", omittingEmptySubsequences: false).count, 200)

        // Build 250 cumulative deltas simulating 48ms streaming arrival over ~12s.
        let totalUTF8 = fullText.utf8.count
        let deltaCount = 250
        var deltas: [String] = []
        deltas.reserveCapacity(deltaCount)
        var cursor = fullText.startIndex
        let strideChars = max(1, fullText.count / deltaCount)
        while cursor < fullText.endIndex {
            let next = fullText.index(cursor, offsetBy: strideChars, limitedBy: fullText.endIndex) ?? fullText.endIndex
            deltas.append(String(fullText[..<next]))
            cursor = next
        }

        // Compare both walkers under the same per-bubble commit rules.
        let legacyStart = Self.mainThreadCPUNanos()
        var legacyResults: [Int] = []
        legacyResults.reserveCapacity(deltas.count)
        for delta in deltas {
            let committed = ChatSegmentedMarkdownCommitPolicy.legacyFullScanCommittedUTF16CountForTesting(
                in: delta, isStreaming: true, previouslyCommittedUTF16Count: legacyResults.last ?? 0
            )
            legacyResults.append(committed)
        }
        let legacyNanos = Self.mainThreadCPUNanos() - legacyStart

        // 2. Optimized O(Δ) incremental scanner (zero heap allocations per delta).
        var scanner = ChatSegmentedMarkdownCommitScanner()
        let incStart = Self.mainThreadCPUNanos()
        var incResults: [Int] = []
        incResults.reserveCapacity(deltas.count)
        var prevInc = 0
        for delta in deltas {
            let committed = scanner.committedUTF16Count(
                in: delta,
                isStreaming: true,
                previouslyCommittedUTF16Count: prevInc
            )
            incResults.append(committed)
            prevInc = committed
        }
        let incNanos = Self.mainThreadCPUNanos() - incStart

        XCTAssertEqual(incResults, legacyResults, "增量状态机结果必须与全量基线 100% 逐帧一致")
        let legacyMs = Double(legacyNanos) / 1_000_000
        let incMs = Double(max(1, incNanos)) / 1_000_000
        let speedup = legacyMs / incMs
        print(String(
            format: "[PERF-SEG-8K] chars=%d deltas=%d legacy=%.3fms incremental=%.3fms speedup=%.1fx scannedBytes=%d/%d",
            fullText.count, deltas.count, legacyMs, incMs, speedup, scanner.totalScannedUTF8Count, totalUTF8
        ))
        XCTAssertGreaterThanOrEqual(speedup, 50.0, "分段提交 O(Δ) 相对旧 O(L²) 应达到 50x+ 提速（实测 \(String(format: "%.1fx", speedup))）")
    }

    /// 8,000 字 / 200 行实时流式解析：对比每次全量解析 vs 前缀块冻结增量解析。
    func testPerf_8000Char_200Line_liveStreaming_prefixFreezeVsFullReparse() async {
        let fullText = Self.eightThousandChar200LineMarkdown()
        let paragraphs = fullText.components(separatedBy: "\n\n")
        var steps: [String] = []
        steps.reserveCapacity(paragraphs.count)
        var cumulative = ""
        for p in paragraphs {
            if !cumulative.isEmpty { cumulative += "\n\n" }
            cumulative += p
            steps.append(cumulative)
        }
        let config = SwiftStreamingMarkdown.MarkdownRenderConfig.default
            .withShouldAnimateText(value: true)
            .withCoalescesAdjacentTextBlocks(value: true)

        // 1. Naive full-document reparse on every step.
        let fullStart = CACurrentMediaTime()
        let parser = SwiftStreamingMarkdown.MarkdownParserImpl()
        let option = SwiftStreamingMarkdown.MarkdownParseOption(
            speculativeRewrite: true,
            repairsRejectedStrongEmphasis: true
        )
        var naiveParsedBytes = 0
        for step in steps {
            naiveParsedBytes += step.utf8.count
            let parsed = await parser.parse(text: step, option: option)
            _ = await SwiftStreamingMarkdown.RenderableDocument(document: parsed.document, config: config)
        }
        let fullMs = (CACurrentMediaTime() - fullStart) * 1_000

        // 2. Prefix-frozen incremental parsing via ChatStableStreamingMarkdownController.
        let incStart = CACurrentMediaTime()
        let metrics = await ChatStableStreamingMarkdownControllerTestSupport.measureIncrementalStreamParsing(
            steps: steps,
            coalesced: true
        )
        let incMs = (CACurrentMediaTime() - incStart) * 1_000

        let byteRatio = Double(naiveParsedBytes) / Double(max(1, metrics.totalParsedUTF8Bytes))
        let timeSpeedup = fullMs / max(0.01, incMs)
        print(String(
            format: "[PERF-LIVE-8K] steps=%d naiveBytes=%d incBytes=%d byteReduction=%.1fx frozenChunks=%d lastTailBytes=%d fullMs=%.1fms incMs=%.1fms speedup=%.1fx",
            steps.count, naiveParsedBytes, metrics.totalParsedUTF8Bytes, byteRatio,
            metrics.frozenChunkCount, metrics.lastTailUTF8Bytes, fullMs, incMs, timeSpeedup
        ))
        XCTAssertTrue(metrics.finalTextMatched)
        XCTAssertGreaterThanOrEqual(metrics.frozenChunkCount, 4)
        XCTAssertGreaterThan(byteRatio, 3.5)
        XCTAssertGreaterThan(timeSpeedup, 3.0)
    }

    /// 200 行 TextKit 1 尾行 O(1) 高度检测 + 静态 AST 缓存去重基准。
    func testPerf_textKitTrailingLineO1_and_staticMarkdownCacheHit() {
        // 1. TextKit 1 O(1) trailing-line wrap detection on a 200-line paragraph.
        let width: CGFloat = 345
        let config = SwiftStreamingMarkdown.MarkdownRenderConfig.default
        let proseAttrs: [NSAttributedString.Key: Any] = [
            .font: config.paragraphStyle.textFonts.normal,
            .typography: config.paragraphStyle.textFonts,
            .foregroundColor: config.paragraphStyle.textColor
        ]
        let view = ParagraphUIView.makeTextKit1View()
        view.frame = CGRect(x: 0, y: 0, width: width, height: 1200)
        view.setGatesStreamingHeightByLineCount(true)
        let longBody = (1...180).map { "第 \($0) 行长文本用于验证 TextKit 尾行 O(1) 测高。" }.joined(separator: "\n") + "\n尾行起点"
        view.setParagraphContents(NSMutableAttributedString(string: longBody, attributes: proseAttrs), lineSpacing: 3.2, animatedByWord: false)
        view.layoutIfNeeded()
        _ = view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))

        let appendCount = 120
        let tkStart = Self.mainThreadCPUNanos()
        for _ in 0..<appendCount {
            _ = view.appendStreamingPlainTail("字", animatedByWord: false, suppressIntrinsicInvalidation: true)
        }
        let tkMs = Double(Self.mainThreadCPUNanos() - tkStart) / 1_000_000
        print(String(
            format: "[PERF-TEXTKIT-O1] baseLines=181 appends=%d total=%.2fms perAppend=%.3fms",
            appendCount, tkMs, tkMs / Double(appendCount)
        ))
        XCTAssertLessThan(tkMs / Double(appendCount), 1.5, "200 行段落尾行直追加平均耗时应低于 1.5ms")

        // 2. Static Markdown AST cache hit & media fast-gate benchmark on realistic historical messages.
        AmberMarkdownAstCache.shared.resetForTesting()
        let sampleDocs = (0..<30).map { idx in
            """
            ## 历史消息总结 \(idx)

            这一条历史回复包含[参考文档](https://example.com/guide/\(idx))、**重点强调**与行内 `swift_token`，但不含图片或视频媒体，应直接命中字节级门控短路。

            - 第一条要点：保持历史滚动阶段零多余 Rust FFI 解析与零流式配置分配
            - 第二条要点：统一 AST 缓存后，媒体解析与静态 Markdown 渲染共享同一解析结果
            - 第三条要点：支持后台预热写入缓存，首屏进入主线程直接 O(1) 命中

            ```swift
            func renderHistoryItem\(idx)(_ markdown: String) -> Int {
                return markdown.utf8.count
            }
            ```
            """
        }
        let coldStart = Self.mainThreadCPUNanos()
        for doc in sampleDocs {
            _ = ChatMarkdownMediaParser.parse(doc, completedUTF8Count: doc.utf8.count)
            _ = AmberMarkdownAstCache.shared.result(for: doc)
        }
        let coldMs = Double(Self.mainThreadCPUNanos() - coldStart) / 1_000_000
        XCTAssertEqual(AmberMarkdownAstCache.shared.ffiParseCountForTesting, sampleDocs.count, "30 条历史消息仅触发 30 次 FFI（0 双次解析）")

        let warmStart = Self.mainThreadCPUNanos()
        for doc in sampleDocs {
            _ = AmberMarkdownAstCache.shared.result(for: doc)
        }
        let warmMs = Double(Self.mainThreadCPUNanos() - warmStart) / 1_000_000
        let cacheSpeedup = coldMs / max(0.001, warmMs)
        print(String(
            format: "[PERF-AST-CACHE] docs=%d cold=%.2fms warm=%.3fms speedup=%.1fx ffiCalls=%d",
            sampleDocs.count, coldMs, warmMs, cacheSpeedup, AmberMarkdownAstCache.shared.ffiParseCountForTesting
        ))
        XCTAssertEqual(AmberMarkdownAstCache.shared.ffiParseCountForTesting, sampleDocs.count)
        XCTAssertGreaterThan(cacheSpeedup, 10.0)
    }
    private func runStreamingHarness(base: String) -> Double {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChatStreamingPerfBaselineTests-\(UUID().uuidString)", isDirectory: true)
        let workspaceStore = IOSWorkspaceStore(baseDirectory: tempDir)

        let model = StreamModel()
        model.markdown = base

        let host = UIHostingController(
            rootView: StreamingBubbleHarness(
                model: model,
                workspaceStore: workspaceStore
            )
        )
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        } else {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        window.layoutIfNeeded()

        // 预热:让初始解析/布局完成,不计入测量。
        pump(seconds: 2.0)

        MarkdownTablePerfProbe.reset()
        ChatFrozenPrefixPerfProbe.reset()
        let deltas = 60
        let start = Self.mainThreadCPUNanos()
        for _ in 0..<deltas {
            model.markdown += "接着上一句继续补充:机制层的所有权在任一时刻只能有一个写入者,"
            pump(seconds: 0.03)
        }
        // 收尾泵:让最后一次节流解析落地。
        pump(seconds: 0.6)
        let elapsed = Self.mainThreadCPUNanos() - start

        let perDeltaMs = Double(elapsed) / Double(deltas) / 1_000_000
        print(String(
            format: "[PERF] endToEnd[tables24KB] deltas=%d mainThreadTotal=%.0fms per-delta=%.2fms | listBody=%d prefixBody=%d cacheHit=%d cacheMiss=%d tableFast=%d tableFull=%d",
            deltas, Double(elapsed) / 1_000_000, perDeltaMs,
            ChatFrozenPrefixPerfProbe.listBodyCount,
            ChatFrozenPrefixPerfProbe.prefixBodyCount,
            ChatFrozenPrefixPerfProbe.sizeCacheHits,
            ChatFrozenPrefixPerfProbe.sizeCacheMisses,
            MarkdownTablePerfProbe.fastExitCount,
            MarkdownTablePerfProbe.fullApplyCount
        ))
        window.isHidden = true
        window.rootViewController = nil
        return perDeltaMs
    }

    private func pump(seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

}

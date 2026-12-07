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

        // 1. Exact pre-Wave-5 O(L²) full-scan baseline (verbatim line walk + per-line NSRegularExpression).
        let legacyRegex = try! NSRegularExpression(pattern: #"(?i)<amber-split\s*/?>"#)
        let legacyStart = Self.mainThreadCPUNanos()
        var legacyResults: [Int] = []
        legacyResults.reserveCapacity(deltas.count)
        var prevLegacy = 0
        for delta in deltas {
            let totalUTF16 = delta.utf16.count
            let safePrev = min(max(0, prevLegacy), totalUTF16)
            var fence = ChatStreamingMarkdownFenceState()
            var insideMath = false
            var lastNonBlankEnd = delta.startIndex
            var hasUncommitted = false
            var committedIdx = delta.startIndex
            var lineStart = delta.startIndex
            while lineStart < delta.endIndex {
                var lineContentEnd = lineStart
                while lineContentEnd < delta.endIndex, !delta[lineContentEnd].isNewline {
                    lineContentEnd = delta.index(after: lineContentEnd)
                }
                guard lineContentEnd < delta.endIndex else { break }
                let lineEnd = delta.index(after: lineContentEnd)
                let slice = delta[lineStart..<lineContentEnd]
                let trimmed = slice.trimmingCharacters(in: .whitespaces)
                let wasFence = fence.isInsideFence
                if fence.consumesCodeLine(slice) {
                    lastNonBlankEnd = lineContentEnd
                    hasUncommitted = true
                    if wasFence && !fence.isInsideFence && !insideMath {
                        committedIdx = lineContentEnd
                        hasUncommitted = false
                    }
                    lineStart = lineEnd
                    continue
                }
                if trimmed.hasPrefix("$$") {
                    if !(trimmed.count >= 4 && trimmed.hasSuffix("$$")) { insideMath.toggle() }
                    lastNonBlankEnd = lineContentEnd
                    hasUncommitted = true
                    if !insideMath {
                        committedIdx = lineContentEnd
                        hasUncommitted = false
                    }
                    lineStart = lineEnd
                    continue
                }
                if insideMath {
                    lastNonBlankEnd = lineContentEnd
                    hasUncommitted = true
                    lineStart = lineEnd
                    continue
                }
                let nsRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
                if let m = legacyRegex.firstMatch(in: trimmed, range: nsRange),
                   m.range.location == 0 && m.range.length == nsRange.length {
                    if hasUncommitted {
                        committedIdx = lastNonBlankEnd
                        hasUncommitted = false
                    }
                    lineStart = lineEnd
                    continue
                }
                if trimmed.isEmpty {
                    if hasUncommitted {
                        committedIdx = lastNonBlankEnd
                        hasUncommitted = false
                    }
                } else {
                    lastNonBlankEnd = lineContentEnd
                    hasUncommitted = true
                }
                lineStart = lineEnd
            }
            let committed = max(safePrev, committedIdx.utf16Offset(in: delta))
            legacyResults.append(committed)
            prevLegacy = committed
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
            format: "[PERF] endToEnd[tables24KB] deltas=%d mainThreadTotal=%.0fms per-delta=%.2fms",
            deltas, Double(elapsed) / 1_000_000, perDeltaMs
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

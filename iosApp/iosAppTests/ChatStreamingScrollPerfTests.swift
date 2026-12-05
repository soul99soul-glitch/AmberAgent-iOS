import XCTest
import SwiftUI
import UIKit
import QuartzCore
import Shared
@testable import SwiftStreamingMarkdown
@testable import iosApp

@MainActor
final class ChatStreamingScrollPerfTests: ChatNativeTimelineReplayTestCase {

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: IOSDisplayPreferenceKeys.replyDeliveryMode)
        IOSChatRenderPreferences.shared.syncFromDefaults()
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: IOSDisplayPreferenceKeys.replyDeliveryMode)
        IOSChatRenderPreferences.shared.syncFromDefaults()
        super.tearDown()
    }

    private func makeToolPart(index: Int, status: String, revision: Int) -> UIMessagePart.Tool {
        let payload = String(repeating: "tool output line \(index) rev \(revision) ", count: 40)
        return UIMessagePart.Tool(
            toolCallId: "perf-tool-\(index)",
            toolName: index % 2 == 0 ? "web_search" : "terminal_execute",
            input: "{\"query\":\"perf test \(index)\"}",
            output: status == "running" ? [] : [
                UIMessagePart.Text(
                    text: "{\"ok\":true,\"status\":\"\(status)\",\"stdout\":\"\(payload)\"}",
                    metadata: nil
                )
            ],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
    }

    private func richHistory(turns: Int) -> [UIMessage] {
        let block = """
        ## 历史章节分析

        这是一段包含**加粗强调**、`inline_code` 与 [链接](https://example.com) 的历史正文，用来模拟真实长对话在上下滑动时的布局和渲染压力。

        ```swift
        func renderFrame(delta: String) -> Int {
            return delta.utf16.count
        }
        ```

        - 要点一：流式增量与工具状态交替更新
        - 要点二：用户在生成期间持续上下滑动查阅历史
        """
        var result: [UIMessage] = []
        result.reserveCapacity(turns * 2)
        for turn in 0..<turns {
            result.append(makeUserMessage("历史问题 #\(turn)：请详细拆解当前模块的性能瓶颈与调用链。"))
            result.append(makeAssistantMessage(
                id: KotlinUuid.companion.random(),
                text: "第 \(turn) 轮分析\n\n" + block,
                finished: true
            ))
        }
        return result
    }

    private func streamingChunk(step: Int) -> String {
        switch step % 6 {
        case 0:
            return "\n\n### 第 \(step) 步分析结论\n\n这段流式正文包含 **重点标记** 与 `metric_\(step)` 指标，"
        case 1:
            return "继续逐句补充技术细节，确保每一拍都会触发真实换行和排版增量。"
        case 2:
            return "\n\n- 检查项 A：主线程单帧预算 8.33ms（120Hz）\n- 检查项 B：流式增量与滚动共存\n"
        case 3:
            return "\n```swift\nlet step\(step) = measure(budgetMs: 8.33)\n```\n"
        case 4:
            return "\n普通连续中文叙述，检验直接追加与增量解析快路径在真实内容下的表现。"
        default:
            return "进一步补充上下文说明与边界条件，保证文本长度持续稳定增长到长回复水平。"
        }
    }

    private func allProbesSummary(counts: [String: [String: Int]], totalUpdates: Int) -> String {
        let sortedKeys = counts.keys.sorted()
        var parts: [String] = []
        for key in sortedKeys {
            let total = counts[key]?.values.reduce(0, +) ?? 0
            if total > 0 {
                let perUpdate = Double(total) / Double(max(1, totalUpdates))
                parts.append(String(format: "%@=%d(%.2f/u)", key, total, perUpdate))
            }
        }
        return parts.joined(separator: " ")
    }

    /// 生产真实多步 Agent 形态：前序工具调用消息 + 当前流式长 Markdown 回复（含实时工具更新）+ 用户持续上下滑动。
    func testStreamingMultiStepToolsAndContinuousScroll() throws {
        let fixture = makeFixture()
        defer {
            ChatRenderProbe.enabled = false
            ChatRenderProbe.reset()
            ParagraphUIViewLiveProbe.onRecord = nil
            fixture.tearDown()
        }

        fixture.model.messages = richHistory(turns: 25)
        fixture.model.send(.initialLoad)
        XCTAssertTrue(pumpUntil(timeout: 5.0) { fixture.model.latestViewport.isContentScrollable })
        pump(seconds: 0.6)

        fixture.model.messages.append(makeUserMessage("请调用多个工具调研并持续输出完整长篇架构报告。"))
        fixture.model.isGenerationActive = true
        fixture.model.send(.userAppend)
        pump(seconds: 0.15)

        // 先产生工具调用消息（与生产多步 Agent 相同：工具消息与回复正文按真实顺序共存）
        let toolMsgID = KotlinUuid.companion.random()
        var toolParts: [UIMessagePart] = (0..<6).map { makeToolPart(index: $0, status: "completed", revision: 0) }
        toolParts.append(makeToolPart(index: 6, status: "running", revision: 0))
        func makeToolMessage() -> UIMessage {
            UIMessage(
                id: toolMsgID,
                role: MessageRole.assistant,
                parts: toolParts,
                annotations: [],
                createdAt: chatNowLocalDateTime(),
                finishedAt: nil,
                modelId: nil,
                usage: nil,
                translation: nil
            )
        }
        let toolMsgIndex = fixture.model.messages.count
        fixture.model.messages.append(makeToolMessage())
        fixture.model.send(.toolCallStarted)
        pump(seconds: 0.1)

        let replyID = KotlinUuid.companion.random()
        var prose = "连续正文开始。正在结合工具输出撰写长篇技术报告。\n\n"
        let replyIndex = fixture.model.messages.count
        fixture.model.messages.append(makeAssistantMessage(id: replyID, text: prose, finished: false))
        fixture.model.send(.streamDelta)
        pump(seconds: 0.4)

        let scrollView = try XCTUnwrap(fixture.scrollView)

        if let pidFile = ProcessInfo.processInfo.environment["AMBER_PERF_PID_FILE"] {
            try? "\(ProcessInfo.processInfo.processIdentifier)".write(toFile: pidFile, atomically: true, encoding: .utf8)
            pump(seconds: 0.4)
        }

        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        ParagraphUIViewLiveProbe.onRecord = { scope in
            ChatRenderProbe.record(scope)
        }

        let gapProbe = DisplayLinkGapProbe()
        gapProbe.start()
        let startCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let startWall = CACurrentMediaTime()

        let totalSteps = 60
        var nextToolIdx = 7
        let scrollFractions: [CGFloat] = [0.96, 0.86, 0.72, 0.56, 0.42, 0.30, 0.46, 0.64, 0.80, 0.94, 1.0]

        for step in 1...totalSteps {
            if step % 6 == 0 {
                // Tool result arrives on the earlier tool message while reply is streaming
                toolParts[toolParts.count - 1] = makeToolPart(index: nextToolIdx - 1, status: "completed", revision: step)
                toolParts.append(makeToolPart(index: nextToolIdx, status: "running", revision: step))
                nextToolIdx += 1
                fixture.model.messages[toolMsgIndex] = makeToolMessage()
                fixture.model.activity = ChatTimelineActivity(
                    anchorMessageID: replyID.toHexDashString(),
                    hasAssistant: true,
                    presentation: .activity(kind: .tool, title: "正在执行工具 #\(nextToolIdx)", systemImage: "wrench", tint: .accent),
                    tool: toolParts.last as? UIMessagePart.Tool,
                    taskSlot: nil,
                    plannedStages: [],
                    stagePlanStartedUptime: nil,
                    liveReasoningSummary: nil,
                    tracksTaskLiveness: false,
                    showsThought: false
                )
                fixture.model.send(.toolResultAppended)
            } else {
                prose += streamingChunk(step: step)
                fixture.model.messages[replyIndex] = makeAssistantMessage(id: replyID, text: prose, finished: false)
                fixture.model.send(.streamDelta)
            }

            let fracA = scrollFractions[step % scrollFractions.count]
            let fracB = scrollFractions[(step + 1) % scrollFractions.count]
            for sub in 0..<3 {
                let t = CGFloat(sub) / 3.0
                let frac = fracA + (fracB - fracA) * t
                let minY = -scrollView.adjustedContentInset.top
                let maxY = max(minY, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
                scrollView.setContentOffset(CGPoint(x: 0, y: minY + (maxY - minY) * frac), animated: false)
                pump(seconds: 0.016)
            }
        }
        pump(seconds: 0.35)

        let endCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let endWall = CACurrentMediaTime()
        gapProbe.stop()
        ChatRenderProbe.enabled = false
        ParagraphUIViewLiveProbe.onRecord = nil

        let cpuMs = Double(endCPU - startCPU) / 1_000_000.0
        let wallMs = (endWall - startWall) * 1000.0
        let gapsMs = gapProbe.gaps.dropFirst(1).map { $0 * 1000.0 }.sorted()
        let p50 = gapsMs.isEmpty ? 0 : gapsMs[gapsMs.count / 2]
        let p95 = gapsMs.isEmpty ? 0 : gapsMs[min(gapsMs.count - 1, Int(Double(gapsMs.count) * 0.95))]
        let maxGap = gapsMs.last ?? 0
        let over18 = gapsMs.filter { $0 > 18.0 }.count
        let over33 = gapsMs.filter { $0 > 33.3 }.count
        let over50 = gapsMs.filter { $0 > 50.0 }.count

        print(String(
            format: "[PERF-MULTISTEP-SCROLL] steps=%d tools=%d chars=%d cpuMs=%.2f perStepMs=%.2f wallMs=%.1f frames=%d gapP50=%.2fms gapP95=%.2fms gapMax=%.2fms over18ms=%d over33ms=%d over50ms=%d",
            totalSteps, nextToolIdx, prose.utf16.count, cpuMs, cpuMs / Double(totalSteps), wallMs,
            gapsMs.count, p50, p95, maxGap, over18, over33, over50
        ))
        print("[PERF-PROBES-MULTISTEP] \(allProbesSummary(counts: ChatRenderProbe.counts, totalUpdates: totalSteps))")

        XCTAssertEqual(fixture.model.messages[replyIndex].id, replyID)
    }

    /// 纯长正文流式（含加粗/代码/列表/表格）+ 持续上下滑动（隔离工具更新，单独测流式+滚动本身的热点）。
    func testStreamingLongProseOnlyAndContinuousScroll() throws {
        let fixture = makeFixture()
        defer {
            ChatRenderProbe.enabled = false
            ChatRenderProbe.reset()
            ParagraphUIViewLiveProbe.onRecord = nil
            fixture.tearDown()
        }

        fixture.model.messages = richHistory(turns: 25)
        fixture.model.send(.initialLoad)
        XCTAssertTrue(pumpUntil(timeout: 5.0) { fixture.model.latestViewport.isContentScrollable })
        pump(seconds: 0.6)

        fixture.model.messages.append(makeUserMessage("请输出一份超长详细报告。"))
        fixture.model.isGenerationActive = true
        fixture.model.send(.userAppend)
        pump(seconds: 0.15)

        let replyID = KotlinUuid.companion.random()
        var prose = "连续正文开始。\n\n"
        let replyIndex = fixture.model.messages.count
        fixture.model.messages.append(makeAssistantMessage(id: replyID, text: prose, finished: false))
        fixture.model.send(.streamDelta)
        pump(seconds: 0.4)

        let scrollView = try XCTUnwrap(fixture.scrollView)

        if let pidFile = ProcessInfo.processInfo.environment["AMBER_PERF_PID_FILE"] {
            try? "\(ProcessInfo.processInfo.processIdentifier)".write(toFile: pidFile, atomically: true, encoding: .utf8)
            pump(seconds: 0.4)
        }

        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        ParagraphUIViewLiveProbe.onRecord = { scope in
            ChatRenderProbe.record(scope)
        }

        let gapProbe = DisplayLinkGapProbe()
        gapProbe.start()
        let startCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let startWall = CACurrentMediaTime()

        let totalSteps = 60
        let scrollFractions: [CGFloat] = [0.96, 0.86, 0.72, 0.56, 0.42, 0.30, 0.46, 0.64, 0.80, 0.94, 1.0]

        for step in 1...totalSteps {
            prose += streamingChunk(step: step)
            fixture.model.messages[replyIndex] = makeAssistantMessage(id: replyID, text: prose, finished: false)
            fixture.model.send(.streamDelta)

            let fracA = scrollFractions[step % scrollFractions.count]
            let fracB = scrollFractions[(step + 1) % scrollFractions.count]
            for sub in 0..<3 {
                let t = CGFloat(sub) / 3.0
                let frac = fracA + (fracB - fracA) * t
                let minY = -scrollView.adjustedContentInset.top
                let maxY = max(minY, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
                scrollView.setContentOffset(CGPoint(x: 0, y: minY + (maxY - minY) * frac), animated: false)
                pump(seconds: 0.016)
            }
        }
        pump(seconds: 0.35)

        let endCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let endWall = CACurrentMediaTime()
        gapProbe.stop()
        ChatRenderProbe.enabled = false
        ParagraphUIViewLiveProbe.onRecord = nil

        let cpuMs = Double(endCPU - startCPU) / 1_000_000.0
        let wallMs = (endWall - startWall) * 1000.0
        let gapsMs = gapProbe.gaps.dropFirst(1).map { $0 * 1000.0 }.sorted()
        let p50 = gapsMs.isEmpty ? 0 : gapsMs[gapsMs.count / 2]
        let p95 = gapsMs.isEmpty ? 0 : gapsMs[min(gapsMs.count - 1, Int(Double(gapsMs.count) * 0.95))]
        let maxGap = gapsMs.last ?? 0
        let over18 = gapsMs.filter { $0 > 18.0 }.count
        let over33 = gapsMs.filter { $0 > 33.3 }.count
        let over50 = gapsMs.filter { $0 > 50.0 }.count

        print(String(
            format: "[PERF-PROSE-SCROLL] steps=%d chars=%d cpuMs=%.2f perStepMs=%.2f wallMs=%.1f frames=%d gapP50=%.2fms gapP95=%.2fms gapMax=%.2fms over18ms=%d over33ms=%d over50ms=%d",
            totalSteps, prose.utf16.count, cpuMs, cpuMs / Double(totalSteps), wallMs,
            gapsMs.count, p50, p95, maxGap, over18, over33, over50
        ))
        print("[PERF-PROBES-PROSE] \(allProbesSummary(counts: ChatRenderProbe.counts, totalUpdates: totalSteps))")

        XCTAssertEqual(fixture.model.messages[replyIndex].id, replyID)
    }

    // MARK: - Full ChatView Production Reproduction (2000-Message History + 55+ Artifacts + Blur/Avatar/Thinking/Tools)

    @MainActor
    private final class FrameHitchRecorder: NSObject {
        private var displayLink: CADisplayLink?
        private var lastTimestamp: CFTimeInterval?
        private var lastCpuNs: UInt64 = 0
        private var onFrame: ((_ elapsed: TimeInterval, _ dtMs: Double) -> Void)?
        private var startWall: CFTimeInterval = 0

        private(set) var dtSamplesMs: [Double] = []
        private(set) var cpuSamplesMs: [Double] = []
        private(set) var wallDurationSec: Double = 0
        private(set) var totalCpuMs: Double = 0

        func start(onFrame: ((_ elapsed: TimeInterval, _ dtMs: Double) -> Void)? = nil) {
            self.onFrame = onFrame
            dtSamplesMs.removeAll(keepingCapacity: true)
            cpuSamplesMs.removeAll(keepingCapacity: true)
            lastTimestamp = nil
            lastCpuNs = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            startWall = CACurrentMediaTime()
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            if #available(iOS 15.0, *) {
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            }
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        func stop() {
            displayLink?.invalidate()
            displayLink = nil
            onFrame = nil
            wallDurationSec = max(0.001, CACurrentMediaTime() - startWall)
        }

        @objc private func tick(_ link: CADisplayLink) {
            let now = CACurrentMediaTime()
            let nowCpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            defer {
                lastTimestamp = now
                lastCpuNs = nowCpu
            }
            guard let prev = lastTimestamp else {
                onFrame?(0, 0)
                return
            }
            let dtMs = max(0, (now - prev) * 1000.0)
            let cpuMs = Double(nowCpu &- lastCpuNs) / 1_000_000.0
            dtSamplesMs.append(dtMs)
            cpuSamplesMs.append(cpuMs)
            totalCpuMs += cpuMs
            onFrame?(now - startWall, dtMs)
        }

        func formattedReport(tag: String) -> String {
            let sortedDt = dtSamplesMs.dropFirst(1).sorted()
            let sortedCpu = cpuSamplesMs.dropFirst(1).sorted()
            let n = sortedDt.count
            guard n > 0 else { return "[\(tag)] no frames" }
            let nominalFrameMs = sortedDt[n / 2] < 12.0 ? (1000.0 / 120.0) : (1000.0 / 60.0)
            let dtP50 = sortedDt[n / 2]
            let dtP95 = sortedDt[min(n - 1, Int(Double(n - 1) * 0.95))]
            let dtMax = sortedDt[n - 1]
            let over8_3 = sortedDt.filter { $0 > 8.33 }.count
            let over16_7 = sortedDt.filter { $0 > 16.7 }.count
            let over20 = sortedDt.filter { $0 > 20.0 }.count
            let over33_3 = sortedDt.filter { $0 > 33.3 }.count
            // Hitch time ratio (ms/s): excess beyond nominal frame interval for frames that missed a vsync (> nominal + 2.5ms)
            let hitchThreshold = nominalFrameMs + 2.5
            let hitchTotalMs = sortedDt.reduce(0.0) { acc, dt in
                dt > hitchThreshold ? acc + (dt - nominalFrameMs) : acc
            }
            let hitchMsPerSec = hitchTotalMs / max(0.001, wallDurationSec)

            let cpuP50 = sortedCpu[n / 2]
            let cpuP95 = sortedCpu[min(n - 1, Int(Double(n - 1) * 0.95))]
            let cpuMax = sortedCpu[n - 1]
            let cpuOver8_3 = sortedCpu.filter { $0 > 8.33 }.count
            let cpuOver16_7 = sortedCpu.filter { $0 > 16.7 }.count
            let cpuHitch8_3MsPerSec = sortedCpu.reduce(0.0) { acc, c in
                c > 8.33 ? acc + (c - 8.33) : acc
            } / max(0.001, wallDurationSec)

            return String(
                format: "[%@] dur=%.2fs frames=%d nominal=%.2fms | dt: hitch=%.2fms/s p50=%.2fms p95=%.2fms max=%.2fms >8.3ms=%d >16.7ms=%d >20ms=%d >33.3ms=%d | cpu: total=%.1fms hitch@120Hz=%.2fms/s p50=%.2fms p95=%.2fms max=%.2fms >8.3ms=%d >16.7ms=%d",
                tag, wallDurationSec, n, nominalFrameMs,
                hitchMsPerSec, dtP50, dtP95, dtMax, over8_3, over16_7, over20, over33_3,
                totalCpuMs, cpuHitch8_3MsPerSec, cpuP50, cpuP95, cpuMax, cpuOver8_3, cpuOver16_7
            )
        }
    }

    private func makeScrapeToolPart(index: Int, turn: Int, running: Bool = false) -> UIMessagePart.Tool {
        let url = "https://news.example.com/articles/turn-\(turn)-item-\(index)?utm_source=search&id=\(index)"
        let outputJSON = "{\"ok\":true,\"url\":\"\(url)\",\"title\":\"核实报道 #\(turn)-\(index)：关于沃伦与猫王原文出处考证\",\"content\":\"这是一段抓取回来的网页正文摘要，用于真实模拟 53+ 产物架索引和工具输出格式化解析的开销。第 \(turn) 轮第 \(index) 条来源。\"}"
        return UIMessagePart.Tool(
            toolCallId: "scrape-\(turn)-\(index)",
            toolName: "scrape_web",
            input: "{\"url\":\"\(url)\"}",
            output: running ? [] : [UIMessagePart.Text(text: outputJSON, metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
    }

    private func makeSearchToolPart(index: Int, turn: Int, running: Bool = false) -> UIMessagePart.Tool {
        let outputJSON = "{\"ok\":true,\"query\":\"肯尼迪 猫王 原文 #\(turn)-\(index)\",\"results\":[{\"title\":\"核实结果 \(index)\",\"url\":\"https://search.example.com/\(turn)/\(index)\",\"snippet\":\"相关史料与报道摘录 \(index)\"}]}"
        return UIMessagePart.Tool(
            toolCallId: "search-\(turn)-\(index)",
            toolName: "web_search",
            input: "{\"query\":\"肯尼迪 猫王 原文 #\(turn)-\(index)\"}",
            output: running ? [] : [UIMessagePart.Text(text: outputJSON, metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
    }

    /// Builds a 2,000-message (1,000-turn) realistic conversation with ~60 scrape/write artifacts
    /// and segmented multi-paragraph assistant replies matching the user's real iPhone 18 Pro session.
    private func makeProductionLongHistory(turns: Int = 1000, artifactTurns: Int = 60) -> [UIMessage] {
        var result: [UIMessage] = []
        result.reserveCapacity(turns * 2)
        let artifactStride = max(1, turns / max(1, artifactTurns))
        for turn in 0..<turns {
            result.append(makeUserMessage("第 \(turn) 轮：那个肯尼迪问猫王、沃伦念错阿里以及黄仁勋那张图是不是真的？帮俺查查原文。"))
            var parts: [UIMessagePart] = []
            if turn % artifactStride == 0 && turn / artifactStride < artifactTurns {
                parts.append(makeSearchToolPart(index: 0, turn: turn))
                parts.append(makeScrapeToolPart(index: 1, turn: turn))
            }
            let replyText = """
            宝宝，第 \(turn) 轮这条俺标了个“可能不准”，得去核一下，别让恁当真事传。

            黄仁勋那张一脸疑惑的反应比什么回应都狠，俺再把第 \(turn) 轮的原文出处顺手给你对一遍。
            """
            parts.append(UIMessagePart.Text(text: replyText, metadata: nil))
            result.append(UIMessage(
                id: KotlinUuid.companion.random(),
                role: MessageRole.assistant,
                parts: parts,
                annotations: [],
                createdAt: chatNowLocalDateTime(),
                finishedAt: chatNowLocalDateTime(),
                modelId: nil,
                usage: nil,
                translation: nil
            ))
        }
        return result
    }

    private func findTimelineScrollView(in root: UIView) -> UIScrollView? {
        var candidates: [UIScrollView] = []
        func visit(_ view: UIView) {
            if let sv = view as? UIScrollView, sv.contentSize.height > sv.bounds.height + 80 {
                candidates.append(sv)
            }
            for child in view.subviews {
                visit(child)
            }
        }
        visit(root)
        return candidates.max(by: { $0.contentSize.height < $1.contentSize.height })
    }

    private func makeFullChatViewHarness(turns: Int = 1000, artifactTurns: Int = 60) async throws -> (
        window: UIWindow,
        conversations: IOSConversationStore,
        viewModel: ChatViewModel,
        scrollView: UIScrollView,
        cleanup: () -> Void
    ) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-full-perf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suiteName = "amber-full-perf-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))

        let previousDeliveryMode = UserDefaults.standard.object(forKey: IOSDisplayPreferenceKeys.replyDeliveryMode)
        UserDefaults.standard.set(IOSChatReplyDeliveryMode.segmentedBlocks.rawValue, forKey: IOSDisplayPreferenceKeys.replyDeliveryMode)
        IOSChatRenderPreferences.shared.syncFromDefaults()

        let conversations = IOSConversationStore(baseDirectory: dir, subagentConversationIDsProvider: { [] })
        await conversations.bootstrap()

        let settings = SettingsStore(userDefaults: defaults)
        settings.apiKey = "sk-perf-test"
        let sharedSettings = IOSSharedSettingsStore(userDefaults: defaults)
        let provider = IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Amber Cloud", apiKey: "sk-perf-test", baseUrl: "https://example.invalid/v1",
            modelName: "Claude Opus 4.7", modelId: "claude-opus-4-7"
        )
        let added = sharedSettings.addProvider(provider)
        let model = try XCTUnwrap(added.models.first { $0.type == ModelType.chat })
        sharedSettings.setCurrentChatModelId(model.id.toHexDashString())

        let viewModel = ChatViewModel(settingsStore: settings, sharedSettings: sharedSettings)
        viewModel.conversationStore = conversations

        let dao = IosDatabaseFactory.shared.createDatabase(
            atFilePath: dir.appendingPathComponent("runs.db").path
        ).agentRuntimeDao()
        let center = ConversationActivityCenter(conversationStore: conversations, dao: dao, startedAt: .distantPast)
        let tasks = IOSAdvancedTaskStore(userDefaults: defaults)
        let activityStore = IOSSubAgentActivityStore(tasks: tasks, defaults: defaults, launchedAt: Date(), loadRuns: { [] })
        let router = RouterPath()

        let convID = try XCTUnwrap(conversations.currentConversation?.id)
        await conversations.renameConversation(id: convID, title: "沃伦念错阿里")
        let history = makeProductionLongHistory(turns: turns, artifactTurns: artifactTurns)
        _ = await conversations.save(messages: history, to: convID)
        viewModel.reloadFromStore(reason: .conversationSwitch)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .dark
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)

        let root = NavigationStack {
            ChatView(settingsStore: settings, sharedSettings: sharedSettings, viewModel: viewModel, activityStore: activityStore)
        }
        .environment(center)
        .environment(conversations)
        .environment(router)
        .environment(\.locale, Locale(identifier: "zh_Hans"))

        let host = UIHostingController(rootView: root)
        window.rootViewController = host
        window.makeKeyAndVisible()
        window.layoutIfNeeded()

        XCTAssertTrue(pumpUntil(timeout: 6.0) { self.findTimelineScrollView(in: window) != nil })
        pump(seconds: 0.6)
        let scrollView = try XCTUnwrap(findTimelineScrollView(in: window))

        let cleanup = {
            if let previousDeliveryMode {
                UserDefaults.standard.set(previousDeliveryMode, forKey: IOSDisplayPreferenceKeys.replyDeliveryMode)
            } else {
                UserDefaults.standard.removeObject(forKey: IOSDisplayPreferenceKeys.replyDeliveryMode)
            }
            IOSChatRenderPreferences.shared.syncFromDefaults()
            ChatRenderProbe.enabled = false
            ChatRenderProbe.reset()
            ParagraphUIViewLiveProbe.onRecord = nil
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: dir)
        }
        return (window, conversations, viewModel, scrollView, cleanup)
    }

    /// 完整生产级 ChatView 复现：2000 条历史消息 + 60 产物角标 + 毛玻璃顶栏 + 头像岛 + 分段气泡 + 正在思考三点波浪 + 底部 tab
    /// 在 Agent 持续搜索、调工具、流式输出、状态切换的同时，用 CADisplayLink 逐帧持续上下滑动。
    func testFullChatViewLongHistorySearchAndContinuousScroll() async throws {
        let harness = try await makeFullChatViewHarness(turns: 1000, artifactTurns: 60)
        defer { harness.cleanup() }

        let viewModel = harness.viewModel
        let scrollView = harness.scrollView

        // 启动一个进行中的 Agent 任务（带思考 + 分段气泡 + 搜索工具）
        viewModel.generationActiveOverrideForTesting = { _ in true }
        viewModel.messages.append(makeUserMessage("那个肯尼迪问猫王是真的假的"))
        viewModel.bumpMessageRevision(reason: .userAppend)
        pump(seconds: 0.15)

        let replyID = KotlinUuid.companion.random()
        var replyText = "宝宝，这条俺标了这个“可能不准”，得去核一下，别让恁当真事传。\n\n俺再核一下“登陆太阳”那句原文。"
        var liveTools: [UIMessagePart] = [makeSearchToolPart(index: 0, turn: 1001, running: true)]
        func makeLiveAssistant(finished: Bool = false) -> UIMessage {
            let reasoning = UIMessagePart.Reasoning(
                reasoning: "先查一下肯尼迪和猫王的原始采访记录，再比对“登陆太阳”出处。",
                createdAt: KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: Int64(Date().timeIntervalSince1970 * 1000)),
                finishedAt: nil,
                metadata: nil
            )
            let textPart = UIMessagePart.Text(text: replyText, metadata: nil)
            return UIMessage(
                id: replyID,
                role: MessageRole.assistant,
                parts: [reasoning] + liveTools + [textPart],
                annotations: [],
                createdAt: chatNowLocalDateTime(),
                finishedAt: finished ? chatNowLocalDateTime() : nil,
                modelId: nil,
                usage: nil,
                translation: nil
            )
        }

        let liveIndex = viewModel.messages.count
        viewModel.messages.append(makeLiveAssistant())
        viewModel.bumpMessageRevision(reason: .toolCallStarted)
        pump(seconds: 0.35)

        // 先轻微上滑让用户进入“查看历史消息”态（复现用户截图里正在上滑看历史的场景）
        let minY = -scrollView.adjustedContentInset.top
        let maxY = max(minY + 400, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        scrollView.setContentOffset(CGPoint(x: 0, y: max(minY, maxY - 220)), animated: false)
        pump(seconds: 0.25)

        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        ParagraphUIViewLiveProbe.onRecord = { scope in
            ChatRenderProbe.record(scope)
        }

        let recorder = FrameHitchRecorder()
        var stepCounter = 0
        var lastStreamTick: TimeInterval = 0
        var lastToolTick: TimeInterval = 0
        var toolSeq = 1
        var streamChunkSeq = 0
        let durationSec: TimeInterval = 4.0

        recorder.start { elapsed, _ in
            stepCounter += 1
            // 平滑正弦往返上下滑动，覆盖当前已加载历史窗口
            let currentMinY = -scrollView.adjustedContentInset.top
            let currentMaxY = max(currentMinY + 400, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
            let span = min(currentMaxY - currentMinY, 2600)
            let wave = 0.5 - 0.5 * cos(elapsed * 2.4)
            let targetY = currentMaxY - 120 - CGFloat(wave) * max(200, span - 200)
            scrollView.setContentOffset(CGPoint(x: 0, y: max(currentMinY, min(currentMaxY, targetY))), animated: false)

            // 每 450ms 产生一次工具搜索/网页抓取结果（复现真机 1-2s toolResultAppended）
            if elapsed - lastToolTick >= 0.45 {
                lastToolTick = elapsed
                liveTools[liveTools.count - 1] = self.makeScrapeToolPart(index: toolSeq, turn: 1001, running: false)
                liveTools.append(self.makeSearchToolPart(index: toolSeq + 1, turn: 1001, running: true))
                toolSeq += 1
                viewModel.messages[liveIndex] = makeLiveAssistant()
                viewModel.bumpMessageRevision(reason: .toolResultAppended)
                viewModel.runActivityRevision &+= 1
            } else if elapsed - lastStreamTick >= 0.05 {
                // 每 50ms 产生一次流式增量（20 Hz）
                lastStreamTick = elapsed
                streamChunkSeq += 1
                replyText += (streamChunkSeq % 5 == 0 ? "\n\n" : "") + "核对第 \(streamChunkSeq) 条史料细节，确认时间线与出处无误。"
                viewModel.messages[liveIndex] = makeLiveAssistant()
                viewModel.bumpMessageRevision(reason: .streamDelta)
            }
        }

        pump(seconds: durationSec)
        recorder.stop()
        ChatRenderProbe.enabled = false
        ParagraphUIViewLiveProbe.onRecord = nil
        viewModel.generationActiveOverrideForTesting = nil

        print(recorder.formattedReport(tag: "PERF-FULL-CHATVIEW-2000"))
        print("[PERF-FULL-PROBES] \(allProbesSummary(counts: ChatRenderProbe.counts, totalUpdates: max(1, toolSeq + streamChunkSeq)))")
        XCTAssertGreaterThan(recorder.dtSamplesMs.count, 30)
    }

    /// 真实生产时间顺序（与真机截图完全一致：先输出分段气泡正文，随后在下方持续思考与调用搜索工具）+ 2000 条历史 + 60 产物角标 + 持续滑动。
    func testFullChatViewChronologicalPartsSearchAndContinuousScroll() async throws {
        let harness = try await makeFullChatViewHarness(turns: 1000, artifactTurns: 60)
        defer { harness.cleanup() }

        let viewModel = harness.viewModel
        let scrollView = harness.scrollView

        viewModel.generationActiveOverrideForTesting = { _ in true }
        viewModel.messages.append(makeUserMessage("那个肯尼迪问猫王是真的假的"))
        viewModel.bumpMessageRevision(reason: .userAppend)
        pump(seconds: 0.15)

        let replyID = KotlinUuid.companion.random()
        var replyText = "宝宝，这条俺标了这个“可能不准”，得去核一下，别让恁当真事传。\n\n俺再核一下“登陆太阳”那句原文。"
        var liveTools: [UIMessagePart] = [makeSearchToolPart(index: 0, turn: 1001, running: true)]
        func makeLiveAssistant(finished: Bool = false) -> UIMessage {
            let reasoning = UIMessagePart.Reasoning(
                reasoning: "先查一下肯尼迪和猫王的原始采访记录，再比对“登陆太阳”出处。",
                createdAt: KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: Int64(Date().timeIntervalSince1970 * 1000)),
                finishedAt: nil,
                metadata: nil
            )
            let textPart = UIMessagePart.Text(text: replyText, metadata: nil)
            // 生产真实顺序：既有正文分段气泡在前，后续追加的工具调用在后，不移动既有 textPart 的索引
            return UIMessage(
                id: replyID,
                role: MessageRole.assistant,
                parts: [reasoning, textPart] + liveTools,
                annotations: [],
                createdAt: chatNowLocalDateTime(),
                finishedAt: finished ? chatNowLocalDateTime() : nil,
                modelId: nil,
                usage: nil,
                translation: nil
            )
        }

        let liveIndex = viewModel.messages.count
        viewModel.messages.append(makeLiveAssistant())
        viewModel.bumpMessageRevision(reason: .toolCallStarted)
        pump(seconds: 0.35)

        let minY = -scrollView.adjustedContentInset.top
        let maxY = max(minY + 400, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        scrollView.setContentOffset(CGPoint(x: 0, y: max(minY, maxY - 220)), animated: false)
        pump(seconds: 0.25)

        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        ParagraphUIViewLiveProbe.onRecord = { scope in
            ChatRenderProbe.record(scope)
        }

        let recorder = FrameHitchRecorder()
        var lastStreamTick: TimeInterval = 0
        var lastToolTick: TimeInterval = 0
        var toolSeq = 1
        var streamChunkSeq = 0
        let durationSec: TimeInterval = 4.0

        recorder.start { elapsed, _ in
            let currentMinY = -scrollView.adjustedContentInset.top
            let currentMaxY = max(currentMinY + 400, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
            let span = min(currentMaxY - currentMinY, 2600)
            let wave = 0.5 - 0.5 * cos(elapsed * 2.4)
            let targetY = currentMaxY - 120 - CGFloat(wave) * max(200, span - 200)
            scrollView.setContentOffset(CGPoint(x: 0, y: max(currentMinY, min(currentMaxY, targetY))), animated: false)

            if elapsed - lastToolTick >= 0.45 {
                lastToolTick = elapsed
                liveTools[liveTools.count - 1] = self.makeScrapeToolPart(index: toolSeq, turn: 1001, running: false)
                liveTools.append(self.makeSearchToolPart(index: toolSeq + 1, turn: 1001, running: true))
                toolSeq += 1
                viewModel.messages[liveIndex] = makeLiveAssistant()
                viewModel.bumpMessageRevision(reason: .toolResultAppended)
                viewModel.runActivityRevision &+= 1
            } else if elapsed - lastStreamTick >= 0.05 {
                lastStreamTick = elapsed
                streamChunkSeq += 1
                replyText += (streamChunkSeq % 5 == 0 ? "\n\n" : "") + "核对第 \(streamChunkSeq) 条史料细节，确认时间线与出处无误。"
                viewModel.messages[liveIndex] = makeLiveAssistant()
                viewModel.bumpMessageRevision(reason: .streamDelta)
            }
        }

        pump(seconds: durationSec)
        recorder.stop()
        ChatRenderProbe.enabled = false
        ParagraphUIViewLiveProbe.onRecord = nil
        viewModel.generationActiveOverrideForTesting = nil

        print(recorder.formattedReport(tag: "PERF-FULL-CHRONOLOGICAL-2000"))
        print("[PERF-CHRONO-PROBES] \(allProbesSummary(counts: ChatRenderProbe.counts, totalUpdates: max(1, toolSeq + streamChunkSeq)))")
        XCTAssertGreaterThan(recorder.dtSamplesMs.count, 30)
    }

    /// 逐项隔离验证 5 大假设与长历史热点，给出每项精确毫秒数与失效计数。
    func testIsolateFiveHypothesesAndLongHistoryHotspots() async throws {
        let harness = try await makeFullChatViewHarness(turns: 1000, artifactTurns: 60)
        defer { harness.cleanup() }

        let viewModel = harness.viewModel
        let conversations = harness.conversations
        let scrollView = harness.scrollView
        let convID = try XCTUnwrap(conversations.currentConversation?.id)

        // 先挂载正在思考的 live assistant（三点波浪 + 扫光 + 头像岛 + 毛玻璃 + 60 产物角标）
        viewModel.generationActiveOverrideForTesting = { _ in true }
        viewModel.messages.append(makeUserMessage("隔离测试问题"))
        viewModel.bumpMessageRevision(reason: .userAppend)
        let replyID = KotlinUuid.companion.random()
        let liveIndex = viewModel.messages.count
        var liveTool = makeSearchToolPart(index: 0, turn: 1002, running: true)
        var liveText = "第一段测试回复。\n\n第二段分段回复。"
        func makeLive() -> UIMessage {
            UIMessage(
                id: replyID,
                role: MessageRole.assistant,
                parts: [
                    UIMessagePart.Reasoning(
                        reasoning: "正在推理...",
                        createdAt: KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: Int64(Date().timeIntervalSince1970 * 1000)),
                        finishedAt: nil,
                        metadata: nil
                    ),
                    liveTool,
                    UIMessagePart.Text(text: liveText, metadata: nil)
                ],
                annotations: [],
                createdAt: chatNowLocalDateTime(),
                finishedAt: nil,
                modelId: nil,
                usage: nil,
                translation: nil
            )
        }
        viewModel.messages.append(makeLive())
        viewModel.bumpMessageRevision(reason: .toolCallStarted)
        pump(seconds: 0.4)

        // [ISO-1] 静止 1.5s：检查思考三点动画、扫光、头像岛 TimelineView、DisplayLink 是否触发任何 SwiftUI 视图树失效
        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        let idleRec = FrameHitchRecorder()
        idleRec.start()
        pump(seconds: 1.5)
        idleRec.stop()
        print(idleRec.formattedReport(tag: "ISO-1-IDLE-ANIM"))
        print("[ISO-1-PROBES] \(allProbesSummary(counts: ChatRenderProbe.counts, totalUpdates: 1))")

        // [ISO-2] 纯上下滑动 2.0s（无流式、无工具结果）：验证毛玻璃顶栏 + 头像岛 + 角标 + 思考动画 + 底部 tab 在纯滚动下的成本
        ChatRenderProbe.reset()
        let scrollRec = FrameHitchRecorder()
        scrollRec.start { elapsed, _ in
            let currentMinY = -scrollView.adjustedContentInset.top
            let currentMaxY = max(currentMinY + 400, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
            let span = min(currentMaxY - currentMinY, 2400)
            let wave = 0.5 - 0.5 * cos(elapsed * 3.0)
            let targetY = currentMaxY - 100 - CGFloat(wave) * max(200, span - 200)
            scrollView.setContentOffset(CGPoint(x: 0, y: max(currentMinY, min(currentMaxY, targetY))), animated: false)
        }
        pump(seconds: 2.0)
        scrollRec.stop()
        print(scrollRec.formattedReport(tag: "ISO-2-PURE-SCROLL-BLUR"))
        print("[ISO-2-PROBES] \(allProbesSummary(counts: ChatRenderProbe.counts, totalUpdates: 1))")

        // [ISO-3] 状态变化广播（runActivityRevision += 1）：检查单行状态 / 后台任务数变化是否广播到所有行
        ChatRenderProbe.reset()
        let tStatus0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for _ in 0..<5 {
            viewModel.runActivityRevision &+= 1
            pump(seconds: 0.05)
        }
        let statusCpuMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - tStatus0) / 1_000_000.0
        print(String(format: "[ISO-3-STATUS-BROADCAST] 5 updates cpu=%.2fms (%.2fms/u) | %@", statusCpuMs, statusCpuMs / 5.0, allProbesSummary(counts: ChatRenderProbe.counts, totalUpdates: 5)))

        // [ISO-4] 流式 delta（在用户远离底部/deferred 状态下）20 次：测单次 CPU 成本
        let minY = -scrollView.adjustedContentInset.top
        let maxY = max(minY + 400, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        scrollView.setContentOffset(CGPoint(x: 0, y: max(minY, maxY - 1200)), animated: false)
        pump(seconds: 0.1)
        ChatRenderProbe.reset()
        let tDelta0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for i in 1...20 {
            liveText += "流式片段\(i)。"
            viewModel.messages[liveIndex] = makeLive()
            viewModel.bumpMessageRevision(reason: .streamDelta)
            pump(seconds: 0.02)
        }
        let deltaCpuMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - tDelta0) / 1_000_000.0
        print(String(format: "[ISO-4-STREAM-DELTA-2000] 20 deltas cpu=%.2fms (%.2fms/delta) | %@", deltaCpuMs, deltaCpuMs / 20.0, allProbesSummary(counts: ChatRenderProbe.counts, totalUpdates: 20)))

        // [ISO-5] 工具结果拆解：逐个函数精确计时（2000 条历史 + 60 产物）
        let contentCache = ConversationArtifactContentCache()
        _ = ConversationArtifactIndex.make(from: viewModel.messages, contentCache: contentCache) // warm cache
        let tArt0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let artIndex = ConversationArtifactIndex.make(from: viewModel.messages, contentCache: contentCache)
        let artMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - tArt0) / 1_000_000.0

        let taskCache = ChatTaskCountCache()
        _ = taskCache.counts(messages: viewModel.messages, isGenerationActive: true) // warm
        let tTask0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        _ = taskCache.counts(messages: viewModel.messages, isGenerationActive: true)
        let taskMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - tTask0) / 1_000_000.0

        let tCtx0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        viewModel.tokenRevision &+= 1
        _ = viewModel.contextSnapshot
        let ctxMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - tCtx0) / 1_000_000.0

        let tSummary0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        var summarySnap = ChatListSummarySnapshot()
        summarySnap.messageIDs = Set(viewModel.messages.map(ChatMessageProjector.messageId(for:)))
        summarySnap.userMessageCount = viewModel.messages.filter {
            $0.role == MessageRole.user && ChatMessageProjector.isConversationMessage($0)
        }.count
        summarySnap.updateTimelineAnchors(from: viewModel.messages)
        let summaryMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - tSummary0) / 1_000_000.0

        let tSave0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let conv = try XCTUnwrap(conversations.currentConversation)
        _ = conv.updateCurrentMessages(messages: viewModel.messages)
        let updateMsgsMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - tSave0) / 1_000_000.0

        print(String(
            format: "[ISO-5-BREAKDOWN-2000] artifactMake=%.2fms(count=%d) taskCountCache=%.2fms contextSnapshot=%.2fms summarySets=%.2fms kmpUpdateCurrentMessages=%.2fms",
            artMs, artIndex.count, taskMs, ctxMs, summaryMs, updateMsgsMs
        ))

        // [ISO-6] 工具结果插入全链路（测 layout-measure / row-compare / row-diff-assistantTurn 与总 CPU）
        ChatRenderProbe.reset()
        let tTool0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for i in 1...5 {
            liveTool = makeScrapeToolPart(index: 500 + i, turn: 1002, running: false)
            viewModel.messages[liveIndex] = makeLive()
            viewModel.bumpMessageRevision(reason: .toolResultAppended)
            pump(seconds: 0.08)
        }
        let toolTotalCpuMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - tTool0) / 1_000_000.0
        print(String(format: "[ISO-6-TOOL-RESULT-E2E] 5 toolResults cpu=%.2fms (%.2fms/u) | %@", toolTotalCpuMs, toolTotalCpuMs / 5.0, allProbesSummary(counts: ChatRenderProbe.counts, totalUpdates: 5)))

        ChatRenderProbe.enabled = false
        viewModel.generationActiveOverrideForTesting = nil
        _ = convID
    }

    /// Task A 基线/验收用例：2,100 条长会话下，对比已加载 60 条 vs 已加载 180 条窗口，
    /// 验证工具结果、历史工具回填、收尾和结构回退帧的布局调用与块重算不随已加载窗口增长。
    func testTwoThousandMessageToolResultAndCompletionLayoutDoesNotScaleWithLoadedWindow() async throws {
        let harness = try await makeFullChatViewHarness(turns: 1050, artifactTurns: 60)
        defer { harness.cleanup() }

        let viewModel = harness.viewModel
        let scrollView = harness.scrollView

        // Append active user + live assistant turn
        viewModel.generationActiveOverrideForTesting = { _ in true }
        viewModel.messages.append(makeUserMessage("请核对历史资料并给出完整结论。"))
        viewModel.bumpMessageRevision(reason: .userAppend)
        pump(seconds: 0.12)

        let replyID = KotlinUuid.companion.random()
        let replyIndex = viewModel.messages.count
        var liveTools: [UIMessagePart] = [makeSearchToolPart(index: 0, turn: 1051, running: true)]
        var replyText = "第一段初步结论，正在继续检索。"
        func makeLive(finished: Bool = false) -> UIMessage {
            UIMessage(
                id: replyID,
                role: MessageRole.assistant,
                parts: [UIMessagePart.Text(text: replyText, metadata: nil)] + liveTools,
                annotations: [],
                createdAt: chatNowLocalDateTime(),
                finishedAt: finished ? chatNowLocalDateTime() : nil,
                modelId: nil,
                usage: nil,
                translation: nil
            )
        }
        viewModel.messages.append(makeLive())
        viewModel.bumpMessageRevision(reason: .toolCallStarted)
        pump(seconds: 0.35)

        func measureEvent(_ label: String, action: () -> Void) -> (
            layoutReq: Int, layoutPlace: Int, layoutMeasure: Int, layoutInv: Int,
            chunkBodies: Int, chunkCompares: Int, rowBodies: Int, cpuMs: Double
        ) {
            ChatRenderProbe.reset()
            ChatRenderProbe.enabled = true
            let t0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            action()
            pump(seconds: 0.12)
            let cpuMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - t0) / 1_000_000.0
            ChatRenderProbe.enabled = false
            let c = ChatRenderProbe.counts
            let sum: (String) -> Int = { key in c[key]?.values.reduce(0, +) ?? 0 }
            let res = (
                layoutReq: sum("layout-request"),
                layoutPlace: sum("layout-place"),
                layoutMeasure: sum("layout-measure"),
                layoutInv: sum("layout-invalidate"),
                chunkBodies: sum("chunk"),
                chunkCompares: sum("chunk-compare"),
                rowBodies: sum("row"),
                cpuMs: cpuMs
            )
            print(String(
                format: "[PERF-A-%@] req=%d place=%d measure=%d inv=%d chunk=%d chunkCmp=%d row=%d cpu=%.2fms",
                label, res.layoutReq, res.layoutPlace, res.layoutMeasure, res.layoutInv,
                res.chunkBodies, res.chunkCompares, res.rowBodies, res.cpuMs
            ))
            return res
        }

        // Measure on initial 60-message window
        let smallTool = measureEvent("W60-TAIL-TOOL") {
            liveTools[0] = self.makeScrapeToolPart(index: 1, turn: 1051, running: false)
            liveTools.append(self.makeSearchToolPart(index: 2, turn: 1051, running: true))
            viewModel.messages[replyIndex] = makeLive()
            viewModel.bumpMessageRevision(reason: .toolResultAppended)
        }
        let smallNewPara = measureEvent("W60-NEW-PARA") {
            replyText += "\n\n第二段新增段落，检验分段入场与结构回退。"
            viewModel.messages[replyIndex] = makeLive()
            viewModel.bumpMessageRevision(reason: .streamDelta)
        }
        let backfillIdx = max(0, replyIndex - 20)
        let origBackfill = viewModel.messages[backfillIdx]
        let smallBackfill = measureEvent("W60-BACKFILL") {
            var parts = origBackfill.parts
            parts.append(self.makeScrapeToolPart(index: 99, turn: 1040, running: false))
            viewModel.messages[backfillIdx] = UIMessage(
                id: origBackfill.id, role: origBackfill.role, parts: parts,
                annotations: origBackfill.annotations, createdAt: origBackfill.createdAt,
                finishedAt: origBackfill.finishedAt, modelId: origBackfill.modelId,
                usage: origBackfill.usage, translation: origBackfill.translation
            )
            viewModel.bumpMessageRevision(reason: .toolResultAppended)
        }
        let smallFallback = measureEvent("W60-STRUCT-FALLBACK") {
            let extraID = KotlinUuid.companion.random()
            viewModel.messages.append(makeAssistantMessage(id: extraID, text: "结构回退新增独立气泡。", finished: false))
            viewModel.bumpMessageRevision(reason: .streamDelta)
        }
        let smallClose = measureEvent("W60-COMPLETE") {
            liveTools[liveTools.count - 1] = self.makeSearchToolPart(index: 2, turn: 1051, running: false)
            viewModel.messages[replyIndex] = makeLive(finished: true)
            let lastIdx = viewModel.messages.count - 1
            let lastMsg = viewModel.messages[lastIdx]
            viewModel.messages[lastIdx] = UIMessage(
                id: lastMsg.id, role: lastMsg.role, parts: lastMsg.parts,
                annotations: lastMsg.annotations, createdAt: lastMsg.createdAt,
                finishedAt: chatNowLocalDateTime(), modelId: lastMsg.modelId,
                usage: lastMsg.usage, translation: lastMsg.translation
            )
            viewModel.generationActiveOverrideForTesting = { _ in false }
            viewModel.bumpMessageRevision(reason: .generationCompleted)
        }

        // Expand loaded history window by paging twice (60 -> 120 -> 180 messages loaded)
        for _ in 0..<2 {
            scrollView.setContentOffset(CGPoint(x: 0, y: -scrollView.adjustedContentInset.top), animated: false)
            pump(seconds: 0.35)
        }
        // Start a second active turn on the 180-message loaded window
        viewModel.generationActiveOverrideForTesting = { _ in true }
        viewModel.messages.append(makeUserMessage("第二轮：窗口已扩展到 180 条，再测工具结果与收尾。"))
        viewModel.bumpMessageRevision(reason: .userAppend)
        pump(seconds: 0.12)

        let reply2ID = KotlinUuid.companion.random()
        let reply2Index = viewModel.messages.count
        var liveTools2: [UIMessagePart] = [makeSearchToolPart(index: 10, turn: 1052, running: true)]
        var replyText2 = "扩展窗口下的首段正文。"
        func makeLive2(finished: Bool = false) -> UIMessage {
            UIMessage(
                id: reply2ID,
                role: MessageRole.assistant,
                parts: [UIMessagePart.Text(text: replyText2, metadata: nil)] + liveTools2,
                annotations: [],
                createdAt: chatNowLocalDateTime(),
                finishedAt: finished ? chatNowLocalDateTime() : nil,
                modelId: nil,
                usage: nil,
                translation: nil
            )
        }
        viewModel.messages.append(makeLive2())
        viewModel.bumpMessageRevision(reason: .toolCallStarted)
        pump(seconds: 0.35)

        let largeTool = measureEvent("W180-TAIL-TOOL") {
            liveTools2[0] = self.makeScrapeToolPart(index: 11, turn: 1052, running: false)
            liveTools2.append(self.makeSearchToolPart(index: 12, turn: 1052, running: true))
            viewModel.messages[reply2Index] = makeLive2()
            viewModel.bumpMessageRevision(reason: .toolResultAppended)
        }
        let largeNewPara = measureEvent("W180-NEW-PARA") {
            replyText2 += "\n\n扩展窗口下的第二段新增正文。"
            viewModel.messages[reply2Index] = makeLive2()
            viewModel.bumpMessageRevision(reason: .streamDelta)
        }
        let largeBackfill = measureEvent("W180-BACKFILL") {
            var parts = origBackfill.parts
            parts.append(self.makeScrapeToolPart(index: 199, turn: 1040, running: false))
            viewModel.messages[backfillIdx] = UIMessage(
                id: origBackfill.id, role: origBackfill.role, parts: parts,
                annotations: origBackfill.annotations, createdAt: origBackfill.createdAt,
                finishedAt: origBackfill.finishedAt, modelId: origBackfill.modelId,
                usage: origBackfill.usage, translation: origBackfill.translation
            )
            viewModel.bumpMessageRevision(reason: .toolResultAppended)
        }
        let largeFallback = measureEvent("W180-STRUCT-FALLBACK") {
            let extra2ID = KotlinUuid.companion.random()
            viewModel.messages.append(makeAssistantMessage(id: extra2ID, text: "扩展窗口下的结构回退新增独立气泡。", finished: false))
            viewModel.bumpMessageRevision(reason: .streamDelta)
        }
        let largeClose = measureEvent("W180-COMPLETE") {
            liveTools2[liveTools2.count - 1] = self.makeSearchToolPart(index: 12, turn: 1052, running: false)
            viewModel.messages[reply2Index] = makeLive2(finished: true)
            let lastIdx = viewModel.messages.count - 1
            let lastMsg = viewModel.messages[lastIdx]
            viewModel.messages[lastIdx] = UIMessage(
                id: lastMsg.id, role: lastMsg.role, parts: lastMsg.parts,
                annotations: lastMsg.annotations, createdAt: lastMsg.createdAt,
                finishedAt: chatNowLocalDateTime(), modelId: lastMsg.modelId,
                usage: lastMsg.usage, translation: lastMsg.translation
            )
            viewModel.generationActiveOverrideForTesting = { _ in false }
            viewModel.bumpMessageRevision(reason: .generationCompleted)
        }
        let loadedStart = viewModel.timelineUpdates.projectionCache.cachedLoadedStartIndex ?? -1
        let loadedCount = viewModel.messages.count - max(0, loadedStart)
        print("[PERF-A-WINDOW] loadedStart=\(loadedStart) total=\(viewModel.messages.count) loadedCount=\(loadedCount)")

        // Assertions for Task A: loaded window expanded to >= 150 messages, yet tail tool result,
        // new paragraph, structural fallback, historical backfill, and completion layout calls stay
        // bounded by changed chunks instead of scaling with loadedCount.
        XCTAssertGreaterThanOrEqual(loadedCount, 150, "Test must exercise expanded loaded history window")
        XCTAssertLessThanOrEqual(largeTool.layoutReq, max(smallTool.layoutReq + 2, 6),
                                 "Tail tool result layout-request must not scale with loaded window size")
        XCTAssertLessThanOrEqual(largeTool.layoutPlace, max(smallTool.layoutPlace + 2, 6),
                                 "Tail tool result layout-place must not scale with loaded window size")
        XCTAssertLessThanOrEqual(largeTool.chunkCompares, max(smallTool.chunkCompares + 2, 4),
                                 "Stable history chunks must not be re-compared on tail tool result")
        XCTAssertLessThanOrEqual(largeTool.chunkBodies, 2,
                                 "Only affected tail chunk(s) should rebuild on tail tool result")

        XCTAssertLessThanOrEqual(largeNewPara.layoutReq, max(smallNewPara.layoutReq + 2, 6),
                                 "New paragraph layout-request must not scale with loaded window size")
        XCTAssertLessThanOrEqual(largeNewPara.layoutPlace, max(smallNewPara.layoutPlace + 2, 6),
                                 "New paragraph layout-place must not scale with loaded window size")

        XCTAssertLessThanOrEqual(largeFallback.layoutReq, max(smallFallback.layoutReq + 4, 10),
                                 "Structural fallback layout-request must not scale with loaded window size")
        XCTAssertLessThanOrEqual(largeFallback.layoutPlace, max(smallFallback.layoutPlace + 4, 10),
                                 "Structural fallback layout-place must not scale with loaded window size")
        XCTAssertLessThanOrEqual(largeFallback.chunkCompares, max(smallFallback.chunkCompares + 2, 6),
                                 "Stable history chunks must not be re-compared on structural fallback")
        XCTAssertLessThanOrEqual(largeFallback.chunkBodies, 2,
                                 "Only affected tail chunk(s) should rebuild on structural fallback")

        XCTAssertLessThanOrEqual(largeBackfill.layoutReq, max(smallBackfill.layoutReq + 2, 6),
                                 "Historical tool backfill layout-request must target only the affected chunk")
        XCTAssertLessThanOrEqual(largeBackfill.layoutPlace, max(smallBackfill.layoutPlace + 2, 6),
                                 "Historical tool backfill layout-place must target only the affected chunk")
        XCTAssertLessThanOrEqual(largeBackfill.chunkBodies, 2,
                                 "Historical tool backfill must only rebuild the affected chunk")

        XCTAssertLessThanOrEqual(largeClose.layoutReq, max(smallClose.layoutReq + 2, 8),
                                 "Generation completion layout-request must not scale with loaded window size")
        XCTAssertLessThanOrEqual(largeClose.layoutPlace, max(smallClose.layoutPlace + 2, 8),
                                 "Generation completion layout-place must not scale with loaded window size")
        XCTAssertLessThanOrEqual(largeClose.chunkCompares, max(smallClose.chunkCompares + 2, 8),
                                 "Stable history chunks must not be re-compared on completion")
        XCTAssertLessThanOrEqual(largeClose.chunkBodies, 2,
                                 "Only affected tail chunk(s) should rebuild on completion")

        viewModel.generationActiveOverrideForTesting = nil
    }

    /// Task B 验收用例：2,468 条消息切换会话时，首帧同步 display-facts 准备量仅覆盖首屏+尾部，
    /// 轻量 ID 索引保留历史定位与引用跳转能力，且翻页加载更早消息时按页补齐显示数据。
    func testConversationSwitchedPreparesOnlyInitialWindowAndPreservesAnchorIndex() async throws {
        let harness = try await makeFullChatViewHarness(turns: 10, artifactTurns: 2)
        defer { harness.cleanup() }

        let conversations = harness.conversations
        let viewModel = harness.viewModel

        let targetID = KotlinUuid.companion.random()
        let ensuredConv = await conversations.ensureConversation(id: targetID, title: "2468-条大对话")
        let targetConv = try XCTUnwrap(ensuredConv)
        let longHistory = makeProductionLongHistory(turns: 1234, artifactTurns: 60) // 2,468 messages
        _ = await conversations.save(messages: longHistory, to: targetConv.id)
        let earlyTargetIndex = 200
        let earlyTargetID = ChatMessageProjector.messageId(for: longHistory[earlyTargetIndex])

        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        let wall0 = CACurrentMediaTime()
        let cpu0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        await conversations.selectConversation(id: targetConv.id)
        let selectCpuMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu0) / 1_000_000.0
        let selectWallMs = (CACurrentMediaTime() - wall0) * 1000.0
        XCTAssertTrue(pumpUntil(timeout: 5.0) { viewModel.messages.count == 2468 })
        pump(seconds: 0.25)
        let firstFrameCpuMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu0) / 1_000_000.0
        let firstFrameWallMs = (CACurrentMediaTime() - wall0) * 1000.0
        let switchCounts = ChatRenderProbe.counts
        ChatRenderProbe.enabled = false

        let displayVisits = switchCounts["display-facts:visit"]?.values.reduce(0, +) ?? 0
        let targetIDs = Set(longHistory.map(ChatMessageProjector.messageId(for:)))
        let targetRowsMounted = (switchCounts["row"] ?? [:]).filter { targetIDs.contains($0.key) }.count
        let loadEarlierCount = switchCounts["scroll:load-earlier"]?.values.reduce(0, +) ?? 0
        print("[PERF-B-SWITCH-PROBES] \(allProbesSummary(counts: switchCounts, totalUpdates: 1))")
        print(String(
            format: "[PERF-B-SWITCH-2468] messages=%d displayVisits=%d targetRowsMounted=%d loadEarlier=%d selectCpu=%.2fms selectWall=%.2fms firstFrameCpu=%.2fms firstFrameWall=%.2fms",
            viewModel.messages.count, displayVisits, targetRowsMounted, loadEarlierCount,
            selectCpuMs, selectWallMs, firstFrameCpuMs, firstFrameWallMs
        ))

        XCTAssertEqual(viewModel.messages.count, 2468)
        // Cold start / conversation switch must only prepare and mount initial page + active tail, never all 2,468 rows.
        XCTAssertLessThanOrEqual(
            displayVisits,
            NativeChatTimelineView.historyPageSize + 4,
            "conversationSwitched must prepare only the first-screen + tail window"
        )
        XCTAssertLessThanOrEqual(
            targetRowsMounted,
            NativeChatTimelineView.historyPageSize,
            "conversationSwitched must mount only the initial history window, not all 2,468 rows"
        )

        // Also benchmark pure prepareDisplayTextsForWindowReset on 2,468 messages directly.
        let benchCache = NativeTimelineProjectionCache()
        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        let prepCpu0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        benchCache.prepareDisplayTextsForWindowReset(messages: viewModel.messages)
        let prepCpuMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - prepCpu0) / 1_000_000.0
        let prepVisits = ChatRenderProbe.counts["display-facts:visit"]?.values.reduce(0, +) ?? 0
        ChatRenderProbe.enabled = false
        print(String(format: "[PERF-B-PREP-ONLY-2468] prepVisits=%d prepCpu=%.2fms", prepVisits, prepCpuMs))
        XCTAssertEqual(prepVisits, NativeChatTimelineView.historyPageSize)

        // Lightweight ID index must still locate unloaded historical messages (index 200) without full display prep.
        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        let resolvedIndex = viewModel.timelineUpdates.projectionCache.messageIndex(
            for: earlyTargetID,
            in: viewModel.messages
        )
        let indexLookupVisits = ChatRenderProbe.counts["display-facts:visit"]?.values.reduce(0, +) ?? 0
        ChatRenderProbe.enabled = false
        XCTAssertEqual(resolvedIndex, earlyTargetIndex, "Lightweight ID index must locate historical message by ID")
        XCTAssertEqual(indexLookupVisits, 0, "Lightweight ID lookup must not trigger display-facts preparation")

        // Paging path prepares only the newly revealed history page.
        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        let pageEnd = max(0, viewModel.messages.count - NativeChatTimelineView.historyPageSize)
        let pageStart = max(0, pageEnd - NativeChatTimelineView.historyPageSize)
        viewModel.timelineUpdates.projectionCache.prepareDisplayTexts(
            messages: viewModel.messages,
            from: pageStart,
            through: pageEnd
        )
        let pageVisits = ChatRenderProbe.counts["display-facts:visit"]?.values.reduce(0, +) ?? 0
        ChatRenderProbe.enabled = false
        print("[PERF-B-PAGE] range=\(pageStart)..<\(pageEnd) pageVisits=\(pageVisits)")
        XCTAssertEqual(pageVisits, pageEnd - pageStart, "History paging must prepare only the newly revealed slice")
    }
}

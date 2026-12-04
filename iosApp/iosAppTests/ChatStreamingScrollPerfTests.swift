import XCTest
import SwiftUI
import UIKit
import QuartzCore
import Shared
@testable import SwiftStreamingMarkdown
@testable import iosApp

@MainActor
final class ChatStreamingScrollPerfTests: ChatNativeTimelineReplayTestCase {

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
}

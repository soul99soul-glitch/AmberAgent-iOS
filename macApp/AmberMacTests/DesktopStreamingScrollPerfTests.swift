import AppKit
import SwiftUI
import XCTest
@testable import AmberMac

@MainActor
final class DesktopStreamingScrollPerfTests: XCTestCase {
    private struct TranscriptHost: View {
        let workspace: DesktopWorkspace

        var body: some View {
            if let conversation = workspace.selectedConversation {
                DesktopTranscript(conversation: conversation, workspace: workspace, focusRequest: nil, showsTopFade: true)
            }
        }
    }

    private func pump(_ interval: TimeInterval) {
        let end = Date().addingTimeInterval(interval)
        while Date() < end {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.008))
        }
    }

    private func findScroll(_ view: NSView) -> NSScrollView? {
        if let scrollView = view as? NSScrollView { return scrollView }
        for child in view.subviews {
            if let found = findScroll(child) { return found }
        }
        return nil
    }

    private func makeTool(_ index: Int, running: Bool, rev: Int) -> DesktopToolCall {
        let payload = String(repeating: "stdout line \(index) rev \(rev) ", count: 24)
        return DesktopToolCall(
            id: "mac-perf-tool-\(index)",
            name: index.isMultiple(of: 2) ? "web_search" : "terminal_execute",
            input: "{\"query\":\"mac perf \(index)\"}",
            output: running ? "" : "{\"ok\":true,\"status\":\"completed\",\"stdout\":\"\(payload)\"}",
            status: running ? .running : .complete
        )
    }

    private func richHistory(turns: Int) -> [DesktopMessage] {
        let md = """
        ## 历史章节分析

        这是一段包含 **加粗强调**、`inline_code` 与说明文字的历史正文，模拟真实长对话在上下滑动时的布局与重绘开销。

        ```swift
        func renderFrame(delta: String, step: Int) -> Double {
            let budget = 8.33
            return Double(delta.count) + Double(step) * budget
        }
        ```

        | 模块 | 帧预算 | 现状 |
        | --- | --- | --- |
        | Transcript | `8.33ms` | **需排查** |
        | Markdown | `16.67ms` | 持续监测 |

        - 检查项一：流式增量与工具调用并行
        - 检查项二：持续上下滑动浏览历史
        """
        var messages: [DesktopMessage] = []
        messages.reserveCapacity(turns * 2)
        for turn in 0..<turns {
            messages.append(DesktopMessage(
                role: .user,
                text: "历史问题 #\(turn)：请分析 macOS 流式回复与滑动掉帧瓶颈。"
            ))
            let tools = turn.isMultiple(of: 3) ? [makeTool(100 + turn, running: false, rev: 0), makeTool(200 + turn, running: false, rev: 0)] : []
            messages.append(DesktopMessage(
                role: .assistant,
                text: "第 \(turn) 轮分析\n\n\(md)",
                tools: tools
            ))
        }
        return messages
    }

    private func streamingChunk(_ step: Int) -> String {
        switch step % 6 {
        case 0:
            return "\n\n### 第 \(step) 步结论\n\n这段流式正文包含 **重点标记** 与 `metric_\(step)`，"
        case 1:
            return "继续逐句补充技术细节，确保每一拍都会触发真实换行、增量解析与流式边缘动画。"
        case 2:
            return "\n\n- 检查项 A：120Hz 帧预算 8.33ms\n- 检查项 B：流式增量与并发工具共存\n"
        case 3:
            return "\n```swift\nlet step\(step) = measure(step: \(step), budget: 8.33)\nfor i in 0..<4 { total += step\(step) }\n```\n"
        case 4:
            return "\n| 指标 | 数值 | 状态 |\n| --- | --- | --- |\n| Step \(step) | `\(step)ms` | **监控中** |\n"
        default:
            return "\n进一步补充上下文说明与边界条件，保证长篇 Markdown 持续增长。"
        }
    }

    func testStreamingWithToolsAndContinuousScroll() throws {
        let workspace = DesktopWorkspace.uiFixture()
        var messages = richHistory(turns: 25)
        messages.append(DesktopMessage(role: .user, text: "请并发执行工具并持续输出长篇性能分析报告。"))
        let toolIndex = messages.count
        var tools = (0..<5).map { makeTool($0, running: false, rev: 0) } + [makeTool(5, running: true, rev: 0)]
        messages.append(DesktopMessage(
            role: .assistant,
            text: "",
            state: .streaming,
            tools: tools
        ))
        let replyIndex = messages.count
        messages.append(DesktopMessage(
            role: .assistant,
            text: "连续正文开始。正在结合工具输出撰写长篇技术报告。\n\n",
            state: .streaming
        ))

        let conversation = DesktopConversation(messages: messages)
        workspace.insertLoadedConversation(conversation, atFront: true)
        workspace.selectedID = conversation.id

        let host = NSHostingView(rootView: TranscriptHost(workspace: workspace))
        let window = NSWindow(
            contentRect: NSRect(x: 60, y: 60, width: 820, height: 740),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }

        // Warmup initial layout
        pump(0.45)

        let scroll = try XCTUnwrap(findScroll(host))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(document.bounds.height, scroll.contentView.bounds.height)

        let totalSteps = 60
        var nextToolIdx = 6
        var streamCpuNs: UInt64 = 0
        var scrollCpuNs: UInt64 = 0
        var stepWallTimesMs: [Double] = []
        stepWallTimesMs.reserveCapacity(totalSteps)

        let fractions: [CGFloat] = [0.96, 0.88, 0.76, 0.62, 0.48, 0.32, 0.20, 0.35, 0.55, 0.72, 0.85, 0.98]

        let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let wallStart = CFAbsoluteTimeGetCurrent()

        for step in 1...totalSteps {
            let s0 = CFAbsoluteTimeGetCurrent()
            let c0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)

            if step.isMultiple(of: 6) {
                tools.removeLast()
                tools.append(makeTool(nextToolIdx - 1, running: false, rev: step))
                tools.append(makeTool(nextToolIdx, running: true, rev: step))
                nextToolIdx += 1
                workspace.conversations[0].messages[toolIndex].tools = tools
            } else {
                workspace.conversations[0].messages[replyIndex].text += streamingChunk(step)
            }
            pump(0.016)
            let c1 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            streamCpuNs += (c1 - c0)

            let maxOffset = max(0, document.bounds.height - scroll.contentView.bounds.height)
            for sub in 0..<2 {
                let f = fractions[(step * 2 + sub) % fractions.count]
                scroll.contentView.scroll(to: NSPoint(x: 0, y: maxOffset * f))
                scroll.reflectScrolledClipView(scroll.contentView)
                pump(0.016)
            }
            let c2 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            scrollCpuNs += (c2 - c1)

            stepWallTimesMs.append((CFAbsoluteTimeGetCurrent() - s0) * 1000.0)
        }

        let cpuMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1e6
        let wallMs = (CFAbsoluteTimeGetCurrent() - wallStart) * 1000.0
        let sorted = stepWallTimesMs.sorted()
        let p50 = sorted[sorted.count / 2]
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        let maxStep = sorted.last ?? 0
        let over50 = sorted.filter { $0 > 50.0 }.count
        let over66 = sorted.filter { $0 > 66.7 }.count
        let chars = workspace.conversations[0].messages[replyIndex].text.count

        print(String(
            format: "[MAC-PERF-STREAM-SCROLL] steps=%d tools=%d chars=%d cpuMs=%.2f (stream=%.2f scroll=%.2f) perStepCpuMs=%.2f wallMs=%.1f stepP50=%.2fms stepP95=%.2fms stepMax=%.2fms over50ms=%d over66ms=%d",
            totalSteps, nextToolIdx, chars, cpuMs, Double(streamCpuNs) / 1e6, Double(scrollCpuNs) / 1e6,
            cpuMs / Double(totalSteps), wallMs, p50, p95, maxStep, over50, over66
        ))
        XCTAssertGreaterThan(chars, 1000)
    }
}

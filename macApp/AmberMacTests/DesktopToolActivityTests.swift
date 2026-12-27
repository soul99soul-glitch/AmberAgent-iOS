import XCTest
@testable import AmberMac

final class DesktopToolActivityTests: XCTestCase {
    func testParsedMediaRefreshesForEqualLengthReplacement() {
        var tool = DesktopToolCall(id: UUID().uuidString, name: "search_web",
            output: #"{"images":["https://example.com/a.png"]}"#)
        let first = DesktopToolPresentationCache.shared.entry(for: tool)
        XCTAssertTrue(first === DesktopToolPresentationCache.shared.entry(for: tool))
        tool.output = #"{"images":["https://example.com/b.png"]}"#
        XCTAssertEqual(first.outputBytes, tool.output.utf8.count)
        XCTAssertEqual(tool.resolvedImages.map(\.url), ["https://example.com/b.png"])
    }

    private func activity(_ name: String, _ input: String, _ status: DesktopToolCall.Status = .complete) -> DesktopToolActivity {
        DesktopToolActivity(DesktopToolCall(id: "1", name: name, input: input, status: status))
    }

    func testVoiceOnlyRowRemainsAnIndependentQuoteTarget() {
        let voice = DesktopMessage(role: .assistant, text: "", audios: [.init(url: "file:///voice.mp3")])
        let next = DesktopMessage(role: .assistant, text: "另一条消息")
        let rows = DesktopTranscriptTurnGrouping.projectRows(messages: [voice, next], hidesToolCalls: true)
        XCTAssertEqual(rows.map { $0.element.id }, [voice.id, next.id])
        XCTAssertEqual(rows.first?.element.audios, voice.audios)
        XCTAssertEqual(activity("quote_reply", "{}", .running).title, "正在引用消息")
        XCTAssertEqual(activity(VoiceMessageTool.name, "{}").title, "已发送语音")
    }

    func testMemoryActionsDescribeReadAndWrite() {
        XCTAssertEqual(activity("memory_tool", #"{"action":"archive","dry_run":true}"#).title, "已预览记忆变更")
        XCTAssertEqual(activity("memory_tool", #"{"action":"unarchive"}"#, .running).title, "正在恢复记忆")
        XCTAssertEqual(activity("app_config", #"{"action":"get"}"#, .running).title, "正在核对设置")
        XCTAssertEqual(activity("data_manage", #"{"action":"list"}"#, .running).title, "正在整理记录")
        XCTAssertEqual(activity("memory_tool", #"{"action":"list"}"#, .running).title, "正在读取记忆")
        XCTAssertEqual(activity("memory_tool", #"{"action":"list"}"#).title, "已读取记忆")
        XCTAssertEqual(activity("memory_tool", #"{"action":"create","content":"x"}"#).title, "已写入记忆")
        XCTAssertEqual(activity("memory_tool", #"{"action":"edit","id":1}"#, .pending).title, "等待确认：更新记忆")
    }

    func testDetailsComeFromArguments() {
        let search = activity("search_web", #"{"query":"  swift   concurrency "}"#)
        XCTAssertEqual(search.summary, "已搜索网页 · swift concurrency")
        XCTAssertEqual(activity("scrape_web", #"{"url":"https://www.example.com/a"}"#).detail, "example.com")
        XCTAssertEqual(activity("workspace_file_read", #"{"path":"notes/plan.md"}"#).detail, "plan.md")
        XCTAssertEqual(activity("workspace_file_list", "{}").summary, "已查看工作区文件")
    }

    func testUnknownToolsAndBadInputHideRawEnglishToolName() {
        let unknown = activity("custom_tool", "not json", .denied)
        XCTAssertEqual(unknown.title, "已拒绝：执行操作…")
        XCTAssertFalse(unknown.title.contains("custom_tool"))
        XCTAssertNil(unknown.detail)
    }

    func testPluginListAndPluginInstallActivities() {
        let listRunning = activity("plugin_list", "{}", .running)
        XCTAssertEqual(listRunning.title, "正在查看已安装插件")
        XCTAssertEqual(listRunning.englishTitle, "Listing installed plugins")

        let listDone = activity("plugin_list", "{}", .complete)
        XCTAssertEqual(listDone.title, "已查看已安装插件")
        XCTAssertEqual(listDone.englishTitle, "Listed installed plugins")

        let installPending = activity("plugin_install", #"{"path":"plugins/note_helper"}"#, .pending)
        XCTAssertEqual(installPending.title, "等待确认：安装插件")
        XCTAssertEqual(installPending.englishTitle, "Awaiting approval: Installing plugin")
        XCTAssertEqual(installPending.detail, "note_helper")

        let installDone = activity("plugin_install", #"{"path":"note_helper/plugin.json"}"#, .complete)
        XCTAssertEqual(installDone.summary, "已安装插件 · plugin.json")
        XCTAssertEqual(installDone.englishSummary, "Installed plugin · plugin.json")
    }

    func testSingleLineTurnToolProgressUpdatesInPlaceAcrossSteps() throws {
        let step1Running = DesktopToolCall(id: "t1", name: "search_web", input: #"{"query":"swift actor"}"#, status: .running)
        let p1 = try XCTUnwrap(DesktopTurnToolProgress(tools: [step1Running], isStreaming: true, hasReplyText: false))
        XCTAssertEqual(p1.status, .running)
        XCTAssertEqual(p1.headline, "去网上翻翻「swift actor」…")
        XCTAssertNil(p1.stepBadge)

        let step1Done = DesktopToolCall(id: "t1", name: "search_web", input: #"{"query":"swift actor"}"#, status: .complete)
        let step2Running = DesktopToolCall(id: "t2", name: "scrape_web", input: #"{"url":"https://developer.apple.com/swift"}"#, status: .running)
        let p2 = try XCTUnwrap(DesktopTurnToolProgress(tools: [step1Done, step2Running], isStreaming: true, hasReplyText: false))
        XCTAssertEqual(p2.status, .running)
        XCTAssertEqual(p2.headline, "点开 developer.apple.com 细看一眼…")
        XCTAssertEqual(p2.stepBadge, "第 2/2 步")

        let step2Done = DesktopToolCall(id: "t2", name: "scrape_web", input: #"{"url":"https://developer.apple.com/swift"}"#, status: .complete)
        let p3 = try XCTUnwrap(DesktopTurnToolProgress(tools: [step1Done, step2Done], isStreaming: true, hasReplyText: false))
        XCTAssertEqual(p3.status, .running)
        XCTAssertEqual(p3.headline, "理一下头绪，马上说…")
        XCTAssertEqual(p3.stepBadge, "查完 2 步")

        let p4 = try XCTUnwrap(DesktopTurnToolProgress(tools: [step1Done, step2Done], isStreaming: false, hasReplyText: true))
        XCTAssertEqual(p4.status, .complete)
        XCTAssertEqual(p4.headline, "网页看完了 · developer.apple.com")
        XCTAssertEqual(p4.stepBadge, "2 步")
        XCTAssertFalse(p4.headline.contains("已完成"))
    }

    func testUniqueInlineStatusPlacementAndHumanStatusCopy() {
        let searchRunning = DesktopToolCall(id: "s1", name: "search_web", input: #"{"query":"TGA 2026"}"#, status: .running)
        let memoryRunning = DesktopToolCall(id: "m1", name: "memory_tool", input: #"{"action":"search"}"#, status: .running)

        // When tool bar is visible, header stays silent so status is never duplicated.
        let withVisibleToolBar = DesktopHumanStatusPhrase.resolvePlacement(
            isStreaming: true,
            isTaskStopping: false,
            hidesToolCalls: false,
            hasVisibleTools: true,
            hasAnyToolActivity: true,
            activeTools: [searchRunning],
            personaPhrase: "正在查资料",
            hasReasoning: true,
            hasVisibleReplyText: false,
            isBufferingFirstSegment: false, isSegmented: true
        )
        XCTAssertEqual(withVisibleToolBar, .toolBar)

        // When hidesToolCalls is enabled, header shows natural human copy (never robotic "正在使用工具…").
        let hiddenTools = DesktopHumanStatusPhrase.resolvePlacement(
            isStreaming: true,
            isTaskStopping: false,
            hidesToolCalls: true,
            hasVisibleTools: false,
            hasAnyToolActivity: true,
            activeTools: [searchRunning],
            personaPhrase: nil,
            hasReasoning: false,
            hasVisibleReplyText: false,
            isBufferingFirstSegment: false, isSegmented: true
        )
        XCTAssertEqual(hiddenTools, .header("正帮你去网上查着呢…"))

        let hiddenMemory = DesktopHumanStatusPhrase.resolvePlacement(
            isStreaming: true,
            isTaskStopping: false,
            hidesToolCalls: true,
            hasVisibleTools: false,
            hasAnyToolActivity: true,
            activeTools: [memoryRunning],
            personaPhrase: nil,
            hasReasoning: false,
            hasVisibleReplyText: false,
            isBufferingFirstSegment: false, isSegmented: true
        )
        XCTAssertEqual(hiddenMemory, .header("翻翻咱们的记录…"))

        // Natural persona phrase is preserved; robotic boilerplate is filtered out.
        XCTAssertEqual(DesktopHumanStatusPhrase.sanitizedPersonaPhrase("朕先替你瞧瞧去…"), "朕先替你瞧瞧去…")
        XCTAssertNil(DesktopHumanStatusPhrase.sanitizedPersonaPhrase("正在使用工具…"))
        XCTAssertNil(DesktopHumanStatusPhrase.sanitizedPersonaPhrase("已完成 3 步操作…"))

        let withPersona = DesktopHumanStatusPhrase.resolvePlacement(
            isStreaming: true,
            isTaskStopping: false,
            hidesToolCalls: false,
            hasVisibleTools: false,
            hasAnyToolActivity: false,
            activeTools: [],
            personaPhrase: "朕先替你瞧瞧去…",
            hasReasoning: false,
            hasVisibleReplyText: false,
            isBufferingFirstSegment: false, isSegmented: true
        )
        XCTAssertEqual(withPersona, .header("朕先替你瞧瞧去…"))

        // Non-streaming shows nothing.
        let finished = DesktopHumanStatusPhrase.resolvePlacement(
            isStreaming: false,
            isTaskStopping: false,
            hidesToolCalls: false,
            hasVisibleTools: false,
            hasAnyToolActivity: false,
            activeTools: [],
            personaPhrase: "朕先替你瞧瞧去…",
            hasReasoning: false,
            hasVisibleReplyText: true,
            isBufferingFirstSegment: false, isSegmented: true
        )
        XCTAssertEqual(finished, .none)
    }

    func testSegmentedTailOwnsLiveStatusThroughToolsAndHiddenThirdBubble() throws {
        let running = DesktopToolCall(id: "s", name: "search_web", input: #"{"query":"private"}"#, status: .running)
        var done = running
        done.status = .complete
        func placement(_ tools: [DesktopToolCall], hidden: Bool = false, segmented: Bool = true,
                       streaming: Bool = true) -> DesktopHumanStatusPhrase.Placement {
            DesktopHumanStatusPhrase.resolvePlacement(
                isStreaming: streaming, isTaskStopping: false, hidesToolCalls: hidden,
                hasVisibleTools: !hidden && !tools.isEmpty, hasAnyToolActivity: !tools.isEmpty,
                activeTools: tools, personaPhrase: nil, hasReasoning: true, hasVisibleReplyText: true,
                isBufferingFirstSegment: false, isSegmented: segmented)
        }
        let first = "我看看。\n<amber-split/>\n"
        XCTAssertEqual(DesktopFinalBubbles.visible(first + "未写完", streaming: true), ["我看看。"])
        XCTAssertEqual(placement([]), .writing)
        let initial = InlineReplyStatus.writing(elapsed: 0)
        XCTAssertEqual(InlineReplyStatus.writing(elapsed: 2.9), initial)
        XCTAssertNotEqual(InlineReplyStatus.writing(elapsed: 6), initial)
        XCTAssertEqual(InlineReplyStatus.writing(elapsed: 36, silence: 30), "等待响应")
        XCTAssertNotEqual(InlineReplyStatus.writing(elapsed: 36, silence: 1), "等待响应")
        for hidden in [true, false] {
            XCTAssertEqual(placement([running], hidden: hidden), .header("正帮你去网上查着呢…"))
            XCTAssertEqual(placement([done], hidden: hidden), .writing)
        }
        let during = try XCTUnwrap(DesktopTurnToolProgress(tools: [running], isStreaming: true, hasReplyText: true))
        XCTAssertTrue(during.showsHistoryOnly(placement: placement([running])))
        XCTAssertFalse(during.showsHistoryOnly(placement: .toolBar))
        let after = try XCTUnwrap(DesktopTurnToolProgress(tools: [done], isStreaming: true, hasReplyText: true))
        XCTAssertFalse(after.showsHistoryOnly(placement: placement([done])))
        XCTAssertEqual(after.status, .complete)
        let third = first + "找到了。\n<amber-split/>\n第三段半截"
        XCTAssertEqual(DesktopFinalBubbles.visible(third, streaming: true), ["我看看。", "找到了。"])
        XCTAssertEqual(placement([done], streaming: false), .none)
        XCTAssertEqual(placement([], segmented: false), .none)
        XCTAssertEqual(placement([running], segmented: false), .toolBar)
    }

    func testMultiRoundTurnPreservesUpfrontAckAndSuppressesZeroInfoFiller() {
        let round1Ack = DesktopMessage(
            role: .assistant,
            text: "行，我这就去翻翻今年 TGA 终榜。",
            tools: [DesktopToolCall(id: "t1", name: "search_web", input: #"{"query":"TGA 2026"}"#, status: .complete)]
        )
        let round2Filler = DesktopMessage(
            role: .assistant,
            text: "正在处理，请稍候",
            tools: [DesktopToolCall(id: "t2", name: "scrape_web", input: #"{"url":"https://example.com"}"#, status: .complete)]
        )
        let round3Final = DesktopMessage(
            role: .assistant,
            text: "年度最佳游戏是《GTA6》。",
            state: .complete
        )

        let projected = DesktopTranscriptTurnGrouping.projectRows(
            messages: [round1Ack, round2Filler, round3Final],
            hidesToolCalls: false
        )
        XCTAssertEqual(projected.count, 1)
        let merged = projected[0].element
        XCTAssertTrue(merged.text.contains("行，我这就去翻翻今年 TGA 终榜。"))
        XCTAssertFalse(merged.text.contains("正在处理，请稍候"))
        XCTAssertTrue(merged.text.contains("年度最佳游戏是《GTA6》。"))
        let textBlocks = merged.orderedDisplayBlocks().compactMap { block -> String? in
            if case .text(let s) = block { return s }
            return nil
        }
        XCTAssertEqual(textBlocks, ["行，我这就去翻翻今年 TGA 终榜。", "年度最佳游戏是《GTA6》。"])
    }

    func testTranscriptTurnGroupingCoalescesMultiStepAssistantTurnsAndSeparatesConcurrentTasks() {
        let userA = DesktopMessage(role: .user, text: "查一下 Swift 6 并发")
        let round1A = DesktopMessage(
            role: .assistant,
            text: "",
            tools: [DesktopToolCall(id: "c1", name: "search_web", input: #"{"query":"swift 6"}"#, status: .complete)]
        )
        let round2A = DesktopMessage(
            role: .assistant,
            text: "已整理好结论",
            state: .streaming,
            tools: [DesktopToolCall(id: "c2", name: "scrape_web", input: #"{"url":"https://swift.org"}"#, status: .complete)]
        )
        let userB = DesktopMessage(role: .user, text: "顺便算一下 2+2")
        let replyB = DesktopMessage(role: .assistant, text: "等于 4", state: .complete)

        let projected = DesktopTranscriptTurnGrouping.projectRows(
            messages: [userA, round1A, round2A, userB, replyB],
            hidesToolCalls: false,
            activeOwnedGroups: [[round1A.id, round2A.id]]
        )
        XCTAssertEqual(projected.count, 4, "Multi-round assistant tool messages in Task A must coalesce into 1 row")
        XCTAssertEqual(projected[0].element.id, userA.id)
        XCTAssertEqual(projected[1].element.id, round1A.id, "Coalesced row stays anchored at the turn's first assistant ID")
        XCTAssertEqual(projected[1].element.tools.map(\.id), ["c1", "c2"])
        XCTAssertEqual(projected[1].element.text, "已整理好结论")
        XCTAssertEqual(projected[1].element.state, .streaming)
        XCTAssertEqual(projected[2].element.id, userB.id)
        XCTAssertEqual(projected[3].element.id, replyB.id)
    }
}

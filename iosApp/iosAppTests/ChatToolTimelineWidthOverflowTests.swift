import XCTest
import SwiftUI
import Shared
@testable import iosApp

/// WebMount 工具胶囊标题不得把聊天列撑出左右对称裁切。
@MainActor
final class ChatToolTimelineWidthOverflowTests: XCTestCase {

    private let screenWidth: CGFloat = 393
    private let columnWidth: CGFloat = 393 - ChatLayout.contentHorizontalInset * 2

    func testCollapsedReasoningAndTappableToolsUseSameRowHeight() {
        let proposal = CGSize(width: columnWidth, height: UIView.layoutFittingExpandedSize.height)
        let reasoning = UIHostingController(rootView: ChatReasoningCard(bodyText: "已完成思考"))
        let reasoningHeight = reasoning.sizeThatFits(in: proposal).height
        XCTAssertEqual(reasoningHeight, 44, accuracy: 0.5)
        let outputs: [[UIMessagePart]] = [[], [UIMessagePart.Text(text: "完成", metadata: nil)]]
        for output in outputs {
            let tool = UIMessagePart.Tool(
                toolCallId: "capsule-height", toolName: "search_web", input: "{}", output: output,
                approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil
            )
            let host = UIHostingController(rootView: ChatToolTimeline(
                steps: [ChatToolStepModel(tool: tool)], onTapStep: { _ in }
            ))
            XCTAssertEqual(host.sizeThatFits(in: proposal).height, reasoningHeight, accuracy: 0.5)
        }
    }

    func testWebMountCapsuleUsesStableActionTitleInsteadOfRawJSON() {
        let input = """
        {"display_name":"GitHub","homepage_url":"https://github.com/openai/codex","site_id":"user_github"}
        """
        let tool = UIMessagePart.Tool(
            toolCallId: "call_wm_site_add",
            toolName: "wm_site_add",
            input: input,
            output: [UIMessagePart.Text(text: #"{"ok":true}"#, metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let title = ChatToolStepModel(tool: tool).title
        XCTAssertEqual(
            title,
            IOSAppLocalization.string("添加 WebMount 站点", defaultValue: "添加 WebMount 站点")
        )
        XCTAssertFalse(title.contains("{"), "标题不应再塞整段 JSON，实际=\(title)")
    }

    func testWebMountCapsuleActionTitleDoesNotDependOnInputShape() {
        let input = #"{"name":"OpenAI Codex","url":"https://github.com/openai/codex"}"#
        let tool = UIMessagePart.Tool(
            toolCallId: "call_wm_site_add_name",
            toolName: "wm_site_add",
            input: input,
            output: [UIMessagePart.Text(text: #"{"ok":true}"#, metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let title = ChatToolStepModel(tool: tool).title
        XCTAssertEqual(
            title,
            IOSAppLocalization.string("添加 WebMount 站点", defaultValue: "添加 WebMount 站点")
        )
        XCTAssertFalse(title.contains("https://"), "不应退回整段 URL，实际=\(title)")
    }

    func testWebMountCapsuleRedactsTypedTextAndURLQuery() {
        let typedSecret = "typed-private-value"
        let typeTool = UIMessagePart.Tool(
            toolCallId: "call_wm_type_private",
            toolName: "wm_type",
            input: "{\"selector\":\"#password\",\"text\":\"\(typedSecret)\"}",
            output: [],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let typeStep = ChatToolStepModel(tool: typeTool)
        XCTAssertEqual(typeStep.title, IOSAppLocalization.string("输入网页字段", defaultValue: "输入网页字段"))
        XCTAssertFalse(typeStep.title.contains(typedSecret))
        XCTAssertFalse(typeStep.detail?.contains(typedSecret) == true)

        let URLSecret = "query-private-value"
        let openTool = UIMessagePart.Tool(
            toolCallId: "call_wm_open_private",
            toolName: "wm_open",
            input: "{\"url\":\"https://example.com/orders?token=\(URLSecret)\"}",
            output: [UIMessagePart.Text(
                text: "{\"status\":\"ready\",\"url\":\"https://example.com/orders?token=\(URLSecret)\"}",
                metadata: nil
            )],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let openStep = ChatToolStepModel(tool: openTool)
        XCTAssertFalse(openStep.title.contains(URLSecret))
        XCTAssertFalse(openStep.detail?.contains(URLSecret) == true)
        XCTAssertEqual(openStep.title, IOSAppLocalization.string("打开网页", defaultValue: "打开网页"))
    }

    /// cell 自 sizing 用无界提案询问理想宽度：胶囊理想宽必须自身就在列宽预算内，
    /// 否则列宽随 toolCallStarted/完成换词跳变、超长行被居中裁切顶到屏幕两端。
    /// 有界提案下的 truncation 由上一条用例覆盖，这里只锁理想宽。
    func testToolCapsuleIdealWidthStaysWithinColumnUnderUnboundedProposal() {
        let longCJK = String(repeating: "长", count: 40)
        let tools: [UIMessagePart.Tool] = [
            UIMessagePart.Tool(
                toolCallId: "call_search_long",
                toolName: "search_web",
                input: #"{"query":""# + longCJK + #""}"#,
                output: [],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            ),
            UIMessagePart.Tool(
                toolCallId: "call_image_long",
                toolName: "generate_image",
                input: #"{"prompt":""# + longCJK + #""}"#,
                output: [],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            ),
            UIMessagePart.Tool(
                toolCallId: "call_mcp_long",
                toolName: "mcp__a_very_long_server_name__a_very_long_tool_name",
                input: "{}",
                output: [],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            ),
        ]
        for tool in tools {
            let host = UIHostingController(rootView: ChatToolTimeline(steps: [ChatToolStepModel(tool: tool)]))
            let fitted = host.sizeThatFits(in: CGSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: UIView.layoutFittingExpandedSize.height
            ))
            XCTAssertLessThanOrEqual(
                fitted.width,
                columnWidth + 1,
                "胶囊理想宽超出列宽（\(tool.toolName)）：fitted=\(fitted)"
            )
        }
    }

    /// 搜索胶囊生命周期三阶段宽度恒定契约（本轮真机 bug 的红测试）：
    /// 同一 tool call 的胶囊理想宽不得随「正在搜索 → 已搜索」换词或状态图标
    /// （转圈 → 对勾）变化——否则执行期间撑宽、完成缩回，胶囊/列宽随
    /// toolCallStarted / toolResultAppended 跳变。
    func testSearchCapsuleIdealWidthConstantAcrossLifecyclePhases() {
        // 真实形态：20+ 字中文查询（超过 subject 截断预算，三阶段共用同一截断后宽度）。
        let query = "苹果公司2026年秋季新品发布会时间安排和产品阵容一览表"
        XCTAssertGreaterThanOrEqual(query.count, 20, "用例前置：查询词应 ≥20 字")
        let input = #"{"query":"\#(query)"}"#

        func capsuleIdealWidth(output: [UIMessagePart]) -> CGFloat {
            let tool = UIMessagePart.Tool(
                toolCallId: "call_search_lifecycle",
                toolName: "search_web",
                input: input,
                output: output,
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )
            let host = UIHostingController(rootView: ChatToolTimeline(steps: [ChatToolStepModel(tool: tool)]))
            return host.sizeThatFits(in: CGSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: UIView.layoutFittingExpandedSize.height
            )).width
        }

        let started = capsuleIdealWidth(output: [])
        let executing = capsuleIdealWidth(output: [])
        let completed = capsuleIdealWidth(output: [
            UIMessagePart.Text(text: #"{"results":[{"title":"苹果秋季发布会 2026"}]}"#, metadata: nil)
        ])

        XCTAssertEqual(
            executing, started,
            "toolCallStarted 与执行中阶段胶囊理想宽不一致：started=\(started) executing=\(executing)"
        )
        XCTAssertEqual(
            completed, started,
            "toolResultAppended 换词（正在搜索→已搜索）后胶囊理想宽变化（执行期间撑宽、完成缩回）：started=\(started) completed=\(completed)"
        )
    }

    func testActiveStatusHostingFitsSearchImageAndGenericToolRows() {
        let tools: [(name: String, input: String)] = [
            ("search_web", #"{"query":"天气"}"#),
            ("generate_image", #"{"prompt":"一只猫"}"#),
            ("custom_tool", "{}")
        ]

        for item in tools {
            let tool = UIMessagePart.Tool(
                toolCallId: "call_active_\(item.name)",
                toolName: item.name,
                input: item.input,
                output: [],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )
            let step = ChatToolStepModel(tool: tool)
            XCTAssertEqual(step.state, .active, item.name)

            let host = UIHostingController(rootView: ChatToolTimeline(
                steps: [step],
                onTapStep: { _ in }
            ))
            let fitted = host.sizeThatFits(in: CGSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: UIView.layoutFittingExpandedSize.height
            ))

            XCTAssertLessThanOrEqual(fitted.width, columnWidth + 1, item.name)
            XCTAssertEqual(fitted.height, 44, accuracy: 0.5, item.name)
        }
    }

    func testTerminalStatusHostingKeepsTheSameToolRowHeight() {
        let active = ChatToolStepModel(
            visualKind: .generic,
            title: "调用工具",
            state: .active
        )
        let terminalStates: [ChatToolStepState] = [.done, .cancelled, .failed]
        let proposal = CGSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: UIView.layoutFittingExpandedSize.height
        )

        func height(for step: ChatToolStepModel) -> CGFloat {
            UIHostingController(rootView: ChatToolTimeline(steps: [step]))
                .sizeThatFits(in: proposal)
                .height
        }

        let activeHeight = height(for: active)
        for state in terminalStates {
            XCTAssertEqual(
                height(for: ChatToolStepModel(
                    visualKind: .generic,
                    title: "调用工具",
                    state: state
                )),
                activeHeight,
                accuracy: 0.5,
                "状态 \(state) 不应改变工具行高度"
            )
        }
    }

    /// 流式 tool 参数会按 `input + delta` 拼 JSON。未完成 JSON 不得回退成胶囊标题，
    /// 否则「搜索 {\"query\":...」先撑宽、解析成功后再缩回短 query。
    func testSearchCapsuleTitleIgnoresIncompleteJSONAndKeepsVerb() {
        func title(input: String, output: [UIMessagePart] = []) -> String {
            ChatToolStepModel(tool: UIMessagePart.Tool(
                toolCallId: "call_search_stream_title",
                toolName: "search_web",
                input: input,
                output: output,
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )).title
        }

        XCTAssertEqual(title(input: ""), "搜索网页")
        XCTAssertEqual(title(input: "{"), "搜索网页")
        XCTAssertEqual(title(input: #"{"query":"天气"#), "搜索网页")
        XCTAssertEqual(title(input: "{}"), "搜索网页")
        XCTAssertEqual(title(input: #"{"query":"天气"}"#), "搜索网页")
        XCTAssertEqual(
            title(
                input: #"{"query":"天气"}"#,
                output: [UIMessagePart.Text(text: #"{"results":[]}"#, metadata: nil)]
            ),
            "搜索网页"
        )
        for input in ["", "{", #"{"query":"天气"#, "{}", #"{"query":"天气"}"#] {
            XCTAssertFalse(
                title(input: input).contains("{"),
                "搜索标题不应暴露原始 JSON，input=\(input) title=\(title(input: input))"
            )
        }
    }

    /// 搜索胶囊从空参 → 截断 JSON → 短 query → 长 query → 出结果，理想宽必须同一值。
    /// 生产路径带详情 chevron；无界提案下 hug 标题会随流式参数跳变。
    func testSearchCapsuleIdealWidthConstantAcrossStreamingInput() {
        func capsuleIdealWidth(input: String, output: [UIMessagePart] = []) -> CGFloat {
            let tool = UIMessagePart.Tool(
                toolCallId: "call_search_stream_width",
                toolName: "search_web",
                input: input,
                output: output,
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )
            let host = UIHostingController(
                rootView: ChatToolTimeline(
                    steps: [ChatToolStepModel(tool: tool)],
                    onTapStep: { _ in }
                )
            )
            return host.sizeThatFits(in: CGSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: UIView.layoutFittingExpandedSize.height
            )).width
        }

        let empty = capsuleIdealWidth(input: "")
        let brace = capsuleIdealWidth(input: "{")
        let partial = capsuleIdealWidth(input: #"{"query":"天气"#)
        let shortQuery = capsuleIdealWidth(input: #"{"query":"天气"}"#)
        let longQuery = capsuleIdealWidth(input: #"{"query":"苹果公司2026年秋季新品发布会时间安排和产品阵容一览表"}"#)
        let completed = capsuleIdealWidth(
            input: #"{"query":"天气"}"#,
            output: [UIMessagePart.Text(text: #"{"results":[{"title":"天气预报"}]}"#, metadata: nil)]
        )

        for (name, width) in [
            ("empty", empty),
            ("brace", brace),
            ("partialJSON", partial),
            ("shortQuery", shortQuery),
            ("longQuery", longQuery),
            ("completed", completed),
        ] {
            XCTAssertEqual(
                width,
                empty,
                "搜索胶囊理想宽在 \(name) 阶段变化：empty=\(empty) \(name)=\(width)"
            )
        }
        XCTAssertLessThanOrEqual(empty, columnWidth + 1, "搜索胶囊理想宽超出列宽：\(empty)")
    }

    func testToolSearchCapsuleHugsContentAndFitsCompactAccessibilityWidth() {
        func model(toolName: String) -> ChatToolStepModel {
            ChatToolStepModel(tool: UIMessagePart.Tool(
                toolCallId: "call_\(toolName)",
                toolName: toolName,
                input: "{}",
                output: [],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            ))
        }

        func idealWidth(_ step: ChatToolStepModel) -> CGFloat {
            UIHostingController(rootView: ChatToolTimeline(steps: [step]))
                .sizeThatFits(in: CGSize(
                    width: CGFloat.greatestFiniteMagnitude,
                    height: UIView.layoutFittingExpandedSize.height
                ))
                .width
        }

        let toolSearch = model(toolName: "tool_search")
        XCTAssertEqual(toolSearch.title, "查找工具")
        XCTAssertLessThanOrEqual(
            idealWidth(toolSearch),
            idealWidth(model(toolName: "search_web")) + 1,
            "tool_search 应只按自身可见标题自适应"
        )

        let compactColumnWidth = 320 - ChatLayout.contentHorizontalInset * 2
        let compactHost = UIHostingController(
            rootView: ChatToolTimeline(steps: [toolSearch])
                .dynamicTypeSize(.accessibility3)
        )
        let fitted = compactHost.sizeThatFits(in: CGSize(
            width: compactColumnWidth,
            height: UIView.layoutFittingExpandedSize.height
        ))
        XCTAssertLessThanOrEqual(fitted.width, compactColumnWidth + 1, "fitted=\(fitted)")
    }

    func testToolSearchCapsuleIdealWidthConstantAcrossLifecycle() {
        func idealWidth(output: [UIMessagePart]) -> CGFloat {
            let tool = UIMessagePart.Tool(
                toolCallId: "call_tool_search_lifecycle",
                toolName: "tool_search",
                input: #"{"query":"browser automation"}"#,
                output: output,
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )
            return UIHostingController(
                rootView: ChatToolTimeline(
                    steps: [ChatToolStepModel(tool: tool)],
                    onTapStep: { _ in }
                )
            )
            .sizeThatFits(in: CGSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: UIView.layoutFittingExpandedSize.height
            ))
            .width
        }

        let active = idealWidth(output: [])
        let completed = idealWidth(output: [
            UIMessagePart.Text(text: #"{"tools":[{"name":"wm_click"}]}"#, metadata: nil)
        ])
        let failed = idealWidth(output: [
            UIMessagePart.Text(text: #"{"error":"tool search failed"}"#, metadata: nil)
        ])

        XCTAssertEqual(completed, active, "tool_search 完成时不应改变胶囊宽度")
        XCTAssertEqual(failed, active, "tool_search 失败时不应改变胶囊宽度")
    }

    func testWebMountCapsuleIdealWidthConstantAcrossStreamingAndLifecycle() {
        func idealWidth(input: String, output: [UIMessagePart] = []) -> CGFloat {
            let tool = UIMessagePart.Tool(
                toolCallId: "call_wm_click_lifecycle",
                toolName: "wm_click",
                input: input,
                output: output,
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )
            return UIHostingController(
                rootView: ChatToolTimeline(
                    steps: [ChatToolStepModel(tool: tool)],
                    onTapStep: { _ in }
                )
            )
            .sizeThatFits(in: CGSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: UIView.layoutFittingExpandedSize.height
            ))
            .width
        }

        let empty = idealWidth(input: "")
        let partialJSON = idealWidth(input: #"{"target":"css:button"#)
        let completeInput = idealWidth(input: #"{"target":"css:button"}"#)
        let completed = idealWidth(
            input: #"{"target":"css:button"}"#,
            output: [UIMessagePart.Text(text: #"{"ok":true,"status":"ready"}"#, metadata: nil)]
        )
        let failed = idealWidth(
            input: #"{"target":"css:button"}"#,
            output: [UIMessagePart.Text(text: #"{"error":"click failed"}"#, metadata: nil)]
        )

        for (phase, width) in [
            ("partialJSON", partialJSON),
            ("completeInput", completeInput),
            ("completed", completed),
            ("failed", failed),
        ] {
            XCTAssertEqual(width, empty, "WebMount 胶囊在 \(phase) 阶段改变宽度")
        }
        XCTAssertLessThanOrEqual(empty, columnWidth + 1, "WebMount 胶囊理想宽超出列宽：\(empty)")
    }

    /// 状态/标签页这类短浏览器动作不携带需要常驻胶囊的目标信息。标题本身应当
    /// 在执行中、成功、失败间保持稳定，并按可见内容收缩；不能再用 20 字透明
    /// 占位把短标题撑成近整列宽。
    func testShortWebMountCapsulesHugStableVisibleTitleWithoutHiddenSentinel() {
        func model(toolName: String, output: [UIMessagePart]) -> ChatToolStepModel {
            ChatToolStepModel(tool: UIMessagePart.Tool(
                toolCallId: "call_\(toolName)_compact",
                toolName: toolName,
                input: #"{"session_id":"ios_wm_example"}"#,
                output: output,
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            ))
        }

        for (toolName, expectedTitle) in [
            ("wm_state", "读取网页状态"),
            ("wm_tab_list", "读取网页标签页"),
        ] {
            let active = model(toolName: toolName, output: [])
            let completed = model(
                toolName: toolName,
                output: [UIMessagePart.Text(text: #"{"ok":true}"#, metadata: nil)]
            )
            let failed = model(
                toolName: toolName,
                output: [UIMessagePart.Text(text: #"{"error":"failed"}"#, metadata: nil)]
            )

            XCTAssertEqual(active.title, IOSAppLocalization.string(expectedTitle, defaultValue: expectedTitle))
            XCTAssertEqual(completed.title, IOSAppLocalization.string(expectedTitle, defaultValue: expectedTitle))
            XCTAssertEqual(failed.title, IOSAppLocalization.string(expectedTitle, defaultValue: expectedTitle))
            let host = UIHostingController(
                rootView: ChatToolTimeline(steps: [active], onTapStep: { _ in })
            )
            let fitted = host.sizeThatFits(in: CGSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: UIView.layoutFittingExpandedSize.height
            ))
            XCTAssertLessThan(
                fitted.width,
                columnWidth * 0.75,
                "短浏览器工具应按内容收缩（\(toolName)）：fitted=\(fitted)"
            )
        }
    }

    func testStatefulToolCapsulesKeepOneAdaptiveTitleAcrossLifecycle() {
        let cases: [(name: String, title: String, input: String)] = [
            ("subagent_dispatch", "启动子智能体", #"{"objective":"检查调用链"}"#),
            ("search_web", "搜索网页", #"{"query":"天气"}"#),
            ("scrape_web", "读取网页", #"{"url":"https://example.com"}"#),
            ("memory_tool", "更新核心记忆", "{}"),
            ("mcp_call", "调用 MCP", #"{"server":"demo","tool":"read"}"#),
            ("model_council_run", "模型议会", "{}"),
            ("generate_image", "生成图片", #"{"prompt":"一只猫"}"#),
            ("ish_handoff", "iSH 交接", "{}"),
            ("ios_ish_execute", "内置 iSH 执行", "{}"),
            ("terminal_execute", "Remote SSH 执行", "{}"),
            (IOSAmberShellToolCatalog.executeToolName, "AmberShell 执行", "{}"),
            (IOSRemoteTerminalToolCatalog.jobStartToolName, "启动终端作业", "{}"),
            ("workspace_file_read", "读取 Workspace 文件", #"{"path":"/workspace/a.md"}"#),
        ]

        func model(_ item: (name: String, title: String, input: String), output: [UIMessagePart]) -> ChatToolStepModel {
            ChatToolStepModel(tool: UIMessagePart.Tool(
                toolCallId: "call_\(item.name)",
                toolName: item.name,
                input: item.input,
                output: output,
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            ))
        }

        func idealWidth(_ step: ChatToolStepModel) -> CGFloat {
            UIHostingController(rootView: ChatToolTimeline(steps: [step], onTapStep: { _ in }))
                .sizeThatFits(in: CGSize(
                    width: CGFloat.greatestFiniteMagnitude,
                    height: UIView.layoutFittingExpandedSize.height
                ))
                .width
        }

        for item in cases {
            let active = model(item, output: [])
            let completed = model(item, output: [
                UIMessagePart.Text(text: #"{"ok":true,"status":"completed"}"#, metadata: nil)
            ])
            let failed = model(item, output: [
                UIMessagePart.Text(text: #"{"ok":false,"status":"failed","error":"failed"}"#, metadata: nil)
            ])
            XCTAssertEqual(active.title, IOSAppLocalization.string(item.title, defaultValue: item.title), item.name)
            XCTAssertEqual(completed.title, IOSAppLocalization.string(item.title, defaultValue: item.title), item.name)
            XCTAssertEqual(failed.title, IOSAppLocalization.string(item.title, defaultValue: item.title), item.name)
            XCTAssertEqual(idealWidth(completed), idealWidth(active), item.name)
            XCTAssertEqual(idealWidth(failed), idealWidth(active), item.name)
            XCTAssertLessThanOrEqual(idealWidth(active), columnWidth + 1, item.name)
        }
    }

    func testLongWebMountToolTitleFitsWhenColumnWidthIsProposed() {
        let input = """
        {"display_name":"GitHub","homepage_url":"https://github.com/openai/codex","site_id":"user_github","timeout_ms":15000}
        """
        let tool = UIMessagePart.Tool(
            toolCallId: "call_wm_site_add",
            toolName: "wm_site_add",
            input: input,
            output: [UIMessagePart.Text(text: #"{"ok":true}"#, metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let host = UIHostingController(rootView: ChatToolTimeline(steps: [ChatToolStepModel(tool: tool)]))
        let fitted = host.sizeThatFits(in: CGSize(
            width: columnWidth,
            height: UIView.layoutFittingExpandedSize.height
        ))
        XCTAssertLessThanOrEqual(fitted.width, columnWidth + 1, "fitted=\(fitted)")
    }

    func testAgentBrowserTaskCardFitsLongAutomationMetadataWithinChatColumn() {
        let record = makeLongWebMountRecord()
        let host = UIHostingController(rootView: AgentBrowserTaskCard(record: record, onOpen: {}))
        let fitted = host.sizeThatFits(in: CGSize(
            width: columnWidth,
            height: UIView.layoutFittingExpandedSize.height
        ))

        XCTAssertLessThanOrEqual(fitted.width, columnWidth + 1, "fitted=\(fitted)")
    }

    func testAgentBrowserCompactBarDoesNotExpandChatForLongRunSummary() {
        let longSummary = String(repeating: "网页自动化摘要没有空格", count: 80)
        let host = UIHostingController(rootView: AgentBrowserTaskCompactBar(
            record: makeLongWebMountRecord(),
            runSummary: longSummary,
            onExpand: {}
        ))
        let fitted = host.sizeThatFits(in: CGSize(
            width: columnWidth,
            height: UIView.layoutFittingExpandedSize.height
        ))

        XCTAssertLessThanOrEqual(fitted.width, columnWidth + 1, "fitted=\(fitted)")
    }

    func testChatBrowserNavigationWithoutSeparateStatusFitsColumn() {
        let record = makeLongWebMountRecord()
        let shortcut = UIHostingController(rootView: AgentBrowserTaskCompactBar(
            record: record, runSummary: nil, showsOnlyShortcut: true, onExpand: {}
        ))
        let expanded = UIHostingController(rootView: AgentBrowserTaskCard(
            record: record, showsStatus: false, onOpen: {}
        ))
        let bounds = CGSize(width: columnWidth, height: UIView.layoutFittingExpandedSize.height)
        XCTAssertLessThanOrEqual(shortcut.sizeThatFits(in: bounds).width, columnWidth + 1)
        XCTAssertLessThanOrEqual(expanded.sizeThatFits(in: bounds).width, columnWidth + 1)
    }

    func testWebMountApprovalCardFitsLongAutomationMetadataWithinChatColumn() {
        let longToken = String(repeating: "segment-without-breaks-", count: 24)
        let request = WebMountToolApprovalRequest(
            id: "approval",
            toolName: "wm_click",
            siteId: "site-\(longToken)",
            siteName: "自动化站点-\(longToken)",
            host: "example.com",
            backend: IOSWebMountBackendKind.local.rawValue,
            mcpServerName: nil,
            redactedURL: "https://example.com/\(longToken)",
            snapshotId: "snapshot-\(longToken)",
            target: "target-\(longToken)",
            action: "点击目标",
            consequence: "可能提交当前页面内容",
            screenshotRetentionWarning: nil,
            siteMemoryChanges: nil,
            siteMemoryBaseline: nil,
            requiresHumanHandoff: false,
            reason: "需要批准当前浏览器动作",
            sessionId: nil,
            runId: nil
        )
        let host = UIHostingController(rootView: WebMountToolApprovalCard(
            request: request,
            onOpenSession: nil,
            onApprove: {},
            onDeny: {}
        ))
        let fitted = host.sizeThatFits(in: CGSize(
            width: columnWidth,
            height: UIView.layoutFittingExpandedSize.height
        ))

        XCTAssertLessThanOrEqual(fitted.width, columnWidth + 1, "fitted=\(fitted)")
    }

    func testDispatchedWebMountMutationKeepsReobserveHintWithoutRenderingAsFailure() {
        let tool = UIMessagePart.Tool(
            toolCallId: "call_wm_unverified",
            toolName: "wm_click",
            input: #"{"target":"css:button","snapshot_id":"document:1"}"#,
            output: [UIMessagePart.Text(
                text: #"{"ok":true,"status":"dispatched_unverified","may_have_applied":true}"#,
                metadata: nil
            )],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )

        let model = ChatToolStepModel(tool: tool)
        XCTAssertEqual(model.state, .done)
        XCTAssertTrue(model.detail?.contains("尚未验证") == true)
    }

    private func makeLongWebMountRecord() -> IOSWebMountSessionRecord {
        let longToken = String(repeating: "segment-without-breaks-", count: 24)
        return IOSWebMountSessionRecord(
            id: "session-\(longToken)",
            siteId: "site-\(longToken)",
            siteName: "自动化站点-\(longToken)",
            title: "页面-\(longToken)",
            redactedURL: "https://example.com/\(longToken)",
            status: IOSWebMountRuntimeStatus.ready.rawValue,
            canGoBack: false,
            canGoForward: false,
            lastActivityMillis: 0,
            isCurrent: true,
            ownerConversationId: nil,
            ownerRunId: nil,
            controlOwner: .agent,
            leaseExpiresAtMillis: nil,
            persistentOptIn: false,
            needsReopen: false,
            backend: .local,
            mcpServerName: nil
        )
    }
}

@MainActor
final class ChatToolGlyphMappingTests: XCTestCase {
    @MainActor
    private final class StatusLoaderProbe {
        var responses: [[String: String]]
        private(set) var calls = 0

        init(responses: [[String: String]]) {
            self.responses = responses
        }

        func load(_ conversationHexes: [String]) async -> [String: String] {
            calls += 1
            guard !responses.isEmpty else { return [:] }
            let index = min(calls - 1, responses.count - 1)
            return responses[index]
        }
    }

    func testSubAgentNotificationRefreshesHostedCapsuleStatus() async throws {
        let probe = StatusLoaderProbe(responses: [
            ["child-ui": "running"],
            ["child-ui": "completed"]
        ])
        let tool = UIMessagePart.Tool(
            toolCallId: "subagent-ui-state",
            toolName: "spawn_agent",
            input: #"{"task_name":"browser","message":"观察页面"}"#,
            output: [UIMessagePart.Text(
                text: #"{"ok":true,"task_name":"browser","child_thread_id":"child-ui","status":"started"}"#,
                metadata: nil
            )],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let step = ChatToolStepModel(tool: tool)
        let host = UIHostingController(rootView: ChatToolTimeline(
            steps: [step],
            onTapStep: { _ in },
            subAgentRunStatusLoader: { [probe] conversationHexes in
                await probe.load(conversationHexes)
            }
        ))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 240)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()

        let loadedInitialStatus = await waitUntil(timeout: 1.0) { probe.calls >= 1 }
        XCTAssertTrue(loadedInitialStatus, "Hosted capsule must load the child's durable status on appearance")
        let initialCalls = probe.calls
        NotificationCenter.default.post(
            name: .amberChatBackgroundJobStateDidChange,
            object: IOSChatBackgroundJobStateEvent(conversationId: "child-ui")
        )
        let refreshed = await waitUntil(timeout: 1.0) { probe.calls > initialCalls }
        XCTAssertTrue(refreshed, "A matching runtime notification must refresh the hosted capsule's status")
    }

    func testFailedOrchestrationReceiptCannotApplyStaleChildRunStatus() throws {
        let tool = UIMessagePart.Tool(
            toolCallId: "orchestration-followup-failed",
            toolName: "followup_task",
            input: #"{"target":"child-old","message":"补充检查"}"#,
            output: [UIMessagePart.Text(
                text: #"{"ok":false,"recipient_thread_id":"child-old","status":"failed","error":"start_failed"}"#,
                metadata: nil
            )],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )

        let step = ChatToolStepModel(tool: tool)
        let presentation = try XCTUnwrap(step.subAgentPresentation)
        XCTAssertEqual(step.state, .failed)
        XCTAssertEqual(presentation.threadID, "child-old")
        XCTAssertFalse(presentation.hasAcceptedReceipt)
        XCTAssertFalse(step.canApplySubAgentRunStatus)
    }

    func testSubAgentRunVisualStateMapsDurableWireStatuses() {
        XCTAssertEqual(ChatSubAgentRunVisualState(rawStatus: "started"), .running)
        XCTAssertEqual(ChatSubAgentRunVisualState(rawStatus: "created"), .queued)
        XCTAssertEqual(ChatSubAgentRunVisualState(rawStatus: "WAITING_EXTERNAL"), .queued)
        XCTAssertEqual(ChatSubAgentRunVisualState(rawStatus: "running"), .running)
        XCTAssertEqual(ChatSubAgentRunVisualState(rawStatus: "COMPLETED"), .completed)
        XCTAssertEqual(ChatSubAgentRunVisualState(rawStatus: "failed"), .failed)
        XCTAssertEqual(ChatSubAgentRunVisualState(rawStatus: "cancelled"), .cancelled)
        XCTAssertEqual(ChatSubAgentRunVisualState(rawStatus: "outcome_unknown"), .unknown)
        XCTAssertEqual(ChatSubAgentRunVisualState.unknown.stepState, .failed)
        XCTAssertNil(ChatSubAgentRunVisualState(rawStatus: "none"))
        XCTAssertNil(ChatSubAgentRunVisualState(rawStatus: nil))
    }

    func testSubAgentRunVisualStateNeverShowsPendingDotForTerminalOutcome() {
        XCTAssertTrue(ChatSubAgentRunVisualState.queued.usesPendingIndicator)
        XCTAssertFalse(ChatSubAgentRunVisualState.unknown.usesPendingIndicator)
        XCTAssertFalse(ChatSubAgentRunVisualState.running.usesPendingIndicator)
        XCTAssertFalse(ChatSubAgentRunVisualState.completed.usesPendingIndicator)
        XCTAssertFalse(ChatSubAgentRunVisualState.failed.usesPendingIndicator)
        XCTAssertFalse(ChatSubAgentRunVisualState.cancelled.usesPendingIndicator)
    }

    func testSubAgentCapsuleResolvesBuiltInIdentityAndShortWorkHint() throws {
        let objective = "搜索公开资料并整理关键证据，然后交叉核对来源和时间线"
        let tool = UIMessagePart.Tool(
            toolCallId: "subagent-explorer-1",
            toolName: "subagent_dispatch",
            input: #"{"role_id":"explorer","objective":"\#(objective)"}"#,
            output: [],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )

        let step = ChatToolStepModel(tool: tool)
        let presentation = try XCTUnwrap(step.subAgentPresentation)
        XCTAssertTrue(step.isSubAgent)
        XCTAssertEqual(presentation.identity, "role:explorer")
        XCTAssertEqual(
            presentation.displayName,
            IOSAppLocalization.string("探索者", defaultValue: "探索者")
        )
        let activeStatus = IOSAppLocalization.string("进行中", defaultValue: "进行中")
        XCTAssertEqual(presentation.status, activeStatus)
        let searchTask = IOSAppLocalization.string("搜索资料", defaultValue: "搜索资料")
        XCTAssertEqual(presentation.workSummary, searchTask)
        XCTAssertEqual(presentation.statusLine, "\(activeStatus) · \(searchTask)")
    }

    func testSubAgentCapsuleKeepsDynamicNameAndIdentityAcrossCompletion() throws {
        let input = #"{"role_id":"source_checker","custom_role_name":"@来源核查","objective":"核对网页来源"}"#
        let activeTool = UIMessagePart.Tool(
            toolCallId: "subagent-dynamic-1",
            toolName: "subagent_dispatch",
            input: input,
            output: [],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let completedTool = UIMessagePart.Tool(
            toolCallId: "subagent-dynamic-1",
            toolName: "subagent_dispatch",
            input: input,
            output: [UIMessagePart.Text(
                text: #"{"ok":true,"role_id":"source_checker","role_name":"来源核查","status":"completed","summary":"已核对来源"}"#,
                metadata: nil
            )],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )

        let active = try XCTUnwrap(ChatToolStepModel(tool: activeTool).subAgentPresentation)
        let completed = try XCTUnwrap(ChatToolStepModel(tool: completedTool).subAgentPresentation)
        XCTAssertEqual(active.displayName, "来源核查")
        XCTAssertEqual(completed.displayName, active.displayName)
        XCTAssertEqual(completed.identity, active.identity)
        XCTAssertEqual(completed.status, IOSAppLocalization.string("已完成", defaultValue: "已完成"))
        XCTAssertEqual(
            completed.workSummary,
            IOSAppLocalization.string("核对来源", defaultValue: "核对来源")
        )
    }

    func testSubAgentPixelSpritesHaveTwentyFourDistinctRPGCharacters() {
        XCTAssertEqual(ChatSubAgentPixelSpriteLibrary.spriteCount, 24)
        XCTAssertEqual(
            ChatSubAgentPixelSpriteLibrary.spriteNames,
            ["勇者", "魔王", "鸟人", "猪头人", "巫师", "骑士", "骷髅", "史莱姆", "蘑菇怪", "外星人",
             "龙", "猫妖", "狐狸", "南瓜怪", "独眼巨人", "机器人", "树精", "幽灵", "石头人", "章鱼",
             "精灵", "忍者", "天使", "蝙蝠"]
        )
        let signatures = Set((0..<ChatSubAgentPixelSpriteLibrary.spriteCount).map {
            ChatSubAgentPixelSpriteLibrary.spriteSignature(for: $0)
        })
        XCTAssertEqual(signatures.count, 24, "24 款 RPG 像素角色必须是实际不同的行数据")
        for index in 0..<ChatSubAgentPixelSpriteLibrary.spriteCount {
            let rows = ChatSubAgentPixelSpriteLibrary.spriteRows(for: index)
            XCTAssertEqual(rows.count, 16)
            XCTAssertTrue(
                rows.allSatisfy { $0.utf8.count == 16 },
                "\(ChatSubAgentPixelSpriteLibrary.spriteNames[index]) 每行必须正好 16 格，缺格会让角色缺一列"
            )
        }

        let sam = ChatSubAgentPixelSpriteLibrary.spriteIndex(for: "dynamic:sam")
        let nora = ChatSubAgentPixelSpriteLibrary.spriteIndex(for: "dynamic:nora_4")
        let leo = ChatSubAgentPixelSpriteLibrary.spriteIndex(for: "dynamic:leo_4")
        XCTAssertEqual(Set([sam, nora, leo]).count, 3, "sam、nora_4、leo_4 应映射到不同 RPG 角色")
    }

    func testSubAgentSpriteRunCyclesHaveFourStepsAndMoveOffBase() {
        for index in 0..<ChatSubAgentPixelSpriteLibrary.spriteCount {
            let identity = "gallery:\(index)"
            let frames = (0..<ChatSubAgentPixelSpriteLibrary.animationStepCount).map {
                ChatSubAgentPixelSpriteLibrary.animatedLayers(
                    forSprite: index, identity: identity, step: $0
                )
            }
            XCTAssertEqual(frames.count, 4, "每个角色的运行循环固定 4 步")
            for frame in frames {
                XCTAssertFalse(frame.isEmpty)
                for layer in frame {
                    XCTAssertEqual(layer.bits.count, 16, "帧必须保持 16 行网格")
                }
            }
            let baseBits = frames[0].map(\.bits)
            XCTAssertTrue(
                frames.dropFirst().contains { $0.map(\.bits) != baseBits },
                "第 \(index) 款角色的循环至少要有一帧离开基础姿态，否则没有动感"
            )
            // 序列必须回到基础帧，收尾状态才与静态头像一致。
            XCTAssertEqual(
                ChatSubAgentPixelSpriteLibrary.stepSequence(forSprite: index).first, 0
            )
        }
    }

    func testSubAgentSpriteMotionPersonalitiesAreStable() {
        // 重装角色呼吸蹲、轻快角色跳、悬浮角色飘 —— 锁定性格表防止无意改动。
        let names = ChatSubAgentPixelSpriteLibrary.spriteNames
        let hopNames: Set = ["勇者", "鸟人", "骷髅", "猫妖", "狐狸", "精灵", "忍者"]
        let floatNames: Set = ["巫师", "外星人", "机器人", "幽灵", "章鱼", "天使", "蝙蝠"]
        for (index, name) in names.enumerated() {
            let sequence = ChatSubAgentPixelSpriteLibrary.stepSequence(forSprite: index)
            if hopNames.contains(name) {
                XCTAssertEqual(sequence, [0, 1, 2, 0], "\(name) 应为跳动循环")
            } else if floatNames.contains(name) {
                XCTAssertEqual(sequence, [0, 2, 0, 2], "\(name) 应为悬浮循环")
            } else {
                XCTAssertEqual(sequence, [0, 1, 1, 0], "\(name) 应为呼吸蹲循环")
            }
        }
        XCTAssertEqual(names.count, 24)
    }

    func testSubAgentRunCycleTempoAndPhaseVaryByIdentity() {
        let sam = "dynamic:sam"
        XCTAssertEqual(
            ChatSubAgentPixelSpriteLibrary.frameInterval(for: sam),
            ChatSubAgentPixelSpriteLibrary.frameInterval(for: sam),
            "同一身份的节奏必须确定"
        )
        XCTAssertTrue(
            (0.3...0.9).contains(ChatSubAgentPixelSpriteLibrary.frameInterval(for: sam)),
            "单帧节奏应保持在肉眼舒适区间"
        )
        XCTAssertTrue(
            (0..<ChatSubAgentPixelSpriteLibrary.animationStepCount).contains(
                ChatSubAgentPixelSpriteLibrary.animationPhase(for: sam)
            )
        )
        let phases = Set((0..<24).map {
            ChatSubAgentPixelSpriteLibrary.animationPhase(for: "dynamic:agent_\($0)")
        })
        XCTAssertEqual(phases, Set(0..<4), "相位偏移应覆盖全部 4 步，避免群体同步跳动")
    }

    func testSpawnCapsuleUsesResolvedNameAfterSiblingCollision() throws {
        let spawn = UIMessagePart.Tool(
            toolCallId: "name-collision", toolName: "spawn_agent",
            input: #"{"task_name":"alex","message":"核对来源"}"#,
            output: [UIMessagePart.Text(
                text: #"{"ok":true,"task_name":"alex_2","agent_path":"/root/alex_2","child_thread_id":"child-2","status":"started"}"#,
                metadata: nil
            )],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let presentation = try XCTUnwrap(ChatToolStepModel(tool: spawn).subAgentPresentation)
        XCTAssertEqual(
            presentation.displayName,
            ChatSubAgentPixelSpriteLibrary.spriteName(for: "dynamic:alex_2")
        )
        XCTAssertEqual(presentation.rawIdentifier, "alex_2")
        XCTAssertEqual(presentation.identity, "dynamic:alex_2")
        XCTAssertEqual(presentation.threadID, "child-2")
    }

    func testOrchestrationCapsulesMapSpawnAndFollowupStatuses() throws {
        let spawn = UIMessagePart.Tool(
            toolCallId: "orchestration-spawn-1",
            toolName: "spawn_agent",
            input: #"{"task_name":"browser","message":"观察页面并整理关键结论"}"#,
            output: [UIMessagePart.Text(
                text: #"{"ok":true,"task_name":"browser","agent_path":"/root/browser","child_thread_id":"child-1","status":"started"}"#,
                metadata: nil
            )],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let spawnStep = ChatToolStepModel(tool: spawn)
        let spawnPresentation = try XCTUnwrap(spawnStep.subAgentPresentation)
        let expectedBrowserDQName = ChatSubAgentPixelSpriteLibrary.spriteName(for: "dynamic:browser")
        XCTAssertTrue(spawnStep.isSubAgent)
        XCTAssertEqual(spawnStep.state, .done)
        XCTAssertEqual(spawnPresentation.displayName, expectedBrowserDQName)
        XCTAssertEqual(spawnPresentation.rawIdentifier, "browser")
        XCTAssertEqual(
            spawnPresentation.status,
            IOSAppLocalization.string("已启动", defaultValue: "已启动")
        )
        XCTAssertEqual(
            spawnPresentation.workSummary,
            IOSAppLocalization.string("检查网页", defaultValue: "检查网页")
        )
        XCTAssertEqual(spawnPresentation.threadID, "child-1")
        XCTAssertNotEqual(
            spawnPresentation.status,
            IOSAppLocalization.string("已完成", defaultValue: "已完成")
        )

        let followup = UIMessagePart.Tool(
            toolCallId: "orchestration-followup-1",
            toolName: "followup_task",
            input: #"{"target":"child-old","message":"补充核对登录状态"}"#,
            output: [UIMessagePart.Text(
                text: #"{"ok":true,"target":"child-1","agent_path":"/root/browser","recipient_thread_id":"child-1","status":"queued"}"#,
                metadata: nil
            )],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let followupStep = ChatToolStepModel(tool: followup)
        let followupPresentation = try XCTUnwrap(followupStep.subAgentPresentation)
        XCTAssertTrue(followupStep.isSubAgent)
        XCTAssertEqual(followupStep.state, .done)
        XCTAssertEqual(followupPresentation.displayName, expectedBrowserDQName)
        XCTAssertEqual(followupPresentation.rawIdentifier, "browser")
        XCTAssertEqual(
            followupPresentation.status,
            IOSAppLocalization.string("已排队", defaultValue: "已排队")
        )
        XCTAssertEqual(
            followupPresentation.workSummary,
            IOSAppLocalization.string("核对登录", defaultValue: "核对登录")
        )
        XCTAssertEqual(followupPresentation.threadID, "child-1")
        XCTAssertEqual(followupPresentation.identity, "dynamic:browser")
        XCTAssertTrue(followupPresentation.hasAcceptedReceipt)
    }

    func testKoboyoMarksParseToNonEmptyPaths() {
        for mark in ChatKoboyoMark.allCases {
            let bounds = mark.renderedPath.boundingRect
            XCTAssertFalse(
                bounds.isNull || bounds.isEmpty || bounds.width < 1 || bounds.height < 1,
                "\(mark.rawValue) path should parse to a drawable glyph"
            )
        }
    }

    func testVisualKindMapsKnownTools() {
        let cases: [(String, ChatToolVisualKind, ChatKoboyoMark, String)] = [
            ("search_web", .search, .solidSearch, "magnifyingglass"),
            ("scrape_web", .web, .solidGlobe, "globe"),
            ("wm_open", .webMount, .solidMonitor, "globe.badge.chevron.backward"),
            ("wm_observe", .webMountObserve, .solidEye, "globe.badge.chevron.backward"),
            ("wm_screenshot", .webMountCapture, .solidCamera, "globe.badge.chevron.backward"),
            ("workspace_file_read", .workspaceRead, .solidDocument, "doc.text"),
            ("workspace_file_write", .workspaceWrite, .solidPen, "folder"),
            ("workspace_artifact_delete", .workspaceDelete, .solidWrench, "folder"),
            ("generate_image", .image, .solidImage, "photo.on.rectangle"),
            ("ish_handoff", .terminal, .solidTerminal, "terminal"),
            ("ios_ish_execute", .terminal, .solidTerminal, "terminal"),
            ("mcp_call", .mcp, .solidPuzzle, "puzzlepiece.extension"),
            ("subagent_dispatch", .subagent, .solidUsers, "person.2.fill"),
            ("spawn_agent", .subagent, .solidUsers, "person.2.fill"),
            ("followup_task", .subagent, .solidUsers, "person.2.fill"),
            ("model_council_run", .council, .solidPeopleGroup, "person.3.sequence"),
            ("memory_tool", .memory, .solidBrain, "brain.head.profile"),
        ]
        for (name, kind, mark, systemImage) in cases {
            let resolved = ChatToolVisualKind.resolve(toolName: name)
            XCTAssertEqual(resolved, kind, name)
            XCTAssertEqual(resolved.koboyoMark, mark, name)
            XCTAssertEqual(resolved.systemImage, systemImage, name)
        }
    }

    func testStepModelUsesKoboyoMarkAndKeepsIslandSystemImage() {
        let tool = UIMessagePart.Tool(
            toolCallId: "c1",
            toolName: "search_web",
            input: #"{"query":"amber"}"#,
            output: [],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let step = ChatToolStepModel(tool: tool)
        XCTAssertEqual(step.visualKind, .search)
        XCTAssertEqual(step.koboyoMark, .solidSearch)
        XCTAssertEqual(step.systemImage, "magnifyingglass")
        XCTAssertTrue(step.visualKind.isImageTool == false)
    }

    func testTerminalOutputAnalysisInvalidatesSameIDAndPartCountWhenResultChanges() {
        func tool(output: String, approvalState: ToolApprovalState = ToolApprovalState.Auto.shared) -> UIMessagePart.Tool {
            UIMessagePart.Tool(
                toolCallId: "ssh-same-id",
                toolName: "terminal_execute",
                input: "{}",
                output: output.isEmpty ? [] : [UIMessagePart.Text(text: output, metadata: nil)],
                approvalState: approvalState,
                streamIndex: nil,
                metadata: nil
            )
        }

        let runningOutput = #"{"status":"running","stdout":"still working"}"#
        let completedOutput = #"{"status":"completed","stdout":"done"}"#
        let running = ChatToolOutputFormatter.analysis(for: tool(output: runningOutput).output)
        let completed = ChatToolOutputFormatter.analysis(for: tool(output: completedOutput).output)

        XCTAssertNil(running.failureReason)
        XCTAssertEqual(running.firstJSONObject?["status"] as? String, "running")
        XCTAssertEqual(completed.firstJSONObject?["status"] as? String, "completed")
        XCTAssertNotEqual(running.joinedText, completed.joinedText)
        XCTAssertEqual(ChatToolStepModel(tool: tool(output: runningOutput)).state, .active)
        XCTAssertEqual(ChatToolStepModel(tool: tool(output: completedOutput)).state, .done)

        // Approval is part of the KMP Tool snapshot, but this output analysis
        // intentionally does not cache a whole step model. A pending tool keeps
        // its current active state while a later replacement can still update
        // the output projection independently.
        XCTAssertEqual(
            ChatToolStepModel(tool: tool(output: "", approvalState: ToolApprovalState.Pending.shared)).state,
            .active
        )
    }

    func testToolOutputAnalysisReusesParsedResultWithoutChangingFailureContract() {
        let output: [UIMessagePart] = [
            UIMessagePart.Text(
                text: #"{"ok":false,"error":"ssh failed","status":"failed"}"#,
                metadata: nil
            ),
            UIMessagePart.Text(text: "retry reminder", metadata: nil)
        ]

        let first = ChatToolOutputFormatter.analysis(for: output)
        let second = ChatToolOutputFormatter.analysis(for: output)
        XCTAssertTrue(first === second, "重复读取相同输出必须复用已解析对象")
        XCTAssertEqual(first.failureReason, "ssh failed")
        XCTAssertEqual(second.failureReason, first.failureReason)
        XCTAssertEqual(second.firstJSONObject?["status"] as? String, "failed")
        XCTAssertEqual(ChatToolOutputFormatter.failureReason(from: output), "ssh failed")
    }

    func testToolOutputAnalysisKeepsLargeToolWorkingSetWarm() {
        let tools = (0..<384).map { index in
            UIMessagePart.Tool(
                toolCallId: "ssh-batch-\(index)",
                toolName: "terminal_execute",
                input: "{}",
                output: [UIMessagePart.Text(
                    text: #"{"status":"completed","stdout":"done-\#(index)"}"#,
                    metadata: nil
                )],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )
        }

        let firstPass = tools.map { ChatToolOutputFormatter.analysis(for: $0) }
        let secondPass = tools.map { ChatToolOutputFormatter.analysis(for: $0) }
        XCTAssertEqual(firstPass.count, 384)
        XCTAssertEqual(secondPass.count, firstPass.count)
        XCTAssertTrue(zip(firstPass, secondPass).allSatisfy { $0 === $1 },
            "整个工具工作集必须命中缓存，逐个重新解析会让此断言失败")
        XCTAssertTrue(secondPass.allSatisfy { $0.firstJSONObject?["status"] as? String == "completed" })
        XCTAssertTrue(secondPass.allSatisfy { $0.failureReason == nil })
    }

    func testImageToolVisualKindFlagsIslandImageKind() {
        XCTAssertTrue(ChatToolVisualKind.image.isImageTool)
        XCTAssertEqual(ChatToolVisualKind.image.activeIslandTint, .green)
        XCTAssertEqual(ChatToolVisualKind.search.activeIslandTint, .cyan)
    }

    private func waitUntil(
        timeout: TimeInterval,
        condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

}

/// Phone-step group header: same capsule metrics as tool rows, one fixed height
/// across live/finished/attention/step-count changes, never wider than the column.
@MainActor
final class ChatPhoneToolGroupHeaderLayoutTests: XCTestCase {
    private let columnWidth: CGFloat = 393 - ChatLayout.contentHorizontalInset * 2

    private func summary(
        steps: Int,
        lastResult: String? = #"{"outcome":"completed","verification":{"status":"satisfied"}}"#,
        approval: ToolApprovalState = ToolApprovalState.Auto.shared,
        generating: Bool = false,
        expanded: Bool = false
    ) throws -> ChatPhoneToolGroupSummary {
        var messages: [UIMessage] = [UIMessage.companion.user(prompt: "go")]
        for index in 0..<steps {
            let isLast = index == steps - 1
            let output = isLast ? lastResult : #"{"outcome":"completed"}"#
            let tool = UIMessagePart.Tool(toolCallId: "h\(index)", toolName: isLast ? "phone_observe" : "phone_act",
                input: "{}", output: output.map { [UIMessagePart.Text(text: $0, metadata: nil)] } ?? [],
                approvalState: isLast ? approval : ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
            messages.append(UIMessage(id: KotlinUuid.companion.random(), role: MessageRole.assistant, parts: [tool],
                annotations: [], createdAt: chatNowLocalDateTime(), finishedAt: chatNowLocalDateTime(),
                modelId: nil, usage: nil, translation: nil))
        }
        let projection = NativeTimelineProjector.build(messages: messages, event: .toolResultAppended,
            isGenerationActive: generating,
            expandedPhoneToolGroupIDs: expanded ? [ChatMessageProjector.messageId(for: messages[1])] : [])
        return try XCTUnwrap(projection.entries.compactMap { $0.phoneToolGroup?.headSummary }.first)
    }

    private func fittedSize(_ summary: ChatPhoneToolGroupSummary, width: CGFloat? = nil,
                            type: DynamicTypeSize = .large) -> CGSize {
        let host = UIHostingController(rootView: ChatPhoneToolGroupHeader(summary: summary)
            .environment(\.dynamicTypeSize, type))
        return host.sizeThatFits(in: CGSize(width: width ?? columnWidth, height: UIView.layoutFittingExpandedSize.height))
    }

    func testHeaderKeepsToolRowHeightAcrossStates() throws {
        let variants = [
            try summary(steps: 1),
            try summary(steps: 140),
            try summary(steps: 3, lastResult: nil, generating: true),
            try summary(steps: 3, lastResult: nil, approval: ToolApprovalState.Pending.shared, generating: true),
            try summary(steps: 3, lastResult: #"{"status":"unknown","outcome":"unknown"}"#),
            try summary(steps: 3, lastResult: #"{"ok":false,"error":"no element"}"#),
            try summary(steps: 3, expanded: true)
        ]
        for variant in variants {
            let size = fittedSize(variant)
            XCTAssertEqual(size.height, 44, accuracy: 0.5, "header must match the 44pt tool row (\(variant.stepCount) steps)")
            XCTAssertLessThanOrEqual(size.width, columnWidth + 0.5)
        }
    }

    func testHeaderFitsNarrowAccessibilityWidth() throws {
        let width = 320 - ChatLayout.contentHorizontalInset * 2
        for variant in [try summary(steps: 12), try summary(steps: 12, lastResult: nil, generating: true),
                        try summary(steps: 12, lastResult: #"{"status":"unknown","outcome":"unknown"}"#)] {
            let size = fittedSize(variant, width: width, type: .accessibility3)
            XCTAssertLessThanOrEqual(size.width, width + 0.5)
            XCTAssertGreaterThanOrEqual(size.height, 44)
            // Stacked lines, not one glyph per line: a handful of AX3 lines at most.
            XCTAssertLessThanOrEqual(size.height, 260, "AX3 header must stack lines instead of squeezing the detail")
        }
        // Step count growth during a live run must not relayout the header.
        XCTAssertEqual(
            fittedSize(try summary(steps: 12, lastResult: nil, generating: true), width: width, type: .accessibility3).height,
            fittedSize(try summary(steps: 13, lastResult: nil, generating: true), width: width, type: .accessibility3).height,
            accuracy: 0.5
        )
    }

    func testCaptureHeaderVariants() async throws {
        let languageKey = IOSAppLanguagePreference.defaultsKey
        let previousLanguage = UserDefaults.standard.object(forKey: languageKey)
        UserDefaults.standard.set("zh-Hans", forKey: languageKey)
        defer {
            if let previousLanguage { UserDefaults.standard.set(previousLanguage, forKey: languageKey) }
            else { UserDefaults.standard.removeObject(forKey: languageKey) }
        }
        let tool = UIMessagePart.Tool(toolCallId: "cap", toolName: "phone_act", input: "{}",
            output: [UIMessagePart.Text(text: #"{"outcome":"completed"}"#, metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        let summaries = [
            try summary(steps: 87),
            try summary(steps: 5, lastResult: nil, generating: true),
            try summary(steps: 5, lastResult: nil, approval: ToolApprovalState.Pending.shared, generating: true),
            try summary(steps: 5, lastResult: #"{"status":"unknown","outcome":"unknown"}"#),
            try summary(steps: 5, expanded: true)
        ]
        let view = VStack(alignment: .leading, spacing: ChatLayout.assistantPartSpacing) {
            ForEach(Array(summaries.enumerated()), id: \.offset) { _, item in
                ChatPhoneToolGroupHeader(summary: item)
            }
            ChatToolTimeline(steps: [ChatToolStepModel(tool: tool)], onTapStep: { _ in })
        }
        .padding(ChatLayout.contentHorizontalInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(AmberTheme.background)
        for (name, type, size) in [("phone-group-headers", DynamicTypeSize.large, CGSize(width: 393, height: 360)),
                                   ("phone-group-headers-narrow-AX3", .accessibility3, CGSize(width: 320, height: 1500))] {
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let previous = scene.windows.first(where: \.isKeyWindow)
            let window = UIWindow(windowScene: scene)
            let host = UIHostingController(rootView: view.environment(\.dynamicTypeSize, type))
            window.rootViewController = host
            window.frame = CGRect(origin: .zero, size: size)
            window.overrideUserInterfaceStyle = .light
            window.makeKeyAndVisible()
            host.view.frame = window.bounds
            try await Task.sleep(for: .milliseconds(350))
            host.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(size: size).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            if let data = image.pngData() {
                try? data.write(to: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(name).png"))
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
    }
}

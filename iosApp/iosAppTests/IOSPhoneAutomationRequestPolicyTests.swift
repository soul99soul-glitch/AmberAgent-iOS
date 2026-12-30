import XCTest
@preconcurrency import Shared
@testable import iosApp

final class IOSPhoneAutomationRequestPolicyTests: XCTestCase {
    private typealias F = IOSChatForegroundFixtures

    func testAutomationRouteRequiresLatestCompletedToolOutputAndCompatibleInput() {
        func tool(_ name: String, _ result: String?) -> UIMessagePart.Tool {
            UIMessagePart.Tool(toolCallId: name, toolName: name, input: "{}",
                output: result.map { [UIMessagePart.Text(text: $0, metadata: nil)] } ?? [],
                approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        }
        let observation = tool("phone_observe", "{}")
        let phone = F.assistantMessage(parts: [observation])
        XCTAssertTrue(AutomationModelRoute.continuesAutomation([phone]))
        XCTAssertFalse(AutomationModelRoute.continuesAutomation([phone, F.userMessage("phone_observe")]))
        XCTAssertFalse(AutomationModelRoute.continuesAutomation([F.assistantMessage(parts: [tool("wm_click", nil)])]))
        XCTAssertFalse(AutomationModelRoute.continuesAutomation([F.assistantMessage(parts: [observation, tool("read_page", "{}")])]))
        let handback = tool("wm_run_goal", #"{"status":"handback"}"#)
        XCTAssertTrue(AutomationModelRoute.continuesAutomation([F.assistantMessage(parts: [handback])]))
        let verified = tool("phone_run_goal", #"{"status":"handback","reason_code":"goal_reached"}"#)
        XCTAssertFalse(AutomationModelRoute.continuesAutomation([F.assistantMessage(parts: [verified])]))
        let model = F.makeParams(toolNames: []).model
        let image = UIMessagePart.Image(url: "fixture", metadata: nil)
        let screenshot = PromptTranscript.shared.doCopyTool(tool: observation, input: "{}", output: [image])
        XCTAssertTrue(AutomationModelRoute.accepts([phone], model: model))
        XCTAssertFalse(AutomationModelRoute.accepts([F.assistantMessage(parts: [screenshot])], model: model))
    }

    func testPlanningIsRequestOnlyAndReplacesOnlyItsOwnSection() {
        let ordinary = F.userMessage("Help with this exercise")
        let unrelated = PromptTranscript.shared.sectionMessage(name: "memory", text: "retained")
        let old = PromptTranscript.shared.sectionMessage(name: "phone_execution", text: "old policy")
        let canonical = [unrelated, ordinary]
        let once = IOSPhoneAutomationRequestPolicy.requestMessages(canonical, tools: IOSPhoneControlToolCatalog.declarations)
        let twice = IOSPhoneAutomationRequestPolicy.requestMessages([old] + once, tools: IOSPhoneControlToolCatalog.declarations)
        XCTAssertEqual(canonical.count, 2)
        XCTAssertFalse(canonical.contains(where: IOSPhoneAutomationRequestPolicy.isPlanningMessage))
        XCTAssertEqual(twice.filter(IOSPhoneAutomationRequestPolicy.isPlanningMessage).count, 1)
        XCTAssertEqual(twice.dropFirst().map(\.id), canonical.map(\.id))
        XCTAssertTrue(twice.first?.toText().contains("phone_run_flow") == true)
        XCTAssertFalse(twice.first?.toText().contains("word chips") == true)
        XCTAssertFalse(twice.first?.toText().contains("For an exercise") == true)
        XCTAssertFalse(twice.first?.toText().contains("wrong feedback") == true)
        XCTAssertFalse(IOSPhoneAutomationRequestPolicy.flowPlanningPrompt.contains("For an exercise"))
        XCTAssertFalse(IOSPhoneAutomationRequestPolicy.flowPlanningPrompt.contains("wrong feedback"))
    }

    func testPresentationGuidanceOnlyUsesAvailableToolsAndSurvivesCoalescedCleanup() {
        let tools = IOSPhoneControlToolCatalog.declarations
        let message = F.userMessage("盯着内容变化，抓到后分析")
        let newRequest = IOSPhoneAutomationRequestPolicy.requestMessages([message], tools: tools)
        XCTAssertTrue(newRequest.first?.toText().contains("phone_launch_app using only bundle_id") == true)
        XCTAssertTrue(newRequest.first?.toText().contains(IOSPhoneAutomationRequestPolicy.presentationPrompt) == true)
        let merged = ChatRuntimeContextBuilder.coalescingSystemMessages(newRequest)
        let frozen = IOSPhoneAutomationRequestPolicy.requestMessages(merged,
            tools: tools.filter { !["phone_return_to_amber", "phone_clipboard", "phone_system", "phone_launch_app"].contains($0.name) })
        XCTAssertFalse(frozen.contains { $0.toText().contains("phone_return_to_amber") })
        XCTAssertFalse(frozen.contains { $0.toText().contains("phone_launch_app") })
        XCTAssertTrue(frozen.first?.toText().contains(IOSPhoneAutomationRequestPolicy.planningPrompt) == true)
        let final = IOSPhoneAutomationRequestPolicy.requestMessages(merged, tools: [])
        XCTAssertEqual(final.map(\.id), [message.id])
    }

    func testFrozenCatalogWithoutFlowAndFinalSummaryRemoveStaleGuidance() {
        let old = PromptTranscript.shared.sectionMessage(name: "phone_execution", text: "old policy")
        let user = F.userMessage("hello")
        for tools in [[], IOSPhoneControlToolCatalog.declarations.filter { $0.name != "phone_run_flow" }] {
            let result = IOSPhoneAutomationRequestPolicy.requestMessages([old, user], tools: tools)
            XCTAssertEqual(result.map(\.id), [user.id])
        }
    }

    func testCoalescedBackgroundHandoffDoesNotDuplicatePlanningOrLoseOtherContext() {
        let other = PromptTranscript.shared.sectionMessage(name: "memory", text: "retained memory")
        let user = F.userMessage("exercise")
        var messages = [other, user]
        for _ in 0..<3 {
            messages = ChatRuntimeContextBuilder.coalescingSystemMessages(
                IOSPhoneAutomationRequestPolicy.requestMessages(messages, tools: IOSPhoneControlToolCatalog.declarations))
            let system = messages.filter { $0.role == .system }.map { $0.toText() }.joined()
            XCTAssertEqual(system.components(separatedBy: IOSPhoneAutomationRequestPolicy.planningPrompt).count - 1, 1)
            XCTAssertTrue(system.contains("retained memory"))
        }
        let summary = IOSPhoneAutomationRequestPolicy.requestMessages(messages, tools: [])
        XCTAssertFalse(summary.contains { $0.toText().contains(IOSPhoneAutomationRequestPolicy.planningPrompt) })
        XCTAssertTrue(summary.contains { $0.toText().contains("retained memory") })
        XCTAssertEqual(summary.last?.id, user.id)
    }

    func testDecisionPreferencePrioritizesGoalOnlyWithinVisibleToolsAndCleansUpOnFallback() {
        let params = Self.params()
        var settings = IOSJevSettings()
        settings.setPinnedModelVersion("jev-phone-fixture-v1")
        settings.setMode(.active, for: .phoneActions)
        let active = IOSPhoneDriverRoute(preferred: .decisionFirst, settings: settings, keyConfigured: true,
                                         coordinator: (nil, false))
        let decision = IOSPhoneAutomationRequestPolicy.projectTools(params, route: active)
        XCTAssertEqual(decision.tools.first?.name, "phone_run_goal")
        XCTAssertEqual(decision.tools.map(\.name).sorted(), params.tools.map(\.name).sorted())
        let planned = IOSPhoneAutomationRequestPolicy.requestMessages(
            [F.userMessage("帮我搜索")], tools: decision.tools, decisionFirst: true)
        XCTAssertTrue(planned.first?.toText().contains("goal_reached") == true)
        let cooldown = IOSPhoneDriverRoute(preferred: .decisionFirst, settings: settings, keyConfigured: true,
                                           coordinator: (5, false))
        let fallback = IOSPhoneAutomationRequestPolicy.projectTools(params, route: cooldown)
        XCTAssertEqual(fallback.tools.map(\.name), params.tools.map(\.name).filter { $0 != "phone_run_goal" })
        XCTAssertTrue(IOSPhoneAutomationRequestPolicy.projectTools(fallback, route: active) === fallback)
        let merged = ChatRuntimeContextBuilder.coalescingSystemMessages(planned)
        let replanned = IOSPhoneAutomationRequestPolicy.requestMessages(merged, tools: fallback.tools)
        XCTAssertTrue(replanned.first?.toText().contains("phone_run_flow") == true)
        XCTAssertFalse(replanned.contains { $0.toText().contains("goal_reached") })
    }

    func testOnlyImmediateLoopHandbackRestoresDefaultReasoning() {
        let params = Self.params()
        let provider = F.makeProviderSetting()
        func level(_ messages: [UIMessage]) -> ReasoningLevel {
            IOSPhoneAutomationRequestPolicy.requestParams(
                params, provider: provider, automaticReasoning: true,
                activePhoneSession: true, messages: messages).reasoningLevel
        }
        func receipt(_ reason: String) -> UIMessage {
            F.assistantMessage(parts: [UIMessagePart.Tool(
                toolCallId: "goal", toolName: "phone_run_goal", input: "{}",
                output: [UIMessagePart.Text(text: #"{"status":"handback","reason_code":"\#(reason)"}"#, metadata: nil)],
                approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)])
        }
        for reason in ["loop_detected", "oscillation"] {
            let handback = receipt(reason)
            XCTAssertEqual(level([handback]), .high)
            XCTAssertEqual(level([handback, receipt("completed")]), .low)
            XCTAssertEqual(level([handback, F.userMessage("oscillation")]), .low)
        }
    }

    func testAutomaticReasoningLowersActivePhoneRequestsOnly() {
        let provider = F.makeProviderSetting()
        for chosen in [ReasoningLevel.high, .xhigh, .auto_, .medium] {
            let params = Self.params(reasoning: chosen)
            let active = IOSPhoneAutomationRequestPolicy.requestParams(
                params, provider: provider, automaticReasoning: true, activePhoneSession: true)
            XCTAssertEqual(active.reasoningLevel, .low)
            XCTAssertEqual(params.reasoningLevel, chosen)
            XCTAssertTrue(IOSPhoneAutomationRequestPolicy.requestParams(
                params, provider: provider, automaticReasoning: true, activePhoneSession: false) === params)
        }

        let flowOnlyTools = IOSPhoneControlToolCatalog.declarations.filter { $0.name == "phone_run_flow" }
        let flowParams = Self.params(reasoning: .high, tools: flowOnlyTools)
        let loweredFlow = IOSPhoneAutomationRequestPolicy.requestParams(
            flowParams, provider: provider, automaticReasoning: true, activePhoneSession: true)
        XCTAssertEqual(loweredFlow.reasoningLevel, .low)
        XCTAssertEqual(loweredFlow.model.id, flowParams.model.id)
        XCTAssertEqual(loweredFlow.temperature, flowParams.temperature)
        XCTAssertEqual(loweredFlow.topP, flowParams.topP)
        XCTAssertEqual(loweredFlow.maxTokens, flowParams.maxTokens)
        XCTAssertEqual(loweredFlow.tools.map(\.name), flowParams.tools.map(\.name))
        XCTAssertEqual(loweredFlow.customHeaders.map(\.value), flowParams.customHeaders.map(\.value))
        XCTAssertEqual(loweredFlow.customBody.count, flowParams.customBody.count)
        XCTAssertTrue(zip(loweredFlow.customBody, flowParams.customBody).allSatisfy { $0 === $1 })
        XCTAssertEqual(flowParams.reasoningLevel, .high)
    }

    func testExplicitReasoningAndUnsupportedOrUnavailableModelsStayUnchanged() {
        let provider = F.makeProviderSetting()
        for level in [ReasoningLevel.high, .max, .low, .off] {
            let params = Self.params(reasoning: level)
            XCTAssertTrue(IOSPhoneAutomationRequestPolicy.requestParams(
                params, provider: provider, automaticReasoning: false, activePhoneSession: true) === params)
        }
        for params in [Self.params(modelID: "deepseek-chat"), Self.params(abilities: []), Self.params(tools: [])] {
            XCTAssertTrue(IOSPhoneAutomationRequestPolicy.requestParams(
                params, provider: provider, automaticReasoning: true, activePhoneSession: true) === params)
        }
        let off = Self.params(reasoning: .off)
        XCTAssertTrue(IOSPhoneAutomationRequestPolicy.requestParams(
            off, provider: provider, automaticReasoning: true, activePhoneSession: true) === off)
    }

    static func params(
        modelID: String = "deepseek-flash", reasoning: ReasoningLevel = .high,
        abilities: [ModelAbility] = [.tool, .reasoning], tools: [Tool] = IOSPhoneControlToolCatalog.declarations
    ) -> TextGenerationParams {
        let model = Model(
            modelId: modelID, displayName: modelID, id: KotlinUuid.companion.random(), type: .chat,
            customHeaders: [], customBodies: [], inputModalities: [], outputModalities: [],
            abilities: abilities, tools: Set<BuiltInTools>(), contextWindowTokens: nil, providerOverwrite: nil)
        return TextGenerationParams(
            model: model, temperature: KotlinFloat(value: 0.2), topP: KotlinFloat(value: 0.9),
            maxTokens: KotlinInt(value: 1024), tools: tools, reasoningLevel: reasoning,
            customHeaders: [CustomHeader(name: "X-Test", value: "retained")],
            customBody: [CustomBody(key: "reasoning_effort", value: Kotlinx_serialization_jsonJson.companion.parseToJsonElement(string: "\"max\""))])
    }
}

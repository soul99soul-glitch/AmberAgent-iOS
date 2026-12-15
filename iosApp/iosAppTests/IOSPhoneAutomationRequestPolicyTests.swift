import XCTest
@preconcurrency import Shared
@testable import iosApp

final class IOSPhoneAutomationRequestPolicyTests: XCTestCase {
    private typealias F = IOSChatForegroundFixtures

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

    func testActivePhoneSessionPreservesUserReasoningAndOnlyLowersForDeterministicFlowOrExplicitLowLatency() {
        let provider = F.makeProviderSetting()
        for chosen in [ReasoningLevel.high, .xhigh, .auto_, .medium] {
            let params = Self.params(reasoning: chosen)
            let unchanged = IOSPhoneAutomationRequestPolicy.requestParams(
                params, provider: provider, automaticReasoning: true, activePhoneSession: true)
            XCTAssertTrue(unchanged === params, "General active phone session must preserve user reasoning \(chosen.name)")
            XCTAssertEqual(unchanged.reasoningLevel, chosen)
        }

        // Narrow exception 1: pure deterministic phone_run_flow batch only.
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

        // Narrow exception 2: user explicitly enabled low-latency mode.
        let generalParams = Self.params(reasoning: .high)
        let explicitLowLatency = IOSPhoneAutomationRequestPolicy.requestParams(
            generalParams, provider: provider, automaticReasoning: false, activePhoneSession: true,
            explicitLowLatencyMode: true)
        XCTAssertEqual(explicitLowLatency.reasoningLevel, .low)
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
                params, provider: provider, automaticReasoning: true, activePhoneSession: true,
                explicitLowLatencyMode: true) === params)
        }
        let off = Self.params(reasoning: .off)
        XCTAssertTrue(IOSPhoneAutomationRequestPolicy.requestParams(
            off, provider: provider, automaticReasoning: true, activePhoneSession: true,
            explicitLowLatencyMode: true) === off)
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

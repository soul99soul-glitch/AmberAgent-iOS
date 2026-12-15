import XCTest
@preconcurrency import Shared
@testable import iosApp

/// I-5 (可解释终态 / 打转守护) coverage: see
/// `docs/IOS_AGENT_HARDENING_PLAN_2026-07-29.md` §W5. Two layers, mirroring
/// `IOSToolArgumentsFailClosedTests`' style (own self-contained fixtures):
///
///  1. `IOSToolLoopGuard` itself — pure signature counting, in isolation from
///     any engine/coordinator plumbing.
///  2. `IOSAgentToolEngine.run`/`executeBatch` — the engine is the shared
///     wiring point for SubAgent / background-handoff / Novel, so proving the
///     guard trips correctly there backs all three callers at once. The
///     `ChatRunKernelAdapter` (foreground) wiring reuses the exact same
///     `IOSToolLoopGuard` type and the same `appendingToolLoopReminder`
///     helper tested in layer 1/pure form below; constructing a full
///     `ChatKernelRunHost` run in a unit test would require the same
///     heavyweight bindings/dependencies scaffolding `ChatKernelRunHost`
///     itself has no dedicated unit test target for elsewhere in this suite,
///     so its wiring correctness is backed by these two layers plus manual
///     code reading rather than a third, coordinator-level test here.
final class IOSToolLoopGuardTests: XCTestCase {

    // MARK: - Layer 1: IOSToolLoopGuard pure signature counting

    func testFirstCallProceeds() {
        var guardian = IOSToolLoopGuard()
        XCTAssertEqual(guardian.check(toolName: "search", input: "{\"query\":\"a\"}"), .proceed)
    }

    func testSecondIdenticalCallReminds() {
        var guardian = IOSToolLoopGuard()
        _ = guardian.check(toolName: "search", input: "{\"query\":\"a\"}")
        let verdict = guardian.check(toolName: "search", input: "{\"query\":\"a\"}")
        guard case .proceedAndRemind(let reminder) = verdict else {
            return XCTFail("Expected proceedAndRemind on the 2nd identical call, got \(verdict)")
        }
        XCTAssertFalse(reminder.isEmpty)
    }

    func testThirdIdenticalWriteCallStops() {
        var guardian = IOSToolLoopGuard()
        _ = guardian.check(toolName: "workspace_write", input: "{\"path\":\"a.txt\",\"content\":\"1\"}")
        _ = guardian.check(toolName: "workspace_write", input: "{\"path\":\"a.txt\",\"content\":\"1\"}")
        let verdict = guardian.check(toolName: "workspace_write", input: "{\"path\":\"a.txt\",\"content\":\"1\"}")
        guard case .stop(let reason) = verdict else {
            return XCTFail("Expected hard stop on the 3rd identical write call, got \(verdict)")
        }
        XCTAssertTrue(reason.contains("workspace_write"), "stop reason should name the tool, was: \(reason)")
    }

    func testFourthAndBeyondIdenticalWriteCallsAlsoStop() {
        var guardian = IOSToolLoopGuard()
        for _ in 0..<3 {
            _ = guardian.check(toolName: "workspace_write", input: "{\"path\":\"a.txt\"}")
        }
        let verdict = guardian.check(toolName: "workspace_write", input: "{\"path\":\"a.txt\"}")
        guard case .stop = verdict else {
            return XCTFail("Expected stop to persist past the 3rd write repeat, got \(verdict)")
        }
    }

    func testDynamicReadOnlyWithChangingOutputNeverRejectsOrStops() {
        var guardian = IOSToolLoopGuard()
        for step in 1...6 {
            let verdict = guardian.check(toolName: "phone_observe", input: #"{"session":"s1"}"#)
            XCTAssertEqual(verdict, .proceed, "Changing read-only observation output at step \(step) must keep proceeding")
            let reminder = guardian.recordResult(
                toolName: "phone_observe",
                input: #"{"session":"s1"}"#,
                outputParts: [UIMessagePart.Text(text: #"{"screen":"step-\#(step)","timestamp":\#(step * 1000)}"#, metadata: nil)]
            )
            XCTAssertNil(reminder, "Progressing output must not emit stagnation reminder")
        }
    }

    func testDynamicReadOnlyWithUnchangedOutputRejectsSingleAt3And4ThenStopsAt5() {
        var guardian = IOSToolLoopGuard()
        // Call 1: executes, records baseline effective hash (volatile timestamp ignored).
        XCTAssertEqual(guardian.check(toolName: "phone_observe", input: #"{"session":"s1"}"#), .proceed)
        XCTAssertNil(guardian.recordResult(
            toolName: "phone_observe",
            input: #"{"session":"s1"}"#,
            outputParts: [UIMessagePart.Text(text: #"{"screen":"same","timestamp":1000}"#, metadata: nil)]
        ))
        // Call 2: executes, returns same effective content (only timestamp changed) -> returns reminder.
        XCTAssertEqual(guardian.check(toolName: "phone_observe", input: #"{"session":"s1"}"#), .proceed)
        let reminder = guardian.recordResult(
            toolName: "phone_observe",
            input: #"{"session":"s1"}"#,
            outputParts: [UIMessagePart.Text(text: #"{"screen":"same","timestamp":2000}"#, metadata: nil)]
        )
        XCTAssertEqual(reminder, IOSToolLoopGuard.reminderText)
        // Call 3: soft single rejection (does not kill batch or whole run).
        guard case .rejectSingle(let reason3) = guardian.check(toolName: "phone_observe", input: #"{"session":"s1"}"#) else {
            return XCTFail("Expected rejectSingle on 3rd stagnant read-only observation")
        }
        XCTAssertTrue(reason3.contains("phone_observe"))
        // Call 4: still soft single rejection.
        guard case .rejectSingle = guardian.check(toolName: "phone_observe", input: #"{"session":"s1"}"#) else {
            return XCTFail("Expected rejectSingle on 4th stagnant read-only observation")
        }
        // Call 5: 5 consecutive no-progress repeats -> hard stop.
        guard case .stop(let reason5) = guardian.check(toolName: "phone_observe", input: #"{"session":"s1"}"#) else {
            return XCTFail("Expected hard stop on 5th consecutive stagnant read-only observation")
        }
        XCTAssertTrue(reason5.contains("phone_observe"))
    }

    func testDifferentArgumentsDoNotTriggerRemindOrStop() {
        var guardian = IOSToolLoopGuard()
        _ = guardian.check(toolName: "search", input: "{\"query\":\"a\"}")
        _ = guardian.check(toolName: "search", input: "{\"query\":\"b\"}")
        let verdict = guardian.check(toolName: "search", input: "{\"query\":\"c\"}")
        XCTAssertEqual(verdict, .proceed, "distinct arguments must never be treated as repeats")
    }

    func testDifferentToolsWithSameArgumentsDoNotTrigger() {
        var guardian = IOSToolLoopGuard()
        _ = guardian.check(toolName: "search", input: "{\"query\":\"a\"}")
        let verdict = guardian.check(toolName: "scrape_web", input: "{\"query\":\"a\"}")
        XCTAssertEqual(verdict, .proceed, "same arguments under a different tool name must not count as a repeat")
    }

    func testSemanticallyIdenticalJSONObjectFormattingCountsAsTheSameSignature() {
        var guardian = IOSToolLoopGuard()
        XCTAssertEqual(
            guardian.check(toolName: "workspace_write", input: #"{"path":"a","limit":3}"#),
            .proceed
        )
        guard case .proceedAndRemind = guardian.check(
            toolName: "workspace_write",
            input: #"{ "limit" : 3, "path" : "a" }"#
        ) else {
            return XCTFail("JSON whitespace and key order must not bypass the second-call reminder")
        }
        guard case .stop = guardian.check(
            toolName: "workspace_write",
            input: #"{"limit":3,"path":"a"}"#
        ) else {
            return XCTFail("semantically identical JSON must stop on the third write call")
        }
    }

    func testInterleavedCallsResetConsecutiveRepeatCount() {
        var guardian = IOSToolLoopGuard()
        // A, B, A, B, A is not a stationary loop. This is the exact shape of
        // WebMount's observe -> mutate -> observe workflow: observe keeps the
        // same session_id while the intervening mutation changes page state.
        XCTAssertEqual(guardian.check(toolName: "search", input: "a"), .proceed)
        XCTAssertEqual(guardian.check(toolName: "search", input: "b"), .proceed)
        XCTAssertEqual(guardian.check(toolName: "search", input: "a"), .proceed)
        XCTAssertEqual(guardian.check(toolName: "search", input: "b"), .proceed)
        XCTAssertEqual(guardian.check(toolName: "search", input: "a"), .proceed)
    }

    // MARK: - Layer 1b: appendingToolLoopReminder (pure append-not-replace helper)

    private func toolPart(toolCallId: String, toolName: String, input: String, output: [UIMessagePart] = []) -> UIMessagePart.Tool {
        UIMessagePart.Tool(
            toolCallId: toolCallId,
            toolName: toolName,
            input: input,
            output: output,
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
    }

    private func message(role: MessageRole, parts: [UIMessagePart]) -> UIMessage {
        UIMessage(
            id: KotlinUuid.companion.random(),
            role: role,
            parts: parts,
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
    }

    func testAppendingToolLoopReminderAppendsWithoutReplacingOriginalOutput() {
        let original = toolPart(
            toolCallId: "tc-1",
            toolName: "search",
            input: "{\"query\":\"a\"}",
            output: [UIMessagePart.Text(text: "{\"ok\":true}", metadata: nil)]
        )
        let messages = [message(role: MessageRole.assistant, parts: [original])]

        let result = appendingToolLoopReminder("please stop repeating", toToolCallId: "tc-1", in: messages)

        guard let updated = result.first?.parts.first as? UIMessagePart.Tool else {
            return XCTFail("Expected the tool part to survive")
        }
        XCTAssertEqual(updated.output.count, 2, "reminder must be appended, not replace the original output")
        XCTAssertEqual((updated.output.first as? UIMessagePart.Text)?.text, "{\"ok\":true}")
        XCTAssertEqual((updated.output.last as? UIMessagePart.Text)?.text, "please stop repeating")
    }

    func testAppendingToolLoopReminderLeavesOtherToolCallsUntouched() {
        let target = toolPart(toolCallId: "tc-1", toolName: "search", input: "a", output: [UIMessagePart.Text(text: "r1", metadata: nil)])
        let other = toolPart(toolCallId: "tc-2", toolName: "search", input: "b", output: [UIMessagePart.Text(text: "r2", metadata: nil)])
        let messages = [message(role: MessageRole.assistant, parts: [target, other])]

        let result = appendingToolLoopReminder("reminder", toToolCallId: "tc-1", in: messages)
        let parts = result.first?.parts.compactMap { $0 as? UIMessagePart.Tool } ?? []

        XCTAssertEqual(parts.first(where: { $0.toolCallId == "tc-2" })?.output.count, 1, "untouched tool call must keep its original output count")
    }

    // MARK: - Layer 2: IOSAgentToolEngine integration

    private func makeProviderSetting() -> ProviderSetting.OpenAI {
        ProviderSetting.OpenAI(
            id: KotlinUuid.companion.random(),
            enabled: true,
            name: "loop-guard-test",
            models: [],
            balanceOption: BalanceOption(enabled: false, apiPath: "", resultPath: ""),
            builtIn: false,
            descriptionText: nil,
            shortDescriptionText: nil,
            apiKey: "sk-test",
            baseUrl: "https://example.test",
            chatCompletionsPath: "/chat/completions",
            useResponseApi: false,
            authMode: OpenAIAuthMode.apiKey,
            brand: OpenAIBrand.generic
        )
    }

    private func makeParams() -> TextGenerationParams {
        let model = Model(
            modelId: "test-model",
            displayName: "test-model",
            id: KotlinUuid.companion.random(),
            type: ModelType.chat,
            customHeaders: [],
            customBodies: [],
            inputModalities: [],
            outputModalities: [],
            abilities: [],
            tools: Set<BuiltInTools>(),
            contextWindowTokens: nil,
            providerOverwrite: nil
        )
        return TextGenerationParams(
            model: model,
            temperature: KotlinFloat(value: 0.7),
            topP: nil,
            maxTokens: nil,
            tools: [],
            reasoningLevel: .off,
            customHeaders: [],
            customBody: []
        )
    }

    private func userMessage(_ text: String) -> UIMessage {
        message(role: MessageRole.user, parts: [UIMessagePart.Text(text: text, metadata: nil)])
    }

    private func toolCallMessage(toolCallId: String, toolName: String, input: String) -> UIMessage {
        message(role: MessageRole.assistant, parts: [toolPart(toolCallId: toolCallId, toolName: toolName, input: input)])
    }

    /// Scripted provider returning a fixed queue of assistant turns. Each
    /// script entry stands in for one model round-trip; the engine calls this
    /// once per loop iteration.
    private final class ScriptedProvider: IOSAgentTextProvider, @unchecked Sendable {
        private var script: [UIMessage]
        private(set) var callCount = 0
        init(_ script: [UIMessage]) { self.script = script }

        func generateText(
            providerSetting: ProviderSetting,
            messages: [UIMessage],
            params: TextGenerationParams
        ) async throws -> MessageChunk {
            callCount += 1
            let message = script.isEmpty
                ? UIMessage(
                    id: KotlinUuid.companion.random(),
                    role: MessageRole.assistant,
                    parts: [UIMessagePart.Text(text: "stop", metadata: nil)],
                    annotations: [],
                    createdAt: chatNowLocalDateTime(),
                    finishedAt: nil,
                    modelId: nil,
                    usage: nil,
                    translation: nil
                )
                : script.removeFirst()
            return MessageChunk(
                id: "chunk-\(UUID().uuidString)",
                model: "test-model",
                choices: [UIMessageChoice(index: 0, delta: nil, message: message, finishReason: "stop")],
                usage: nil
            )
        }
    }

    /// Records every call so a test can assert the executor was (or was not)
    /// reached on the 3rd identical call.
    private final class RecordingExecutor: IOSToolExecutor {
        private(set) var calls: [(name: String, arguments: String)] = []
        private var results: [IOSAgentToolOutcome]
        init(_ result: IOSAgentToolOutcome = .filled("{\"ok\":true}")) { self.results = [result] }
        init(results: [IOSAgentToolOutcome]) { self.results = results }

        func execute(name: String, arguments: String, isUserInitiated: Bool) async -> IOSAgentToolOutcome {
            calls.append((name, arguments))
            return results.count > 1 ? results.removeFirst() : results[0]
        }
    }

    func testEngineAllowsRepeatedWaitsUntilCompletion() async {
        for (toolName, input) in [
            ("wait", #"{"cell_id":"cell-1","timeout_ms":1000}"#),
            ("terminal_job_wait", #"{"job_id":"job-1","wait_timeout_seconds":1}"#)
        ] {
            let provider = ScriptedProvider((1...4).map {
                toolCallMessage(toolCallId: "wait-\($0)", toolName: toolName, input: input)
            } + [message(role: .assistant, parts: [UIMessagePart.Text(text: "done", metadata: nil)])])
            let executor = RecordingExecutor(results: [
                .filled(#"{"status":"running"}"#),
                .filled(#"{"status":"running"}"#),
                .filled(#"{"status":"running"}"#),
                .filled(#"{"status":"completed","result":"42"}"#)
            ])
            let engine = IOSAgentToolEngine(
                provider: provider,
                executors: [toolName: executor],
                configuration: .init(maxSteps: 5)
            )
            let result = await engine.run(
                providerSetting: makeProviderSetting(),
                messages: [userMessage("wait for the result")],
                params: makeParams()
            )

            XCTAssertEqual(executor.calls.count, 4, toolName)
            XCTAssertFalse(result.guardStopped, toolName)
            XCTAssertFalse(result.hitStepLimit, toolName)
            let finalTool = result.messages.flatMap(\.parts)
                .compactMap { $0 as? UIMessagePart.Tool }.last
            XCTAssertEqual(
                finalTool?.output.compactMap { ($0 as? UIMessagePart.Text)?.text },
                [#"{"status":"completed","result":"42"}"#]
            )
        }
    }

    func testRepeatedWaitsStillRespectStepBudget() async {
        let provider = ScriptedProvider((1...4).map {
            toolCallMessage(toolCallId: "wait-\($0)", toolName: "wait", input: #"{"cell_id":"cell-1"}"#)
        })
        let executor = RecordingExecutor(.filled(#"{"status":"running"}"#))
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["wait": executor],
            configuration: .init(maxSteps: 3)
        )
        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("wait for the result")],
            params: makeParams()
        )

        XCTAssertEqual(executor.calls.count, 3)
        XCTAssertTrue(result.hitStepLimit)
        XCTAssertFalse(result.guardStopped)
    }

    /// Write tool called 3 times with identical args: 1st executes, 2nd executes + reminds,
    /// 3rd hard-stops and triggers one tool-free summary turn.
    func testEngineRemindsOnSecondWriteRepeatAndStopsOnThird() async {
        let repeatedInput = #"{"path":"notes.md","content":"same"}"#
        let provider = ScriptedProvider([
            toolCallMessage(toolCallId: "tc-1", toolName: "workspace_write", input: repeatedInput),
            toolCallMessage(toolCallId: "tc-2", toolName: "workspace_write", input: repeatedInput),
            toolCallMessage(toolCallId: "tc-3", toolName: "workspace_write", input: repeatedInput),
            message(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "final summary", metadata: nil)])
        ])
        let executor = RecordingExecutor(.filled("{\"ok\":true}"))
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["workspace_write": executor],
            configuration: .init(maxSteps: 8)
        )

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("write three times")],
            params: makeParams()
        )

        XCTAssertEqual(executor.calls.count, 2, "the 3rd identical write call must never reach the executor")
        XCTAssertTrue(result.guardStopped, "write loop must hard-stop rather than silently complete")
        XCTAssertFalse(result.hitStepLimit)
        XCTAssertEqual(provider.callCount, 4)
        XCTAssertEqual(result.stepsExecuted, 4)
        XCTAssertEqual(
            result.messages.last?.parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined(),
            "final summary"
        )

        let toolParts = result.messages
            .flatMap(\.parts)
            .compactMap { $0 as? UIMessagePart.Tool }

        let firstOutput = toolParts.first(where: { $0.toolCallId == "tc-1" })?.output
            .compactMap { $0 as? UIMessagePart.Text }.map(\.text) ?? []
        XCTAssertEqual(firstOutput, ["{\"ok\":true}"])

        let secondOutput = toolParts.first(where: { $0.toolCallId == "tc-2" })?.output
            .compactMap { $0 as? UIMessagePart.Text }.map(\.text) ?? []
        XCTAssertEqual(secondOutput.count, 2)
        XCTAssertEqual(secondOutput.first, "{\"ok\":true}")
        XCTAssertEqual(secondOutput.last, IOSToolLoopGuard.reminderText)

        let thirdOutput = toolParts.first(where: { $0.toolCallId == "tc-3" })?.output
            .compactMap { $0 as? UIMessagePart.Text }.first?.text ?? ""
        XCTAssertTrue(thirdOutput.contains("\"error\":\"tool_loop_guard_stopped\""), "output was: \(thirdOutput)")
        XCTAssertTrue(thirdOutput.contains("workspace_write"), "output was: \(thirdOutput)")
        XCTAssertTrue(thirdOutput.contains("\"ok\":false"), "output was: \(thirdOutput)")
    }

    /// Dynamic read-only observation with unchanged output: 3rd repeat rejects ONLY that single call
    /// with a synthetic correction while independent sibling calls in the same batch STILL execute
    /// and the run continues cleanly to the next model round.
    func testEngineReadOnlyRejectsSingleAt3WithoutKillingSiblingOrRunAndStopsAt5() async {
        let repeatedInput = #"{"query":"same thing"}"#
        let batchWithSibling = message(role: MessageRole.assistant, parts: [
            toolPart(toolCallId: "tc-3", toolName: "search", input: repeatedInput),
            toolPart(toolCallId: "tc-sibling", toolName: "phone_status", input: "{}")
        ])
        let provider = ScriptedProvider([
            toolCallMessage(toolCallId: "tc-1", toolName: "search", input: repeatedInput),
            toolCallMessage(toolCallId: "tc-2", toolName: "search", input: repeatedInput),
            batchWithSibling,
            message(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "recovered cleanly", metadata: nil)])
        ])
        let searchExecutor = RecordingExecutor(.filled(#"{"ok":true,"hits":[]}"#))
        let statusExecutor = RecordingExecutor(.filled(#"{"ok":true,"connected":true}"#))
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["search": searchExecutor, "phone_status": statusExecutor],
            configuration: .init(maxSteps: 8)
        )

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("check status and search")],
            params: makeParams()
        )

        XCTAssertFalse(result.guardStopped, "3rd stagnant read-only call must NOT abort the whole run")
        XCTAssertEqual(searchExecutor.calls.count, 2, "3rd stagnant read-only call must be skipped")
        XCTAssertEqual(statusExecutor.calls.count, 1, "independent sibling tool in same batch MUST still execute")
        XCTAssertEqual(result.messages.last?.toText(), "recovered cleanly")

        let tc3Out = result.messages.flatMap(\.parts).compactMap { $0 as? UIMessagePart.Tool }
            .first(where: { $0.toolCallId == "tc-3" })?.output
            .compactMap { ($0 as? UIMessagePart.Text)?.text }.joined() ?? ""
        XCTAssertTrue(tc3Out.contains("tool_loop_guard_rejected_single"), "output was: \(tc3Out)")

        // Now verify 5 consecutive stagnant read-only calls DO hard-stop.
        let hardStopProvider = ScriptedProvider([
            toolCallMessage(toolCallId: "r-1", toolName: "search", input: repeatedInput),
            toolCallMessage(toolCallId: "r-2", toolName: "search", input: repeatedInput),
            toolCallMessage(toolCallId: "r-3", toolName: "search", input: repeatedInput),
            toolCallMessage(toolCallId: "r-4", toolName: "search", input: repeatedInput),
            toolCallMessage(toolCallId: "r-5", toolName: "search", input: repeatedInput),
            message(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "stopped after 5", metadata: nil)])
        ])
        let stagnantExecutor = RecordingExecutor(.filled(#"{"ok":true,"hits":[]}"#))
        let stopEngine = IOSAgentToolEngine(
            provider: hardStopProvider,
            executors: ["search": stagnantExecutor],
            configuration: .init(maxSteps: 10)
        )
        let stopResult = await stopEngine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("repeat five times")],
            params: makeParams()
        )
        XCTAssertEqual(stagnantExecutor.calls.count, 2)
        XCTAssertTrue(stopResult.guardStopped, "5 consecutive stagnant read-only repeats must hard-stop")
        XCTAssertEqual(stopResult.messages.last?.toText(), "stopped after 5")
    }

    func testEngineDoesNotTripGuardForDistinctArguments() async {
        let provider = ScriptedProvider([
            toolCallMessage(toolCallId: "tc-1", toolName: "search", input: "{\"query\":\"a\"}"),
            toolCallMessage(toolCallId: "tc-2", toolName: "search", input: "{\"query\":\"b\"}"),
            toolCallMessage(toolCallId: "tc-3", toolName: "search", input: "{\"query\":\"c\"}"),
            message(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "done", metadata: nil)])
        ])
        let executor = RecordingExecutor(.filled("{\"ok\":true}"))
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["search": executor],
            configuration: .init(maxSteps: 8)
        )

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("look up three different things")],
            params: makeParams()
        )

        XCTAssertEqual(executor.calls.count, 3, "distinct arguments must never trip the guard")
        XCTAssertFalse(result.guardStopped)
    }

    func testEngineContinuesToFinalAnswerAfterOneToolFailure() async {
        let provider = ScriptedProvider([
            toolCallMessage(toolCallId: "tc-failed", toolName: "search", input: #"{"query":"bilibili"}"#),
            message(role: MessageRole.assistant, parts: [UIMessagePart.Text(
                text: "网页读取失败；现有信息不足以给出结果。",
                metadata: nil
            )])
        ])
        let executor = RecordingExecutor(.failed("browser session unavailable"))
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["search": executor],
            configuration: .init(maxSteps: 8)
        )

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("打开哔哩哔哩")],
            params: makeParams()
        )

        XCTAssertEqual(executor.calls.count, 1)
        XCTAssertEqual(provider.callCount, 2, "ordinary tool failure must return to the model for a conclusion")
        XCTAssertFalse(result.guardStopped)
        XCTAssertFalse(result.hitStepLimit)
        XCTAssertEqual(
            result.messages.last?.parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined(),
            "网页读取失败；现有信息不足以给出结果。"
        )
        let failureOutput = result.messages
            .flatMap(\.parts)
            .compactMap { $0 as? UIMessagePart.Tool }
            .first(where: { $0.toolCallId == "tc-failed" })?
            .output.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined() ?? ""
        XCTAssertTrue(failureOutput.contains("browser session unavailable"))
    }

    func testPreExistingBatchPropagatesGuardStopAndResolvesRemainingTools() async {
        let repeatedInput = #"{"path":"same.txt","content":"x"}"#
        let preExisting = message(role: MessageRole.assistant, parts: [
            toolPart(toolCallId: "tc-1", toolName: "workspace_write", input: repeatedInput),
            toolPart(toolCallId: "tc-2", toolName: "workspace_write", input: repeatedInput),
            toolPart(toolCallId: "tc-3", toolName: "workspace_write", input: repeatedInput),
            toolPart(toolCallId: "tc-4", toolName: "phone_act", input: #"{"action":"tap"}"#),
        ])
        let provider = ScriptedProvider([
            message(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "pre-existing summary", metadata: nil)])
        ])
        let writeExecutor = RecordingExecutor()
        let phoneExecutor = RecordingExecutor()
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: [
                "workspace_write": writeExecutor,
                "phone_act": phoneExecutor,
            ],
            configuration: .init(maxSteps: 8)
        )

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [preExisting],
            params: makeParams()
        )

        XCTAssertTrue(result.guardStopped)
        XCTAssertEqual(result.stepsExecuted, 1)
        XCTAssertEqual(provider.callCount, 1, "a pre-existing guard stop still needs one tool-free final answer")
        XCTAssertEqual(writeExecutor.calls.count, 2)
        XCTAssertEqual(phoneExecutor.calls.count, 0, "tools after the terminal guard stop must never execute")

        let outputs = result.messages
            .flatMap(\.parts)
            .compactMap { $0 as? UIMessagePart.Tool }
        XCTAssertTrue(outputs.allSatisfy { !$0.output.isEmpty })
        let skipped = outputs.first { $0.toolCallId == "tc-4" }?.output
            .compactMap { $0 as? UIMessagePart.Text }
            .first?.text ?? ""
        XCTAssertTrue(skipped.contains("tool_not_executed"), "remaining tools need an explicit non-executed result")
        XCTAssertEqual(
            result.messages.last?.parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined(),
            "pre-existing summary"
        )
    }

    // MARK: - F7: `ChatToolStepModel.firstJSONObject` survives "JSON + appended reminder text"

    /// `appendingToolLoopReminder` (tested above) appends the reminder as a
    /// SEPARATE `UIMessagePart.Text`, after the tool's own JSON output part —
    /// it never mutates that first part. The timeline summary/failure-
    /// detection helpers used to `joined(separator: "\n")` every Text part
    /// and parse the whole blob as one JSON object, which broke the instant a
    /// reminder was attached (valid JSON + a Chinese sentence is not valid
    /// JSON). `firstJSONObject` must instead find the tool's own JSON by
    /// trying each part independently.
    func testFirstJSONObjectParsesJSONPartEvenWithAppendedReminderText() {
        let parts: [UIMessagePart] = [
            UIMessagePart.Text(text: "{\"ok\":true,\"path\":\"/tmp/a\"}", metadata: nil),
            UIMessagePart.Text(text: IOSToolLoopGuard.reminderText, metadata: nil)
        ]

        let object = ChatToolStepModel.firstJSONObject(in: parts)
        XCTAssertEqual(object?["ok"] as? Bool, true, "must still recognize the tool's own JSON result")
        XCTAssertEqual(object?["path"] as? String, "/tmp/a")
    }

    func testFirstJSONObjectReturnsNilWhenNoPartParsesAsJSON() {
        let parts: [UIMessagePart] = [
            UIMessagePart.Text(text: "not json at all", metadata: nil)
        ]
        XCTAssertNil(ChatToolStepModel.firstJSONObject(in: parts))
    }

    func testFirstJSONObjectUnchangedForTheCommonSingleJSONPartCase() {
        let parts: [UIMessagePart] = [
            UIMessagePart.Text(text: "{\"exit_code\":0,\"stdout\":\"hi\"}", metadata: nil)
        ]
        let object = ChatToolStepModel.firstJSONObject(in: parts)
        XCTAssertEqual(object?["exit_code"] as? Int, 0)
        XCTAssertEqual(object?["stdout"] as? String, "hi")
    }
}

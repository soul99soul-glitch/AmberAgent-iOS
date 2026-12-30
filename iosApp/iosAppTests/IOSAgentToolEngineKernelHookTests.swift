import XCTest
@testable import iosApp
import Shared

/// P0-2 B1: engine kernel-hook tests.
///
/// Pins the non-default hook behavior used by `ChatRunKernelAdapter`.
final class IOSAgentToolEngineKernelHookTests: XCTestCase {

    private typealias F = IOSChatForegroundFixtures

    /// Scripted provider that also records the exact `messages` array uploaded
    /// on every provider round — the hook assertions read "what the model saw"
    /// from here rather than from the returned transcript.
    private final class UploadRecordingProvider: IOSAgentTextProvider, @unchecked Sendable {
        private var script: [UIMessage]
        private(set) var uploads: [[UIMessage]] = []
        init(_ script: [UIMessage]) { self.script = script }

        func generateText(
            providerSetting: ProviderSetting,
            messages: [UIMessage],
            params: TextGenerationParams
        ) async throws -> MessageChunk {
            uploads.append(messages)
            if !script.isEmpty {
                return F.chunk(with: script.removeFirst())
            }
            return F.chunk(with: F.assistantText("stop"))
        }
    }

    /// Executor that echoes `ok:<name>` and records invocation order.
    private final class OrderRecordingExecutor: IOSToolExecutor, @unchecked Sendable {
        var duringExecution: (() -> Void)?
        private(set) var invocations: [String] = []
        func execute(name: String, arguments: String, isUserInitiated: Bool) async -> IOSAgentToolOutcome {
            invocations.append(name)
            duringExecution?()
            return .filled("{\"ok\":true,\"tool\":\"\(name)\"}")
        }
    }

    /// Returns the foreground wait control marker for `wait_agent`, while
    /// completing every other tool normally. This deliberately supports a
    /// mixed batch so the engine test can prove later tool outputs are kept.
    private final class WaitMarkerExecutor: IOSToolExecutor, @unchecked Sendable {
        let yielded: Bool
        private(set) var invocations: [String] = []

        init(yielded: Bool) {
            self.yielded = yielded
        }

        func execute(name: String, arguments: String, isUserInitiated: Bool) async -> IOSAgentToolOutcome {
            invocations.append(name)
            if name == "wait_agent" {
                let marker = yielded ? ",\"yielded\":true" : ",\"timed_out\":true"
                return .filled("{\"ok\":true,\"tool\":\"wait_agent\"\(marker)}")
            }
            return .filled("{\"ok\":true,\"tool\":\"\(name)\"}")
        }
    }

    /// String recorder safe to capture from `@Sendable` hook closures under
    /// Swift 6 strict concurrency (tests are single-threaded in practice).
    private final class EventRecorder: @unchecked Sendable {
        private(set) var values: [String] = []
        func append(_ value: String) { values.append(value) }
        var count: Int { values.count }
    }

    func testBackgroundTextRequestRemovesGeneratedImagesButKeepsReceipt() async throws {
        let provider = UploadRecordingProvider([])
        let call = makeToolMessage(toolCallId: "generated", toolName: "generate_image")
        let tool = try XCTUnwrap(call.parts.first as? UIMessagePart.Tool)
        let output = [UIMessagePart.Image(url: "amber-image-generation://image-generation/a.png", metadata: nil),
                      UIMessagePart.Text(text: #"{"ok":true}"#, metadata: nil)] as [UIMessagePart]
        let original = PromptTranscript.shared.doCopyTool(tool: tool, input: "{}", output: output)
        _ = try await IOSAgentProviderStep.generateTextCancellably(
            provider: provider, providerSetting: F.makeProviderSetting(),
            messages: [F.assistantMessage(parts: [original])], params: F.makeParams(toolNames: []))
        let sent = try XCTUnwrap(provider.uploads.first?.first?.parts.first as? UIMessagePart.Tool)
        XCTAssertFalse(sent.output.contains { $0 is UIMessagePart.Image })
        XCTAssertTrue((sent.output.first as? UIMessagePart.Text)?.text.contains(#""ok":true"#) == true)
        XCTAssertTrue(original.output.first is UIMessagePart.Image)
    }

    private func makeToolMessage(toolCallId: String, toolName: String) -> UIMessage {
        F.assistantMessage(parts: [UIMessagePart.Tool(
            toolCallId: toolCallId,
            toolName: toolName,
            input: "{}",
            output: [],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )])
    }

    // MARK: - prepareRequestMessages

    func testPrepareRequestMessagesAppliesEveryRoundWithoutTouchingCanonicalTranscript() async {
        // Two rounds: tool call, then final text. The hook appends a marker
        // user message to the REQUEST only — the model must see it on both
        // rounds, and the returned transcript must stay free of it.
        let provider = UploadRecordingProvider([
            makeToolMessage(toolCallId: "tc-1", toolName: "echo"),
            F.assistantText("done")
        ])
        let executor = OrderRecordingExecutor()
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["echo": executor],
            configuration: .init(maxSteps: 4)
        )

        let hookCalls = EventRecorder()
        let result = await engine.run(
            providerSetting: F.makeProviderSetting(),
            messages: [F.userMessage("hi")],
            params: F.makeParams(toolNames: ["echo"]),
            prepareRequestMessages: { messages in
                hookCalls.append("call")
                return messages + [F.userMessage("runtime-context-\(hookCalls.count)")]
            }
        )

        XCTAssertEqual(hookCalls.count, 2, "hook must fire before every provider round")
        XCTAssertEqual(provider.uploads.count, 2)
        // Round 1 upload: original user message + marker.
        XCTAssertEqual(provider.uploads[0].count, 2)
        XCTAssertTrue(F.toolOutputText(toolCallId: "tc-1", in: result.messages).contains("\"tool\":\"echo\""))
        // Round 2 upload must contain the tool output AND a fresh marker.
        let round2Texts = provider.uploads[1].flatMap { $0.parts }.compactMap { ($0 as? UIMessagePart.Text)?.text }
        XCTAssertTrue(round2Texts.contains("runtime-context-2"), "round-2 upload should carry a fresh marker")
        // Canonical transcript: no marker anywhere, tool output filled in place.
        let resultTexts = result.messages.flatMap { $0.parts }.compactMap { ($0 as? UIMessagePart.Text)?.text }
        XCTAssertFalse(resultTexts.contains { $0.hasPrefix("runtime-context-") },
                       "request-only transform must not leak into the canonical transcript")
        XCTAssertEqual(result.stepsExecuted, 2)
    }

    // MARK: - drainSteer

    func testDrainSteerFiresAfterMailboxAndFoldsIntoNextRoundUpload() async {
        let provider = UploadRecordingProvider([
            makeToolMessage(toolCallId: "tc-1", toolName: "echo"),
            F.assistantText("done")
        ])
        let executor = OrderRecordingExecutor()
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["echo": executor],
            configuration: .init(maxSteps: 4)
        )

        let drainOrder = EventRecorder()
        let mailboxResult = IOSMailboxDrainResult(values: [F.userMessage("mailbox-envelope")])
        let result = await engine.run(
            providerSetting: F.makeProviderSetting(),
            messages: [F.userMessage("hi")],
            params: F.makeParams(toolNames: ["echo"]),
            mailboxDrain: {
                drainOrder.append("mailbox")
                // A real mailbox envelope is claimed once. The final plain-text
                // boundary may probe again, but it must see an empty mailbox
                // rather than manufacture a fresh message and loop forever.
                return drainOrder.count == 1 ? mailboxResult : IOSMailboxDrainResult(values: [])
            },
            drainSteer: {
                drainOrder.append("steer")
                return [F.userMessage("steer-note")]
            }
        )

        XCTAssertEqual(drainOrder.values, ["mailbox", "steer", "mailbox"],
                       "round-boundary consumption order must be mailbox first, then steer; final text gets one empty mailbox probe")
        XCTAssertEqual(provider.uploads.count, 2)
        let round2Texts = provider.uploads[1].flatMap { $0.parts }.compactMap { ($0 as? UIMessagePart.Text)?.text }
        guard let mailboxIndex = round2Texts.firstIndex(of: "mailbox-envelope"),
              let steerIndex = round2Texts.firstIndex(of: "steer-note") else {
            return XCTFail("round-2 upload must fold in both mailbox and steer messages, got \(round2Texts)")
        }
        XCTAssertLessThan(mailboxIndex, steerIndex, "mailbox content precedes steer content in the upload")
        // Both are canonical (unlike prepareRequestMessages): they persist.
        let resultTexts = result.messages.flatMap { $0.parts }.compactMap { ($0 as? UIMessagePart.Text)?.text }
        XCTAssertTrue(resultTexts.contains("mailbox-envelope"))
        XCTAssertTrue(resultTexts.contains("steer-note"))
    }

    func testMailboxDrainSkipsTheFinalToolRoundWithoutAProviderRound() async {
        let provider = UploadRecordingProvider([
            makeToolMessage(toolCallId: "tc-last", toolName: "echo")
        ])
        let executor = OrderRecordingExecutor()
        let drainCalls = EventRecorder()
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["echo": executor],
            configuration: .init(maxSteps: 1, honorApprovalPause: false)
        )

        let result = await engine.run(
            providerSetting: F.makeProviderSetting(),
            messages: [F.userMessage("hi")],
            params: F.makeParams(toolNames: ["echo"]),
            mailboxDrain: {
                drainCalls.append("drain")
                return IOSMailboxDrainResult(values: [F.userMessage("must survive")])
            }
        )

        XCTAssertEqual(executor.invocations, ["echo"])
        XCTAssertEqual(drainCalls.values, [],
                       "a final tool round cannot claim a mailbox envelope without a next provider upload")
        XCTAssertTrue(result.hitStepLimit)
        XCTAssertEqual(provider.uploads.count, 1)
    }

    func testMailboxDrainCollapsesAStableEnvelopeAlreadyInTheUpload() async {
        let envelopeMessage = amberMailboxMessage(
            envelopeId: "resume-duplicate-1",
            authorThreadId: "/root",
            type: "NEW_TASK",
            payload: "同一信封"
        )
        let provider = UploadRecordingProvider([F.assistantText("done")])
        let mailboxResult = IOSMailboxDrainResult(values: [envelopeMessage])
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: [:],
            configuration: .init(maxSteps: 3, honorApprovalPause: false)
        )

        let result = await engine.run(
            providerSetting: F.makeProviderSetting(),
            messages: [F.userMessage("hi"), envelopeMessage],
            params: F.makeParams(toolNames: []),
            mailboxDrain: {
                mailboxResult
            }
        )

        let stableId = envelopeMessage.id.toHexDashString().lowercased()
        XCTAssertEqual(
            result.messages.filter { $0.id.toHexDashString().lowercased() == stableId }.count,
            1,
            "post-accept drain must not append the already persisted envelope again"
        )
    }

    func testForegroundWaitYieldsAfterCompletingEveryToolInTheBatch() async {
        let batch = F.assistantMessage(parts: [
            UIMessagePart.Tool(
                toolCallId: "tc-wait",
                toolName: "wait_agent",
                input: "{}",
                output: [],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            ),
            UIMessagePart.Tool(
                toolCallId: "tc-after-wait",
                toolName: "after_wait",
                input: "{}",
                output: [],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )
        ])
        let provider = UploadRecordingProvider([batch, F.assistantText("must not request another round")])
        let executor = WaitMarkerExecutor(yielded: true)
        let drainCalls = EventRecorder()
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["wait_agent": executor, "after_wait": executor],
            configuration: .init(maxSteps: 4)
        )

        let result = await engine.run(
            providerSetting: F.makeProviderSetting(),
            messages: [F.userMessage("等待")],
            params: F.makeParams(toolNames: ["wait_agent", "after_wait"]),
            drainSteer: {
                drainCalls.append("steer")
                return [F.userMessage("queued input")]
            }
        )

        XCTAssertTrue(result.yielded, "foreground wait marker must release the run")
        XCTAssertEqual(executor.invocations, ["wait_agent", "after_wait"],
                       "a yielded wait must not skip later tools in the same provider batch")
        XCTAssertEqual(provider.uploads.count, 1,
                       "yield must stop before requesting another provider round")
        XCTAssertEqual(drainCalls.count, 0,
                       "queued steer stays for the host terminal path to consume")
        XCTAssertTrue(F.toolOutputText(toolCallId: "tc-wait", in: result.messages).contains("yielded"))
        XCTAssertTrue(F.toolOutputText(toolCallId: "tc-after-wait", in: result.messages).contains("after_wait"))
    }

    func testBackgroundWaitResultWithoutYieldContinuesToTheNextProviderRound() async {
        let provider = UploadRecordingProvider([
            makeToolMessage(toolCallId: "tc-wait-bg", toolName: "wait_agent"),
            F.assistantText("后台继续")
        ])
        let executor = WaitMarkerExecutor(yielded: false)
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["wait_agent": executor],
            configuration: .init(maxSteps: 4)
        )

        let result = await engine.run(
            providerSetting: F.makeProviderSetting(),
            messages: [F.userMessage("后台等待")],
            params: F.makeParams(toolNames: ["wait_agent"])
        )

        XCTAssertFalse(result.yielded, "ordinary timeout output must remain a normal tool result")
        XCTAssertEqual(provider.uploads.count, 2)
        XCTAssertEqual(executor.invocations, ["wait_agent"])
        XCTAssertTrue(result.messages.contains { $0.toText().contains("后台继续") })
    }

    func testMailboxDrainSkipsTheGuardStoppedBatchBeforeTerminalExplanation() async {
        // A real provider issues a fresh tool-call id for every repeated call.
        // Reusing one id makes the engine correctly discard the echoed call as
        // already completed before the loop guard can observe the third repeat.
        let provider = UploadRecordingProvider([
            makeToolMessage(toolCallId: "tc-loop-1", toolName: "echo"),
            makeToolMessage(toolCallId: "tc-loop-2", toolName: "echo"),
            makeToolMessage(toolCallId: "tc-loop-3", toolName: "echo")
        ])
        let executor = OrderRecordingExecutor()
        let drainCalls = EventRecorder()
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["echo": executor],
            configuration: .init(maxSteps: 8, honorApprovalPause: false)
        )

        let result = await engine.run(
            providerSetting: F.makeProviderSetting(),
            messages: [F.userMessage("loop")],
            params: F.makeParams(toolNames: ["echo"]),
            mailboxDrain: {
                drainCalls.append("drain")
                // The third call is the guard-stopped batch. Returning a value
                // there would prove that an erroneous drain claimed it.
                if drainCalls.count == 3 {
                    return IOSMailboxDrainResult(values: [F.userMessage("must stay pending")])
                }
                return IOSMailboxDrainResult(values: [])
            }
        )

        XCTAssertTrue(result.guardStopped)
        XCTAssertEqual(drainCalls.count, 2,
                       "guardStopped must skip mailbox drain before the terminal explanation turn")
        XCTAssertFalse(result.messages.contains { $0.toText() == "must stay pending" })
    }

    // MARK: - sortPendingToolCalls

    func testSortPendingToolCallsReordersBatchExecutionButFillsOutputsInPlace() async {
        // One assistant turn carrying TWO tool calls in model order [A, B].
        // The sorter reverses them; execution must follow [B, A] while outputs
        // still land on their own toolCallIds.
        let twoToolMessage = F.assistantMessage(parts: [
            UIMessagePart.Tool(
                toolCallId: "tc-a", toolName: "tool_a", input: "{}",
                output: [], approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil, metadata: nil
            ),
            UIMessagePart.Tool(
                toolCallId: "tc-b", toolName: "tool_b", input: "{}",
                output: [], approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil, metadata: nil
            )
        ])
        let provider = UploadRecordingProvider([twoToolMessage, F.assistantText("done")])
        let executor = OrderRecordingExecutor()
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["tool_a": executor, "tool_b": executor],
            configuration: .init(maxSteps: 4)
        )

        let result = await engine.run(
            providerSetting: F.makeProviderSetting(),
            messages: [F.userMessage("hi")],
            params: F.makeParams(toolNames: ["tool_a", "tool_b"]),
            sortPendingToolCalls: { tools in tools.reversed() }
        )

        XCTAssertEqual(executor.invocations, ["tool_b", "tool_a"],
                       "batch execution order must follow the sorter, not the model emission order")
        XCTAssertTrue(F.toolOutputText(toolCallId: "tc-a", in: result.messages).contains("\"tool\":\"tool_a\""))
        XCTAssertTrue(F.toolOutputText(toolCallId: "tc-b", in: result.messages).contains("\"tool\":\"tool_b\""))
        XCTAssertEqual(provider.uploads.count, 2)
        XCTAssertEqual(result.stepsExecuted, 2)
    }

    func testSameBatchRunsBusinessThenNativeThenLive() async {
        let names = ["render_live_widget", "tool_a", "render_native_ui"]
        let batch = F.assistantMessage(parts: names.map { name in
            UIMessagePart.Tool(
                toolCallId: name, toolName: name, input: "{}", output: [],
                approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil
            )
        })
        let provider = UploadRecordingProvider([batch, F.assistantText("done")])
        let executor = OrderRecordingExecutor()
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: Dictionary(uniqueKeysWithValues: names.map { ($0, executor as any IOSToolExecutor) }),
            configuration: .init(maxSteps: 4)
        )

        let result = await engine.run(
            providerSetting: F.makeProviderSetting(), messages: [F.userMessage("compare options")],
            params: F.makeParams(toolNames: names)
        )

        XCTAssertEqual(executor.invocations, ["tool_a", "render_native_ui", "render_live_widget"])
        XCTAssertTrue(F.toolOutputText(toolCallId: "render_live_widget", in: result.messages).contains("render_live_widget"))
    }

    func testSteerDuringToolFinishesAtomicActionAndPairsSkippedSiblingsBeforeReplan() async throws {
        let batch = F.assistantMessage(parts: ["first", "second"].flatMap {
            makeToolMessage(toolCallId: $0, toolName: $0).parts
        })
        let provider = UploadRecordingProvider([batch, F.assistantText("replanned")])
        let signal = IOSLiveInterjectionSignal()
        let executor = OrderRecordingExecutor()
        executor.duringExecution = {
            signal.signal()
            XCTAssertFalse(Task.isCancelled)
            XCTAssertTrue(IOSLiveInterjectionSignal.toolPlanIsStale?() == true)
        }
        let engine = IOSAgentToolEngine(provider: provider, executors: ["first": executor, "second": executor])
        let result = await engine.run(providerSetting: F.makeProviderSetting(), messages: [F.userMessage("start")],
            params: F.makeParams(toolNames: ["first", "second"]),
            drainSteer: { signal.revision > 0 ? [F.userMessage("new direction")] : [] }, interjections: signal)
        XCTAssertEqual(executor.invocations, ["first"])
        XCTAssertEqual(provider.uploads.count, 2)
        let upload = try XCTUnwrap(provider.uploads.last)
        XCTAssertTrue(F.toolOutputText(toolCallId: "first", in: upload).contains("true"))
        XCTAssertTrue(F.toolOutputText(toolCallId: "second", in: upload).contains("not_sent"))
        XCTAssertEqual(upload.last?.toText(), "new direction")
        XCTAssertEqual(result.messages.last?.toText(), "replanned")
    }

    func testHandoffWithPendingSteerClosesStaleCallsBeforeFirstUpload() async throws {
        let tool = makeToolMessage(toolCallId: "old-call", toolName: "old-tool")
        let provider = UploadRecordingProvider([F.assistantText("replanned")])
        let executor = OrderRecordingExecutor()
        let engine = IOSAgentToolEngine(provider: provider, executors: ["old-tool": executor])
        let update = "use the new plan"
        // The sidecar can predate the restored signal, so its initial revision is zero.
        let drains = EventRecorder()
        let result = await engine.run(providerSetting: F.makeProviderSetting(), messages: [F.userMessage("start"), tool],
            params: F.makeParams(toolNames: ["old-tool"]), drainSteer: {
                drains.append("drain")
                return drains.count == 1 ? [F.userMessage(update)] : []
            },
            interjections: IOSLiveInterjectionSignal())

        XCTAssertTrue(executor.invocations.isEmpty)
        let upload = try XCTUnwrap(provider.uploads.first)
        XCTAssertTrue(F.toolOutputText(toolCallId: "old-call", in: upload).contains("not_sent"))
        XCTAssertEqual(upload.filter { $0.toText() == update }.count, 1)
        XCTAssertEqual(upload.last?.toText(), update)
        XCTAssertEqual(result.messages.last?.toText(), "replanned")
    }

    // MARK: - preemptToolBatch

    func testPreemptToolBatchFillsFailureAndTerminatesWithoutExecution() async {
        // 预算/硬失败语义:流完成、未决调用已检测,但整批不得执行——
        // 原地失败化 + guardStopped 终态,账本零记录。
        let provider = UploadRecordingProvider([
            makeToolMessage(toolCallId: "tc-1", toolName: "echo")
        ])
        let executor = OrderRecordingExecutor()
        let ledgerLog = IOSRunEventLog()
        let ledger = IOSRunEventLogLedger(log: ledgerLog)
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["echo": executor],
            configuration: .init(maxSteps: 4),
            ledger: ledger,
            ledgerRunId: "run-preempt"
        )

        let result = await engine.run(
            providerSetting: F.makeProviderSetting(),
            messages: [F.userMessage("hi")],
            params: F.makeParams(toolNames: ["echo"]),
            preemptToolBatch: { tools in
                XCTAssertEqual(tools.map(\.toolCallId), ["tc-1"])
                return "工具调用未执行:已达到本轮工具循环上限。"
            }
        )

        XCTAssertTrue(result.guardStopped, "批量准入拒绝必须以 guardStopped 终态收口")
        XCTAssertTrue(executor.invocations.isEmpty, "被拒绝的批次不得执行任何调用")
        XCTAssertTrue(ledgerLog.snapshot().isEmpty, "未执行的批次不进账本(无 Started/Finished)")
        XCTAssertEqual(provider.uploads.count, 1, "拒绝发生在流完成后,不追加模型轮")
        XCTAssertTrue(
            F.toolOutputText(toolCallId: "tc-1", in: result.messages).contains("上限"),
            "失败文案要回填进工具输出"
        )
    }

    // MARK: - resolveUnexposedToolCall

    func testResolveUnexposedToolCallWritesFailedWithoutStartedAndContinues() async {
        // CG-C P0-a Fix B 语义:目录有、可见集没有 → 引导软失败。账本只写
        // Finished(failed)(无 Started),循环继续到下一轮模型。
        let provider = UploadRecordingProvider([
            makeToolMessage(toolCallId: "tc-1", toolName: "hidden_tool"),
            F.assistantText("改用已暴露工具")
        ])
        let ledgerLog = IOSRunEventLog()
        let ledger = IOSRunEventLogLedger(log: ledgerLog)
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: [:],
            configuration: .init(maxSteps: 4),
            ledger: ledger,
            ledgerRunId: "run-unexposed"
        )

        let result = await engine.run(
            providerSetting: F.makeProviderSetting(),
            messages: [F.userMessage("hi")],
            params: F.makeParams(toolNames: []),
            resolveUnexposedToolCall: { tool in
                XCTAssertEqual(tool.toolCallId, "tc-1")
                return [UIMessagePart.Text(
                    text: "{\"ok\":false,\"error\":\"tool_not_exposed\"}",
                    metadata: nil
                )]
            }
        )

        XCTAssertNil(result.pendingApproval)
        XCTAssertFalse(result.guardStopped)
        XCTAssertEqual(result.stepsExecuted, 2, "软失败后循环继续到下一轮")
        XCTAssertEqual(provider.uploads.count, 2)
        XCTAssertEqual(
            ledgerLog.snapshot(),
            [.toolCallFinished(tool: "tc-1", outcome: "failed")],
            "软失败只留 Finished(failed) 痕,不写 Started"
        )
        XCTAssertTrue(
            F.toolOutputText(toolCallId: "tc-1", in: result.messages).contains("tool_not_exposed")
        )
    }

}

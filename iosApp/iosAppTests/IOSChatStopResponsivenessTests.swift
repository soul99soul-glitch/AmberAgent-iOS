import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSChatStopResponsivenessTests: IOSChatKernelRunHostTestCase {

    // MARK: - Helpers

    /// Provider that deliberately ignores `Task.cancel()` in `generateText` (simulating a KMP
    /// suspend bridge or unresponsive transport that never unwinds on Swift cancellation).
    private final class NonCooperativeBlockingProvider: IOSAgentTextProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        private var entered = false

        var isEntered: Bool { lock.withLock { entered } }

        func generateText(
            providerSetting: ProviderSetting,
            messages: [UIMessage],
            params: TextGenerationParams
        ) async throws -> MessageChunk {
            await withCheckedContinuation { cont in
                let shouldResume = lock.withLock {
                    entered = true
                    if released { return true }
                    continuation = cont
                    return false
                }
                if shouldResume { cont.resume() }
            }
            return F.chunk(with: F.assistantText("late blocking reply"))
        }

        func release() {
            let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                released = true
                let current = continuation
                continuation = nil
                return current
            }
            cont?.resume()
        }
    }

    /// Streaming provider that emits partial text/reasoning and then hangs without completing,
    /// allowing tests to verify cancellation mid-stream with `IOSLiveInterjectionSignal`.
    private final class PartialThenHangingStreamingProvider: IOSAgentTextProvider, IOSAgentStreamingProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var didEmitChunk = false
        private var completionCallback: (@Sendable () -> Void)?
        private let emitText: String

        var didEmit: Bool { lock.withLock { didEmitChunk } }

        init(emitText: String = "正在思考中的半截回答") {
            self.emitText = emitText
        }

        func supportsStreaming(providerSetting: ProviderSetting) -> Bool { true }

        func generateText(
            providerSetting: ProviderSetting,
            messages: [UIMessage],
            params: TextGenerationParams
        ) async throws -> MessageChunk {
            F.chunk(with: F.assistantText("unused"))
        }

        func streamText(
            providerSetting: ProviderSetting,
            messages: [UIMessage],
            params: TextGenerationParams,
            onChunk: @escaping @Sendable (MessageChunk) -> Void,
            onComplete: @escaping @Sendable () -> Void,
            onError: @escaping @Sendable (KotlinThrowable) -> Void
        ) -> Kotlinx_coroutines_coreJob? {
            let delta = UIMessage(
                id: KotlinUuid.companion.random(),
                role: MessageRole.assistant,
                parts: [UIMessagePart.Text(text: emitText, metadata: nil)],
                annotations: [],
                createdAt: chatNowLocalDateTime(),
                finishedAt: nil,
                modelId: nil,
                usage: nil,
                translation: nil
            )
            onChunk(MessageChunk(
                id: UUID().uuidString,
                model: params.model.modelId,
                choices: [UIMessageChoice(index: 0, delta: delta, message: nil, finishReason: nil)],
                usage: nil
            ))
            lock.withLock {
                didEmitChunk = true
                completionCallback = onComplete
            }
            return nil
        }

        func completeLate() {
            let callback = lock.withLock { () -> (@Sendable () -> Void)? in
                let current = completionCallback
                completionCallback = nil
                return current
            }
            callback?()
        }
    }

    // MARK: - 1. Preamble OAuth resolution cancellation

    func testCancelDuringPreambleProviderResolutionCancelsImmediatelyWithoutWaitingForTimeout() async {
        let harness = makeHarness()
        let provider = HostBlockingProvider()
        let host = makeHost(harness: harness, provider: provider)

        var resolverEntered = false
        var resolverObservedCancellation = false
        host.providerResolverOverrideForTesting = { setting in
            resolverEntered = true
            do {
                try await Task.sleep(nanoseconds: 60_000_000_000)
                return setting
            } catch is CancellationError {
                resolverObservedCancellation = true
                throw CancellationError()
            }
        }

        start(host, harness: harness)
        let entered = await waitForCondition(timeoutSeconds: 2) { resolverEntered }
        XCTAssertTrue(entered)

        host.cancel()

        let terminal = await harness.waitForTerminal()
        XCTAssertEqual(terminal, AgentRunStatus.cancelled.wireName)
        let becameIdle = await waitForHostIdle(host)
        XCTAssertTrue(becameIdle)
        XCTAssertTrue(resolverObservedCancellation, "Preamble provider resolution task must receive cancellation immediately")
        XCTAssertFalse(harness.isLoading)
        XCTAssertEqual(provider.callCount, 0, "Cancelled preamble must never start provider streaming")
    }

    // MARK: - 2. Stubborn tool execution finalizes Host immediately

    func testCancelDuringStubbornToolExecutionFinalizesHostImmediatelyWithoutWaitingForTool() async {
        let transport = NonCooperativeSearchTransport()
        defer { transport.release() }
        let previousGlobalAutoApprove = IOSLocalToolExecutor.isGlobalAutoApproveEnabled
        UserDefaults.standard.set(true, forKey: "app.amber.ios.globalAutoApprove")
        defer { UserDefaults.standard.set(previousGlobalAutoApprove, forKey: "app.amber.ios.globalAutoApprove") }
        let harness = makeHarness(
            exposedToolNames: ["search_web"],
            searchTransport: transport
        )
        let provider = HostScriptedProvider(rounds: [
            toolRound("stubborn-tool-1", "search_web", #"{"query":"amber stop"}"#),
            textRound("must never run"),
        ])
        let host = makeHost(harness: harness, provider: provider)
        start(host, harness: harness)

        let toolStarted = await waitForCondition(timeoutSeconds: 2) { transport.isExecuting }
        XCTAssertTrue(toolStarted)

        host.cancel()

        // Must finalize Host & clear isLoading IMMEDIATELY while the stubborn tool is still blocked!
        let terminal = await harness.waitForTerminal()
        XCTAssertEqual(terminal, AgentRunStatus.cancelled.wireName)
        let becameIdle = await waitForHostIdle(host)
        XCTAssertTrue(becameIdle, "Host must become idle immediately without waiting for a non-cooperative tool")
        XCTAssertFalse(harness.isLoading)
        XCTAssertTrue(transport.isExecuting)
        let cancelledToolOutput = F.toolOutputText(toolCallId: "stubborn-tool-1", in: harness.messages)
        XCTAssertTrue(cancelledToolOutput.contains("User cancelled."))

        // Releasing the stubborn tool late must not start another round or mutate the finalized transcript.
        transport.release()
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(provider.callCount, 1)
        XCTAssertFalse(host.isRunning)
        XCTAssertEqual(F.toolOutputText(toolCallId: "stubborn-tool-1", in: harness.messages), cancelledToolOutput)
    }

    // MARK: - 3. Non-cooperative blocking provider exits immediately on cancellation

    func testBlockingProviderCancelsImmediatelyEvenWhenUnderlyingGenerateTextIgnoresCancellation() async {
        let provider = NonCooperativeBlockingProvider()
        defer { provider.release() }
        let harness = makeHarness()
        let host = makeHost(harness: harness, provider: provider)
        start(host, harness: harness)

        let entered = await waitForCondition(timeoutSeconds: 2) { provider.isEntered }
        XCTAssertTrue(entered)

        host.cancel()

        let terminal = await harness.waitForTerminal()
        XCTAssertEqual(terminal, AgentRunStatus.cancelled.wireName)
        let becameIdle = await waitForHostIdle(host)
        XCTAssertTrue(becameIdle)
        XCTAssertFalse(harness.isLoading)
        XCTAssertFalse(harness.messages.contains { $0.toText().contains("late blocking reply") })
    }

    // MARK: - 4. Second cancel tap forces immediate cancellation (not silently swallowed)

    func testSecondCancelTapForcesImmediateCancellationDuringSlowUploadPrep() async {
        let harness = makeHarness()
        let provider = HostBlockingProvider()
        var prepEntered = false
        var prepContinuation: CheckedContinuation<Void, Never>?
        defer { prepContinuation?.resume() }
        harness.bindings.prepareImageAttachments = { messages, _, _, _ in
            prepEntered = true
            // Deliberately ignore Task cancellation to simulate a slow non-cooperative prep step.
            await withCheckedContinuation { prepContinuation = $0 }
            return messages
        }
        let host = makeHost(harness: harness, provider: provider)
        start(host, harness: harness)

        let entered = await waitForCondition(timeoutSeconds: 2) { prepEntered }
        XCTAssertTrue(entered)

        // First tap marks host as cancelling; second tap forces immediate cancellation publication
        // instead of being silently swallowed by `guard cancelCause == nil`.
        host.cancel()
        XCTAssertTrue(host.isCancelling)
        host.cancel()

        let terminal = await harness.waitForTerminal()
        XCTAssertEqual(terminal, AgentRunStatus.cancelled.wireName)
        let becameIdle = await waitForHostIdle(host)
        XCTAssertTrue(becameIdle)
        XCTAssertFalse(harness.isLoading)
        XCTAssertEqual(provider.callCount, 0)
    }

    // MARK: - 5. Upload preparation cancels while waiting on initialCloudSoulSync

    func testUploadPreparationCancelsImmediatelyWhileAwaitingInitialCloudSoulSync() async {
        let harness = makeHarness()
        let previousSync = MacGatewayStore.shared.initialCloudSoulSync
        var releaseSync: CheckedContinuation<Void, Never>?
        let hangingSync = Task<Void, Never> {
            await withCheckedContinuation { releaseSync = $0 }
        }
        MacGatewayStore.shared.initialCloudSoulSync = hangingSync
        defer {
            MacGatewayStore.shared.initialCloudSoulSync = previousSync
            releaseSync?.resume()
        }

        let preparation = ChatRunUploadPreparation(
            runId: "cancel-soul-sync",
            conversationId: harness.conversationId,
            settings: harness.dependencies.sharedSettings.snapshot,
            toolExposureBridge: harness.toolExposureBridge,
            mcpEnabled: { false },
            bindings: harness.bindings,
            isCurrentRun: { true },
            onPreparedUpload: { _, _, _ in XCTFail("Cancelled upload must not publish") }
        )
        let uploadTask = Task { @MainActor () -> Bool in
            do {
                _ = try await preparation.prepareUploadMessages(
                    harness.messages,
                    provider: harness.providerSetting,
                    params: harness.params
                )
                return false
            } catch is CancellationError {
                return true
            } catch {
                XCTFail("Expected CancellationError, got \(error)")
                return false
            }
        }
        await Task.yield()
        uploadTask.cancel()

        let cancelled = await uploadTask.value
        XCTAssertTrue(cancelled)
        XCTAssertFalse(hangingSync.isCancelled, "Cancelling one chat run must not cancel the shared soul sync task")
    }

    // MARK: - 6. Interjection-wrapped streaming cancellation preserves partial assistant

    func testInterjectionWrappedStreamCancellationPreservesPartialAssistant() async {
        let provider = PartialThenHangingStreamingProvider(emitText: "部分流式正文")
        let signal = IOSLiveInterjectionSignal()
        let engine = IOSAgentToolEngine(provider: provider, executors: [:])
        let task = Task.detached {
            let setting = IOSChatForegroundFixtures.makeProviderSetting()
            let messages = [IOSChatForegroundFixtures.userMessage("ask")]
            let params = IOSChatForegroundFixtures.makeParams(toolNames: [])
            return await engine.run(
                providerSetting: setting,
                messages: messages,
                params: params,
                interjections: signal
            )
        }
        let emitted = await waitForCondition(timeoutSeconds: 2) { provider.didEmit }
        XCTAssertTrue(emitted)

        task.cancel()
        let result = await task.value
        provider.completeLate()

        XCTAssertTrue(result.wasCancelled)
        XCTAssertTrue(
            result.messages.contains { $0.role == .assistant && $0.toText().contains("部分流式正文") },
            "Stopping a live-interjection-enabled stream must preserve partial streamed assistant text"
        )
    }

    // MARK: - 7. Composer stop mode & routing (Local / Cloud / Unified Mac)

    func testComposerStopRoutingForLocalCloudAndUnifiedMacDelegation() {
        // Unified timeline + Mac target selected + local run active -> stays in stop mode and stops local!
        XCTAssertTrue(
            ChatView.resolvedComposerStopMode(
                isCloudMainDialogueActive: false,
                isRemoteSendTarget: true,
                isRunActive: true,
                isRecognizingImages: false,
                hasSendableContent: false,
                sendEnabled: false,
                remoteStopTargetWorkItemId: nil,
                isSubmittingCloudDialogue: false
            )
        )
        XCTAssertEqual(
            ChatView.resolvedComposerStopAction(
                isCloudMainDialogueActive: false,
                isRecognizingImages: false,
                isLocalRunActive: true,
                unifiedRemoteTarget: (.mac, "work-mac-1")
            ),
            .localGeneration
        )

        // Unified timeline + Mac target selected + no local run + active Mac work item -> stop mode & stops Mac!
        XCTAssertTrue(
            ChatView.resolvedComposerStopMode(
                isCloudMainDialogueActive: false,
                isRemoteSendTarget: true,
                isRunActive: false,
                isRecognizingImages: false,
                hasSendableContent: false,
                sendEnabled: false,
                remoteStopTargetWorkItemId: "work-mac-1",
                isSubmittingCloudDialogue: false
            )
        )
        XCTAssertEqual(
            ChatView.resolvedComposerStopAction(
                isCloudMainDialogueActive: false,
                isRecognizingImages: false,
                isLocalRunActive: false,
                unifiedRemoteTarget: (.mac, "work-mac-1")
            ),
            .unifiedRemote(role: .mac, workItemId: "work-mac-1")
        )

        // Cloud main dialogue active -> routes to cloud main dialogue stop!
        XCTAssertTrue(
            ChatView.resolvedComposerStopMode(
                isCloudMainDialogueActive: true,
                isRemoteSendTarget: true,
                isRunActive: false,
                isRecognizingImages: false,
                hasSendableContent: false,
                sendEnabled: false,
                remoteStopTargetWorkItemId: "work-cloud-1",
                isSubmittingCloudDialogue: false
            )
        )
        XCTAssertEqual(
            ChatView.resolvedComposerStopAction(
                isCloudMainDialogueActive: true,
                isRecognizingImages: false,
                isLocalRunActive: true,
                unifiedRemoteTarget: (.mac, "work-mac-1")
            ),
            .cloudMainDialogue
        )

        // Vision recognition active -> stops vision recognition
        XCTAssertEqual(
            ChatView.resolvedComposerStopAction(
                isCloudMainDialogueActive: false,
                isRecognizingImages: true,
                isLocalRunActive: false,
                unifiedRemoteTarget: nil
            ),
            .visionRecognition
        )
    }

    // MARK: - 8. ChatViewModel.cancelGeneration preserves cancelled tool fill & clears orphan loading

    func testViewModelCancelGenerationPreservesCancelledToolFillAndClearsOrphanLoading() async throws {
        let transport = NonCooperativeSearchTransport()
        defer { transport.release() }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stop-vm-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let defaultsSuite = "stop.vm.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let sharedSettings = IOSSharedSettingsStore(userDefaults: defaults)
        let provider = IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Stop test OpenAI",
            apiKey: "test-key",
            baseUrl: "https://api.example.com/v1",
            modelName: "GPT Test",
            modelId: "gpt-test"
        )
        let added = sharedSettings.addProvider(provider)
        let chatModel = try XCTUnwrap(added.models.first { $0.type == ModelType.chat })
        sharedSettings.setCurrentChatModelId(chatModel.id.description())
        sharedSettings.setEnableWebSearch(true)
        let settingsStore = SettingsStore(
            userDefaults: defaults,
            storageKey: "stop-vm-settings-\(UUID().uuidString)"
        )
        let previousGlobalAutoApprove = IOSLocalToolExecutor.isGlobalAutoApproveEnabled
        UserDefaults.standard.set(true, forKey: "app.amber.ios.globalAutoApprove")
        defer { UserDefaults.standard.set(previousGlobalAutoApprove, forKey: "app.amber.ios.globalAutoApprove") }
        sharedSettings.syncLegacySettingsStoreForCurrentChat(settingsStore)

        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let db = IosDatabaseFactory.shared.createDatabase(
            atFilePath: directory.appendingPathComponent("stop-vm.db").path
        )
        let viewModel = ChatViewModel(
            settingsStore: settingsStore,
            sharedSettings: sharedSettings,
            searchTransport: transport,
            autoGenerateResponses: true,
            agentRuntimeDao: db.agentRuntimeDao()
        )
        viewModel.conversationStore = store
        viewModel.kernelTextProviderOverrideForTesting = HostScriptedProvider(rounds: [
            toolRound("vm-tool-1", "search_web", #"{"query":"stop preserves fill"}"#),
            textRound("must not continue"),
        ])
        viewModel.reloadFromStore()

        viewModel.inputText = "帮我查一下"
        XCTAssertTrue(viewModel.sendMessage())
        let toolEntered = await waitForCondition(timeoutSeconds: 3) { transport.isExecuting }
        XCTAssertTrue(toolEntered)

        viewModel.cancelGeneration()

        let settled = await waitForCondition(timeoutSeconds: 3) {
            !viewModel.isGenerationActive && !viewModel.isLoading
        }
        XCTAssertTrue(settled, "ViewModel must settle to idle immediately even when tool ignores cancellation")
        let output = F.toolOutputText(toolCallId: "vm-tool-1", in: viewModel.messages)
        XCTAssertTrue(
            output.contains("User cancelled."),
            "Cancelled tool output must be spliced into viewModel.messages rather than dropped by premature slot.isTerminal"
        )

        // Orphan isLoading = true with no active run must also be cleared by cancelGeneration().
        viewModel.currentRun.state.isLoading = true
        viewModel.cancelGeneration()
        XCTAssertFalse(viewModel.isLoading)
    }
}

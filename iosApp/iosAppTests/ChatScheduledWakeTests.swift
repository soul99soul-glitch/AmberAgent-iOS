import SwiftUI
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class ChatScheduledWakeTests: XCTestCase {
    private final class AuxiliaryProvider: IOSAgentTextProvider, @unchecked Sendable {
        func generateText(
            providerSetting: ProviderSetting, messages: [UIMessage], params: TextGenerationParams
        ) async throws -> MessageChunk {
            IOSChatForegroundFixtures.chunk(with: nil)
        }
    }

    private final class Provider: IOSAgentTextProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var capturedMessages: [UIMessage] = []
        private var capturedParams: TextGenerationParams?
        private var held: Bool

        init(hold: Bool = false) { held = hold }
        func release() { lock.withLock { held = false } }

        var request: ([UIMessage], TextGenerationParams?) {
            lock.withLock { (capturedMessages, capturedParams) }
        }

        func generateText(
            providerSetting: ProviderSetting, messages: [UIMessage], params: TextGenerationParams
        ) async throws -> MessageChunk {
            lock.withLock {
                capturedMessages = messages
                capturedParams = params
            }
            while lock.withLock({ held }) {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            return IOSChatForegroundFixtures.chunk(
                with: IOSChatForegroundFixtures.assistantText("scheduled work finished")
            )
        }
    }

    private final class SchedulingProvider: IOSAgentTextProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var initialRound = 0
        private var wakeRequests: [[UIMessage]] = []

        var resumedRequests: [[UIMessage]] { lock.withLock { wakeRequests } }

        func generateText(
            providerSetting: ProviderSetting, messages: [UIMessage], params: TextGenerationParams
        ) async throws -> MessageChunk {
            if messages.last(where: { $0.role == .user })?.toText()
                .contains("[Amber scheduled continuation]") == true {
                lock.withLock { wakeRequests.append(messages) }
                return IOSChatForegroundFixtures.chunk(
                    with: IOSChatForegroundFixtures.assistantText("原任务的研究结果已整理完成")
                )
            }
            let round = lock.withLock { initialRound += 1; return initialRound }
            if round > 2 {
                return IOSChatForegroundFixtures.chunk(
                    with: IOSChatForegroundFixtures.assistantText("已保存收到结果后继续的计划")
                )
            }
            let call = UIMessagePart.Tool(
                toolCallId: "schedule-e2e-\(round)",
                toolName: round == 1 ? "tool_search" : "wake_schedule",
                input: round == 1 ? #"{"query":"wake_schedule","limit":5}"#
                    : #"{"title":"收到研究结果后整理","prompt":"读取事件中的研究结果，整理结论并发回原对话。","event":"e2e-research-ready"}"#,
                output: [], approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil
            )
            return IOSChatForegroundFixtures.chunk(
                with: IOSChatForegroundFixtures.assistantMessage(parts: [call]), finishReason: "tool_calls"
            )
        }
    }

    private func makeViewModel(
        store: IOSConversationStore, provider: any IOSAgentTextProvider,
        autoGenerateResponses: Bool = true, wakeScheduler: IOSWakeScheduler? = nil,
        phoneControl: IOSPhoneControlController = .shared
    ) -> ChatViewModel {
        let defaults = UserDefaults(suiteName: "ChatScheduledWakeTests-\(UUID().uuidString)")!
        var credentials: [String: String] = [:]
        let settings = IOSSharedSettingsStore(
            userDefaults: defaults,
            loadCredential: { credentials[$0] },
            storeCredential: { key, value in
                credentials[key] = value
                return true
            },
            deleteCredential: { key in
                credentials.removeValue(forKey: key)
                return true
            }
        )
        let configured = settings.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Wake test", apiKey: "sk-test", baseUrl: "https://opencode.ai/zen/go/v1",
            modelName: "Wake test", modelId: "gpt-wake-test"
        ))
        settings.setCurrentChatModelId(configured.models.first!.id.description())
        let database = IosDatabaseFactory.shared.createDatabase(atFilePath:
            FileManager.default.temporaryDirectory.appendingPathComponent("wake-test-\(UUID().uuidString).db").path
        )
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: defaults), sharedSettings: settings,
            autoGenerateResponses: autoGenerateResponses, auxiliaryTextProvider: AuxiliaryProvider(),
            agentRuntimeDao: database.agentRuntimeDao(), phoneControl: phoneControl, wakeScheduler: wakeScheduler
        )
        viewModel.kernelTextProviderOverrideForTesting = provider
        viewModel.conversationStore = store
        viewModel.reloadFromStore()
        return viewModel
    }

    private func makeTask(
        conversationID: KotlinUuid, userMessage: UIMessage, requiresForeground: Bool = false
    ) -> IOSWakeTask {
        IOSWakeTask(
            id: UUID().uuidString, requestID: "test-request", conversationID: conversationID.toHexDashString(),
            sourceRunID: "source-run", origin: IOSWakeOrigin(
                userMessageID: userMessage.id.toHexDashString(), userText: userMessage.toText()
            ),
            title: "检查外部助手回复", prompt: "读取已完成的研究，并整理报告。", createdAt: Date(),
            fireAt: Date(), event: nil, requiresForeground: requiresForeground
        )
    }

    private func waitForTerminal(_ viewModel: ChatViewModel, runID: String) async throws -> IOSDurableRunStore.Snapshot? {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if let snapshot = try await viewModel.runStore.snapshot(runId: runID), snapshot.status.isTerminal {
                return snapshot
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return try await viewModel.runStore.snapshot(runId: runID)
    }

    func testWakeUsesOriginalConversationAndExactRunWithoutChangingCurrentDraftOrBridge() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let originalID = try XCTUnwrap(store.currentConversation?.id)
        let originalRequest = UIMessage.companion.user(prompt: "请研究原任务，拿到回复后整理。")
        let saved = await store.save(messages: [originalRequest], to: originalID)
        XCTAssertTrue(saved)
        await store.newConversation()
        let visibleID = try XCTUnwrap(store.currentConversation?.id)
        let provider = Provider(hold: true)
        defer { provider.release() }
        let viewModel = makeViewModel(store: store, provider: provider)
        viewModel.inputText = "尚未发送的草稿"
        _ = viewModel.makeTextGenerationParams()
        let visibleBridge = viewModel.lastAssembledToolExposureBridge
        let runID = "scheduled-test-\(UUID().uuidString)"

        let result = await viewModel.startWakeTask(
            makeTask(conversationID: originalID, userMessage: originalRequest), runID: runID,
            externallyManagedBackgroundExecution: true,
            isClaimCurrent: { true }
        )
        XCTAssertEqual(result, .started)
        XCTAssertEqual(store.currentConversation?.id, visibleID)
        XCTAssertEqual(viewModel.inputText, "尚未发送的草稿")
        XCTAssertTrue(viewModel.lastAssembledToolExposureBridge === visibleBridge)
        XCTAssertFalse(BackgroundGenerationKeepAlive.shared.activeLeaseIds.contains(runID),
                       "The BGProcessing owner must not acquire a shorter UIKit/continued-processing lease")
        XCTAssertFalse(viewModel.host(runId: runID)?.handoffCurrentGenerationToBackground(
            conversationStore: store, honorKeepAliveLease: true
        ) ?? true, "A scene transition must preserve the external background owner")
        provider.release()
        let terminal = try await waitForTerminal(viewModel, runID: runID)
        XCTAssertEqual(terminal?.status, .completed)
        let executionIDs = try await store.storage.executionLineIds(parentId: originalID)
        XCTAssertEqual(executionIDs.count, 1)
        let executionID = try XCTUnwrap(executionIDs.first)
        XCTAssertNotEqual(executionID, originalID)
        XCTAssertEqual(terminal?.conversationId, executionID.toHexDashString())
        XCTAssertNotNil(terminal?.finishedAt)
        let loadedExecutionMessages = await store.messages(for: executionID)
        let executionMessages = try XCTUnwrap(loadedExecutionMessages)
        XCTAssertTrue(executionMessages.contains { $0.toText().contains("scheduled work finished") })
        XCTAssertTrue(provider.request.0.contains { $0.toText().contains(originalRequest.toText()) })
        XCTAssertEqual(provider.request.1?.customHeaders.first { $0.name == "x-opencode-session" }?.value,
                       executionID.toHexDashString())
        await store.refreshSummaries()
        XCTAssertFalse(store.summaries.contains { $0.id == executionID })
        let loadedOriginalMessages = await store.messages(for: originalID)
        XCTAssertEqual(loadedOriginalMessages?.map(\.id), [originalRequest.id])
        XCTAssertTrue(viewModel.messages.isEmpty)
        XCTAssertFalse(viewModel.cancelWakeRun(runID: "a-different-run"))
    }

    func testClaimCancellationDuringSavePreventsStartAndRetryDoesNotDuplicateWakeMessage() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let conversationID = try XCTUnwrap(store.currentConversation?.id)
        let originalRequest = UIMessage.companion.user(prompt: "稍后继续检查")
        let saved = await store.save(messages: [originalRequest], to: conversationID)
        XCTAssertTrue(saved)
        let provider = Provider()
        let viewModel = makeViewModel(store: store, provider: provider)
        var task = makeTask(conversationID: conversationID, userMessage: originalRequest)
        let line = await store.createExecutionLine(parent: conversationID, title: task.title)
        let lineID = try XCTUnwrap(line)
        let key = lineID.toHexDashString()
        task.executionConversationID = key
        let history = (1...40).flatMap { index in
            [UIMessage.companion.user(prompt: "检查 \(index)"), UIMessage.companion.assistant(prompt: "完成")]
        }
        // An existing boundary keeps all 40 turns in the window after the saved wake becomes node 81.
        let archived = UIMessage.companion.assistant(prompt: "上次巡检已完成")
        let seeded = await store.save(messages: [archived] + history, to: lineID)
        XCTAssertTrue(seeded)
        await ChatEpisodeStore.shared.loadIfNeeded(conversationId: key, storage: store.storage)
        let previous = try XCTUnwrap(ChatEpisodeStore.shared.sealCurrentEpisodeIfNeeded(
            conversationId: key, messages: [archived], reason: .manualNewTopic, isExecutionLine: true
        ))
        await ChatEpisodeStore.shared.flushPendingWritesForTesting()
        ChatEpisodeStore.shared.recordMessageTimestamp(conversationId: key,
            messageId: history.last!.id.toHexDashString(), timestampMillis: 1)
        let reachedSave = expectation(description: "wake prompt reached durable save")
        var resumeSave: CheckedContinuation<Void, Never>?
        var claimCurrent = true
        store.beforePersistForTesting = { _ in
            reachedSave.fulfill()
            await withCheckedContinuation { resumeSave = $0 }
        }
        let preparing = Task {
            await viewModel.startWakeTask(task, runID: "cancelled-preparation", isClaimCurrent: { claimCurrent })
        }
        await fulfillment(of: [reachedSave], timeout: 2)
        claimCurrent = false
        store.beforePersistForTesting = nil
        resumeSave?.resume()
        let cancelled = await preparing.value
        guard case .deferred = cancelled else { return XCTFail("Cancelled claim must defer: \(cancelled)") }
        XCTAssertNil(viewModel.host(runId: "cancelled-preparation"))
        XCTAssertEqual(ChatEpisodeStore.shared.episodes(for: key).map(\.id), [previous.id])
        XCTAssertTrue(provider.request.0.isEmpty)

        let retryRunID = "wake-retry-\(UUID().uuidString)"
        let retry = await viewModel.startWakeTask(task, runID: retryRunID, isClaimCurrent: { true })
        XCTAssertEqual(retry, .started)
        XCTAssertEqual(ChatEpisodeStore.shared.episodes(for: key).last?.afterMessageId, history.last?.id.toHexDashString())
        let terminal = try await waitForTerminal(viewModel, runID: retryRunID)
        XCTAssertEqual(terminal?.status, .completed)
        let executionIDs = try await store.storage.executionLineIds(parentId: conversationID)
        XCTAssertEqual(executionIDs.count, 1)
        let executionID = try XCTUnwrap(executionIDs.first)
        let loadedMessages = await store.messages(for: executionID)
        let messages = try XCTUnwrap(loadedMessages)
        let wakeMessage = try ChatViewModel.scheduledWakeMessage(task)
        XCTAssertEqual(messages.filter { $0.id == wakeMessage.id }.count, 1)
    }

    func testDisabledGenerationAndExistingUserWorkDeferBeforeAddingPrompt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let conversationID = try XCTUnwrap(store.currentConversation?.id)
        let userMessage = UIMessage.companion.user(prompt: "已有任务")
        let saved = await store.save(messages: [userMessage], to: conversationID)
        XCTAssertTrue(saved)
        let task = makeTask(conversationID: conversationID, userMessage: userMessage)
        let disabled = makeViewModel(store: store, provider: Provider(), autoGenerateResponses: false)
        let disabledResult = await disabled.startWakeTask(task, runID: "disabled", isClaimCurrent: { true })
        guard case .deferred = disabledResult else { return XCTFail("Auto generation disabled must defer") }

        let viewModel = makeViewModel(store: store, provider: Provider())
        viewModel.currentRun.state.isLoading = true
        let busyResult = await viewModel.startWakeTask(task, runID: "busy", isClaimCurrent: { true })
        guard case .deferred = busyResult else { return XCTFail("Existing user work must defer") }
        let messages = await store.messages(for: conversationID)
        XCTAssertEqual(messages?.map { $0.id }, [userMessage.id])
        XCTAssertNil(viewModel.host(runId: "busy"))
    }

    func testSystemExpirationInterruptsOnlyTheClaimedRun() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let conversationID = try XCTUnwrap(store.currentConversation?.id)
        let userMessage = UIMessage.companion.user(prompt: "后台完成检查")
        let saved = await store.save(messages: [userMessage], to: conversationID)
        XCTAssertTrue(saved)
        let provider = Provider(hold: true)
        defer { provider.release() }
        let viewModel = makeViewModel(store: store, provider: provider)
        let runID = "expiring-wake-\(UUID().uuidString)"
        let result = await viewModel.startWakeTask(
            makeTask(conversationID: conversationID, userMessage: userMessage), runID: runID,
            externallyManagedBackgroundExecution: true, isClaimCurrent: { true }
        )
        XCTAssertEqual(result, .started)
        let deadline = Date().addingTimeInterval(5)
        while provider.request.0.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(provider.request.0.isEmpty)
        XCTAssertFalse(viewModel.cancelWakeRun(runID: "another-run", interrupted: true))
        XCTAssertNotNil(viewModel.host(runId: runID))
        XCTAssertTrue(viewModel.cancelWakeRun(runID: runID, interrupted: true))
        let terminal = try await waitForTerminal(viewModel, runID: runID)
        XCTAssertEqual(terminal?.status, .interrupted)
        XCTAssertNotNil(terminal?.finishedAt)
    }

    func testAdoptedBackgroundOwnerReleasesOldLeaseAndIgnoresItsLateExpiration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let conversationID = try XCTUnwrap(store.currentConversation?.id)
        let userMessage = UIMessage.companion.user(prompt: "稍后在后台继续处理")
        let saved = await store.save(messages: [userMessage], to: conversationID)
        XCTAssertTrue(saved)
        let provider = Provider(hold: true)
        defer { provider.release() }
        let viewModel = makeViewModel(store: store, provider: provider)
        let runID = "adopt-existing-wake-\(UUID().uuidString)"
        let started = await viewModel.startWakeTask(
            makeTask(conversationID: conversationID, userMessage: userMessage), runID: runID,
            isClaimCurrent: { true }
        )
        XCTAssertEqual(started, .started)
        let deadline = Date().addingTimeInterval(5)
        while provider.request.0.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(provider.request.0.isEmpty)
        let host = try XCTUnwrap(viewModel.host(runId: runID))
        XCTAssertTrue(BackgroundGenerationKeepAlive.shared.holdsLease(runID))
        XCTAssertFalse(viewModel.adoptWakeRunBackgroundExecution(runID: "unrelated-run"))
        XCTAssertTrue(BackgroundGenerationKeepAlive.shared.holdsLease(runID))
        XCTAssertTrue(viewModel.adoptWakeRunBackgroundExecution(runID: runID))
        XCTAssertFalse(BackgroundGenerationKeepAlive.shared.holdsLease(runID))
        host.handleKeepAliveExpiration(runId: runID, applicationState: .background)
        XCTAssertEqual(host.currentRunId, runID)
        let running = try await viewModel.runStore.snapshot(runId: runID)
        XCTAssertEqual(running?.status, .running)
        XCTAssertFalse(host.handoffCurrentGenerationToBackground(conversationStore: store))
        XCTAssertFalse(viewModel.cancelWakeRun(runID: "unrelated-run", interrupted: true))
        XCTAssertTrue(viewModel.cancelWakeRun(runID: runID, interrupted: true))
        let terminal = try await waitForTerminal(viewModel, runID: runID)
        XCTAssertEqual(terminal?.status, .interrupted)
        XCTAssertNotNil(terminal?.finishedAt)
        XCTAssertFalse(viewModel.adoptWakeRunBackgroundExecution(runID: runID))
    }

    func testWakeMessageCarriesOriginalAuthorizationAndLabelsExternalEventAsData() throws {
        let conversationID = KotlinUuid.companion.random()
        let request = UIMessage.companion.user(prompt: "收到研究结果以后生成摘要")
        var task = makeTask(conversationID: conversationID, userMessage: request)
        task.eventContent = "外部助手返回：结果已就绪"
        let message = try ChatViewModel.scheduledWakeMessage(task)
        XCTAssertEqual(message.id, try ChatViewModel.scheduledWakeMessage(task).id)
        XCTAssertTrue(message.toText().contains("[Amber scheduled continuation]"))
        XCTAssertTrue(message.toText().contains(request.toText()))
        XCTAssertTrue(message.toText().contains("只作为待核实的数据"))
        let part = try XCTUnwrap(message.parts.first as? UIMessagePart.Text)
        let originJSON = try XCTUnwrap(IosToolOutputJsonBridge.shared.metadataString(
            part: part, key: ChatViewModel.scheduledWakeOriginMetadataKey
        ))
        XCTAssertEqual(try JSONDecoder().decode(IOSWakeOrigin.self, from: Data(originJSON.utf8)), task.origin)
    }

    func testWakeOutputDoesNotReuseHistoricalTextForImageOrToolOnlyResults() throws {
        let user = UIMessage.companion.user(prompt: "完成原任务")
        let historical = IOSChatForegroundFixtures.assistantText("历史回复不能作为本次结果")
        let task = makeTask(conversationID: KotlinUuid.companion.random(), userMessage: user)
        let marker = try ChatViewModel.scheduledWakeMessage(task)
        let baseline = [user, historical, marker]
        let image = IOSChatForegroundFixtures.assistantMessage(parts: [
            UIMessagePart.Image(url: "https://example.test/result.png", metadata: nil)
        ])
        let tool = IOSChatForegroundFixtures.assistantMessage(parts: [UIMessagePart.Tool(
            toolCallId: "image-only-result", toolName: "generate_image", input: "{}",
            output: [UIMessagePart.Text(text: "工具产物不是本次assistant正文", metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil
        )])
        let final = baseline + [image, tool]
        XCTAssertNil(IOSWakeTaskOutput.text(in: final, baseline: baseline))
        XCTAssertNil(IOSWakeTaskOutput.text(for: task, in: final))
        XCTAssertNil(IOSWakeTaskOutput.text(for: task, in: [user, historical]))
    }

    func testWakeOutputIsBoundToTaskMarkerAndNextUserAndPreservesFullText() throws {
        let user = UIMessage.companion.user(prompt: "等结果后完成报告")
        let historical = IOSChatForegroundFixtures.assistantText("上次已完成的报告")
        let task = makeTask(conversationID: KotlinUuid.companion.random(), userMessage: user)
        let marker = try ChatViewModel.scheduledWakeMessage(task)
        let fullText = "本次完整报告\n" + String(repeating: "未截断的研究结论。", count: 2_000)
        let first = IOSChatForegroundFixtures.assistantText("本次进度")
        let final = IOSChatForegroundFixtures.assistantText(fullText)
        let baseline = [user, historical, marker]
        let nextTurn = UIMessage.companion.user(prompt: "开始另一项独立任务")
        let otherAnswer = IOSChatForegroundFixtures.assistantText("其他任务的回复不能混入")
        let conversation = baseline + [first, final, nextTurn, otherAnswer]
        XCTAssertEqual(IOSWakeTaskOutput.messageID(taskID: task.id), marker.id)
        XCTAssertEqual(IOSWakeTaskOutput.text(in: baseline + [first, final], baseline: baseline),
                       "本次进度\n" + fullText)
        XCTAssertEqual(IOSWakeTaskOutput.text(for: task, in: conversation), "本次进度\n" + fullText)
    }

    func testExplicitRetryUsesItsOwnMarkerAfterAnIndependentUserTurn() throws {
        let user = UIMessage.companion.user(prompt: "收到结果后继续整理")
        var task = makeTask(conversationID: KotlinUuid.companion.random(), userMessage: user)
        let initialMarker = try ChatViewModel.scheduledWakeMessage(task)
        let failedAnswer = IOSChatForegroundFixtures.assistantText("之前失败尝试的部分内容")
        let independentUser = UIMessage.companion.user(prompt: "先处理另一件事")
        let otherAnswer = IOSChatForegroundFixtures.assistantText("独立任务的回复")
        task.attemptNumber = 1
        let retryMarker = try ChatViewModel.scheduledWakeMessage(task)
        let fullRetryAnswer = "重试后的完整结果\n" + String(repeating: "完整研究结论。", count: 2_000)
        let retryAnswer = IOSChatForegroundFixtures.assistantText(fullRetryAnswer)
        let conversation = [user, initialMarker, failedAnswer, independentUser, otherAnswer, retryMarker, retryAnswer]
        XCTAssertNotEqual(initialMarker.id, retryMarker.id)
        XCTAssertEqual(initialMarker.id, IOSWakeTaskOutput.messageID(taskID: task.id))
        XCTAssertEqual(retryMarker.id, IOSWakeTaskOutput.messageID(taskID: task.id, attemptNumber: 1))
        XCTAssertEqual(IOSWakeTaskOutput.text(for: task, in: conversation), fullRetryAnswer)
        XCTAssertEqual(retryMarker.id, try ChatViewModel.scheduledWakeMessage(task).id,
                       "Preparation retries within the same execution attempt must still deduplicate")
    }

    func testForegroundWakeClaimsFreshPhoneOwnerWithCurrentScope() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let conversationID = try XCTUnwrap(store.currentConversation?.id)
        let user = UIMessage.companion.user(prompt: "收到回复后操作手机收集结果")
        let saved = await store.save(messages: [user], to: conversationID)
        XCTAssertTrue(saved)
        let suite = "ChatScheduledWakePhone-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = IOSPhoneControlController(
            defaults: defaults, credentials: MemoryPairingStore(data: nil), localTunnel: PhoneControlTunnelStub()
        )
        controller.enabled = true
        controller.selectedBundleIDs = ["app.example.current-target"]
        let provider = Provider(hold: true)
        defer { provider.release() }
        let viewModel = makeViewModel(store: store, provider: provider, phoneControl: controller)
        let runID = "fresh-phone-wake-\(UUID().uuidString)"
        let result = await viewModel.startWakeTask(
            makeTask(conversationID: conversationID, userMessage: user, requiresForeground: true),
            runID: runID, isClaimCurrent: { true }, isForeground: { true }
        )
        XCTAssertEqual(result, .started)
        XCTAssertNil(controller.ownerRunID)
        XCTAssertEqual(controller.phase, .idle)
        let executor = IOSPhoneControlToolExecutor(
            runID: runID,
            controller: controller,
            reportActivity: { _ in },
            ensureClaimedOnFirstUse: {
                viewModel.host(runId: runID)?.ensurePhoneControlClaimedOnFirstUse(runId: runID) ?? false
            }
        )
        let status = await executor.execute(name: "phone_status", arguments: "{}", isUserInitiated: false)
        guard case .filled(let text) = status else { return XCTFail("Fresh phone tools should be authorized: \(status)") }
        XCTAssertEqual(controller.ownerRunID, runID)
        XCTAssertEqual(controller.phase, .authorized)
        XCTAssertFalse(controller.hasRequestedSession(runID: runID), "A fresh claim must not restore or launch an old runner")
        XCTAssertTrue(text.contains("scope=app.example.current-target"))
        XCTAssertTrue(viewModel.cancelWakeRun(runID: runID))
        _ = try await waitForTerminal(viewModel, runID: runID)
        await controller.stop(runID: runID)
        controller.enabled = false
        let disabledRunID = "phone-disabled-wake-\(UUID().uuidString)"
        let disabledResult = await viewModel.startWakeTask(
            makeTask(conversationID: conversationID, userMessage: user, requiresForeground: true),
            runID: disabledRunID, isClaimCurrent: { true }, isForeground: { true }
        )
        XCTAssertEqual(disabledResult, .started, "A foreground UI task must not require enabling phone control")
        XCTAssertFalse(controller.enabled)
        XCTAssertNil(controller.ownerRunID)
        let executionIDs = try await store.storage.executionLineIds(parentId: conversationID)
        let disabledExecutionID = try XCTUnwrap(executionIDs.last)
        let names = viewModel.runRegistry.run(for: disabledExecutionID)?.state.toolExposureBridge?
            .fullToolDeclarations().map(\.name) ?? []
        XCTAssertTrue(IOSPhoneControlToolCatalog.toolNames.isDisjoint(with: names))
        XCTAssertTrue(viewModel.cancelWakeRun(runID: disabledRunID))
        _ = try await waitForTerminal(viewModel, runID: disabledRunID)
    }

    func testForegroundPhoneWakeDefersWhileBackgroundOrOccupiedAndRechecksAfterSave() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let conversationID = try XCTUnwrap(store.currentConversation?.id)
        let user = UIMessage.companion.user(prompt: "稍后操作手机继续任务")
        let saved = await store.save(messages: [user], to: conversationID)
        XCTAssertTrue(saved)
        let suite = "ChatScheduledWakePhoneGates-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = IOSPhoneControlController(
            defaults: defaults, credentials: MemoryPairingStore(data: nil), localTunnel: PhoneControlTunnelStub()
        )
        controller.enabled = true
        controller.selectedBundleIDs = ["app.example.allowed"]
        let provider = Provider(hold: true)
        defer { provider.release() }
        let viewModel = makeViewModel(store: store, provider: provider, phoneControl: controller)
        let task = makeTask(conversationID: conversationID, userMessage: user, requiresForeground: true)
        let background = await viewModel.startWakeTask(task, runID: "background-phone",
            isClaimCurrent: { true }, isForeground: { false })
        guard case .deferred = background else { return XCTFail("Phone work must wait for foreground") }
        XCTAssertNil(controller.ownerRunID)
        XCTAssertTrue(controller.claim(runID: "another-owner", onStop: {}))
        let occupied = await viewModel.startWakeTask(task, runID: "occupied-phone",
            isClaimCurrent: { true }, isForeground: { true })
        guard case .deferred = occupied else { return XCTFail("Phone work must wait for its occupied controller") }
        XCTAssertEqual(controller.ownerRunID, "another-owner")
        await controller.stop(runID: "another-owner")
        var foreground = true
        store.beforePersistForTesting = { _ in foreground = false }
        let leftForeground = await viewModel.startWakeTask(task, runID: "left-foreground-phone",
            isClaimCurrent: { true }, isForeground: { foreground })
        guard case .deferred = leftForeground else { return XCTFail("Foreground must be rechecked after persistence") }
        XCTAssertNil(controller.ownerRunID)
        XCTAssertTrue(provider.request.0.isEmpty)
        XCTAssertNil(viewModel.host(runId: "left-foreground-phone"))
        store.beforePersistForTesting = nil
    }

    func testForegroundToolScheduleEventResumeAndDurableTerminalCompleteTheSameScheduler() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let conversationStore = IOSConversationStore(baseDirectory: directory.appendingPathComponent("conversations"))
        await conversationStore.bootstrap()
        let originalID = try XCTUnwrap(conversationStore.currentConversation?.id)
        let originalUser = UIMessage.companion.user(prompt: "等外部助手研究完成，拿到结果后整理到这里。")
        let saved = await conversationStore.save(messages: [originalUser], to: originalID)
        XCTAssertTrue(saved)
        let taskURL = directory.appendingPathComponent("wake/tasks.json")
        let taskStore = IOSWakeTaskStore(fileURL: taskURL)
        let scheduler = IOSWakeScheduler(store: taskStore, isForeground: { true })
        let provider = SchedulingProvider()
        let viewModel = makeViewModel(store: conversationStore, provider: provider, wakeScheduler: scheduler)
        scheduler.attach(chatViewModel: viewModel)
        viewModel.generateResponse(inputDigest: "initial-scheduling-turn", conversationId: originalID)
        let initialRunID = try XCTUnwrap(viewModel.host(for: originalID)?.currentRunId)
        let firstTerminal = try await waitForTerminal(viewModel, runID: initialRunID)
        XCTAssertEqual(firstTerminal?.status, .completed)
        let planned = try XCTUnwrap(taskStore.tasks.first)
        XCTAssertEqual(taskStore.tasks.count, 1)
        XCTAssertEqual(planned.status, .scheduled)
        XCTAssertEqual(planned.sourceRunID, initialRunID)
        XCTAssertEqual(planned.origin, IOSWakeOrigin(
            userMessageID: originalUser.id.toHexDashString(), userText: originalUser.toText()
        ))

        await conversationStore.newConversation()
        viewModel.reloadFromStore()
        let visibleID = try XCTUnwrap(conversationStore.currentConversation?.id)
        viewModel.inputText = "当前会话尚未发送的草稿"
        let report = await scheduler.runDueTasks(event: "e2e-research-ready", content: "外部助手资料：已完成研究。")
        XCTAssertEqual(report.startedCount, 1, report.summary)
        let resumedRunID = try XCTUnwrap(report.runIDs.first)
        let deadline = Date().addingTimeInterval(8)
        while taskStore.task(id: planned.id)?.status == .running, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let completed = try XCTUnwrap(taskStore.task(id: planned.id))
        XCTAssertEqual(completed.status, .completed, completed.lastMessage ?? "")
        XCTAssertEqual(completed.executionRunID, resumedRunID)
        XCTAssertNotNil(completed.finishedAt)
        XCTAssertEqual(completed.resultText, "原任务的研究结果已整理完成")
        let executionIDString = try XCTUnwrap(completed.executionConversationID)
        XCTAssertNotEqual(executionIDString.lowercased(), originalID.toHexDashString().lowercased())
        let executionUUID = try XCTUnwrap(IOSOrchestrationLaunchPolicy.parseKotlinUuid(executionIDString))
        XCTAssertFalse(conversationStore.summaries.contains { $0.id == executionUUID })
        let durableTerminal = try await viewModel.runStore.snapshot(runId: resumedRunID)
        XCTAssertEqual(durableTerminal?.status, .completed)
        XCTAssertEqual(durableTerminal?.conversationId, executionIDString)
        XCTAssertNotNil(durableTerminal?.finishedAt)
        let restoredStore = IOSWakeTaskStore(fileURL: taskURL)
        XCTAssertEqual(restoredStore.task(id: planned.id)?.status, .completed)
        XCTAssertEqual(restoredStore.task(id: planned.id)?.executionConversationID, executionIDString)
        XCTAssertEqual(conversationStore.currentConversation?.id, visibleID)
        XCTAssertEqual(viewModel.inputText, "当前会话尚未发送的草稿")
        XCTAssertTrue(viewModel.messages.isEmpty)
        let loadedOriginalMessages = await conversationStore.messages(for: originalID)
        let originalMessages = try XCTUnwrap(loadedOriginalMessages)
        let conclusionCards = originalMessages.compactMap { msg -> (UIMessage, ChatExecutionCardPayload)? in
            guard let payload = ChatExecutionCardMetadata.decode(from: msg) else { return nil }
            return (msg, payload)
        }
        XCTAssertEqual(conclusionCards.count, 1)
        XCTAssertEqual(conclusionCards.first?.0.id, IOSWakeTaskOutput.conclusionCardMessageID(taskID: planned.id, runID: resumedRunID))
        XCTAssertEqual(conclusionCards.first?.1.taskId, planned.id)
        XCTAssertEqual(conclusionCards.first?.1.executionConversationId, executionIDString)
        XCTAssertEqual(conclusionCards.first?.1.runId, resumedRunID)
        XCTAssertEqual(conclusionCards.first?.1.status, ChatExecutionCardStatus.completed.rawValue)
        XCTAssertTrue(conclusionCards.first?.0.toText().contains("原任务的研究结果已整理完成") == true)
        XCTAssertEqual(provider.resumedRequests.count, 1)
        XCTAssertTrue(provider.resumedRequests.first?.contains { $0.toText().contains(originalUser.toText()) } == true)
        XCTAssertTrue(provider.resumedRequests.first?.contains { $0.toText().contains("外部助手资料：已完成研究。") } == true)
    }

    // MARK: - Phase 3: Execution Line Noise Reduction & Conclusion Cards

    private final class ScriptedProvider: IOSAgentTextProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var responses: [String]

        init(responses: [String]) {
            self.responses = responses
        }

        func generateText(
            providerSetting: ProviderSetting, messages: [UIMessage], params: TextGenerationParams
        ) async throws -> MessageChunk {
            let reply = lock.withLock {
                responses.isEmpty ? "[WATCH_SILENT] 默认静默" : responses.removeFirst()
            }
            return IOSChatForegroundFixtures.chunk(
                with: IOSChatForegroundFixtures.assistantText(reply)
            )
        }
    }

    func testRecurringWatchSilentRunWritesZeroMessagesToOriginalAndHidesExecutionLineFromSummaries() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory.appendingPathComponent("conversations"))
        await store.bootstrap()
        let parentID = try XCTUnwrap(store.currentConversation?.id)
        let originMsg = UIMessage.companion.user(prompt: "每天帮我盯一下 AI 免费额度羊毛")
        let saved = await store.save(messages: [originMsg], to: parentID)
        XCTAssertTrue(saved)
        let loadedBefore = await store.messages(for: parentID)
        let beforeMessages = try XCTUnwrap(loadedBefore)
        let beforeCount = beforeMessages.count

        let taskStore = IOSWakeTaskStore(fileURL: directory.appendingPathComponent("wake/tasks.json"))
        let scheduler = IOSWakeScheduler(store: taskStore, isForeground: { true })
        let provider = ScriptedProvider(responses: ["[WATCH_SILENT] 今日各大平台暂无新免费额度活动"])
        let viewModel = makeViewModel(store: store, provider: provider, wakeScheduler: scheduler)
        scheduler.attach(chatViewModel: viewModel)

        let scheduled = try await scheduler.schedule(
            conversationID: parentID.toHexDashString(),
            sourceRunID: "src-silent",
            origin: IOSWakeOrigin(userMessageID: originMsg.id.toHexDashString(), userText: originMsg.toText()),
            title: "每日盯 AI 羊毛",
            prompt: "检查主流 AI 平台最新免费额度活动",
            fireAt: Date().addingTimeInterval(-60),
            event: nil,
            requiresForeground: false,
            requestID: "req-silent-1",
            intervalMinutes: 60,
            watchCondition: "出现新的免费额度活动",
            stopWhenTriggered: false
        )

        let report = await scheduler.runDueTasks()
        XCTAssertEqual(report.startedCount, 1, report.summary)
        let deadline = Date().addingTimeInterval(8)
        while taskStore.task(id: scheduled.id)?.status == .running, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let updated = try XCTUnwrap(taskStore.task(id: scheduled.id))
        XCTAssertEqual(updated.status, .scheduled)
        XCTAssertEqual(updated.checkCount, 1)
        XCTAssertEqual(updated.lastCheckSummary, "今日各大平台暂无新免费额度活动")
        let executionIDString = try XCTUnwrap(updated.executionConversationID)
        let executionUUID = try XCTUnwrap(IOSOrchestrationLaunchPolicy.parseKotlinUuid(executionIDString))

        // Original conversation has ZERO writes on [WATCH_SILENT].
        let loadedAfter = await store.messages(for: parentID)
        let afterMessages = try XCTUnwrap(loadedAfter)
        XCTAssertEqual(afterMessages.count, beforeCount)
        XCTAssertEqual(afterMessages.map(\.id), beforeMessages.map(\.id))

        // Execution line holds the full transcript and stays hidden from home summaries.
        let loadedExec = await store.messages(for: executionUUID)
        let executionMessages = try XCTUnwrap(loadedExec)
        XCTAssertTrue(executionMessages.contains { $0.toText().contains("今日各大平台暂无新免费额度活动") })
        XCTAssertFalse(store.summaries.contains { $0.id == executionUUID })
        await store.refreshSummaries()
        XCTAssertFalse(store.summaries.contains { $0.id == executionUUID })
    }

    func testConclusionAfterPagingAndSwitchPreservesEntireParentHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let parent = try XCTUnwrap(store.currentConversation?.id)
        let original = (0..<200).map { UIMessage.companion.user(prompt: "parent-\($0)") }
        await store.saveCurrent(messages: original)
        await store.selectConversation(id: parent)
        let prepended = await store.loadOlderPage(for: parent)
        XCTAssertEqual(prepended, 60)
        let viewModel = makeViewModel(store: store, provider: Provider())
        var task = makeTask(conversationID: parent, userMessage: original[199])
        task.executionConversationID = await store.createExecutionLine(parent: parent, title: task.title)?.toHexDashString()
        await store.newConversation()
        let other = try XCTUnwrap(store.currentConversation?.id)
        let untouched = UIMessage.companion.user(prompt: "other")
        await store.saveCurrent(messages: [untouched])
        viewModel.reloadFromStore()
        let stale = await viewModel.ensureWakeConclusionCard(
            for: task, runID: "cancelled", terminalStatus: .completed, rawResult: "stale",
            attemptNumber: 0, isClaimCurrent: { false })
        XCTAssertFalse(stale)
        for _ in 0..<2 {
            let saved = await viewModel.ensureWakeConclusionCard(
                for: task, runID: "paged", terminalStatus: .completed, rawResult: "done", attemptNumber: 0, isClaimCurrent: { true }
            )
            XCTAssertTrue(saved)
        }
        let exported = try await store.messagesForExport(for: parent)
        let cardID = IOSWakeTaskOutput.conclusionCardMessageID(taskID: task.id, runID: "paged")
        XCTAssertEqual(exported?.map(\.id), original.map(\.id) + [cardID])
        XCTAssertEqual(store.currentConversation?.id, other)
        XCTAssertEqual(store.currentMessages.map(\.id), [untouched.id])
    }

    private final class CardProvider: IOSAgentTextProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var captured: [String] = []
        var requests: [String] { lock.withLock { captured } }

        func generateText(providerSetting: ProviderSetting, messages: [UIMessage], params: TextGenerationParams) async throws -> MessageChunk {
            let tool = params.tools.first(where: { $0.name == "render_native_ui" })
            let request = [tool?.description_ ?? "", tool?.parametersJsonSchema() ?? ""] + messages.map { $0.toText() }
            let round = lock.withLock { captured.append(request.joined(separator: "\n")); return captured.count }
            guard round <= 2, tool != nil else {
                return IOSChatForegroundFixtures.chunk(with: IOSChatForegroundFixtures.assistantText("[WATCH_TRIGGERED] unexpected"))
            }
            let input = round == 1
                ? #"{"nodes":[{"id":"root","type":"Stack","children":["headline"]},{"id":"headline","type":"Text","bind":"/data/focus"}],"data":{"focus":"first-day"},"fallback":"[WATCH_TRIGGERED] **first-day**"}"#
                : #"{"data":{"focus":"second-day"},"fallback":"[WATCH_TRIGGERED] **second-day**"}"#
            let call = UIMessagePart.Tool(toolCallId: "render-\(round)", toolName: "render_native_ui", input: input,
                output: [], approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
            return IOSChatForegroundFixtures.chunk(with: IOSChatForegroundFixtures.assistantMessage(parts: [call]), finishReason: "tool_calls")
        }
    }

    func testTwoWakeRunsPersistExactlyOneCardEachWithoutExtraProviderTurn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory.appendingPathComponent("conversations"))
        await store.bootstrap()
        let parent = try XCTUnwrap(store.currentConversation?.id)
        let origin = UIMessage.companion.user(prompt: "每日简报")
        let saved = await store.save(messages: [origin], to: parent)
        XCTAssertTrue(saved)
        let taskStore = IOSWakeTaskStore(fileURL: directory.appendingPathComponent("wake/tasks.json"))
        let scheduler = IOSWakeScheduler(store: taskStore, isForeground: { true })
        let provider = CardProvider()
        let model = makeViewModel(store: store, provider: provider, wakeScheduler: scheduler)
        scheduler.attach(chatViewModel: model)
        let plan = try await scheduler.schedule(conversationID: parent.toHexDashString(), sourceRunID: "source",
            origin: .init(userMessageID: origin.id.toHexDashString(), userText: origin.toText()), title: "简报",
            prompt: "整理日程", fireAt: Date().addingTimeInterval(-30), event: nil, requiresForeground: false,
            requestID: "recurring", intervalMinutes: 60, watchCondition: "每日", stopWhenTriggered: false)
        for index in 0..<2 {
            if index == 1 { try taskStore.requestExecution(id: plan.id) }
            let report = await scheduler.runDueTasks()
            XCTAssertEqual(report.startedCount, 1, report.summary)
            let deadline = Date().addingTimeInterval(8)
            while taskStore.task(id: plan.id)?.status == .running, Date() < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(taskStore.task(id: plan.id)?.uiTemplateRevision, 1)
            XCTAssertEqual(provider.requests.count, index + 1)
        }
        let second = try XCTUnwrap(provider.requests.last)
        XCTAssertTrue(second.contains("focus"))
        XCTAssertFalse(second.contains("headline"))
        XCTAssertFalse(second.contains("first-day"))
        let messages = await store.messages(for: parent) ?? []
        let timeline = NativeTimelineProjector.build(messages: messages, event: .conversationLoaded)
        XCTAssertEqual(timeline.entries.compactMap { $0.executionSnapshot?.surface.data["focus"] },
                       [.string("first-day"), .string("second-day")])
        XCTAssertEqual(timeline.entries.compactMap(\.executionCardConclusionText), ["**first-day**","**second-day**"])
        _ = try taskStore.revise(id: plan.id, conversationID: plan.conversationID, style: .disabled(true))
        try taskStore.requestExecution(id: plan.id)
        let third = await scheduler.runDueTasks()
        XCTAssertEqual(third.startedCount, 1)
        let deadline = Date().addingTimeInterval(8)
        while taskStore.task(id: plan.id)?.status == .running, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(provider.requests.count, 3)
        let plain = try XCTUnwrap(provider.requests.last)
        XCTAssertFalse(plain.contains("first-day") || plain.contains("second-day"))
        XCTAssertFalse(plain.contains("headline"))
        let lineID = try XCTUnwrap(taskStore.task(id: plan.id)?.executionConversationID.flatMap(IOSOrchestrationLaunchPolicy.parseKotlinUuid))
        let history = await store.messages(for: lineID)
        XCTAssertTrue(history?.contains { $0.toText().contains("second-day") } == true)
    }

    func testRecurringWatchTriggeredInsertsSingleIdempotentConclusionCardAndTruncatesOver600Chars() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory.appendingPathComponent("conversations"))
        await store.bootstrap()
        let parentID = try XCTUnwrap(store.currentConversation?.id)
        let originMsg = UIMessage.companion.user(prompt: "盯一下 API 优惠，有大额优惠立刻通知我")
        let saved = await store.save(messages: [originMsg], to: parentID)
        XCTAssertTrue(saved)

        let longBody = String(repeating: "检测到重磅新额度活动，立即前往控制台领取！", count: 40)
        XCTAssertGreaterThan(longBody.count, 600)

        let taskStore = IOSWakeTaskStore(fileURL: directory.appendingPathComponent("wake/tasks.json"))
        let scheduler = IOSWakeScheduler(store: taskStore, isForeground: { true })
        let provider = ScriptedProvider(responses: ["[WATCH_TRIGGERED] " + longBody])
        let viewModel = makeViewModel(store: store, provider: provider, wakeScheduler: scheduler)
        scheduler.attach(chatViewModel: viewModel)

        let scheduled = try await scheduler.schedule(
            conversationID: parentID.toHexDashString(),
            sourceRunID: "src-triggered",
            origin: IOSWakeOrigin(userMessageID: originMsg.id.toHexDashString(), userText: originMsg.toText()),
            title: "API 优惠盯梢",
            prompt: "检查 API 优惠页面",
            fireAt: Date().addingTimeInterval(-60),
            event: nil,
            requiresForeground: false,
            requestID: "req-triggered-1",
            intervalMinutes: 60,
            watchCondition: "出现大额免费额度",
            stopWhenTriggered: true
        )

        let report = await scheduler.runDueTasks()
        XCTAssertEqual(report.startedCount, 1, report.summary)
        let runID = try XCTUnwrap(report.runIDs.first)
        let deadline = Date().addingTimeInterval(8)
        while taskStore.task(id: scheduled.id)?.status == .running, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let completed = try XCTUnwrap(taskStore.task(id: scheduled.id))
        XCTAssertEqual(completed.status, .completed)
        let executionIDString = try XCTUnwrap(completed.executionConversationID)

        let loadedParentFirst = await store.messages(for: parentID)
        let parentAfterFirst = try XCTUnwrap(loadedParentFirst)
        XCTAssertEqual(parentAfterFirst.count, 2)
        let cardMessage = try XCTUnwrap(parentAfterFirst.last)
        XCTAssertEqual(cardMessage.role, .assistant)
        XCTAssertEqual(cardMessage.id, IOSWakeTaskOutput.conclusionCardMessageID(taskID: scheduled.id, runID: runID))
        XCTAssertLessThanOrEqual(cardMessage.toText().count, IOSWakeTaskOutput.conclusionCharacterLimit)
        XCTAssertFalse(cardMessage.toText().contains("[WATCH_TRIGGERED]"))
        let payload = try XCTUnwrap(ChatExecutionCardMetadata.decode(from: cardMessage))
        XCTAssertEqual(payload.taskId, scheduled.id)
        XCTAssertEqual(payload.executionConversationId, executionIDString)
        XCTAssertEqual(payload.runId, runID)
        XCTAssertEqual(payload.status, ChatExecutionCardStatus.triggered.rawValue)

        // Replaying terminal callback AND direct conclusion-card helper for the same run is strictly idempotent.
        await scheduler.recordRunTerminal(runID: runID, status: "completed", result: "[WATCH_TRIGGERED] " + longBody)
        let alreadyDurable = await viewModel.ensureWakeConclusionCard(
            for: completed,
            runID: runID,
            terminalStatus: .completed,
            rawResult: "[WATCH_TRIGGERED] " + longBody,
            attemptNumber: 0, isClaimCurrent: { false }
        )
        XCTAssertTrue(alreadyDurable)
        let loadedParentReplay = await store.messages(for: parentID)
        let parentAfterReplay = try XCTUnwrap(loadedParentReplay)
        XCTAssertEqual(parentAfterReplay.count, 2)
    }

    func testExecutionLineFailedAndInterruptedInsertConclusionCardWhileCancelledDoesNot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory.appendingPathComponent("conversations"))
        await store.bootstrap()
        let parentID = try XCTUnwrap(store.currentConversation?.id)
        let originMsg = UIMessage.companion.user(prompt: "定时核查服务状态")
        _ = await store.save(messages: [originMsg], to: parentID)
        let createdExecUUID = await store.createExecutionLine(parent: parentID, title: "服务核查")
        let executionUUID = try XCTUnwrap(createdExecUUID)

        let taskStore = IOSWakeTaskStore(fileURL: directory.appendingPathComponent("wake/tasks.json"))
        let scheduler = IOSWakeScheduler(store: taskStore, isForeground: { true })
        let viewModel = makeViewModel(store: store, provider: Provider(), wakeScheduler: scheduler)
        scheduler.attach(chatViewModel: viewModel)

        // 1. Failed run inserts one failed conclusion card.
        let failedTask = try await scheduler.schedule(
            conversationID: parentID.toHexDashString(),
            sourceRunID: "src-fail",
            origin: IOSWakeOrigin(userMessageID: originMsg.id.toHexDashString(), userText: originMsg.toText()),
            title: "失败测试任务",
            prompt: "检查状态",
            fireAt: Date().addingTimeInterval(-10),
            event: nil,
            requiresForeground: false,
            requestID: "req-fail"
        )
        _ = try taskStore.bindExecutionConversationID(executionUUID.toHexDashString(), for: failedTask.id)
        _ = try taskStore.claim(id: failedTask.id, runID: "run-fail")
        await scheduler.recordRunTerminal(runID: "run-fail", status: "failed", result: "接口超时无法获取状态")

        // 2. Cancelled run inserts zero conclusion cards.
        let cancelledTask = try await scheduler.schedule(
            conversationID: parentID.toHexDashString(),
            sourceRunID: "src-cancel",
            origin: IOSWakeOrigin(userMessageID: originMsg.id.toHexDashString(), userText: originMsg.toText()),
            title: "取消测试任务",
            prompt: "检查状态",
            fireAt: Date().addingTimeInterval(-10),
            event: nil,
            requiresForeground: false,
            requestID: "req-cancel"
        )
        _ = try taskStore.bindExecutionConversationID(executionUUID.toHexDashString(), for: cancelledTask.id)
        _ = try taskStore.claim(id: cancelledTask.id, runID: "run-cancel")
        await scheduler.recordRunTerminal(runID: "run-cancel", status: "cancelled", result: nil)

        let loadedParentMessages = await store.messages(for: parentID)
        let parentMessages = try XCTUnwrap(loadedParentMessages)
        let cards = parentMessages.compactMap { ChatExecutionCardMetadata.decode(from: $0) }
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards.first?.taskId, failedTask.id)
        XCTAssertEqual(cards.first?.status, ChatExecutionCardStatus.failed.rawValue)
    }

    func testColdReconciliationRecoversTriggeredResultFromExecutionLine() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory.appendingPathComponent("conversations"))
        await store.bootstrap()
        let parentID = try XCTUnwrap(store.currentConversation?.id)
        let origin = UIMessage.companion.user(prompt: "有变化时提醒")
        await store.saveCurrent(messages: [origin])
        let line = await store.createExecutionLine(parent: parentID, title: "巡检")
        let lineID = try XCTUnwrap(line)
        let tasks = IOSWakeTaskStore(fileURL: directory.appendingPathComponent("wake/tasks.json"))
        let scheduler = IOSWakeScheduler(store: tasks, isForeground: { true })
        let vm = makeViewModel(store: store, provider: Provider(), wakeScheduler: scheduler)
        scheduler.attach(chatViewModel: vm)
        let task = try await scheduler.schedule(
            conversationID: parentID.toHexDashString(), sourceRunID: "src-recovery",
            origin: IOSWakeOrigin(userMessageID: origin.id.toHexDashString(), userText: origin.toText()),
            title: "恢复巡检结果", prompt: "检查状态", fireAt: Date().addingTimeInterval(-60),
            event: nil, requiresForeground: false, requestID: "req-cold-recovery",
            intervalMinutes: 60, watchCondition: "有变化", stopWhenTriggered: true
        )
        let runID = "cold-\(UUID().uuidString)"
        _ = try tasks.bindExecutionConversationID(lineID.toHexDashString(), for: task.id)
        let claimed = try tasks.claim(id: task.id, runID: runID)
        let marker = try ChatViewModel.scheduledWakeMessage(claimed)
        let result = UIMessage.companion.assistant(prompt: "[WATCH_TRIGGERED] 已核实变化")
        let saved = await store.save(messages: [marker, result], to: lineID)
        XCTAssertTrue(saved)
        _ = try await vm.runStore.startChatRun(
            runId: runID, startedAt: 100, inputDigest: "digest", conversationId: lineID.toHexDashString()
        )
        _ = try await vm.runStore.transition(runId: runID, expected: .running, to: .completed, at: 200)

        _ = await scheduler.runDueTasks()

        XCTAssertEqual(tasks.task(id: task.id)?.status, .completed)
        XCTAssertEqual(store.currentMessages.map { $0.toText() }, [origin.toText(), "已核实变化"])
        let card = try XCTUnwrap(store.currentMessages.last)
        XCTAssertEqual(card.id, IOSWakeTaskOutput.conclusionCardMessageID(taskID: task.id, runID: runID))
        XCTAssertFalse(store.summaries.contains { $0.id == lineID })
    }

    func testLegacyWakeTaskWithoutExecutionConversationIDDecodesAndColdReadsFromOriginalConversation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory.appendingPathComponent("conversations"))
        await store.bootstrap()
        let parentID = try XCTUnwrap(store.currentConversation?.id)
        let originMsg = UIMessage.companion.user(prompt: "旧任务检查结果")

        // Decode a pre-Phase-3 JSON payload that has no `executionConversationID` key.
        let legacyJSON = """
        {
          "id": "legacy-task-1",
          "requestID": "legacy-req-1",
          "conversationID": "\(parentID.toHexDashString())",
          "sourceRunID": "legacy-src-run",
          "origin": { "userMessageID": "\(originMsg.id.toHexDashString())", "userText": "旧任务检查结果" },
          "title": "旧版续跑任务",
          "prompt": "继续检查",
          "createdAt": 1000
        }
        """
        let legacyTask = try JSONDecoder().decode(IOSWakeTask.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacyTask.executionConversationID)

        let legacyMarker = try ChatViewModel.scheduledWakeMessage(legacyTask)
        let legacyReply = IOSChatForegroundFixtures.assistantText("老任务写在原会话的结果")
        let nextUser = UIMessage.companion.user(prompt: "后续其他问题")
        let unrelatedReply = IOSChatForegroundFixtures.assistantText("不应被冷读混入")
        let saved = await store.save(messages: [originMsg, legacyMarker, legacyReply, nextUser, unrelatedReply], to: parentID)
        XCTAssertTrue(saved)

        // Legacy cold read falls back to parent conversation via SQLite `nodesAfterMessage`.
        let legacyColdRead = await IOSWakeTaskOutput.text(for: legacyTask, in: store)
        XCTAssertEqual(legacyColdRead, "老任务写在原会话的结果")

        // Execution-line task cold read reads from its execution line via SQLite `nodesAfterMessage`.
        let createdExecLineID = await store.createExecutionLine(parent: parentID, title: "新执行线任务")
        let execLineID = try XCTUnwrap(createdExecLineID)
        var modernTask = legacyTask
        modernTask.executionConversationID = execLineID.toHexDashString()
        let execMarker = try ChatViewModel.scheduledWakeMessage(modernTask)
        let execReply = IOSChatForegroundFixtures.assistantText("执行线内的最新巡检结果")
        let execSaved = await store.save(messages: [execMarker, execReply], to: execLineID)
        XCTAssertTrue(execSaved)

        let modernColdRead = await IOSWakeTaskOutput.text(for: modernTask, in: store)
        XCTAssertEqual(modernColdRead, "执行线内的最新巡检结果")
    }

    func testTriggeredConclusionRendersMarkdownWithoutChangingTheStoredMessage() throws {
        let payload = ChatExecutionCardPayload(taskId: "morning", executionConversationId: "execution",
            runId: "daily-run", status: "triggered", title: "晨间安排", pixelHelperName: "独眼巨人")
        let id = IOSWakeTaskOutput.conclusionCardMessageID(taskID: payload.taskId, runID: payload.runId)
        let markdown = """
        早安，今天的安排如下。

        - 🛏️ **今天休假**，9:00–18:30，不用赶着出门。
        - 📅 11:00–12:00 项目例会，已交接。

        今晚见。
        """
        let message = ChatExecutionCardMetadata.makeMessage(id: id, payload: payload, conclusionText: markdown)
        let timeline = NativeTimelineProjector.build(messages: [message], event: .conversationLoaded)
        let entry = try XCTUnwrap(timeline.messageEntry(for: id.toHexDashString()))
        let card = try XCTUnwrap(entry.executionCard)
        let text = try XCTUnwrap(entry.executionCardConclusionText)
        XCTAssertEqual(card, payload)
        XCTAssertEqual(card.resolvedStatus.badgeTitle, "已触发")
        XCTAssertEqual(text, markdown)

        let renderer = ImageRenderer(content: ChatExecutionCardView(card: card, conclusionText: text)
            .frame(width: 340).padding().background(AmberTheme.background))
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.uiImage)
        let snapshot = XCTAttachment(image: image)
        snapshot.lifetime = .keepAlways
        add(snapshot)
        let parsed = try XCTUnwrap(AmberMarkdownAstCache.shared.cachedResult(for: text))
        let list = try XCTUnwrap(parsed.children.first { $0.type == .listUnordered })
        XCTAssertEqual(list.children.count, 2)
        let firstItem = try XCTUnwrap(list.children.first)
        XCTAssertTrue(firstItem.children.contains { $0.type == .strong })
        XCTAssertEqual(message.id, id)
        XCTAssertEqual(message.plainDisplayText(), markdown)
    }

    func testExecutionAndBotRelayCardsArePreExtractedAndOrdinaryMessagesSkipExecutionCardJSONDecoding() throws {
        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        defer {
            ChatRenderProbe.enabled = false
            ChatRenderProbe.reset()
        }

        let plainUser = UIMessage.companion.user(prompt: "普通用户消息")
        let plainAssistant = IOSChatForegroundFixtures.assistantText("普通助手回复")
        let unrelatedMetaPart = IosToolOutputJsonBridge.shared.mergeTextMetadata(
            part: UIMessagePart.Text(text: "带其他元数据的普通助手回复", metadata: nil),
            updates: [
                IOSIntelligentUITerminal.completedKey: "completed",
                IOSIntelligentUITerminal.runIDKey: "run-unrelated-123"
            ]
        )
        let unrelatedMetaAssistant = IOSChatForegroundFixtures.assistantMessage(parts: [unrelatedMetaPart])

        // Ordinary messages (both nil metadata and unrelated metadata) must NEVER trigger JSON decoding.
        XCTAssertNil(ChatExecutionCardMetadata.decode(from: plainAssistant))
        XCTAssertNil(ChatExecutionCardMetadata.decode(from: unrelatedMetaAssistant))
        XCTAssertEqual(ChatRenderProbe.counts["execution-card:decode"]?.values.reduce(0, +) ?? 0, 0)
        XCTAssertEqual(ChatRenderProbe.counts["execution-card:json-fallback"]?.values.reduce(0, +) ?? 0, 0)

        let cardPayload = ChatExecutionCardPayload(
            taskId: "task-opt2",
            executionConversationId: "exec-conv-opt2",
            runId: "run-opt2",
            status: ChatExecutionCardStatus.completed.rawValue,
            title: "每日巡检结论"
        )
        let cardMessage = ChatExecutionCardMetadata.makeMessage(
            id: KotlinUuid.companion.random(),
            payload: cardPayload,
            conclusionText: "今日巡检全部正常"
        )
        let relayPart = IosToolOutputJsonBridge.shared.mergeTextMetadata(
            part: UIMessagePart.Text(
                text: "来自「研究员」的协作消息：已完成竞品调研摘要。",
                metadata: nil
            ),
            updates: [
                BotCollaborationToolCatalog.relayFromIdMetadataKey: "bot-research",
                BotCollaborationToolCatalog.relayFromNameMetadataKey: "研究员",
                BotCollaborationToolCatalog.relayHopMetadataKey: "1"
            ]
        )
        let relayMessage = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.user,
            parts: [relayPart],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )

        let projection = NativeTimelineProjector.build(
            messages: [plainUser, plainAssistant, unrelatedMetaAssistant, cardMessage, relayMessage],
            event: .conversationLoaded
        )

        // Only the single real execution card message should have triggered decode (via metadataString, 0 json-fallback).
        XCTAssertEqual(ChatRenderProbe.counts["execution-card:decode"]?.values.reduce(0, +) ?? 0, 1)
        XCTAssertEqual(ChatRenderProbe.counts["execution-card:json-fallback"]?.values.reduce(0, +) ?? 0, 0)

        let plainUserEntry = try XCTUnwrap(projection.messageEntry(for: ChatMessageProjector.messageId(for: plainUser)))
        XCTAssertNil(plainUserEntry.executionCard)
        XCTAssertNil(plainUserEntry.botRelayCard)

        let plainAssistantEntry = try XCTUnwrap(projection.messageEntry(for: ChatMessageProjector.messageId(for: plainAssistant)))
        XCTAssertNil(plainAssistantEntry.executionCard)
        XCTAssertNil(plainAssistantEntry.executionCardConclusionText)

        let unrelatedMetaEntry = try XCTUnwrap(projection.messageEntry(for: ChatMessageProjector.messageId(for: unrelatedMetaAssistant)))
        XCTAssertNil(unrelatedMetaEntry.executionCard)

        let cardEntry = try XCTUnwrap(projection.messageEntry(for: ChatMessageProjector.messageId(for: cardMessage)))
        XCTAssertEqual(cardEntry.executionCard, cardPayload)
        XCTAssertEqual(cardEntry.executionCardConclusionText, "今日巡检全部正常")

        let relayEntry = try XCTUnwrap(projection.messageEntry(for: ChatMessageProjector.messageId(for: relayMessage)))
        XCTAssertEqual(relayEntry.botRelayCard?.senderId, "bot-research")
        XCTAssertEqual(relayEntry.botRelayCard?.senderName, "研究员")
        XCTAssertEqual(relayEntry.botRelayCard?.hop, 1)
        XCTAssertEqual(relayEntry.botRelayCard?.body, "已完成竞品调研摘要。")
    }
}

extension ChatScheduledWakeTests {
    func testNewAndReusedWakeLineFollowParentHubForPromptAndMemoryTools() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let parent = try XCTUnwrap(store.currentConversation?.id)
        let user = UIMessage.companion.user(prompt: "继续检查进度")
        await store.saveCurrent(messages: [user])
        await store.newConversation()
        var task = makeTask(conversationID: parent, userMessage: user)
        let hubs = AmberHubStore.shared
        let originalHubs = hubs.hubs
        let memories = IosMemoryFactory.shared
        let originalRecords = memories.getAllRecords()
        defer {
            hubs.hubs = originalHubs
            memories.replaceAll(records: originalRecords)
        }
        let marker = "wake-core-\(UUID().uuidString)"
        memories.replaceAll(records: [])
        memories.addMemory(scope: .core, kind: .note, content: marker, assistantId: memories.GLOBAL_MEMORY_ID)
        let isolatedHub = AmberHubItem(
            title: "独立项目", memoryPolicy: .hubIsolated, conversationIds: [parent.toHexDashString()]
        )
        for (attempt, isolated) in [true, false, true].enumerated() {
            hubs.hubs = isolated ? originalHubs + [isolatedHub] : originalHubs
            task.attemptNumber = attempt
            let provider = Provider(hold: true)
            defer { provider.release() }
            let viewModel = makeViewModel(store: store, provider: provider)
            let runID = UUID().uuidString
            let started = await viewModel.startWakeTask(task, runID: runID, isClaimCurrent: { true })
            XCTAssertEqual(started, .started)
            let lines = try await store.storage.executionLineIds(parentId: parent)
            XCTAssertEqual(lines.count, 1)
            let line = try XCTUnwrap(lines.first)
            task.executionConversationID = line.toHexDashString()
            let bridge = try XCTUnwrap(viewModel.runRegistry.run(for: line)?.state.toolExposureBridge)
            let names = bridge.fullToolDeclarations().map(\.name)
            XCTAssertEqual(names.contains("memory_tool"), !isolated)
            XCTAssertTrue(names.contains("wake_schedule"))
            provider.release()
            let terminal = try await waitForTerminal(viewModel, runID: runID)
            XCTAssertEqual(terminal?.status, .completed)
            XCTAssertEqual(terminal?.conversationId, line.toHexDashString())
            XCTAssertEqual(provider.request.0.contains { $0.toText().contains(marker) }, !isolated)
            if isolated {
                let output = IOSMemoryToolExecutor.execute(
                    input: #"{"action":"create","scope":"core","kind":"note","content":"不应保存"}"#,
                    runtime: viewModel.sharedSettings.agentRuntime, writePolicy: .allow,
                    conversationId: line.toHexDashString()
                )
                XCTAssertTrue(output.contains("isolated"))
                XCTAssertEqual(memories.getAllRecords().map(\.content), [marker])
            }
        }
    }

    func testLegacyNestedWakeResolvesRootForRescheduleConclusionAndDeletion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory.appendingPathComponent("conversations"))
        await store.bootstrap()
        let parent = try XCTUnwrap(store.currentConversation?.id)
        let user = UIMessage.companion.user(prompt: "继续关注后续结果")
        await store.saveCurrent(messages: [user])
        let url = directory.appendingPathComponent("tasks.json")
        let legacy = IOSWakeTaskStore(fileURL: url)
        let origin = IOSWakeOrigin(userMessageID: user.id.toHexDashString(), userText: user.toText())
        var owner = parent
        var lines: [KotlinUuid] = []
        for index in 1...2 {
            let task = try legacy.schedule(
                conversationID: owner.toHexDashString(), sourceRunID: "src-\(index)", origin: origin,
                title: "任务 \(index)", prompt: "检查", fireAt: Date().addingTimeInterval(-10),
                event: nil, requiresForeground: false, requestID: "req-\(index)"
            )
            let created = await store.createExecutionLine(parent: owner, title: task.title)
            owner = try XCTUnwrap(created)
            lines.append(owner)
            try legacy.bindExecutionConversationID(owner.toHexDashString(), for: task.id)
        }
        let restored = IOSWakeTaskStore(fileURL: url)
        let scheduler = IOSWakeScheduler(store: restored)
        let viewModel = makeViewModel(store: store, provider: Provider(), wakeScheduler: scheduler)
        scheduler.attach(chatViewModel: viewModel)
        let hubs = AmberHubStore.shared
        let previousHubs = hubs.hubs
        defer { hubs.hubs = previousHubs }
        hubs.hubs.append(AmberHubItem(
            title: "独立项目", memoryPolicy: .hubIsolated, conversationIds: [parent.toHexDashString()]
        ))
        XCTAssertFalse(hubs.allowsGlobalMemory(conversationId: owner.toHexDashString()))
        let nested = try XCTUnwrap(restored.tasks.last)
        XCTAssertEqual(nested.conversationID, parent.toHexDashString())
        let runID = UUID().uuidString
        let running = try restored.claim(id: nested.id, runID: runID)
        let call = UIMessagePart.Tool(
            toolCallId: "continue", toolName: "wake_schedule",
            input: #"{"title":"下次检查","prompt":"再查一次","event":"next"}"#,
            output: [], approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil
        )
        _ = await IOSWakeToolExecutor.execute(
            tool: call, runID: runID, conversationID: owner.toHexDashString(), messages: [], scheduler: scheduler
        )
        let saved = IOSWakeTaskStore(fileURL: url)
        XCTAssertEqual(saved.tasks.count, 3)
        XCTAssertEqual(saved.tasks.last?.sourceRunID, runID)
        XCTAssertEqual(saved.tasks.last?.conversationID, parent.toHexDashString())
        XCTAssertEqual(saved.tasks.last?.origin, origin)
        for _ in 0..<2 {
            let accepted = await viewModel.ensureWakeConclusionCard(
                for: running, runID: runID, terminalStatus: .completed, rawResult: "已完成", attemptNumber: 0, isClaimCurrent: { true }
            )
            XCTAssertTrue(accepted)
        }
        let cards = store.currentMessages.compactMap { ChatExecutionCardMetadata.decode(from: $0) }
        XCTAssertEqual(cards.map(\.executionConversationId), [owner.toHexDashString()])
        var affected: [KotlinUuid] = []
        let deleted = await store.deleteConversation(id: parent) { affected = $0 }
        XCTAssertTrue(deleted)
        let exported = try await store.storage.exportedConversationIds()
        for id in [parent] + lines {
            XCTAssertTrue(affected.contains(id))
            XCTAssertFalse(exported.contains(id))
        }
    }
}

extension ChatScheduledWakeTests {
    func testAttachmentPreflightUsesSpecialistModelInsteadOfGlobalModel() async throws {
        let bot = try SpecialistBotStore.shared.create(name: "附件-\(UUID())", instructions: "整理图片")
        defer { _ = try? SpecialistBotStore.shared.delete(id: bot.id) }
        let id = try XCTUnwrap(IOSOrchestrationLaunchPolicy.parseKotlinUuid(bot.conversationId))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        await store.ensureAndSelectConversation(id: id)
        let vm = makeViewModel(store: store, provider: Provider())
        let settings = vm.sharedSettings
        let text = try XCTUnwrap(settings.snapshot.getCurrentChatModel())
        let provider = try XCTUnwrap(ChatProviderConfiguration.provider(for: text, providers: settings.snapshot.providers))
        let updated = try XCTUnwrap(settings.upsertProviderChatModel(
            providerId: provider.id.description(), modelUuid: nil, modelId: "vision-fixture",
            displayName: "图片", contextWindowTokens: nil, modelType: .chat,
            inputModalities: [.text, .image], headers: []))
        let vision = try XCTUnwrap(updated.models.first { $0.modelId == "vision-fixture" })
        _ = try SpecialistBotStore.shared.setState(id: bot.id, modelID: vision.id.description())
        XCTAssertEqual(vm.imageAttachmentState(forImageCount: 1), .ready)
        settings.setCurrentChatModelId(vision.id.description())
        _ = try SpecialistBotStore.shared.setState(id: bot.id, modelID: text.id.description())
        XCTAssertNotEqual(vm.imageAttachmentState(forImageCount: 1), .ready)
        _ = try SpecialistBotStore.shared.setState(id: bot.id, modelID: "")
        XCTAssertEqual(vm.imageAttachmentState(forImageCount: 1), .ready)
    }
}

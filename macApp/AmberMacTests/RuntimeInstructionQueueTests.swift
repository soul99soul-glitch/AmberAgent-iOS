import XCTest
@testable import AmberMac

@MainActor final class RuntimeInstructionQueueTests: XCTestCase {
    private final class Provider: DesktopTextProvider {
        var asynchronous = false
        var runs: [DesktopGeneration] = []
        var inputs: [[DesktopMessage]] = []
        var contexts: [DesktopRunContext] = []
        var responseIDs: [UUID] = []
        func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration { DesktopGeneration() }
        func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage], responseID: UUID, context: DesktopRunContext) throws -> DesktopGeneration {
            let run = DesktopGeneration(cancellationCompletesAsynchronously: asynchronous)
            runs.append(run); inputs.append(messages); contexts.append(context); responseIDs.append(responseID)
            return run
        }
    }
    @MainActor private final class Storage: DesktopConversationStorage {
        var values: [DesktopConversation]
        var failSave = false
        var failDelete = false
        init(_ values: [DesktopConversation]) { self.values = values }
        func loadAll() async throws -> [DesktopConversation] { values }
        func save(_ value: DesktopConversation) async throws -> DesktopConversation {
            if failSave { throw DesktopRuntimeError.message("disk full") }
            values.removeAll { $0.id == value.id }; values.append(value); return value
        }
        func updateMetadata(_ id: UUID, title: String?, isPinned: Bool?) async throws {}
        func delete(_ id: UUID) async throws {
            if failDelete { throw DesktopRuntimeError.message("delete failed") }
            values.removeAll { $0.id == id }
        }
    }
    private func setup(tools: Bool = false, asynchronous: Bool = false) throws -> (DesktopWorkspace, Provider, Storage, UUID, UUID) {
        let defaults = UserDefaults(suiteName: "amber.queue.\(UUID().uuidString)")!
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        settings.injectCurrentTimePerTurn = false
        // Keep provider inputs verbatim for the order and exactly-once assertions.
        settings.intelligentUIEnabled = false
        var config = settings.selectedProvider!
        config.modelID = "test-model"
        try settings.saveProvider(config, apiKey: "test-key")
        let first = DesktopConversation(title: "first"), second = DesktopConversation(title: "second")
        let storage = Storage([first, second]), provider = Provider()
        provider.asynchronous = asynchronous
        let tasks = DesktopAgentTasks(defaults: defaults); tasks.toolsEnabled = tools
        let workspace = DesktopWorkspace(settings: settings, storage: storage, provider: provider,
            initialConversations: [first, second], agentTasks: tasks)
        workspace.draft = "initial"; workspace.send()
        return (workspace, provider, storage, first.id, second.id)
    }

    func testHandoffIncludesOnlyAcknowledgedSupplementsOnce() async throws {
        let (workspace, _, _, owner, _) = try setup(tools: true)
        let active = try XCTUnwrap(workspace.composerFollowupTask)
        for text in ["two", "three"] { workspace.draft = text; workspace.send() }
        let turns = workspace.drainQueuedInstructions(owner: owner, token: active.token)
        XCTAssertEqual(active.run.submittedText, "initial")
        for _ in 0..<2 {
            let saved = await workspace.persistAgentTurns(turns, owner: owner, token: active.token)
            XCTAssertTrue(saved)
            XCTAssertEqual(active.run.submittedText, "initial\ntwo\nthree")
        }
        workspace.stopAll()
    }

    func testDeferredBatchKeepsSourceAndAllSubmittedText() async throws {
        let (workspace, provider, _, _, _) = try setup()
        for text in ["two", "three"] { workspace.draft = text; workspace.send() }
        XCTAssertTrue(workspace.instructionQueue.allSatisfy { $0.directComposerInput && $0.originalDraft == nil })
        provider.runs[0].yield(.complete)
        for _ in 0..<200 where provider.runs.count < 2 { await Task.yield() }
        XCTAssertEqual(provider.runs.count, 2)
        XCTAssertEqual(provider.runs.last?.submittedText, "two\nthree")
        workspace.stopAll()
    }

    func testConsecutiveSendsStayOnOriginalRunAndProjectEachBubbleOnce() async throws {
        let (workspace, provider, storage, owner, _) = try setup()
        let token = try XCTUnwrap(workspace.selectedConversationActiveTasks.first?.token)
        workspace.apply([.snapshot(text: "obsolete", reasoning: "")], for: owner, token: token)
        for text in ["two", "three"] {
            workspace.draft = text
            workspace.send()
        }
        XCTAssertEqual(provider.runs.count, 1)
        XCTAssertEqual(workspace.selectedQueuedMessages.map(\.runID), [token, token])
        let projected = workspace.pendingFollowupBubbles(in: owner)
        XCTAssertEqual(projected.map(\.text), ["two", "three"])
        XCTAssertEqual(workspace.lastLocalSendID, projected.last?.id)
        let drain = try XCTUnwrap(provider.contexts[0].drainSteer)
        let inputs = await drain()
        XCTAssertEqual(inputs.map(\.id), projected.map(\.id))
        XCTAssertEqual(workspace.pendingFollowupBubbles(in: owner).map(\.id), inputs.map(\.id))
        let repeated = await drain()
        XCTAssertTrue(repeated.isEmpty)
        workspace.apply([.transcript(inputs)], for: owner, token: token)
        XCTAssertTrue(workspace.pendingFollowupBubbles(in: owner).isEmpty)
        let reply = DesktopMessage(id: provider.responseIDs[0], role: .assistant, text: "answer")
        workspace.apply([.transcript(inputs + [reply]), .complete], for: owner, token: token)
        _ = await workspace.flush()
        XCTAssertEqual(storage.values.first { $0.id == owner }?.messages.map(\.text), ["initial", "two", "three", "answer"])
        XCTAssertTrue(workspace.selectedQueuedMessages.isEmpty)
        XCTAssertEqual(provider.runs.count, 1)
    }

    func testFollowupTargetsLatestLocalRunOrExplicitSelectionWithinConversation() async throws {
        let (workspace, provider, _, owner, other) = try setup(tools: true)
        let first = try XCTUnwrap(workspace.composerFollowupTask?.token)
        workspace.draft = "independent"; workspace.sendIndependentTask()
        let second = try XCTUnwrap(workspace.composerFollowupTask?.token)
        XCTAssertNotEqual(first, second)
        workspace.draft = "for second"; workspace.send()
        workspace.selectSupplementTarget(first)
        workspace.draft = "for first"; workspace.send()
        workspace.draft = "also second"; workspace.send()
        XCTAssertEqual(workspace.selectedQueuedMessages.map(\.runID), [second, first, second])
        workspace.select(other)
        XCTAssertNil(workspace.composerFollowupTask)
        workspace.draft = "other"; workspace.send()
        workspace.draft = "for other"; workspace.send()
        XCTAssertEqual(provider.contexts.map(\.conversationID), [owner, owner, other])
        XCTAssertEqual(workspace.pendingFollowupBubbles(in: other).map(\.text), ["for other"])
        for (context, expected) in zip(provider.contexts, [["for first"], ["for second", "also second"], ["for other"]]) {
            let inputs = await context.drainSteer?()
            XCTAssertEqual(inputs?.map(\.text), expected)
        }
        workspace.stopAll()
        _ = await workspace.flush()
        XCTAssertTrue(workspace.instructionQueue.allSatisfy { $0.status == .pending })
        XCTAssertEqual(workspace.instructionQueue.count, 4)
    }

    func testStopWithBufferedCompletionKeepsReplyWithoutResendingQuote() async throws {
        let (workspace, provider, _, owner, _) = try setup()
        workspace.startReply(to: try XCTUnwrap(workspace.selectedConversation?.messages.first), in: owner)
        workspace.draft = "withheld"; workspace.send()
        provider.runs[0].yield(.snapshot(text: "done", reasoning: ""))
        provider.runs[0].yield(.complete)
        workspace.stop()
        _ = await workspace.flush()
        XCTAssertEqual(provider.runs.count, 1)
        XCTAssertEqual(workspace.selectedConversation?.messages.last?.text, "done")
        XCTAssertEqual(workspace.selectedConversation?.messages.last?.state, .complete)
        XCTAssertEqual(workspace.selectedQueuedMessages.map(\.status), [.pending])
    }

    func testQuoteAndTextContinueInOrderOnlyAfterEachSuccess() async throws {
        let (workspace, provider, _, owner, _) = try setup()
        workspace.startReply(to: try XCTUnwrap(workspace.selectedConversation?.messages.first), in: owner)
        workspace.draft = "quote"; workspace.send()
        workspace.draft = "text"; workspace.send()
        workspace.apply([.complete], for: owner)
        _ = await workspace.flush()
        XCTAssertEqual(provider.runs.count, 2)
        let quoted = try XCTUnwrap(provider.inputs.last?.last)
        XCTAssertTrue(quoted.text.contains("引用的消息："))
        XCTAssertTrue(quoted.text.contains("initial"))
        XCTAssertTrue(quoted.text.contains("quote"))
        XCTAssertEqual(workspace.selectedQueuedMessages.map(\.text), ["text"])
        let live = await provider.contexts.last?.drainSteer?()
        XCTAssertEqual(live, [])
        workspace.apply([.complete], for: owner)
        _ = await workspace.flush()
        XCTAssertEqual(provider.runs.count, 3)
        XCTAssertEqual(provider.inputs.last?.last?.text, "text")
        XCTAssertTrue(workspace.selectedQueuedMessages.isEmpty)
        workspace.stop()
    }

    func testManualContinuationValidatesEachMediaSubmissionSeparately() async throws {
        let (workspace, provider, _, owner, _) = try setup()
        var config = try XCTUnwrap(workspace.settings.selectedProvider)
        let idx = try XCTUnwrap(config.models.firstIndex { $0.id == config.selectedModelID })
        config.models[idx].inputModalities = [.text, .audio]
        try workspace.settings.saveProvider(config, apiKey: "test-key")
        let token = try XCTUnwrap(workspace.composerFollowupTask?.token)
        for name in ["first", "second"] {
            let media = DesktopMessageAttachment(name: "\(name).wav", mimeType: "audio/wav", kind: .audio,
                                                 dataURL: "data:audio/wav;base64,YWJj", byteCount: 8 * 1024 * 1024)
            _ = try workspace.requestConfiguration(submission: [media])
            workspace.instructionQueue.append(.init(conversationID: owner, runID: token, text: name, attachments: [media]))
        }
        workspace.stop()
        _ = await workspace.flush()
        workspace.sendQueuedInstructions()
        XCTAssertEqual(provider.runs.count, 2, workspace.errorMessage ?? "")
        XCTAssertEqual(provider.inputs.last?.last?.text, "first")
        XCTAssertEqual(workspace.selectedQueuedMessages.filter { $0.status == .pending }.map(\.text), ["second"])
        workspace.apply([.complete], for: owner)
        _ = await workspace.flush()
        XCTAssertEqual(provider.runs.count, 3)
        XCTAssertEqual(provider.inputs.last?.last?.text, "second")
        workspace.stop()
    }

    func testDeferredHeadDoesNotInterruptMacUIAndWithdrawalWakesLiveText() async throws {
        let (workspace, provider, _, owner, _) = try setup(tools: true)
        let pending = try XCTUnwrap(provider.contexts[0].macUIAccess?.hasPending)
        var wakes = 0
        provider.runs[0].onSupplement = { wakes += 1 }
        workspace.startReply(to: try XCTUnwrap(workspace.selectedConversation?.messages.first), in: owner)
        workspace.draft = "quote"; workspace.send()
        workspace.draft = "redirect"; workspace.send()
        XCTAssertFalse(pending())
        XCTAssertEqual(wakes, 0)
        let before = await provider.contexts[0].drainSteer?()
        XCTAssertEqual(before, [])
        workspace.withdrawQueuedInstruction(try XCTUnwrap(workspace.selectedQueuedMessages.first?.id))
        XCTAssertTrue(pending())
        XCTAssertEqual(wakes, 1)
        let after = await provider.contexts[0].drainSteer?()
        XCTAssertEqual(after?.map(\.text), ["redirect"])
        XCTAssertFalse(pending())
        workspace.stop()
    }

    func testTwoCompletionsBeforePersistenceResumeBothQueues() async throws {
        let (workspace, provider, _, owner, _) = try setup()
        let first = try XCTUnwrap(workspace.composerFollowupTask?.token)
        workspace.draft = "A1"; workspace.send()
        workspace.draft = "B"; workspace.sendIndependentTask()
        let second = try XCTUnwrap(workspace.composerFollowupTask?.token)
        workspace.draft = "B1"; workspace.send()
        workspace.apply([.complete], for: owner, token: first)
        workspace.apply([.complete], for: owner, token: second)
        _ = await workspace.flush()
        XCTAssertEqual(provider.inputs.dropFirst(2).compactMap { $0.last?.text }, ["A1", "B1"])
        XCTAssertTrue(workspace.selectedQueuedMessages.isEmpty)
        workspace.stopAll()
    }

    func testWaitingContinuationRemainsVisibleAndStartsWhenSlotReopens() async throws {
        let (workspace, provider, _, owner, _) = try setup()
        workspace.maxConcurrentTasks = 1
        workspace.draft = "A1"; workspace.send()
        workspace.apply([.complete], for: owner)
        workspace.draft = "B"; workspace.sendIndependentTask()
        _ = await workspace.flush()
        XCTAssertEqual(provider.runs.count, 2)
        XCTAssertEqual(workspace.pendingFollowupBubbles(in: owner).map(\.text), ["A1"])
        workspace.apply([.complete], for: owner)
        _ = await workspace.flush()
        XCTAssertEqual(provider.runs.count, 3)
        XCTAssertEqual(provider.inputs.last?.last?.text, "A1")
        XCTAssertTrue(workspace.pendingFollowupBubbles(in: owner).isEmpty)
        workspace.stop()
    }

    func testFailedPreRequestSaveRestoresWithdrawableInputDespiteFinalSnapshot() async throws {
        let (workspace, provider, storage, owner, _) = try setup(tools: true)
        _ = await workspace.flush()
        workspace.draft = "not sent"; workspace.send()
        let inputs = await provider.contexts[0].drainSteer?() ?? []
        let input = try XCTUnwrap(inputs.first)
        storage.failSave = true
        let saved = await provider.contexts[0].persistTurns?(inputs)
        XCTAssertEqual(saved, false)
        let failure = DesktopMessage(id: provider.responseIDs[0], role: .assistant, text: "checkpoint failed")
        workspace.apply([.transcript(inputs + [failure]), .failed("checkpoint failed")], for: owner)
        storage.failSave = false
        _ = await workspace.flush()
        XCTAssertEqual(workspace.selectedQueuedMessages.map(\.status), [.pending])
        XCTAssertFalse(storage.values.flatMap(\.messages).contains { $0.id == input.id })
        workspace.withdrawQueuedInstruction(input.id)
        XCTAssertEqual(workspace.draft, "not sent")
        XCTAssertEqual(provider.runs.count, 1)
    }

    func testDeleteRollbackResolvesLeasedInputsByCanonicalID() async throws {
        for accepted in [false, true] {
            let (workspace, provider, storage, owner, _) = try setup(asynchronous: true)
            _ = await workspace.flush()
            workspace.draft = "leased"; workspace.send()
            let inputs = await provider.contexts[0].drainSteer?() ?? []
            if accepted { workspace.apply([.transcript(inputs)], for: owner, checkpoint: false) }
            storage.failDelete = true
            workspace.delete(owner)
            _ = await workspace.flush()
            workspace.select(owner)
            let restored = try XCTUnwrap(workspace.selectedQueuedMessages.first)
            XCTAssertEqual(restored.status, accepted ? .awaitingSave : .pending)
            if accepted {
                workspace.retryQueuedMessageSave()
                _ = await workspace.flush()
                XCTAssertEqual(storage.values.flatMap(\.messages).filter { $0.id == restored.id }.count, 1)
            } else {
                workspace.withdrawQueuedInstruction(restored.id)
                XCTAssertEqual(workspace.draft, "leased")
            }
            XCTAssertTrue(workspace.selectedQueuedMessages.isEmpty)
            XCTAssertEqual(provider.runs.count, 1)
        }
    }

    func testQueuedQuoteStaysWithItsSubmissionAndReturnsWhenWithdrawn() throws {
        let (workspace, _, _, owner, _) = try setup()
        let anchor = try XCTUnwrap(workspace.selectedConversation?.messages.first)
        let token = try XCTUnwrap(workspace.selectedConversationActiveTasks.first?.token)
        workspace.startReply(to: anchor, in: owner)
        workspace.selectSupplementTarget(token)
        workspace.draft = "补充"
        workspace.send()
        let queued = try XCTUnwrap(workspace.selectedQueuedMessages.first)
        XCTAssertNil(workspace.pendingReplyTo)
        XCTAssertEqual(queued.replyTo?.originRef, anchor.resolvedOrigin(in: owner))
        workspace.withdrawQueuedInstruction(queued.id)
        XCTAssertEqual(workspace.pendingReplyTo?.originRef, anchor.resolvedOrigin(in: owner))
        XCTAssertEqual(workspace.draft, "补充")
    }

    func testLateSupplementContinuesAfterCompletionForOriginalOwner() async throws {
        let (workspace, provider, storage, owner, other) = try setup()
        let tokenA = try XCTUnwrap(workspace.selectedConversationActiveTasks.first?.token)
        workspace.selectSupplementTarget(tokenA)
        workspace.draft = "follow up"; workspace.send()
        XCTAssertEqual(workspace.selectedQueuedMessages.map(\.text), ["follow up"])
        XCTAssertEqual(workspace.selectedQueuedMessages.map(\.kind), [.supplement])
        XCTAssertEqual(provider.runs.count, 1)
        // The model may have already completed before the workspace sees the terminal event.
        workspace.select(other)
        provider.runs[0].yield(.snapshot(text: "done", reasoning: "")); provider.runs[0].yield(.complete)
        for _ in 0..<200 where provider.runs.count < 2 { await Task.yield() }
        XCTAssertEqual(provider.runs.count, 2)
        XCTAssertEqual(workspace.selectedID, other)
        XCTAssertEqual(provider.contexts.last?.conversationID, owner)
        XCTAssertEqual(provider.inputs.last?.filter { $0.role == .user }.map(\.text), ["initial", "follow up"])
        provider.runs.last?.yield(.complete)
        _ = await workspace.flush()
        workspace.select(owner)
        XCTAssertTrue(workspace.selectedQueuedMessages.isEmpty)
        XCTAssertEqual(storage.values.first { $0.id == owner }?.messages.filter { $0.text == "follow up" }.count, 1)
        XCTAssertTrue(storage.values.first { $0.id == other }?.messages.isEmpty == true)
    }

    func testToolBoundaryLeasesOnceAndOnlyDurableCanonicalAckRemovesQueue() async throws {
        let (workspace, provider, storage, owner, _) = try setup(tools: true)
        let tokenA = try XCTUnwrap(workspace.selectedConversationActiveTasks.first?.token)
        workspace.selectSupplementTarget(tokenA)
        workspace.draft = "steer"; workspace.send()
        let drain = try XCTUnwrap(provider.contexts[0].drainSteer)
        let queued = await drain()
        XCTAssertEqual(queued.map(\.text), ["steer"])
        XCTAssertEqual(queued.first?.role, .user)
        XCTAssertEqual(workspace.selectedQueuedMessages.first?.status, .delivering)
        let nextDrain = await drain()
        XCTAssertTrue(nextDrain.isEmpty)
        let persist = try XCTUnwrap(provider.contexts[0].persistTurns)
        let turn = DesktopMessage(id: provider.responseIDs[0], role: .assistant, text: "tool complete")
        storage.failSave = true
        let failedAck = await persist([turn] + queued)
        XCTAssertFalse(failedAck)
        XCTAssertEqual(workspace.selectedQueuedMessages.count, 1)
        storage.failSave = false
        let savedAck = await persist([turn] + queued)
        XCTAssertTrue(savedAck)
        XCTAssertTrue(workspace.selectedQueuedMessages.isEmpty)
        XCTAssertEqual(storage.values.first { $0.id == owner }?.messages.last?.id, queued[0].id)
        workspace.stop(); _ = await workspace.flush()
    }

    func testStopPreservesPendingQueueAndWithdrawalAppendsToDraft() async throws {
        let (workspace, provider, _, _, _) = try setup(tools: true)
        workspace.draft = "keep this"; workspace.send()
        let id = try XCTUnwrap(workspace.selectedQueuedMessages.first?.id)
        let drain = try XCTUnwrap(provider.contexts[0].drainSteer)
        workspace.stop()
        let nextDrain = await drain()
        XCTAssertTrue(nextDrain.isEmpty)
        XCTAssertEqual(workspace.selectedQueuedMessages.first?.status, .pending)
        workspace.draft = "new draft"
        workspace.withdrawQueuedInstruction(id)
        XCTAssertEqual(workspace.draft, "new draft\n\nkeep this")
        XCTAssertTrue(workspace.selectedQueuedMessages.isEmpty)
        _ = await workspace.flush()
    }

    func testFailedRunRetainsQueueForExplicitSendAndStaleRunCannotDrain() async throws {
        let (workspace, provider, _, _, _) = try setup(tools: true)
        workspace.draft = "retry separately"; workspace.send()
        let oldDrain = try XCTUnwrap(provider.contexts[0].drainSteer)
        provider.runs[0].yield(.failed("offline"))
        for _ in 0..<100 where workspace.isGenerating { await Task.yield() }
        XCTAssertEqual(provider.runs.count, 1)
        XCTAssertEqual(workspace.selectedQueuedMessages.count, 1)
        _ = await workspace.flush()
        workspace.sendQueuedInstructions()
        XCTAssertEqual(provider.runs.count, 2)
        let stale = await oldDrain()
        XCTAssertTrue(stale.isEmpty)
        XCTAssertEqual(provider.inputs[1].last?.text, "retry separately")
        workspace.stop(); _ = await workspace.flush()
    }

    func testSubmittedInstructionWriteFailureShowsAwaitingSaveWithoutResending() async throws {
        let (workspace, provider, storage, owner, _) = try setup(tools: true)
        workspace.draft = "already submitted"; workspace.queueInstruction()
        let drain = try XCTUnwrap(provider.contexts[0].drainSteer)
        let queued = await drain()
        let call = DesktopMessage(id: provider.responseIDs[0], role: .assistant, text: "tool result")
        let final = DesktopMessage(role: .assistant, text: "done")
        storage.failSave = true
        provider.runs[0].yield(.transcript([call] + queued + [final])); provider.runs[0].yield(.complete)
        for _ in 0..<200 where workspace.isGenerating || workspace.selectedQueuedMessages.first?.status != .awaitingSave { await Task.yield() }
        XCTAssertEqual(workspace.selectedQueuedMessages.first?.status, .awaitingSave)
        workspace.sendQueuedInstructions()
        XCTAssertEqual(provider.runs.count, 1)
        storage.failSave = false
        workspace.retryQueuedMessageSave()
        _ = await workspace.flush()
        XCTAssertTrue(workspace.selectedQueuedMessages.isEmpty)
        XCTAssertEqual(storage.values.first { $0.id == owner }?.messages.filter { $0.id == queued[0].id }.count, 1)
    }

    func testExplicitSendRetriesOriginalResponseSaveBeforeSendingPendingQueueOnce() async throws {
        let (workspace, provider, storage, owner, _) = try setup()
        workspace.draft = "next request"; workspace.queueInstruction()
        storage.failSave = true
        provider.runs[0].yield(.snapshot(text: "completed but not saved", reasoning: "")); provider.runs[0].yield(.complete)
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(provider.runs.count, 1)
        XCTAssertEqual(workspace.selectedQueuedMessages.first?.status, .pending)
        storage.failSave = false
        workspace.sendQueuedInstructions()
        workspace.sendQueuedInstructions()
        for _ in 0..<200 where provider.runs.count < 2 { await Task.yield() }
        XCTAssertEqual(provider.runs.count, 2)
        XCTAssertEqual(provider.inputs[1].filter { $0.text == "next request" }.count, 1)
        XCTAssertTrue(storage.values.first { $0.id == owner }?.messages.contains { $0.text == "completed but not saved" } == true)
        provider.runs[1].yield(.complete)
        _ = await workspace.flush()
        XCTAssertTrue(workspace.selectedQueuedMessages.isEmpty)
    }

    func testDeleteFailureRestoresQueueAndWithdrawingAttachmentRestoresDraft() async throws {
        let (workspace, provider, storage, owner, _) = try setup()
        let tokenA = try XCTUnwrap(workspace.selectedConversationActiveTasks.first?.token)
        let document = DesktopImportedDocument(id: UUID(), name: "note.txt", sourceURL: nil, kind: .text,
            byteCount: 4, text: "note", image: nil, pageCount: nil, note: nil)
        try workspace.addGeneratedImageAttachments([document], to: owner)
        workspace.selectSupplementTarget(tokenA)
        workspace.draft = "attachment draft"
        workspace.send()
        let deferred = try XCTUnwrap(workspace.selectedQueuedMessages.first)
        XCTAssertEqual(deferred.kind, .supplement)
        XCTAssertEqual(deferred.runID, tokenA)
        XCTAssertEqual(deferred.attachments.count, 1)
        let live = await provider.contexts[0].drainSteer?()
        XCTAssertTrue(live?.isEmpty == true)
        workspace.withdrawQueuedInstruction(deferred.id)
        XCTAssertEqual(workspace.draft, "attachment draft")
        XCTAssertEqual(workspace.pendingAttachments, [document])
        XCTAssertTrue(workspace.selectedQueuedMessages.isEmpty)
        workspace.removeAttachment(document.id)
        workspace.send()
        storage.failDelete = true
        workspace.delete(owner); _ = await workspace.flush()
        workspace.select(owner)
        XCTAssertEqual(workspace.selectedQueuedMessages.map(\.text), ["attachment draft"])
        let drained = await provider.contexts[0].drainSteer?()
        XCTAssertTrue(drained?.isEmpty == true)
    }

    func testExplicitIndependentSendAnswersImmediatelyAndKeepsEachTaskInItsOwnSlot() async throws {
        let (workspace, provider, storage, owner, _) = try setup(tools: true)
        let tasksAfterA = workspace.selectedConversationActiveTasks
        XCTAssertEqual(tasksAfterA.count, 1)
        let tokenA = tasksAfterA[0].token
        let replyAID = provider.responseIDs[0]

        // 1. While Task A is still running, explicitly sending an independent message B starts Task B immediately without waiting for A.
        workspace.draft = "second independent question B"
        workspace.sendIndependentTask()
        XCTAssertEqual(provider.runs.count, 2, "Independent message B must start immediately while A is running")
        XCTAssertTrue(workspace.selectedQueuedMessages.isEmpty, "Independent message B must not be trapped in supplement queue")
        XCTAssertEqual(workspace.selectedConversationActiveTasks.count, 2)
        let replyBID = provider.responseIDs[1]
        XCTAssertEqual(provider.inputs[1].filter { $0.role == .user }.map(\.text), ["initial", "second independent question B"])
        XCTAssertFalse(provider.inputs[1].contains(where: { $0.id == replyAID }),
            "Task B request history must exclude Task A's uncommitted in-flight assistant placeholder")

        // 2. Task B finishes first while Task A is still running tools.
        provider.runs[1].yield(.snapshot(text: "Answer B ready first", reasoning: ""))
        provider.runs[1].yield(.complete)
        workspace.apply(provider.runs[1].drain(), for: owner, token: workspace.selectedConversationActiveTasks[1].token)
        XCTAssertEqual(workspace.selectedConversationActiveTasks.map(\.token), [tokenA])
        XCTAssertTrue(workspace.isSelectedConversationGenerating, "Conversation remains generating while Task A is still active")

        // 3. User explicitly selects Task A to supplement; Task A consumes it at its next reasoning boundary.
        workspace.selectSupplementTarget(tokenA)
        workspace.draft = "extra constraint for A"
        workspace.send()
        XCTAssertNil(workspace.selectedSupplementRunID, "Supplement selection resets after submitting supplement")
        XCTAssertEqual(workspace.selectedQueuedMessages.count, 1)
        XCTAssertEqual(workspace.selectedQueuedMessages.first?.kind, .supplement)
        XCTAssertEqual(workspace.selectedQueuedMessages.first?.runID, tokenA)

        let drainedByB = await provider.contexts[1].drainSteer?() ?? []
        XCTAssertTrue(drainedByB.isEmpty, "Task B must never consume Task A's supplement")
        let drainedByA = await provider.contexts[0].drainSteer?() ?? []
        XCTAssertEqual(drainedByA.map(\.text), ["extra constraint for A"])

        // 4. Task A emits multi-turn transcript (tool call + steered user + final answer A) and completes.
        //    Task A's turns must stay in Task A's position BEFORE Task B's user and assistant messages!
        let toolTurnA = DesktopMessage(
            id: replyAID,
            role: .assistant,
            text: "",
            tools: [DesktopToolCall(id: "call-1", name: "search_web", input: #"{"query":"swift"}"#, output: "ok", status: .complete)]
        )
        let finalA = DesktopMessage(role: .assistant, text: "Answer A with supplement", state: .streaming)
        provider.runs[0].yield(.transcript([toolTurnA] + drainedByA + [finalA]))
        provider.runs[0].yield(.complete)
        workspace.apply(provider.runs[0].drain(), for: owner, token: tokenA)
        _ = await workspace.flush()

        XCTAssertFalse(workspace.isGenerating)
        let finalMessages = try XCTUnwrap(workspace.selectedConversation?.messages)
        XCTAssertEqual(
            finalMessages.map(\.text),
            ["initial", "", "extra constraint for A", "Answer A with supplement", "second independent question B", "Answer B ready first"]
        )
        XCTAssertEqual(finalMessages.first(where: { $0.id == finalA.id })?.state, .complete)
        XCTAssertEqual(finalMessages.first(where: { $0.id == replyBID })?.state, .complete)
        let savedMessages = try XCTUnwrap(storage.values.first(where: { $0.id == owner })?.messages)
        XCTAssertEqual(savedMessages.map(\.id), finalMessages.map(\.id))
    }

    func testTerminationKeepsTaskCPendingUntilQuitIsCancelled() async throws {
        let (workspace, provider, _, owner, _) = try setup(tools: true)
        workspace.maxConcurrentTasks = 2
        workspace.draft = "task B"
        workspace.sendIndependentTask()
        workspace.draft = "task C"
        workspace.sendIndependentTask()
        let queued = try XCTUnwrap(workspace.selectedQueuedMessages.first)
        XCTAssertEqual(queued.kind, .newTask)
        XCTAssertEqual(provider.runs.count, 2)

        workspace.isTerminating = true
        workspace.stopAll()
        XCTAssertTrue(workspace.queuedRequestTasks.isEmpty)
        _ = await workspace.flush()
        workspace.startNextQueuedNewTasks()
        XCTAssertFalse(workspace.isGenerating)
        XCTAssertEqual(provider.runs.count, 2)
        XCTAssertEqual(workspace.selectedQueuedMessages.first?.status, .pending)
        XCTAssertNil(workspace.selectedConversation?.messages.first { $0.id == queued.id })

        // A failure elsewhere in the quit flush can leave this owner ready to resume.
        workspace.resumeAfterCancelledTermination()
        XCTAssertFalse(workspace.isTerminating)
        XCTAssertEqual(provider.runs.count, 3)
        XCTAssertEqual(provider.contexts.last?.conversationID, owner)
        XCTAssertEqual(provider.inputs.last?.filter { $0.id == queued.id }.count, 1)
        workspace.stopAll()
        _ = await workspace.flush()
    }

    func testStoppingTaskAOnlyStopsTaskBContinuesAndConcurrencyLimitQueuesTaskC() async throws {
        let (workspace, provider, storage, owner, _) = try setup(tools: true)
        workspace.maxConcurrentTasks = 2
        let tokenA = try XCTUnwrap(workspace.selectedConversationActiveTasks.first?.token)
        let replyAID = provider.responseIDs[0]

        // Start Task B concurrently (reaches maxConcurrentTasks = 2).
        workspace.draft = "task B"
        workspace.sendIndependentTask()
        XCTAssertEqual(provider.runs.count, 2)
        let tokenB = try XCTUnwrap(workspace.selectedConversationActiveTasks.last?.token)
        let replyBID = provider.responseIDs[1]
        XCTAssertTrue(workspace.isSelectedConversationAtConcurrencyLimit)

        // Sending Task C while A and B are both running queues C as .newTask with pending status.
        workspace.draft = "task C queued by concurrency cap"
        workspace.sendIndependentTask()
        XCTAssertEqual(provider.runs.count, 2, "Task C must wait in queue when concurrency limit is reached")
        XCTAssertEqual(workspace.selectedQueuedMessages.count, 1)
        XCTAssertEqual(workspace.selectedQueuedMessages.first?.kind, .newTask)
        XCTAssertEqual(workspace.selectedQueuedMessages.first?.status, .pending)
        XCTAssertEqual(workspace.selectedQueuedMessages.first?.text, "task C queued by concurrency cap")

        // Stopping Task A ONLY stops Task A; Task B keeps running, and freed slot auto-starts Task C!
        provider.runs[0].yield(.snapshot(text: "partial A", reasoning: ""))
        workspace.stop(tokenA)
        _ = await workspace.flush()

        for _ in 0..<200 where provider.runs.count < 3 { await Task.yield() }
        XCTAssertEqual(provider.runs.count, 3, "Freeing Task A's slot must automatically dequeue and start Task C")
        let tokenC = try XCTUnwrap(workspace.selectedConversationActiveTasks.last?.token)
        XCTAssertEqual(Set(workspace.selectedConversationActiveTasks.map(\.token)), Set([tokenB, tokenC]))

        let msgA = try XCTUnwrap(workspace.selectedConversation?.messages.first(where: { $0.id == replyAID }))
        XCTAssertEqual(msgA.state, .cancelled)
        XCTAssertEqual(msgA.text, "partial A")

        let msgBWhileRunning = try XCTUnwrap(workspace.selectedConversation?.messages.first(where: { $0.id == replyBID }))
        XCTAssertEqual(msgBWhileRunning.state, .streaming, "Stopping A must not cancel B")

        provider.runs[1].yield(.snapshot(text: "completed B", reasoning: ""))
        provider.runs[1].yield(.complete)
        workspace.apply(provider.runs[1].drain(), for: owner, token: tokenB)

        provider.runs[2].yield(.snapshot(text: "completed C", reasoning: ""))
        provider.runs[2].yield(.complete)
        workspace.apply(provider.runs[2].drain(), for: owner, token: tokenC)
        _ = await workspace.flush()

        XCTAssertFalse(workspace.isGenerating)
        XCTAssertTrue(workspace.selectedQueuedMessages.isEmpty)
        let saved = try XCTUnwrap(storage.values.first(where: { $0.id == owner }))
        XCTAssertEqual(
            saved.messages.map { "\($0.role.rawValue):\($0.text):\($0.state.rawValue)" },
            [
                "user:initial:complete",
                "assistant:partial A:cancelled",
                "user:task B:complete",
                "assistant:completed B:complete",
                "user:task C queued by concurrency cap:complete",
                "assistant:completed C:complete",
            ]
        )
    }
    private func queuedImage() -> DesktopImportedDocument {
        .init(id: UUID(), name: "photo.png", sourceURL: nil, kind: .image, byteCount: 3, text: "",
              image: .init(dataURL: "data:image/png;base64,YWJj", thumbnailData: Data("abc".utf8),
                           pixelWidth: 1, pixelHeight: 1, mimeType: "image/png"),
              pageCount: nil, note: nil)
    }

    func testWithdrawImageOnlyNewTaskPreservesAttachmentAndProtectsLaterDraft() async throws {
        let (workspace, _, _, owner, _) = try setup()
        workspace.maxConcurrentTasks = 1
        let image = queuedImage()
        try workspace.addGeneratedImageAttachments([image], to: owner)
        workspace.sendIndependentTask()
        let queued = try XCTUnwrap(workspace.selectedQueuedMessages.first)
        XCTAssertEqual(queued.kind, .newTask)
        XCTAssertTrue(queued.text.isEmpty)
        workspace.draft = "later"
        workspace.withdrawQueuedInstruction(queued.id)
        XCTAssertEqual(workspace.draft, "later")
        XCTAssertTrue(workspace.pendingAttachments.isEmpty)
        XCTAssertEqual(workspace.selectedQueuedMessages, [queued])
        workspace.draft = ""
        workspace.withdrawQueuedInstruction(queued.id)
        XCTAssertTrue(workspace.selectedQueuedMessages.isEmpty)
        XCTAssertTrue(workspace.draft.isEmpty)
        XCTAssertEqual(workspace.pendingAttachments, [image])
        workspace.stop()
        _ = await workspace.flush()
    }

    func testWithdrawInterleavedImagesRestoresRawDraftAndAnchorsOnOriginalConversation() async throws {
        let (workspace, _, _, owner, other) = try setup()
        workspace.maxConcurrentTasks = 1
        let images = [queuedImage(), queuedImage()]
        let anchors = [images[0].id: "甲", images[1].id: "甲乙"]
        let raw = "甲乙丙  "
        try workspace.addGeneratedImageAttachments(images, to: owner)
        workspace.attachmentDraftAnchors[owner] = anchors
        workspace.draft = raw
        workspace.sendIndependentTask()
        let queued = try XCTUnwrap(workspace.selectedQueuedMessages.first)
        XCTAssertTrue(queued.text.contains("attachment://"))
        workspace.select(other)
        workspace.draft = "unrelated"
        workspace.withdrawQueuedInstruction(queued.id)
        XCTAssertEqual(workspace.draft, "unrelated")
        workspace.select(owner)
        XCTAssertEqual(workspace.draft, raw)
        XCTAssertEqual(workspace.pendingAttachments, images)
        XCTAssertEqual(workspace.attachmentDraftAnchors[owner], anchors)
        XCTAssertTrue(workspace.selectedQueuedMessages.isEmpty)
        workspace.sendIndependentTask()
        XCTAssertEqual(workspace.selectedQueuedMessages.first?.text, queued.text)
        XCTAssertEqual(workspace.selectedQueuedMessages.first?.attachments, queued.attachments)
        workspace.stopAll()
        _ = await workspace.flush()
    }

}

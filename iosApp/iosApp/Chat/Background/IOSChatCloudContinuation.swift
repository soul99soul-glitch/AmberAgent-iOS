import Foundation
@preconcurrency import Shared

/// A handoff carries only a public goal and a count. It never serializes the working
/// transcript, tool results, local attachments, reasoning, or partially streamed text.
struct IOSChatCloudContinuation {
    struct Option: Decodable { let ifBackgroundExpires: Bool }
    private struct Standby: Decodable {
        let ok: Bool
        let status: String
        let task: String
        let binding: String
    }

    static let searchDigestKey = "app.amber.search.completedQueryDigest"
    static let requestPrefix = "ios-continuation."
    let requestID: String
    let conversationID: String
    let text: String
    let needsAutomaticGrant: Bool

    static func requestID(for runID: String) -> String { requestPrefix + chatInputDigest(for: runID) }

    static func binding(_ connection: MacGatewayConnection, _ conversationID: String) -> String {
        chatInputDigest(for: [connection.gatewayId, connection.deviceId, connection.fingerprint, conversationID]
            .joined(separator: "\u{0}"))
    }

    static func acceptableGoal(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSensitiveMemoryContent(text)
            && IOSCredentialRedactor.redactCredentials(text) == text
    }

    static func hasOnlyPublicSteps(_ messages: [UIMessage], user: UIMessage) -> Bool {
        guard let index = messages.lastIndex(where: { $0.role == .user }), messages[index].id == user.id else {
            return false
        }
        // The model may already have queued a local action before the ledger has
        // recorded its first attempt. Check the unexecuted plan as well.
        return messages.dropFirst(index + 1).allSatisfy { message in
            message.parts.allSatisfy { part in
                guard let tool = part as? UIMessagePart.Tool else { return true }
                return IOSSearchExecutor.supportedToolNames.contains(tool.toolName)
                    || tool.toolName == "tools_list" || tool.toolName == "tool_search"
                    || (tool.toolName == CrossDeviceToolNames.delegateTo && !tool.output.isEmpty)
            }
        }
    }

    /// The durable tool ledger covers the entire run, including steps dropped during
    /// context compaction. Unknown, denied, private, and already delegated calls fail closed.
    @MainActor
    static func plan(
        runID: String, conversationID: String, user: UIMessage, transactions: [IOSToolTransactionSnapshot],
        connection: MacGatewayConnection, mayAutoDelegate: Bool
    ) -> Self? {
        guard user.role == .user, user.parts.allSatisfy({ $0 is UIMessagePart.Text }),
              !runID.isEmpty, !conversationID.isEmpty, !transactions.isEmpty else { return nil }
        let original = ChatRuntimeContextBuilder.realUserText(of: user)
        guard acceptableGoal(original) else { return nil }
        let objectiveDigest = chatInputDigest(for: original)
        var alreadySearched = false
        var completedSearches = 0
        var standbyGoal: String?
        for transaction in transactions {
            guard transaction.runId == runID else { return nil }
            if transaction.state == .started && IOSSearchExecutor.supportedToolNames.contains(transaction.toolName) {
                // The interrupted network read supplies no evidence or completed progress.
                continue
            }
            guard transaction.state == .finished || transaction.state == .reconciled else { return nil }
            switch transaction.toolName {
            case "tools_list", "tool_search", "scrape_web":
                continue
            case "search_web":
                guard let payload = transaction.resultPayload,
                      let parts = try? IosToolOutputJsonBridge.shared.decode(json: payload),
                      let part = parts.first,
                      let digest = IosToolOutputJsonBridge.shared.metadataString(part: part, key: searchDigestKey)
                else { return nil }
                completedSearches += 1
                alreadySearched = alreadySearched || digest == objectiveDigest
            case CrossDeviceToolNames.delegateTo:
                guard standbyGoal == nil, let payload = transaction.resultPayload,
                      let parts = try? IosToolOutputJsonBridge.shared.decode(json: payload),
                      let receipt = parts.first as? UIMessagePart.Text,
                      let standby = try? JSONDecoder().decode(Standby.self, from: Data(receipt.text.utf8)),
                      standby.ok, standby.status == "background_standby",
                      standby.binding == binding(connection, conversationID), acceptableGoal(standby.task)
                else { return nil }
                standbyGoal = standby.task
            default:
                return nil
            }
        }
        // An unrelated search does not make the user's whole message public. Without
        // scoped prior approval only an exact, already searched objective is eligible.
        guard standbyGoal != nil || (mayAutoDelegate && alreadySearched) else { return nil }
        let progress = completedSearches == 0 ? "" : "\n本机已完成 \(completedSearches) 次公开检索，请核实资料后继续。"
        return Self(requestID: requestID(for: runID), conversationID: conversationID,
                    text: (standbyGoal ?? original) + progress, needsAutomaticGrant: standbyGoal == nil)
    }

    @MainActor
    func authorized(by runtime: ChatToolRuntime, connection: MacGatewayConnection) -> Bool {
        // A standby goal already passed the original delegate_to approval. An exact
        // public search still needs its own host grant under the current pairing.
        guard needsAutomaticGrant else { return true }
        let name = CrossDeviceToolNames.delegateTo
        let arguments = IOSWorkspaceStore.json(["target": "cloud", "task": text])
        guard IOSLocalToolExecutor.isHighRiskAutoApproveEnabled,
              runtime.shouldAutoApproveCrossDeviceTool(toolName: name, arguments: arguments,
                  conversationId: conversationID, isOrchestratedChild: false),
              let grant = runtime.egressApprovalRequest(for: runtime.toolCall(name: name, input: arguments),
                  conversationId: conversationID)?.egressAuthorization else { return false }
        return grant.consume(name: name, arguments: arguments, conversationId: conversationID,
                             target: connection.gatewayId, pairingDeviceId: connection.deviceId)
    }

    @MainActor
    func submit(to store: MacGatewayStore, connection: MacGatewayConnection) async -> Bool {
        await store.initialPayloadHydrationTask?.value
        guard store.endpointRole == .cloud, store.connection == connection,
              store.client != nil, store.isReachable == true else { return false }
        // sendCloudDialogueMessage journals this key before POST. A missing receipt
        // remains owned by its existing reconciliation path, never a second local answer.
        if let previous = store.cloudDialogueSubmissions.first(where: { $0.requestId == requestID }) {
            return previous.conversationId == conversationID && previous.isUnifiedDelegation
                && !previous.isConfirmedNotExecuted
        }
        let outcome = await store.delegateInUnifiedTimeline(
            to: .cloud, text: text, conversationId: conversationID, requestId: requestID
        )
        switch outcome {
        case .success(let receipt):
            // A malformed receipt cannot establish non-execution. Preserve the
            // staged intent for reconciliation rather than start a second owner.
            return receipt.requestId == requestID || store.cloudDialogueSubmissions.contains {
                $0.requestId == requestID && $0.isAwaitingReceiptConfirmation
            }
        case .failure(let error):
            if store.connection != connection { return !MacGatewayStore.isDeterministicNonExecutionError(error) }
            return store.cloudDialogueSubmissions.contains {
                $0.requestId == requestID && $0.isUnifiedDelegation && !$0.isConfirmedNotExecuted
            }
        }
    }
}

@MainActor
extension IOSChatBackgroundGenerationCoordinator {
    /// A foreground lease can expire before its successor has started its first model
    /// call. In that case reserve ownership here. For a running job the expiration
    /// callback has already atomically cancelled the operation and reserved its terminal.
    func continueInCloudIfEligible(
        job: IOSChatBackgroundRuntimeJob, execution: IOSChatBackgroundExecution,
        runState: IOSChatBackgroundRunState, fromForeground: Bool
    ) async -> Bool {
        let store = continuationGateway ?? MacGatewayStore.shared
        let id = execution.identifier
        guard store.isApplicationInBackground(),
              let connection = store.connection, store.isReachable == true,
              job.mode == .continueModel, job.responseId == nil, job.subAgentTimeoutSeconds == nil,
              job.fullToolNames.contains(CrossDeviceToolNames.delegateTo)
                || job.params.tools.contains(where: { $0.name == CrossDeviceToolNames.delegateTo }),
              !ChatRuntimeContextBuilder.isScheduledWakeConversation(job.runDisplayBaseline),
              let user = job.runDisplayBaseline.last(where: { $0.role == .user }),
              IOSChatCloudContinuation.hasOnlyPublicSteps(job.displayMessages, user: user),
              IOSChatCloudContinuation.hasOnlyPublicSteps(job.messagesSnapshot.messages, user: user),
              await job.toolRuntime.orchestrationToolService?.isOrchestratedChild(conversationId: job.conversationId) != true,
              let transactions = await toolLedger.toolTransactions(runId: job.runId),
              activeBackgroundTasks[id] === execution, activeRunStates[id] === runState,
              job.interjections.revision == 0, store.connection == connection,
              store.isApplicationInBackground() else { return false }
        let conversationID = job.conversationId.toHexDashString()
        let mayAutoDelegate = job.executionPolicy?.highRiskAutoApproveEnabled == true
        guard let plan = IOSChatCloudContinuation.plan(
            runID: job.runId, conversationID: conversationID, user: user, transactions: transactions,
            connection: connection, mayAutoDelegate: mayAutoDelegate
        ), plan.authorized(by: job.toolRuntime, connection: connection) else { return false }

        if fromForeground {
            guard runState.expireAndReserveTerminal(requireUnclaimed: true) == .persistFailure,
                  runState.finalizeTerminal(as: .expiration) else { return false }
        }
        let transferred = await plan.submit(to: store, connection: connection)
        guard activeBackgroundTasks[id] === execution, activeRunStates[id] === runState else { return true }
        if !transferred {
            if !fromForeground { return false }
            if !(await persistExpirationPause(job: job, requestId: id)) { releaseRuntimeOwnership(requestId: id) }
            return true
        }
        // The local execution ended. The gateway owns completion and the only reply.
        let recorded = await recordRun(job.runId, status: .interrupted, conversationId: job.conversationId,
                                       interruptedReason: "cloud_continuation")
        guard activeBackgroundTasks[id] === execution else { return true }
        if runState.claimSystemTaskCompletion() { execution.setTaskCompleted(success: false) }
        WatchTaskCoordinator.shared.publish(runId: job.runId, conversationId: conversationID,
            presentation: .cancelled(), summary: "本机已停下，云端回执见原对话。")
        await job.liveActivityController.end(runId: job.runId, presentation: .cancelled(), dismissalDelay: 0)
        guard activeBackgroundTasks[id] === execution else { return true }
        if recorded {
            finish(runId: job.runId, requestId: id)
        } else {
            releaseRuntimeOwnership(requestId: id)
        }
        return true
    }
}

extension MacDelegatedTimelineRun {
    var isBackgroundContinuation: Bool {
        endpointRole == .cloud && requestId?.hasPrefix(IOSChatCloudContinuation.requestPrefix) == true
    }
}

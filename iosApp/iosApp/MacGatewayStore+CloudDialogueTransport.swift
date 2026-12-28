import Foundation
import os
import SwiftUI

extension MacGatewayStore {
    /// Sends a main dialogue message (`POST /v2/dialogue/messages`) when in Paired Cloud Main Dialogue mode.
    /// Persists `requestId` and payload before sending so retries reuse the identical `requestId`.
    @discardableResult
    func sendCloudDialogueMessage(
        text: String,
        requestId: String = UUID().uuidString.lowercased(),
        conversationId: String? = nil,
        retryOfWorkItemId: String? = nil,
        isUnifiedDelegation: Bool = false,
        replyTo: MacGatewayCloudDialogueReplyTo? = nil,
        attachments: [MacGatewayDialogueAttachmentInput]? = nil
    ) async -> Result<MacGatewayCloudDialogueReceipt, Error> {
        guard let connection, let client else {
            return .failure(MacGatewayError.server(localized("未与云端或 Mac 配对")))
        }
        await initialPayloadHydrationTask?.value
        guard !Task.isCancelled, self.client === client else { return .failure(CancellationError()) }
        let existing = cloudDialogueSubmissions.first {
            $0.requestId == requestId && $0.kind == .mainMessage
        }
        if existing?.hasAttachments == true, attachments?.isEmpty != false {
            return .failure(MacGatewayError.server(localized("请连同附件一起重新发送")))
        }
        let effectiveText = existing?.text ?? text
        if let existing, let replyTo, existing.replyTo?.originRef != replyTo.originRef {
            return .failure(MacGatewayError.conflict("request_id_conflict"))
        }
        let effectiveReplyTo = existing?.replyTo ?? replyTo
        if let effectiveReplyTo, effectiveReplyTo.originRef.isLocalLedger {
            return .failure(MacGatewayError.server(localized("该引用来自未同步的本地消息，请先取消引用后再发送到云端")))
        }
        let effectiveConversationId = if let existing {
            existing.conversationId
        } else if retryOfWorkItemId != nil {
            conversationId
        } else {
            Self.nonEmptyTrimmed(conversationId) ?? effectiveReplyTo?.conversationId ?? cloudDialogueConversationId
        }
        var request = MacGatewayCloudDialogueInputRequest(
            requestId: requestId,
            text: effectiveText,
            conversationId: effectiveConversationId,
            replyTo: effectiveReplyTo?.wireRefInput,
            attachments: attachments
        )
        if existing == nil { request.turnContext = RingReadout.submission?.hint }
        if let validationError = request.validationError {
            return .failure(MacGatewayError.server(validationError))
        }

        let stagingError = stageDialogueIntent(requestID: requestId, connection: connection) {
            upsertSubmission(
                MacGatewayCloudDialoguePersistedSubmission(
                    gatewayId: connection.gatewayId,
                    deviceId: connection.deviceId,
                    kind: .mainMessage,
                    requestId: requestId,
                    workItemId: nil,
                    text: effectiveText,
                    receipt: existing?.receipt,
                    lastError: nil,
                    updatedAt: Date(),
                    isConfirmedNotExecuted: false,
                    conversationId: request.conversationId,
                    retryOfWorkItemId: existing?.retryOfWorkItemId ?? retryOfWorkItemId,
                    isUnifiedDelegation: existing?.isUnifiedDelegation ?? isUnifiedDelegation,
                    replyTo: effectiveReplyTo,
                    hasAttachments: request.attachments?.isEmpty == false
                )
            )
            if !isUnifiedDelegation, existing == nil, retryOfWorkItemId == nil, let explicitId = Self.nonEmptyTrimmed(conversationId) {
                cloudDialogueConversationId = explicitId
            }
        }
        if let stagingError { return .failure(stagingError) }
        if !isUnifiedDelegation {
            beginCloudPersonaStatus(text: effectiveText, requestID: requestId, workItemID: nil,
                                   conversationID: effectiveConversationId)
        }


        busyCloudDialogueRequestIds.insert(requestId)
        defer { busyCloudDialogueRequestIds.remove(requestId) }
        resetCloudDialoguePollBackoff(restartIfSleeping: true)
        startCloudDialoguePollingIfNeeded()

        do {
            await initialCloudSoulSync?.value
            guard self.client === client else { return .failure(CancellationError()) }
            let receipt = try await client.postDialogueMessage(request, delegation: existing?.isUnifiedDelegation ?? isUnifiedDelegation)
            guard self.client === client else { return .failure(CancellationError()) }
            cloudDialogueTransportState = .healthy
            isReachable = true
            applyReceipt(receipt)
            if !isUnifiedDelegation, selectedCloudDialogueWorkItemId == nil,
               (receipt.conversationId ?? request.conversationId) == cloudDialogueConversationId,
               receipt.workItemIds.count == 1,
               let firstWorkItem = receipt.workItemIds.first,
               activeCloudDialogueTargetWorkItemIds == [firstWorkItem] {
                selectedCloudDialogueWorkItemId = firstWorkItem
            }
            persistCloudDialogueState()
            resetCloudDialoguePollBackoff(restartIfSleeping: true)
            startCloudDialoguePollingIfNeeded()
            return .success(receipt)
        } catch {
            guard self.client === client else { return .failure(CancellationError()) }
            if forgetIfRevoked(error, for: client) {
                return .failure(MacGatewayError.unauthorized)
            }
            updateCloudDialogueTransportState(for: error)
            recordSubmissionError(
                requestId: requestId,
                error: cloudDialogueFriendlyErrorMessage(for: error),
                isConfirmedNotExecuted: Self.isDeterministicNonExecutionError(error)
            )
            persistCloudDialogueState()
            return .failure(error)
        }
    }

    /// Appends a follow-up input to a specific running cloud task (`POST /v2/work-items/{id}/inputs`).
    /// Starts in `.received` state and only transitions to `.consumed` when consumed at the next model reasoning boundary.
    @discardableResult
    func sendCloudWorkItemInput(
        workItemId: String,
        text: String,
        requestId: String = UUID().uuidString.lowercased(),
        conversationId: String? = nil,
        isUnifiedDelegation: Bool = false,
        replyTo: MacGatewayCloudDialogueReplyTo? = nil,
        attachments: [MacGatewayDialogueAttachmentInput]? = nil
    ) async -> Result<MacGatewayCloudDialogueReceipt, Error> {
        guard let connection, let client else {
            return .failure(MacGatewayError.server(localized("未与云端或 Mac 配对")))
        }
        await initialPayloadHydrationTask?.value
        guard !Task.isCancelled, self.client === client else { return .failure(CancellationError()) }
        let existing = cloudDialogueSubmissions.first {
            $0.requestId == requestId && $0.kind == .followupInput
        }
        let effectiveWorkItemId = existing?.workItemId ?? workItemId
        let effectiveText = existing?.text ?? text
        if let existing, let replyTo, existing.replyTo?.originRef != replyTo.originRef {
            return .failure(MacGatewayError.conflict("request_id_conflict"))
        }
        let effectiveReplyTo = existing?.replyTo ?? replyTo
        if let effectiveReplyTo, effectiveReplyTo.originRef.isLocalLedger {
            return .failure(MacGatewayError.server(localized("该引用来自未同步的本地消息，请先取消引用后再发送到云端")))
        }
        let effectiveConversationId = if let existing {
            existing.conversationId
        } else {
            Self.nonEmptyTrimmed(conversationId) ?? self.conversationId(forWorkItemId: effectiveWorkItemId)
        }
        var request = MacGatewayCloudDialogueInputRequest(
            requestId: requestId,
            text: effectiveText,
            conversationId: effectiveConversationId,
            replyTo: effectiveReplyTo?.wireRefInput,
            attachments: attachments
        )
        if existing == nil { request.turnContext = RingReadout.submission?.hint }
        if existing?.hasAttachments == true, request.attachments?.isEmpty != false {
            return .failure(MacGatewayError.server(localized("请连同附件一起重新发送")))
        }
        if let validationError = request.validationError {
            return .failure(MacGatewayError.server(validationError))
        }

        let stagingError = stageDialogueIntent(requestID: requestId, connection: connection) {
            upsertSubmission(
                MacGatewayCloudDialoguePersistedSubmission(
                    gatewayId: connection.gatewayId,
                    deviceId: connection.deviceId,
                    kind: .followupInput,
                    requestId: requestId,
                    workItemId: effectiveWorkItemId,
                    text: effectiveText,
                    receipt: existing?.receipt,
                    lastError: nil,
                    updatedAt: Date(),
                    isConfirmedNotExecuted: false,
                    conversationId: request.conversationId,
                    isUnifiedDelegation: existing?.isUnifiedDelegation ?? isUnifiedDelegation,
                    replyTo: effectiveReplyTo,
                    hasAttachments: request.attachments?.isEmpty == false
                )
            )
            upsertFollowupRecord(
                requestId: requestId,
                eventId: existing?.receipt?.eventId,
                workItemId: effectiveWorkItemId,
                topicId: existing?.receipt?.topicId,
                text: effectiveText,
                state: existing?.receipt?.state ?? .received,
                lastError: nil,
                conversationId: request.conversationId
            )
        }
        if let stagingError { return .failure(stagingError) }
        if !isUnifiedDelegation {
            beginCloudPersonaStatus(text: effectiveText, requestID: requestId, workItemID: effectiveWorkItemId,
                                   conversationID: effectiveConversationId)
        }


        busyCloudDialogueRequestIds.insert(requestId)
        defer { busyCloudDialogueRequestIds.remove(requestId) }

        do {
            let receipt = try await client.postWorkItemInput(workItemId: effectiveWorkItemId, request,
                delegation: existing?.isUnifiedDelegation ?? isUnifiedDelegation)
            guard self.client === client else { return .failure(CancellationError()) }
            let merged = applyReceipt(receipt)
            persistCloudDialogueState()
            resetCloudDialoguePollBackoff(restartIfSleeping: true)
            startCloudDialoguePollingIfNeeded()
            return .success(merged)
        } catch {
            guard self.client === client else { return .failure(CancellationError()) }
            if forgetIfRevoked(error, for: client) {
                return .failure(MacGatewayError.unauthorized)
            }
            recordSubmissionError(
                requestId: requestId,
                error: error.localizedDescription,
                isConfirmedNotExecuted: Self.isDeterministicNonExecutionError(error)
            )
            if let idx = cloudDialogueFollowups.firstIndex(where: { $0.requestId == requestId }) {
                cloudDialogueFollowups[idx].lastError = error.localizedDescription
            }
            persistCloudDialogueState()
            return .failure(error)
        }
    }

    /// Stops a running cloud task via the independent control path (`POST /v2/work-items/{id}/stop`).
    /// Immediately surfaces the intermediate `"已请求停止"` state and schedules pending follow-ups for receipt checks,
    /// while leaving the final outcome to the executor's authoritative `task_result` or `stop_too_late`.
    @discardableResult
    func stopCloudWorkItem(
        workItemId: String,
        requestId: String = UUID().uuidString.lowercased(),
        conversationId: String? = nil
    ) async -> Result<MacGatewayCloudDialogueReceipt, Error> {
        guard let connection, let client else {
            return .failure(MacGatewayError.server(localized("未与云端或 Mac 配对")))
        }
        await initialPayloadHydrationTask?.value
        guard !Task.isCancelled, self.client === client else { return .failure(CancellationError()) }
        let existing = cloudDialogueSubmissions.first {
            $0.requestId == requestId && $0.kind == .stopWorkItem
        }
        let effectiveWorkItemId = existing?.workItemId ?? workItemId
        let effectiveConversationId = if let existing {
            existing.conversationId
        } else {
            Self.nonEmptyTrimmed(conversationId) ?? self.conversationId(forWorkItemId: effectiveWorkItemId)
        }
        if let validationError = MacGatewayCloudDialogueStopRequest(
            requestId: requestId,
            conversationId: effectiveConversationId
        ).validationError {
            return .failure(MacGatewayError.server(validationError))
        }

        let stagingError = stageDialogueIntent(requestID: requestId, connection: connection) {
            upsertSubmission(
                MacGatewayCloudDialoguePersistedSubmission(
                    gatewayId: connection.gatewayId,
                    deviceId: connection.deviceId,
                    kind: .stopWorkItem,
                    requestId: requestId,
                    workItemId: effectiveWorkItemId,
                    text: nil,
                    receipt: existing?.receipt,
                    lastError: nil,
                    updatedAt: Date(),
                    isConfirmedNotExecuted: false,
                    conversationId: effectiveConversationId
                )
            )
            markWorkItemStopRequested(
                workItemId: effectiveWorkItemId,
                topicId: existing?.receipt?.topicId,
                eventSeq: nil,
                optimisticRequestId: requestId
            )
            if selectedCloudDialogueWorkItemId == effectiveWorkItemId {
                selectedCloudDialogueWorkItemId = nil
            }
        }
        if let stagingError { return .failure(stagingError) }
        if cloudPersonaWorkItemID == effectiveWorkItemId { endCloudPersonaStatus() }


        busyCloudDialogueRequestIds.insert(requestId)
        defer { busyCloudDialogueRequestIds.remove(requestId) }

        do {
            let receipt = try await client.stopWorkItem(
                workItemId: effectiveWorkItemId,
                requestId: requestId,
                conversationId: effectiveConversationId
            )
            guard self.client === client else { return .failure(CancellationError()) }
            applyReceipt(receipt)
            markWorkItemStopRequested(
                workItemId: effectiveWorkItemId,
                topicId: receipt.topicId,
                eventSeq: nil
            )
            persistCloudDialogueState()
            resetCloudDialoguePollBackoff(restartIfSleeping: true)
            startCloudDialoguePollingIfNeeded()
            return .success(receipt)
        } catch {
            guard self.client === client else { return .failure(CancellationError()) }
            if forgetIfRevoked(error, for: client) {
                return .failure(MacGatewayError.unauthorized)
            }
            let rejected = Self.isDeterministicNonExecutionError(error)
            if rejected, var progress = cloudDialogueProgressByWorkItem[effectiveWorkItemId],
               progress.isStopRequested, progress.optimisticStopRequestId == requestId {
                progress.isStopRequested = false
                progress.optimisticStopRequestId = nil
                if case MacGatewayError.conflict("task_terminal") = error {
                    progress.isOutcomeUnknown = true
                    progress.statusLine = localized("云端任务已结束")
                }
                cloudDialogueProgressByWorkItem[effectiveWorkItemId] = progress
            }
            recordSubmissionError(
                requestId: requestId,
                error: error.localizedDescription,
                isConfirmedNotExecuted: rejected
            )
            persistCloudDialogueState()
            return .failure(error)
        }
    }

    /// Queries the latest receipt (`GET /v2/dialogue/receipts/{requestId}`) and synchronizes follow-up state.
    @discardableResult
    func refreshCloudDialogueReceipt(requestId: String) async -> Result<MacGatewayCloudDialogueReceipt, Error> {
        guard let client else {
            return .failure(MacGatewayError.server(localized("未与云端或 Mac 配对")))
        }
        await initialPayloadHydrationTask?.value
        guard !Task.isCancelled, self.client === client else { return .failure(CancellationError()) }
        do {
            let receipt = try await client.dialogueReceipt(requestId: requestId)
            guard self.client === client else { return .failure(CancellationError()) }
            let merged = applyReceipt(receipt, isRefresh: true)
            persistCloudDialogueState()
            let soulStore = boundSoulStore ?? .shared
            if let rev = receipt.soulRevision {
                await syncCloudSoulIfNeeded(observedRevision: rev, soulStore: soulStore)
            }
            return .success(merged)
        } catch {
            guard self.client === client else { return .failure(CancellationError()) }
            if forgetIfRevoked(error, for: client) {
                return .failure(MacGatewayError.unauthorized)
            }
            return .failure(error)
        }
    }

    /// Explicit recovery action #1 for `outcomeUnknown`: recheck receipts, dialogue events, and work item detail.
    @discardableResult
    func recheckOutcomeUnknownCloudWorkItem(
        workItemId: String
    ) async -> Result<MacGatewayCloudDialogueWorkItemProgress?, Error> {
        guard let client else {
            return .failure(MacGatewayError.server(localized("未与云端或 Mac 配对")))
        }
        var lastError: Error?

        // 1. Refresh receipts associated with this workItemId
        let relatedRequestIds = Set(
            cloudDialogueSubmissions
                .filter { $0.workItemId == workItemId || ($0.receipt?.workItemIds.contains(workItemId) ?? false) }
                .map(\.requestId)
            + cloudDialogueFollowups
                .filter { $0.workItemId == workItemId && !$0.requestId.hasPrefix("event:") }
                .map(\.requestId)
        )
        for reqId in relatedRequestIds {
            guard self.client === client else { return .failure(CancellationError()) }
            if case .failure(let error) = await refreshCloudDialogueReceipt(requestId: reqId) {
                if case MacGatewayError.unauthorized = error { return .failure(error) }
                lastError = error
            }
        }

        // 2. Poll dialogue events to catch any authoritative task_result / stop_too_late
        guard self.client === client else { return .failure(CancellationError()) }
        let pollResult = await pollCloudDialogueEvents()
        guard self.client === client else { return .failure(CancellationError()) }
        if case .failure(let error) = pollResult {
            if case MacGatewayError.unauthorized = error { return .failure(error) }
            lastError = error
        }

        // 3. If still outcomeUnknown, query authoritative GET /v2/work-items/{id}
        if cloudDialogueProgressByWorkItem[workItemId]?.needsOutcomeUnknownAction == true {
            do {
                let detail = try await client.workItem(id: workItemId)
                guard self.client === client else { return .failure(CancellationError()) }
                let stillUnknown = detail.outcomeUnknown == true || detail.workItem.outcomeUnknown == true
                if !stillUnknown, detail.workItem.state.isTerminal,
                   var progress = cloudDialogueProgressByWorkItem[workItemId] {
                    let mappedOutcome: MacGatewayCloudDialogueOutcome
                    switch detail.workItem.state {
                    case .completed: mappedOutcome = .completed
                    case .failed: mappedOutcome = .failed
                    case .cancelled: mappedOutcome = .cancelled
                    default: mappedOutcome = .unknown
                    }
                    if mappedOutcome != .unknown {
                        progress.outcome = mappedOutcome
                        progress.isOutcomeUnknown = false
                        progress.outcomeUnknownResolution = .rechecked
                        progress.isStopRequested = false
                        let summary = Self.nonEmptyTrimmed(detail.resultMarkdown)
                            ?? Self.nonEmptyTrimmed(detail.failure)
                            ?? Self.nonEmptyTrimmed(detail.workItem.progress)
                        if let summary { progress.statusLine = summary }
                        progress.sourceRefs = MacGatewayCloudDialogueEvent.mergedSourceAnnotations(
                            sourceRefs: progress.sourceRefs, sourcePaths: detail.sourceRefs ?? detail.workItem.sourceRefs)
                        progress.sourcePaths = MacGatewayCloudDialogueEvent.mergedSourceAnnotations(
                            sourceRefs: progress.sourcePaths, sourcePaths: detail.sourcePaths ?? detail.workItem.sourcePaths)
                        cloudDialogueProgressByWorkItem[workItemId] = progress
                        clearOutcomeUnknownFlagsForWorkItem(workItemId, abandoned: false)
                        persistCloudDialogueState()
                    }
                }
                return .success(cloudDialogueProgressByWorkItem[workItemId])
            } catch {
                guard self.client === client else { return .failure(CancellationError()) }
                if forgetIfRevoked(error, for: client) {
                    return .failure(MacGatewayError.unauthorized)
                }
                lastError = error
            }
        }

        if let lastError, cloudDialogueProgressByWorkItem[workItemId]?.needsOutcomeUnknownAction == true {
            return .failure(lastError)
        }
        return .success(cloudDialogueProgressByWorkItem[workItemId])
    }

    /// Explicit recovery action #2 for `outcomeUnknown`: submit a fresh retry turn with a new `requestId`
    /// and stable `conversationId`, resolving the stuck unknown state on the prior work item.
    @discardableResult
    func retryOutcomeUnknownCloudWorkItem(
        workItemId: String,
        text: String? = nil,
        requestId: String = UUID().uuidString.lowercased()
    ) async -> Result<MacGatewayCloudDialogueReceipt, Error> {
        guard let progress = cloudDialogueProgressByWorkItem[workItemId], progress.needsOutcomeUnknownAction else {
            return .failure(MacGatewayError.server(localized("任务当前无需重试")))
        }
        let pendingRetry = cloudDialogueSubmissions.first {
            $0.retryOfWorkItemId == workItemId && $0.isAwaitingReceiptConfirmation
        }
        let retryId = pendingRetry?.requestId ?? requestId
        guard !busyCloudDialogueRequestIds.contains(retryId) else {
            return .failure(MacGatewayError.server(localized("正在提交重试请求")))
        }
        let explicitRetryText = Self.nonEmptyTrimmed(text)
        let originalSubmission = cloudDialogueSubmissions.first { submission in
            submission.kind == .mainMessage && (submission.workItemId == workItemId || submission.receipt?.workItemIds.contains(workItemId) == true)
        }
        let originalEvent = cloudDialogueEvents.last { event in
            guard event.kind == .userMessage || event.kind == .followup else { return false }
            if event.workItemId == workItemId { return true }
            return event.kind == .userMessage && !progress.topicId.isEmpty && event.topicId == progress.topicId
        }
        if originalSubmission?.hasAttachments == true || originalEvent?.attachments?.isEmpty == false {
            return .failure(MacGatewayError.server(localized("请在输入框连同附件一起重新发送")))
        }
        let submissionRetryText = Self.nonEmptyTrimmed(originalSubmission?.text)
        let eventRetryText = Self.nonEmptyTrimmed(originalEvent?.text)
        guard let retryText = pendingRetry?.text ?? explicitRetryText ?? submissionRetryText ?? eventRetryText else {
            return .failure(MacGatewayError.server(localized("缺少可重试的消息内容")))
        }
        return await sendCloudDialogueMessage(
            text: retryText,
            requestId: retryId,
            conversationId: conversationId(forWorkItemId: workItemId),
            retryOfWorkItemId: workItemId,
            isUnifiedDelegation: cloudDialogueSubmissions.contains { $0.isUnifiedDelegation && ($0.workItemId == workItemId || $0.receipt?.workItemIds.contains(workItemId) == true) }
        )
    }

    /// Explicit recovery action #3 for `outcomeUnknown`: abandon the uncertain work item so the client never remains stuck.
    @discardableResult
    func abandonOutcomeUnknownCloudWorkItem(workItemId: String) -> Bool {
        guard var progress = cloudDialogueProgressByWorkItem[workItemId],
              progress.needsOutcomeUnknownAction else {
            return false
        }
        progress.outcomeUnknownResolution = .abandoned
        progress.isStopRequested = false
        cloudDialogueProgressByWorkItem[workItemId] = progress
        clearOutcomeUnknownFlagsForWorkItem(workItemId, abandoned: true)
        if selectedCloudDialogueWorkItemId == workItemId {
            selectedCloudDialogueWorkItemId = nil
        }
        persistCloudDialogueState()
        return true
    }

    /// Polls `GET /v2/dialogue/events?after=<cursor>&limit=<limit>`.
    /// Before fetching events, reconciles any persisted unconfirmed submissions via `GET /v2/dialogue/receipts/{requestId}`
    /// (claiming existing server receipts or re-sending with the original `requestId` when not yet accepted).
    /// Cursor only advances when `page.items` is non-empty.
    @discardableResult
    func pollCloudDialogueEvents(limit: Int = 100, reconcileSubmissions: Bool = true) async -> Result<MacGatewayCloudDialogueEventsPage, Error> {
        guard let client else {
            return .failure(MacGatewayError.server(localized("未与云端或 Mac 配对")))
        }
        await initialPayloadHydrationTask?.value
        guard !Task.isCancelled, self.client === client else { return .failure(CancellationError()) }
        if reconcileSubmissions { await reconcilePendingCloudDialogueSubmissionsIfNeeded() }
        guard !Task.isCancelled, self.client === client else { return .failure(CancellationError()) }
        let currentCursor = cloudDialogueCursor
        do {
            let (page, negotiatedFeatures) = try await client.dialogueEventsWithFeatures(after: currentCursor, limit: limit)
            guard !Task.isCancelled, self.client === client else { return .failure(CancellationError()) }
            if negotiatedFeatures != cloudDialogueFeatureSupport {
                cloudDialogueFeatureSupport = negotiatedFeatures
            }
            if cloudDialogueTransportState != .healthy {
                cloudDialogueTransportState = .healthy
            }
            if isReachable != true {
                isReachable = true
            }
            let soulStore = boundSoulStore ?? .shared
            var pulledAuthoritativeSoul = false
            if endpointRole == .cloud, let rev = page.soulRevision {
                pulledAuthoritativeSoul = await syncCloudSoulIfNeeded(
                    observedRevision: rev,
                    soulStore: soulStore
                )
                guard !Task.isCancelled, self.client === client else { return .failure(CancellationError()) }
            }
            if endpointRole == .cloud, let memRev = page.memoryRev, memRev > cloudMemoryCursor() {
                await syncCloudMemoryIfNeeded(trigger: .dialogueHint, observedRev: memRev)
                guard !Task.isCancelled, self.client === client else { return .failure(CancellationError()) }
            }
            let didMutate = ingestCloudDialogueEventsPage(page, requestedAfter: currentCursor, limit: limit,
                                                         skipSoulSync: pulledAuthoritativeSoul)
            if didMutate {
                persistCloudDialogueState()
                notifyWatchRemoteStateChanged()
                // A terminal page can end hidden polling before its ambiguous inputs get another receipt check.
                if !shouldPollCloudDialogue {
                    await reconcileFlaggedCloudDialogueFollowups(for: client)
                    guard self.client === client else { return .failure(CancellationError()) }
                }
            }
            if negotiatedFeatures.replyRef && negotiatedFeatures.reaction {
                let historyAfter = cloudDialogueInteractionHistoryCursor ?? 0
                if historyAfter < currentCursor {
                    // An older client advanced the ordinary cursor without seeing M3 metadata.
                    // Replay one page per poll without reviving trimmed bubbles or running arrival effects.
                    let history = try await client.dialogueEventsWithFeatures(after: historyAfter, limit: 100)
                    guard !Task.isCancelled, self.client === client else { return .failure(CancellationError()) }
                    if history.features.replyRef && history.features.reaction,
                       historyAfter == (cloudDialogueInteractionHistoryCursor ?? 0) {
                        restoreHistoricalInteractions(history.page, through: currentCursor)
                        let reached = history.page.items.isEmpty ? currentCursor : history.page.nextCursor
                        cloudDialogueInteractionHistoryCursor = reached >= currentCursor ? cloudDialogueCursor : max(historyAfter, reached)
                        persistCloudDialogueState()
                    }
                } else if cloudDialogueInteractionHistoryCursor != cloudDialogueCursor {
                    cloudDialogueInteractionHistoryCursor = cloudDialogueCursor
                    persistCloudDialogueState()
                }
            } else if cloudDialogueInteractionHistoryCursor == nil && currentCursor == 0 {
                // Keep a replay boundary when the paired server gains both features later.
                cloudDialogueInteractionHistoryCursor = 0
            }
            var publicPage = page
            publicPage.items.removeAll(where: \.requiresConversationScope)
            return .success(publicPage)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), self.client === client else {
                return .failure(CancellationError())
            }
            if forgetIfRevoked(error, for: client) {
                return .failure(MacGatewayError.unauthorized)
            }
            updateCloudDialogueTransportState(for: error)
            return .failure(error)
        }
    }

    // Keep only the origin keys across HTTP pages. A reply preview may arrive on
    // a later page, after the obsolete digest itself has already been dropped.
    func removeLegacyNotes(from items: [MacGatewayCloudDialogueEvent]) -> [MacGatewayCloudDialogueEvent] {
        for event in items where event.isLegacySilentNote { legacySilentOrigins.insert(event.timelineOrigin) }
        guard !legacySilentOrigins.isEmpty else { return items }
        return items.compactMap { raw in
            guard !raw.isLegacySilentNote else { return nil }
            var event = raw
            if let quote = event.replyTo, legacySilentOrigins.contains(quote.originRef) { event.replyTo = nil }
            return event
        }
    }

    func restoreHistoricalInteractions(_ page: MacGatewayCloudDialogueEventsPage, through cursor: Int64) {
        let indices = Dictionary(cloudDialogueEvents.indices.map { (cloudDialogueEvents[$0].timelineOrigin, $0) }, uniquingKeysWith: { _, newer in newer })
        for event in removeLegacyNotes(from: page.items) where event.seq <= cursor && !event.requiresConversationScope {
            if event.kind == .messageReaction, let target = event.resolvedReactionTarget(), let actor = event.actor {
                cloudDialogueReactionLedger.apply(reactionEventId: event.id, target: target, actor: actor,
                    emoji: event.emoji, seq: event.seq, updatedAtMs: event.updatedAtMs ?? 0,
                    sourceLedgerId: event.originLedgerId ?? event.ledgerId ?? target.originLedgerId)
            } else if let index = indices[event.timelineOrigin], let reply = event.replyTo, cloudDialogueEvents[index].replyTo != reply {
                cloudDialogueEvents[index].replyTo = reply
            }
        }
    }

    /// Reconciles persisted submissions that were interrupted before receiving a receipt,
    /// and refreshes receipts for turns that have received an upfront acknowledgement while awaiting `WorkItem` assignment.
    func reconcilePendingCloudDialogueSubmissionsIfNeeded() async {
        guard let connection, let client else { return }
        let inactive = dialogueInactivity()
        let pendingSubmissions = cloudDialogueSubmissions
            .filter { $0.gatewayId == connection.gatewayId && $0.deviceId == connection.deviceId && !busyCloudDialogueRequestIds.contains($0.requestId) }
            .sorted { $0.updatedAt < $1.updatedAt }

        for submission in pendingSubmissions {
            guard self.client === client else { return }
            if submission.isAwaitingReceiptConfirmation {
                do {
                    let receipt = try await client.dialogueReceipt(requestId: submission.requestId)
                    guard self.client === client else { return }
                    applyReceipt(receipt)
                    if submission.kind == .stopWorkItem, let targetWorkItemId = submission.workItemId ?? receipt.workItemIds.first {
                        markWorkItemStopRequested(workItemId: targetWorkItemId, topicId: receipt.topicId, eventSeq: nil)
                    }
                    persistCloudDialogueState()
                } catch {
                    guard self.client === client else { return }
                    if forgetIfRevoked(error, for: client) { return }
                    guard !submission.isUnifiedDelegation, !submission.hasAttachments,
                          Self.isReceiptNotFoundError(error), !busyCloudDialogueRequestIds.contains(submission.requestId),
                          cloudDialogueSubmissions.first(where: { $0.requestId == submission.requestId })?.isAwaitingReceiptConfirmation == true
                    else { continue }
                    switch submission.kind {
                    case .mainMessage:
                        if let text = submission.text { _ = await sendCloudDialogueMessage(text: text, requestId: submission.requestId) }
                    case .followupInput:
                        if let workItemId = submission.workItemId, let text = submission.text {
                            _ = await sendCloudWorkItemInput(workItemId: workItemId, text: text, requestId: submission.requestId)
                        }
                    case .stopWorkItem:
                        if let workItemId = submission.workItemId {
                            _ = await stopCloudWorkItem(workItemId: workItemId, requestId: submission.requestId)
                        }
                    }
                }
            } else if submission.kind == .mainMessage, !inactive.requests.contains(submission.requestId),
                      let receipt = submission.receipt,
                      (cloudDialogueReceipts[receipt.requestId]?.state ?? receipt.state) == .received,
                      (cloudDialogueReceipts[receipt.requestId]?.workItemIds ?? receipt.workItemIds).isEmpty,
                      cloudDialogueEvents.contains(where: { $0.topicId == receipt.topicId && $0.isUpfrontAcknowledgement }),
                      !cloudDialogueEvents.contains(where: { $0.topicId == receipt.topicId && $0.workItemId != nil }) {
                if let refreshed = try? await client.dialogueReceipt(requestId: submission.requestId), self.client === client {
                    applyReceipt(refreshed, isRefresh: true)
                    persistCloudDialogueState()
                }
            }
        }

        await reconcileFlaggedCloudDialogueFollowups(for: client)
    }

    func reconcileFlaggedCloudDialogueFollowups(for client: MacGatewayClient) async {
        for followup in followupsNeedingReceiptReconciliation {
            guard self.client === client else { return }
            guard !busyCloudDialogueRequestIds.contains(followup.requestId) else { continue }
            _ = await refreshCloudDialogueReceipt(requestId: followup.requestId)
        }
    }

    /// Polls consecutive pages of `/v2/dialogue/events` until caught up (bounded by `maxPages`),
    /// so foreground resume and opening the Notes wall pull new Cloud proactive cards even while
    /// the composer is in local mode (`isCloudMainDialogueSelected == false`).
    func pollCloudDialogueCatchUp(maxPages: Int = 5) async {
        guard client != nil, maxPages > 0 else { return }
        for pageIndex in 0..<maxPages {
            guard !Task.isCancelled, client != nil else { return }
            let beforeCursor = cloudDialogueCursor
            let result = await pollCloudDialogueEvents(limit: 100, reconcileSubmissions: pageIndex == 0)
            guard case .success(let page) = result else { return }
            if page.items.count < 100 || cloudDialogueCursor <= beforeCursor {
                return
            }
        }
    }

    @discardableResult
    func removeArchivedProactiveEvent(signalId: String) -> Bool {
        guard let clean = Self.nonEmptyTrimmed(signalId) else { return false }
        let removed = pruneDismissedProactiveEvents(signalIds: [clean])
        if removed {
            persistCloudDialogueState()
        }
        return removed
    }

    @discardableResult
    func pruneDismissedProactiveEvents(signalIds: Set<String>) -> Bool {
        guard !signalIds.isEmpty else { return false }
        let beforeCount = cloudDialogueEvents.count
        cloudDialogueEvents.removeAll { event in
            guard event.kind == .proactiveMessage else { return false }
            let resolvedId = Self.resolvedProactiveSignalKey(for: event)
            return !resolvedId.isEmpty && signalIds.contains(resolvedId)
        }
        let beforeFollowupCount = cloudWallFollowupEvents.count
        cloudWallFollowupEvents.removeAll { event in
            let resolvedId = Self.resolvedProactiveSignalKey(for: event)
            return !resolvedId.isEmpty && signalIds.contains(resolvedId)
        }
        return cloudDialogueEvents.count != beforeCount
            || cloudWallFollowupEvents.count != beforeFollowupCount
    }

    nonisolated static func resolvedProactiveSignalKey(for event: MacGatewayCloudDialogueEvent) -> String {
        if let sig = event.proactiveSignalId?.trimmingCharacters(in: .whitespacesAndNewlines), !sig.isEmpty {
            return sig
        }
        let trimmedId = event.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedId.hasPrefix("proactive:") {
            return String(trimmedId.dropFirst("proactive:".count))
        }
        return trimmedId
    }

    @discardableResult
    func ingestCloudDialogueEventsPage(
        _ page: MacGatewayCloudDialogueEventsPage,
        requestedAfter: Int64,
        limit: Int = 100,
        skipSoulSync: Bool = false,
        advanceCursor: Bool = true
    ) -> Bool {
        // The time a backlog is downloaded cannot date its historical turns.
        if advanceCursor, cloudDialogueInitialHistoryThroughSeq == nil, page.items.count < limit {
            cloudDialogueInitialHistoryThroughSeq = max(requestedAfter, page.items.map(\.seq).max() ?? requestedAfter)
        }
        var dismissedSet = Set<String>()
        var prunedDismissed = false
        if let dismissedIds = page.dismissedProactiveSignalIds, !dismissedIds.isEmpty {
            let cleaned = dismissedIds.compactMap { Self.nonEmptyTrimmed($0) }
            if !cleaned.isEmpty {
                dismissedSet = Set(cleaned)
                onDismissedProactiveSignalIdsReceived?(cleaned)
                prunedDismissed = pruneDismissedProactiveEvents(signalIds: dismissedSet)
            }
        }
        // Empty page must NOT advance cursor (but still persists pruned dismissals if any).
        guard !page.items.isEmpty else { return prunedDismissed }
        let pageHasAuthoritativeSoulRevision = page.soulRevision != nil

        var eventsById = Dictionary(cloudDialogueEvents.map { ($0.timelineOrigin, $0) }, uniquingKeysWith: { _, newer in newer })
        var wallFollowupsBySignal = Dictionary(
            cloudWallFollowupEvents.compactMap { event -> (String, MacGatewayCloudDialogueEvent)? in
                let key = Self.resolvedProactiveSignalKey(for: event)
                return key.isEmpty ? nil : (key, event)
            },
            uniquingKeysWith: { _, newer in newer }
        )
        var didMutateWallFollowups = false
        let now = Date()
        let sortedIncoming = removeLegacyNotes(from: page.items).sorted { lhs, rhs in
            lhs.seq != rhs.seq ? lhs.seq < rhs.seq : lhs.id < rhs.id
        }.map(Self.cloudDialogueDisplayEvent)
        let previousCursor = cloudDialogueCursor
        let expectsFirstReply = isAwaitingCloudMainReply
        var newlyAcceptedEvents: [MacGatewayCloudDialogueEvent] = []
        var didApplySyntheticProgress = false
        let isLivePollBatch = previousCursor > 0
        var didMutateReactions = false
        for event in sortedIncoming {
            if event.requiresConversationScope {
                if event.isWallEligibleFollowup {
                    let resolvedId = Self.resolvedProactiveSignalKey(for: event)
                    if !resolvedId.isEmpty, dismissedSet.isEmpty || !dismissedSet.contains(resolvedId) {
                        if wallFollowupsBySignal[resolvedId] != event {
                            wallFollowupsBySignal[resolvedId] = event
                            didMutateWallFollowups = true
                        }
                    }
                }
                continue
            }
            if event.kind == .unknown {
                continue
            }
            if event.kind == .proactiveMessage, !dismissedSet.isEmpty {
                let resolvedId = Self.resolvedProactiveSignalKey(for: event)
                if !resolvedId.isEmpty, dismissedSet.contains(resolvedId) {
                    continue
                }
            }
            // M3: intercept message_reaction before bubble/timeline insertion, generation, or memory handling.
            if event.kind == .messageReaction {
                if let target = event.resolvedReactionTarget(), let actor = event.actor {
                    let sourceLedger = event.originLedgerId ?? event.ledgerId ?? target.originLedgerId
                    let updatedAtMs = event.updatedAtMs ?? Int64(now.timeIntervalSince1970 * 1_000)
                    let applied = cloudDialogueReactionLedger.apply(
                        reactionEventId: event.id,
                        target: target,
                        actor: actor,
                        emoji: event.emoji,
                        seq: event.seq,
                        updatedAtMs: updatedAtMs,
                        sourceLedgerId: sourceLedger
                    )
                    if applied {
                        didMutateReactions = true
                        let targetLoaded = eventsById[target] != nil
                        if isLivePollBatch, targetLoaded, let emoji = event.emoji, !emoji.isEmpty {
                            let normActor = actor.lowercased() == MacGatewayMessageReactionConstants.actorUser
                                ? MacGatewayMessageReactionConstants.actorUser
                                : MacGatewayMessageReactionConstants.actorAgent
                            cloudDialogueAnimatedReactionKeys.insert("\(target.canonicalKey)|\(normActor)|\(event.seq)|\(emoji)")
                            if cloudDialogueAnimatedReactionKeys.count > 120 {
                                cloudDialogueAnimatedReactionKeys.removeFirst()
                            }
                        }
                    }
                }
                continue
            }
            // Deduplicate by stable event.id so duplicate or overlapping pages apply each event at most once,
            // while allowing unseen late events to merge at their historical seq position.
            guard eventsById[event.timelineOrigin] == nil else {
                continue
            }
            if event.kind == .assistantReply, event.outcome == nil {
                let latestTurnUserSeq = eventsById.values
                    .filter { $0.timelineOrigin.originLedgerId == event.timelineOrigin.originLedgerId && $0.timelineOrigin.conversationId == event.timelineOrigin.conversationId && $0.topicId == event.topicId && $0.kind == .userMessage && $0.seq < event.seq }
                    .map(\.seq)
                    .max() ?? 0
                let priorTurnReplies = eventsById.values.filter {
                    $0.timelineOrigin.originLedgerId == event.timelineOrigin.originLedgerId &&
                        $0.timelineOrigin.conversationId == event.timelineOrigin.conversationId &&
                        $0.topicId == event.topicId && $0.kind == .assistantReply &&
                        $0.outcome == nil &&
                        $0.seq > latestTurnUserSeq &&
                        $0.seq < event.seq
                }
                let incomingFingerprint = ChatTaskCommentaryCoalescer.normalizedFingerprint(event.text)
                let isExactDuplicate = priorTurnReplies.contains {
                    ChatTaskCommentaryCoalescer.normalizedFingerprint($0.text) == incomingFingerprint &&
                        ($0.workItemId == event.workItemId || $0.isUpfrontAcknowledgement)
                }
                let isRedundantWaitingFiller = !priorTurnReplies.isEmpty &&
                    ChatTaskCommentaryCoalescer.isZeroInformationWaitingText(event.text)
                if isExactDuplicate || isRedundantWaitingFiller {
                    if !event.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        var syntheticProgress = event
                        syntheticProgress.kind = .processEvent
                        applyCloudDialogueEvent(
                            syntheticProgress,
                            allowHeuristicSoulFallback: !pageHasAuthoritativeSoulRevision,
                            skipSoulSync: skipSoulSync
                        )
                        didApplySyntheticProgress = true
                    }
                    continue
                }
            }
            eventsById[event.timelineOrigin] = event
            if cloudDialogueFirstSeenAtByEventId[event.id] == nil {
                cloudDialogueFirstSeenAtByEventId[event.id] = now
            }
            newlyAcceptedEvents.append(event)
        }
        var eventsChanged = false
        if !newlyAcceptedEvents.isEmpty {
            let sortedEvents = eventsById.values.sorted { lhs, rhs in
                lhs.seq != rhs.seq ? lhs.seq < rhs.seq : lhs.id < rhs.id
            }
            if cloudDialogueEvents != sortedEvents {
                cloudDialogueEvents = sortedEvents
                eventsChanged = true
            }
        }
        if didMutateWallFollowups {
            let sortedFollowups = wallFollowupsBySignal.values.sorted { lhs, rhs in
                lhs.seq != rhs.seq ? lhs.seq < rhs.seq : lhs.id < rhs.id
            }
            let boundedFollowups = Array(sortedFollowups.suffix(Self.maxRetainedCloudWallFollowupEvents))
            if cloudWallFollowupEvents != boundedFollowups {
                cloudWallFollowupEvents = boundedFollowups
            } else {
                didMutateWallFollowups = false
            }
        }
        for event in newlyAcceptedEvents {
            if let approvalId = event.approvalId, event.id.hasPrefix("approval-resolved:") {
                approvalRefreshGeneration += 1
                pendingCrossDeviceApprovals.removeAll { $0.id == approvalId }
            }
            applyCloudDialogueEvent(
                event,
                allowHeuristicSoulFallback: !pageHasAuthoritativeSoulRevision,
                skipSoulSync: skipSoulSync
            )
            updateCloudSuggestionTrigger(event)
            if event.seq > previousCursor, previousCursor > 0 || expectsFirstReply,
               cloudCompletionFeedback.isForegroundVisible,
               event.kind == .proactiveMessage || (event.role == "assistant" && (event.kind == .assistantReply || event.kind == .taskResult)) {
                cloudDialogueEntranceEventIds.insert(event.id)
            }
            // Initial history and unseen older events are not new reply completions.
            if event.seq > previousCursor, previousCursor > 0 || expectsFirstReply,
               event.isSuccessfulReplyCompletion {
                cloudCompletionFeedback.begin(runID: event.completionFeedbackID)
                cloudCompletionFeedback.complete(runID: event.completionFeedbackID,
                    messageID: event.id, textParts: [0: event.text])
            }
            writeBackUnifiedDelegatedResultIfNeeded(for: event,
                replayingHistory: event.seq <= previousCursor || (previousCursor == 0 && !expectsFirstReply))
        }
        if isLivePollBatch, self === MacGatewayStore.shared.slot(for: .cloud),
           sortedIncoming.contains(where: { $0.seq > previousCursor && $0.sourceKind == "open_loop_storyline" }),
           let client {
            Task { @MainActor [weak self] in
                guard self?.client === client else { return }
                await CloudProactiveStore.shared.refreshStorylines()
            }
        }
        if newlyAcceptedEvents.contains(where: { $0.approvalId != nil && $0.id.hasPrefix("approval-pending:") }), let client {
            Task { @MainActor in
                guard self.client === client else { return }
                await refreshPendingCrossDeviceApprovals()
            }
        }
        let maxSeenSeq = page.items.map(\.seq).max() ?? requestedAfter
        let nextCursor = max(cloudDialogueCursor, max(page.nextCursor, maxSeenSeq))
        let cursorChanged = advanceCursor && nextCursor != cloudDialogueCursor
        if cursorChanged {
            cloudDialogueCursor = nextCursor
        }
        let didTrimWindow = trimCloudDialogueMemoryWindowIfNeeded()
        return prunedDismissed || eventsChanged || didMutateWallFollowups || !newlyAcceptedEvents.isEmpty || didApplySyntheticProgress || didMutateReactions || cursorChanged || didTrimWindow
    }

    /// §0.5 / §4: Writes a completed Mac/Cloud unified-delegation result back into the local conversation store
    /// as a persisted `crossDeviceCard(kind: .result)` so local Agent turns can read it after switching back to local.
    @discardableResult
    func writeBackUnifiedDelegatedResultIfNeeded(
        for event: MacGatewayCloudDialogueEvent,
        replayingHistory: Bool = false,
        inserterOverride: (@MainActor (CrossDeviceCard, String?) async -> Bool)? = nil
    ) -> Bool {
        guard event.isUnifiedDelegationTerminal else { return false }
        guard (event.requiredVersion ?? 1) == 1,
              event.requiredFeature == nil || event.requiredFeature == IOSCollabDelivery.feature else {
            retainUnsupported(event, id: event.id)
            return false
        }
        // A direct Cloud reply belongs to the dialogue timeline. Only Cloud task results
        // are also persisted as local cards, including when replaying cached history.
        guard endpointRole != .cloud || event.kind == .taskResult else { return false }
        let eventConversationId = Self.nonEmptyTrimmed(event.conversationId)
        var matchingSubmission: MacGatewayCloudDialoguePersistedSubmission?
        for sub in cloudDialogueSubmissions where sub.isUnifiedDelegation {
            guard let convId = sub.conversationId, !convId.isEmpty else { continue }
            if endpointRole == .cloud, let eventConversationId,
               eventConversationId.caseInsensitiveCompare(convId) != .orderedSame { continue }
            // A newer follow-up can refer to the same work item. Prefer the
            // explicit causal request, retaining the existing legacy fallback.
            if sub.requestId == event.causedByRequestId {
                matchingSubmission = sub
                break
            }
            guard matchingSubmission == nil else { continue }
            if let wid = event.workItemId, sub.workItemId == wid || (sub.receipt?.workItemIds.contains(wid) == true) {
                matchingSubmission = sub
            }
            if event.causedByRequestId == nil, event.workItemId == nil,
               (endpointRole != .cloud || eventConversationId != nil),
               !event.topicId.isEmpty, sub.receipt?.topicId == event.topicId {
                matchingSubmission = sub
                break
            }
        }
        let assistantInserter = activeCrossDeviceAssistantMessageInserter
        let cardInserter = inserterOverride ?? activeCrossDeviceCardInserter ?? MacGatewayStore.shared.activeCrossDeviceCardInserter
        guard let matchingSubmission, let conversationId = matchingSubmission.conversationId, !conversationId.isEmpty,
              (inserterOverride != nil || assistantInserter != nil || cardInserter != nil) else {
            return false
        }
        let dedupeKey = UnifiedDelegationResultKey.make(
            role: endpointRole, conversationId: conversationId, requestId: matchingSubmission.requestId,
            workItemId: Self.nonEmptyTrimmed(event.workItemId)
        )
        guard writtenBackDelegationKeys.insert(dedupeKey).inserted else { return false }
        let body = event.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = Self.isStructuredCrossDeviceResult(body)
            ? ChatToolDetailSheet.humanizedOutputSummary(toolName: CrossDeviceToolNames.delegateTo, rawOutput: body, failureReason: nil)
            : IOSCredentialRedactor.redactCredentials(body)
        let targetLabel = (endpointRole == .mac) ? "Mac" : "云端"
        let titleSource = matchingSubmission.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = titleSource.isEmpty ? "\(targetLabel)执行结果" : String(titleSource.prefix(48))
        let summary = detail.isEmpty ? ((event.attachments ?? []).isEmpty ? "执行已结束" : "已返回附件结果") : String(detail.prefix(160))
        let rawAttachments: [MacGatewayDialogueAttachmentMeta] = event.attachments ?? []
        let attachments: [CrossDeviceCardAttachment] = rawAttachments.map { att in
            CrossDeviceCardAttachment(
                name: att.filename ?? "附件",
                mimeType: att.mimeType,
                sizeBytes: att.byteSize,
                relayId: att.relayId
            )
        }
        let status: CrossDeviceCard.Status = event.outcome == nil || event.outcome == .completed ? .done : .failed
        let fallbackDate = matchingSubmission.createdAt ?? matchingSubmission.updatedAt
        let timestamp = event.createdAtMs ?? event.updatedAtMs ??
            (replayingHistory ? Int64(fallbackDate.timeIntervalSince1970 * 1000) : nil)
        let card = CrossDeviceCard(
            kind: .result,
            cardId: dedupeKey,
            sourceDeviceId: endpointRole.rawValue,
            sourceDeviceName: connection?.name ?? targetLabel,
            title: title,
            status: status,
            createdAt: timestamp ?? Int64(Date().timeIntervalSince1970 * 1_000),
            payload: CrossDeviceCardPayload(
                targetLabel: targetLabel,
                summary: summary,
                detailText: detail,
                attachments: attachments.isEmpty ? nil : attachments
            )
        )
        let currentClient = client
        Task { @MainActor in
            let saved: Bool
            if let inserterOverride {
                saved = await inserterOverride(card, conversationId)
            } else if let assistantInserter {
                var textParts: [String] = []
                if !detail.isEmpty {
                    textParts.append(detail)
                } else if rawAttachments.isEmpty {
                    textParts.append(status == .failed ? "\(targetLabel)未能完成这项任务。" : "\(targetLabel)已完成这项任务。")
                }
                var imageDataURLs: [String] = []
                var files: [CrossDeviceCardAttachment] = []
                for att in attachments {
                    guard let relayId = att.relayId, !relayId.isEmpty, let currentClient,
                          let full = try? await currentClient.getRelayItem(id: relayId),
                          let data = full.dataBase64.flatMap({ Data(base64Encoded: $0) }) ?? full.text.map({ Data($0.utf8) }),
                          !data.isEmpty else {
                        guard client === currentClient else { return }
                        writtenBackDelegationKeys.remove(dedupeKey)
                        retryDelegatedResults[dedupeKey] = event
                        return
                    }
                    let mime = full.mimeType.isEmpty ? att.mimeType : full.mimeType
                    if mime.lowercased().hasPrefix("image/") {
                        imageDataURLs.append("data:\(mime);base64,\(data.base64EncodedString())")
                    } else {
                        let path = Self.persistCrossDeviceMedia(data: data, mimeType: mime, preferredName: att.name)
                        guard !path.isEmpty else {
                            guard client === currentClient else { return }
                            writtenBackDelegationKeys.remove(dedupeKey)
                            retryDelegatedResults[dedupeKey] = event
                            return
                        }
                        files.append(.init(name: att.name, mimeType: mime, sizeBytes: Int64(data.count), relayId: relayId, localPath: path))
                        textParts.append("[附带文件：\(att.name)（\(path)）]")
                    }
                }
                guard client === currentClient else { return }
                let text = IOSCredentialRedactor.redactCredentials(textParts.joined(separator: "\n\n"))
                if collabModel != nil, let work = event.workItemId, !work.isEmpty {
                    let source = endpointRole.rawValue
                    do {
                        var row = try await resolveDelivery(task: work, type: "work_item_id", source: source,
                            conversation: conversationId, event: event.id, negotiated: event.deliveryId != nil,
                            version: event.resultVersion ?? 1, deliveryID: event.deliveryId)
                        row.createdAtMs = event.createdAtMs ?? row.createdAtMs ?? timestamp
                        if row.request == nil, !titleSource.isEmpty { row.request = .string(titleSource) }
                        guard client === currentClient else { return }
                        saved = try await commitDelivery(row, key: dedupeKey, source: source,
                            conversation: conversationId, text: text, label: targetLabel, images: imageDataURLs,
                            files: files, status: status).complete
                    } catch { saved = false }
                } else if event.deliveryId != nil {
                    saved = false
                } else {
                    saved = await assistantInserter(dedupeKey, text, targetLabel, imageDataURLs, files, conversationId)
                }
            } else if let cardInserter {
                saved = await cardInserter(card, conversationId)
            } else {
                saved = false
            }
            guard client === currentClient else { return }
            if saved {
                retryDelegatedResults.removeValue(forKey: dedupeKey)
            } else {
                writtenBackDelegationKeys.remove(dedupeKey)
                retryDelegatedResults[dedupeKey] = event
            }
        }
        return true
    }

    /// Identifies old generated cards whose original direct reply is still in the paired Cloud history.
    func legacyCloudReplyCardsByConversation() -> [String: [String: Set<String>]] {
        guard endpointRole == .cloud else { return [:] }
        let replies = Dictionary(grouping: cloudDialogueEvents.filter {
            $0.isUnifiedDelegationTerminal && $0.kind == .assistantReply && ($0.attachments ?? []).isEmpty
        }, by: \.causedByRequestId)
        var cards: [String: [String: Set<String>]] = [:]
        for submission in cloudDialogueSubmissions where submission.isUnifiedDelegation && submission.kind == .mainMessage {
            guard let conversationId = submission.conversationId, let receipt = submission.receipt,
                  receipt.workItemIds.isEmpty, submission.workItemId == nil,
                  receipt.conversationId == conversationId else { continue }
            let originals = (replies[submission.requestId] ?? []).filter {
                $0.conversationId == conversationId && $0.topicId == receipt.topicId && $0.causedByInputId == receipt.eventId
            }
            if !originals.isEmpty {
                cards[conversationId, default: [:]]["result:cloud:\(submission.requestId)"] = Set(
                    originals.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                )
            }
        }
        return cards
    }

    func resolveWorkItemProgress(
        for event: MacGatewayCloudDialogueEvent,
        defaultOutcome: MacGatewayCloudDialogueOutcome?
    ) -> (key: String, progress: MacGatewayCloudDialogueWorkItemProgress) {
        let topicFallbackKey = "topic:\(event.topicId)"
        let key = event.workItemId ?? topicFallbackKey
        var current = cloudDialogueProgressByWorkItem[key]
        if let workItemId = event.workItemId,
           let provisional = cloudDialogueProgressByWorkItem.removeValue(forKey: topicFallbackKey) {
            migrateDismissedUnifiedRunKey(
                fromWorkItemId: topicFallbackKey,
                toWorkItemId: workItemId
            )
            if current == nil {
                current = MacGatewayCloudDialogueWorkItemProgress(
                    workItemId: workItemId, topicId: event.topicId, statusLine: provisional.statusLine,
                    processEventCount: provisional.processEventCount, lastEventSeq: provisional.lastEventSeq,
                    outcome: provisional.outcome, isStopRequested: provisional.isStopRequested,
                    isStopTooLate: provisional.isStopTooLate, isOutcomeUnknown: provisional.isOutcomeUnknown,
                    outcomeUnknownResolution: provisional.outcomeUnknownResolution,
                    conversationId: provisional.conversationId, parentRunId: provisional.parentRunId,
                    executorKind: provisional.executorKind, executorId: provisional.executorId,
                    epoch: provisional.epoch, observedSeq: provisional.observedSeq, ledgerId: provisional.ledgerId,
                    sourceRefs: provisional.sourceRefs, sourcePaths: provisional.sourcePaths
                )
            } else {
                current?.processEventCount += provisional.processEventCount
            }
        }
        var resolved = current ?? MacGatewayCloudDialogueWorkItemProgress(
            workItemId: key, topicId: event.topicId, statusLine: event.text,
            processEventCount: 0, lastEventSeq: event.seq, outcome: defaultOutcome, isStopRequested: false
        )
        applyContractMetadata(from: event, to: &resolved)
        return (key, resolved)
    }

    func applyContractMetadata(
        from event: MacGatewayCloudDialogueEvent,
        to progress: inout MacGatewayCloudDialogueWorkItemProgress
    ) {
        if let conversationId = Self.nonEmptyTrimmed(event.conversationId) {
            progress.conversationId = conversationId
        }
        if let parentRunId = Self.nonEmptyTrimmed(event.parentRunId) {
            progress.parentRunId = parentRunId
        }
        if let executorKind = Self.nonEmptyTrimmed(event.executorKind) {
            progress.executorKind = executorKind
        }
        if let executorId = Self.nonEmptyTrimmed(event.executorId) {
            progress.executorId = executorId
        }
        if let epoch = event.epoch {
            progress.epoch = epoch
        }
        if let observedSeq = event.observedSeq {
            progress.observedSeq = observedSeq
        }
        if let ledgerId = Self.nonEmptyTrimmed(event.ledgerId) {
            progress.ledgerId = ledgerId
        }
        if let incomingRefs = event.sourceRefs, !incomingRefs.isEmpty {
            progress.sourceRefs = MacGatewayCloudDialogueEvent.mergedSourceAnnotations(
                sourceRefs: progress.sourceRefs,
                sourcePaths: incomingRefs
            )
        }
        if let incomingPaths = event.sourcePaths, !incomingPaths.isEmpty {
            progress.sourcePaths = MacGatewayCloudDialogueEvent.mergedSourceAnnotations(
                sourceRefs: progress.sourcePaths,
                sourcePaths: incomingPaths
            )
        }
    }

    func applyCloudDialogueEvent(
        _ event: MacGatewayCloudDialogueEvent,
        allowHeuristicSoulFallback: Bool = true,
        skipSoulSync: Bool = false
    ) {
        RingReadout.shared.receive(event, on: self)
        settleCloudPersonaStatus(for: event)
        if event.outcomeUnknown == true,
           [.taskResult, .processEvent, .assistantReply, .stopTooLate].contains(event.kind) {
            var (key, progress) = resolveWorkItemProgress(for: event, defaultOutcome: nil)
            guard progress.canRecordUnknownOutcome, event.seq >= progress.lastEventSeq else { return }
            progress.isOutcomeUnknown = true
            progress.isStopRequested = false
            progress.lastEventSeq = event.seq
            if let text = Self.nonEmptyTrimmed(event.text) { progress.statusLine = text }
            if event.kind == .processEvent { progress.processEventCount += 1 }
            if event.kind == .stopTooLate { progress.isStopTooLate = true }
            cloudDialogueProgressByWorkItem[key] = progress
            return
        }
        switch event.kind {
        case .processEvent:
            var (key, resolved) = resolveWorkItemProgress(for: event, defaultOutcome: nil)
            // Ignore out-of-order stale process events or events arriving after terminal settlement.
            guard event.seq >= resolved.lastEventSeq, resolved.outcome == nil else { break }
            if !resolved.isStopRequested {
                resolved.statusLine = event.text
            }
            resolved.processEventCount += 1
            resolved.lastEventSeq = max(resolved.lastEventSeq, event.seq)
            if let outcome = event.outcome, outcome != .unknown {
                if resolved.isOutcomeUnknown {
                    resolved.isOutcomeUnknown = false
                    resolved.outcomeUnknownResolution = .rechecked
                    clearOutcomeUnknownFlagsForWorkItem(key, abandoned: false)
                }
                resolved.outcome = outcome
                resolved.isStopRequested = false
            }
            cloudDialogueProgressByWorkItem[key] = resolved

        case .taskResult:
            let resolvedOutcome = event.outcome == .unknown ? nil : (event.outcome ?? .completed)
            var (key, resolved) = resolveWorkItemProgress(for: event, defaultOutcome: resolvedOutcome)
            resolved.lastEventSeq = max(resolved.lastEventSeq, event.seq)
            if let resolvedOutcome {
                if resolved.isOutcomeUnknown {
                    resolved.isOutcomeUnknown = false
                    resolved.outcomeUnknownResolution = .rechecked
                    clearOutcomeUnknownFlagsForWorkItem(key, abandoned: false)
                }
                resolved.outcome = resolvedOutcome
                resolved.isStopRequested = false
            }
            if !event.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolved.statusLine = event.text
            }
            cloudDialogueProgressByWorkItem[key] = resolved
            if let workItemId = event.workItemId, resolved.outcome == .cancelled {
                markPendingFollowupsForReconciliation(workItemId: workItemId, topicId: nil)
            }
            markMainMessageReceiptsConsumed(forTopicId: event.topicId, upToSeq: event.seq)
            if !skipSoulSync {
                syncCloudDialogueSoulIfNeeded(for: event, allowHeuristicFallback: allowHeuristicSoulFallback)
            }

        case .stopRequested:
            if let workItemId = event.workItemId {
                markWorkItemStopRequested(workItemId: workItemId, topicId: event.topicId, eventSeq: event.seq)
            }

        case .stopTooLate:
            var (key, resolved) = resolveWorkItemProgress(for: event, defaultOutcome: nil)
            resolved.lastEventSeq = max(resolved.lastEventSeq, event.seq)
            resolved.isStopRequested = false
            resolved.isStopTooLate = true
            if resolved.isOutcomeUnknown {
                resolved.isOutcomeUnknown = false
                resolved.outcomeUnknownResolution = .rechecked
                clearOutcomeUnknownFlagsForWorkItem(key, abandoned: false)
            }
            if resolved.outcome == nil || resolved.outcome == .unknown || resolved.outcome == .cancelled {
                if let outcome = event.outcome, outcome != .unknown && outcome != .cancelled {
                    resolved.outcome = outcome
                } else {
                    resolved.outcome = .completed
                }
            }
            let stopRequestedLabel = localized("已请求停止")
            let trimmedEventText = event.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let currentTrimmed = resolved.statusLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedEventText.isEmpty && (currentTrimmed.isEmpty || currentTrimmed == stopRequestedLabel) {
                resolved.statusLine = trimmedEventText
            } else if currentTrimmed.isEmpty || currentTrimmed == stopRequestedLabel {
                resolved.statusLine = localized("停止前已完成")
            }
            cloudDialogueProgressByWorkItem[key] = resolved
            markMainMessageReceiptsConsumed(forTopicId: event.topicId, upToSeq: event.seq)

        case .followup:
            if let workItemId = event.workItemId {
                let causedByRequestId = Self.nonEmptyTrimmed(event.causedByRequestId)
                let matchedIdx = cloudDialogueFollowups.firstIndex(where: { $0.eventId == event.id })
                    ?? causedByRequestId.flatMap { reqId in
                        cloudDialogueFollowups.firstIndex(where: { $0.requestId == reqId })
                    }
                if let idx = matchedIdx {
                    cloudDialogueFollowups[idx].eventId = event.id
                    cloudDialogueFollowups[idx].topicId = event.topicId
                    if let convId = Self.nonEmptyTrimmed(event.conversationId) {
                        cloudDialogueFollowups[idx].conversationId = convId
                    }
                    if let ledgerId = Self.nonEmptyTrimmed(event.ledgerId) {
                        cloudDialogueFollowups[idx].ledgerId = ledgerId
                    }
                } else {
                    cloudDialogueFollowups.append(
                        MacGatewayCloudDialogueFollowupRecord(
                            requestId: causedByRequestId ?? "event:\(event.id)",
                            eventId: event.id,
                            workItemId: workItemId,
                            topicId: event.topicId,
                            text: event.text,
                            state: .received,
                            lastError: nil,
                            conversationId: Self.nonEmptyTrimmed(event.conversationId),
                            ledgerId: Self.nonEmptyTrimmed(event.ledgerId)
                        )
                    )
                }
            }

        case .inputConsumed:
            updateFollowupStateFromEvent(event, newState: .consumed)

        case .inputCancelled:
            updateFollowupStateFromEvent(event, newState: .cancelled)

        case .userMessage:
            if cloudDialogueConversationId == nil, let id = Self.nonEmptyTrimmed(event.conversationId),
               cloudDialogueSubmissions.contains(where: {
                   !$0.isUnifiedDelegation && $0.kind == .mainMessage && $0.retryOfWorkItemId == nil && $0.receipt?.eventId == event.id
               }) {
                cloudDialogueConversationId = id
            }

        case .assistantReply:
            if !event.isUpfrontAcknowledgement {
                markMainMessageReceiptsConsumed(forTopicId: event.topicId, upToSeq: event.seq)
                if !skipSoulSync {
                    syncCloudDialogueSoulIfNeeded(for: event, allowHeuristicFallback: allowHeuristicSoulFallback)
                }
            }

        case .proactiveMessage:
            break

        case .messageReaction:
            break

        case .unknown:
            break
        }
    }

}

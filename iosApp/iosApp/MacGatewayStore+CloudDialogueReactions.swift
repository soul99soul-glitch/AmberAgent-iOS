import Foundation
import os
import SwiftUI

extension MacGatewayStore {
    // MARK: - M3 Cloud Quote Reply & Bubble Reactions

    func cloudReactions(for event: MacGatewayCloudDialogueEvent) -> [String: MacGatewayMessageReactionState] {
        let ref = event.timelineOrigin
        return cloudDialogueReactionLedger.reactions(for: ref)
    }

    func startCloudReply(to event: MacGatewayCloudDialogueEvent) {
        guard event.supportsMessageInteraction else {
            return
        }
        let ref = event.timelineOrigin
        let role = (event.role == "user" || event.kind == .userMessage || event.kind == .followup) ? "user" : "assistant"
        cloudDialoguePendingReplyTo = MacGatewayCloudDialogueReplyTo(
            conversationId: ref.conversationId,
            originLedgerId: ref.originLedgerId,
            eventId: ref.eventId,
            role: role,
            preview: MacGatewayCloudDialogueReplyTo.sanitizedPreview(from: cloudDialogueDisplayText(for: event))
        )
    }

    func cancelCloudReply() {
        cloudDialoguePendingReplyTo = nil
    }

    /// Scoped readers own the fold and cursor. The PUT must never stage private reaction data in the shared transcript.
    func setScopedCloudMessageReaction(
        for event: MacGatewayCloudDialogueEvent, emoji: String?, baseSeq: Int64
    ) async -> Result<MacGatewayCloudDialogueReactionResult, Error> {
        guard let client, event.requiresConversationScope else {
            return .failure(MacGatewayError.server(localized("原消息不可用")))
        }
        do {
            let response = try await client.putDialogueReaction(target: event.timelineOrigin, baseSeq: baseSeq, emoji: emoji)
            guard self.client === client, !Task.isCancelled else { return .failure(CancellationError()) }
            return .success(response.result)
        } catch {
            guard self.client === client else { return .failure(CancellationError()) }
            _ = forgetIfRevoked(error, for: client)
            return .failure(error)
        }
    }

    /// Sends `PUT /v2/dialogue/messages/{eventId}/reaction`, converges on 409 conflict, and for
    /// proactive cards idempotently maps explicit `👍`/`👎` to positive/negative feedback (withdrawal
    /// only updates display and surfaces a lightweight explanation).
    @discardableResult
    func setCloudMessageReaction(
        for event: MacGatewayCloudDialogueEvent,
        emoji: String?,
        requestId: String = UUID().uuidString.lowercased()
    ) async -> Result<MacGatewayCloudDialogueReactionResult, Error> {
        guard let client else {
            return .failure(MacGatewayError.server(localized("未与云端或 Mac 配对")))
        }
        guard !event.requiresConversationScope else { return .failure(MacGatewayError.server(localized("请在原会话回应"))) }
        let target = event.timelineOrigin
        let prevEmoji = cloudDialogueReactionLedger.reactions(for: target)[MacGatewayMessageReactionConstants.actorUser]?.emoji
        let baseSeq = cloudDialogueReactionLedger.currentSeq(for: target, actor: MacGatewayMessageReactionConstants.actorUser)
        do {
            let (result, features) = try await client.putDialogueReaction(
                target: target,
                requestId: requestId,
                baseSeq: baseSeq,
                emoji: emoji
            )
            guard self.client === client else { return .failure(CancellationError()) }
            if features.negotiated {
                cloudDialogueFeatureSupport = features
            }
            let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
            let resolvedTarget = result.resolvedTarget
            let applied = cloudDialogueReactionLedger.apply(
                reactionEventId: result.reactionEventId,
                target: resolvedTarget,
                actor: result.actor,
                emoji: result.emoji,
                seq: result.seq,
                updatedAtMs: result.updatedAtMs > 0 ? result.updatedAtMs : nowMs,
                sourceLedgerId: resolvedTarget.originLedgerId,
                allowEqualSeq: result.conflict || result.replayed || result.unchanged
            )
            if applied, !result.conflict, let activeEmoji = result.emoji, !activeEmoji.isEmpty {
                cloudDialogueAnimatedReactionKeys.insert("\(resolvedTarget.canonicalKey)|user|\(result.seq)|\(activeEmoji)")
            }
            if event.kind == .proactiveMessage,
               let signalId = event.proactive?.signalId,
               !signalId.isEmpty {
                if !result.conflict && result.emoji == nil && (prevEmoji == "👍" || prevEmoji == "👎") {
                    cloudDialogueReactionNotice = localized("已撤回表情显示，不会自动解除已执行的静音设置")
                } else {
                    cloudDialogueReactionNotice = nil
                }
            }
            persistCloudDialogueState()
            return .success(result)
        } catch {
            guard self.client === client else { return .failure(CancellationError()) }
            _ = forgetIfRevoked(error, for: client)
            return .failure(error)
        }
    }

    func markWorkItemOutcomeUnknown(_ workItemId: String, receipt: MacGatewayCloudDialogueReceipt) {
        var progress = cloudDialogueProgressByWorkItem[workItemId] ?? MacGatewayCloudDialogueWorkItemProgress(
            workItemId: workItemId, topicId: receipt.topicId, statusLine: localized("结果待确认"),
            processEventCount: 0, lastEventSeq: cloudDialogueCursor, outcome: nil
        )
        guard progress.canRecordUnknownOutcome else { return }
        progress.isOutcomeUnknown = true
        progress.isStopRequested = false
        progress.topicId = receipt.topicId
        progress.conversationId = Self.nonEmptyTrimmed(receipt.conversationId) ?? progress.conversationId
        progress.parentRunId = Self.nonEmptyTrimmed(receipt.parentRunId) ?? progress.parentRunId
        progress.executorKind = Self.nonEmptyTrimmed(receipt.executorKind) ?? progress.executorKind
        progress.executorId = Self.nonEmptyTrimmed(receipt.executorId) ?? progress.executorId
        progress.epoch = receipt.epoch ?? progress.epoch
        progress.observedSeq = receipt.observedSeq ?? progress.observedSeq
        progress.ledgerId = Self.nonEmptyTrimmed(receipt.ledgerId) ?? progress.ledgerId
        cloudDialogueProgressByWorkItem[workItemId] = progress
    }

    func clearOutcomeUnknownFlagsForWorkItem(_ workItemId: String, abandoned: Bool) {
        for idx in cloudDialogueFollowups.indices where cloudDialogueFollowups[idx].workItemId == workItemId {
            cloudDialogueFollowups[idx].isOutcomeUnknown = false
        }
        for idx in cloudDialogueSubmissions.indices {
            let matchesWorkItem = cloudDialogueSubmissions[idx].workItemId == workItemId
                || (cloudDialogueSubmissions[idx].receipt?.workItemIds.contains(workItemId) ?? false)
            if matchesWorkItem || (abandoned && cloudDialogueSubmissions[idx].retryOfWorkItemId == workItemId) {
                cloudDialogueSubmissions[idx].isOutcomeUnknown = false
                if abandoned {
                    cloudDialogueSubmissions[idx].isAbandoned = true
                }
            }
        }
    }

    func markWorkItemStopRequested(
        workItemId: String,
        topicId: String?,
        eventSeq: Int64?,
        optimisticRequestId: String? = nil
    ) {
        let alreadySettled = cloudDialogueProgressByWorkItem[workItemId].map {
            $0.outcome?.isTerminal == true || $0.isStopTooLate
        } ?? false
        if !alreadySettled {
            markPendingFollowupsForReconciliation(workItemId: workItemId, topicId: nil)
        }
        if var current = cloudDialogueProgressByWorkItem[workItemId] {
            if let eventSeq {
                current.lastEventSeq = max(current.lastEventSeq, eventSeq)
            }
            // Only enter intermediate "已请求停止" if an authoritative task_result or stop_too_late has not already settled this WorkItem.
            if current.outcome == nil && !current.isStopTooLate && !current.isOutcomeUnknown {
                current.isStopRequested = true
                current.optimisticStopRequestId = optimisticRequestId
                if optimisticRequestId == nil { current.statusLine = localized("已请求停止") }
            }
            cloudDialogueProgressByWorkItem[workItemId] = current
        } else {
            var progress = MacGatewayCloudDialogueWorkItemProgress(
                workItemId: workItemId,
                topicId: topicId ?? "",
                statusLine: optimisticRequestId == nil ? localized("已请求停止") : "",
                processEventCount: 0,
                lastEventSeq: eventSeq ?? cloudDialogueCursor,
                outcome: nil,
                isStopRequested: true,
                conversationId: conversationId(forWorkItemId: workItemId)
            )
            progress.optimisticStopRequestId = optimisticRequestId
            cloudDialogueProgressByWorkItem[workItemId] = progress
        }
    }

    /// A scoped reply closes the matching wait without copying its text into shared progress or suggestions.
    func finishScopedDialogueTurn(_ event: MacGatewayCloudDialogueEvent, conversationId: String) {
        guard event.privateAudienceOnly, event.conversationId == conversationId,
              event.kind == .assistantReply || event.kind == .taskResult, !event.isUpfrontAcknowledgement,
              let requestId = event.causedByRequestId, var receipt = cloudDialogueReceipts[requestId],
              receipt.state == .received, receipt.conversationId == conversationId,
              receipt.eventId == event.causedByInputId, receipt.topicId == event.topicId else { return }
        receipt.state = .consumed
        cloudDialogueReceipts[requestId] = receipt
        if let index = cloudDialogueSubmissions.firstIndex(where: { $0.requestId == requestId }) {
            cloudDialogueSubmissions[index].receipt = receipt
        }
        settleCloudPersonaStatus(for: event)
        persistCloudDialogueState()
    }

    func markMainMessageReceiptsConsumed(forTopicId topicId: String, upToSeq: Int64) {
        let consumedEventIds = Set(
            cloudDialogueEvents
                .filter { $0.kind == .userMessage && $0.topicId == topicId && $0.seq <= upToSeq }
                .map(\.id)
        )
        let nonMainRequestIds = Set(
            cloudDialogueFollowups.map(\.requestId)
                + cloudDialogueSubmissions.filter { $0.kind != .mainMessage }.map(\.requestId)
        )
        for (reqId, var receipt) in cloudDialogueReceipts where !nonMainRequestIds.contains(reqId) {
            if receipt.state == .received,
               (receipt.topicId == topicId || consumedEventIds.contains(receipt.eventId)) {
                receipt.state = .consumed
                cloudDialogueReceipts[reqId] = receipt
            }
        }
        for idx in cloudDialogueSubmissions.indices where cloudDialogueSubmissions[idx].kind == .mainMessage {
            if var receipt = cloudDialogueSubmissions[idx].receipt,
               receipt.state == .received,
               (receipt.topicId == topicId || consumedEventIds.contains(receipt.eventId)) {
                receipt.state = .consumed
                cloudDialogueSubmissions[idx].receipt = receipt
            }
        }
    }

    func updateCloudDialogueTransportState(for error: Error) {
        if case MacGatewayError.unreachable = error {
            if isReachable != false { isReachable = false }
            let nextState: MacGatewayCloudDialogueTransportState = .failed(error.localizedDescription)
            if cloudDialogueTransportState != nextState { cloudDialogueTransportState = nextState }
            return
        }
        if case MacGatewayError.certificateMismatch = error {
            if isReachable != false { isReachable = false }
            let nextState: MacGatewayCloudDialogueTransportState = .failed(error.localizedDescription)
            if cloudDialogueTransportState != nextState { cloudDialogueTransportState = nextState }
            return
        }
        if case MacGatewayError.server(let message) = error {
            let normalized = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized == "not found" || normalized == "not_found" || normalized.contains("404") {
                if cloudDialogueTransportState != .unsupportedEndpoint {
                    cloudDialogueTransportState = .unsupportedEndpoint
                }
                return
            }
        }
        let nextState: MacGatewayCloudDialogueTransportState = .failed(error.localizedDescription)
        if cloudDialogueTransportState != nextState {
            cloudDialogueTransportState = nextState
        }
    }

    func cloudDialogueFriendlyErrorMessage(for error: Error) -> String {
        if case MacGatewayError.server(let message) = error {
            let normalized = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized == "not found" || normalized == "not_found" || normalized.contains("404") {
                return localized("当前连接的节点未启用云端对话服务（/v2/dialogue 404）")
            }
        }
        return error.localizedDescription
    }

    func syncCloudDialogueSoulIfNeeded(
        for event: MacGatewayCloudDialogueEvent,
        allowHeuristicFallback: Bool = true
    ) {
        guard endpointRole == .cloud else { return }
        let soulStore = boundSoulStore ?? .shared
        if let rev = event.soulRevision, client != nil {
            Task { @MainActor in
                await self.syncCloudSoulIfNeeded(observedRevision: rev, soulStore: soulStore)
            }
            return
        }
        let userEvents = cloudDialogueEvents.filter {
            ($0.kind == .userMessage || $0.kind == .followup) && $0.topicId == event.topicId
        }
        let latestUserText = userEvents.last?.text
            ?? cloudDialogueSubmissions.first(where: { $0.kind == .mainMessage || $0.kind == .followupInput })?.text
            ?? ""
        let recentContext = userEvents.dropLast().suffix(3).map(\.text).joined(separator: "\n")
        _ = AgentSoulCloudBridge.syncFromTurnIfNeeded(
            userText: latestUserText,
            assistantText: event.text,
            recentConversationContext: recentContext,
            allowHeuristicInference: allowHeuristicFallback && event.soulRevision == nil,
            store: soulStore
        )
    }

    /// Strict causal binding for `input_consumed` and `input_cancelled`:
    /// 1) exact `causedByInputId` against local follow-up `inputId`/`eventId`
    /// 2) exact `causedByRequestId` against local `requestId`
    /// 3) exact deterministic prefix `consumed:<inputId>` / `cancelled:<inputId>`
    /// 4) NO text or first-pending guessing fallback: when legacy server omits all causal IDs,
    ///    keep `.received` and flag `needsReceiptReconciliation` to verify via original `requestId`.
    func updateFollowupStateFromEvent(
        _ event: MacGatewayCloudDialogueEvent,
        newState: MacGatewayCloudDialogueReceiptState
    ) {
        let causedByInputId = Self.nonEmptyTrimmed(event.causedByInputId)
        let causedByRequestId = Self.nonEmptyTrimmed(event.causedByRequestId)
        let deterministicInputId = event.deterministicCausalInputId

        func requestId(forInputId id: String) -> String? {
            if let receipt = cloudDialogueReceipts.values.first(where: { $0.eventId == id }) { return receipt.requestId }
            if let submission = cloudDialogueSubmissions.first(where: { $0.receipt?.eventId == id }) { return submission.requestId }
            return cloudDialogueFollowups.first { $0.eventId == id }?.requestId
        }

        let matchedRequestId: String
        let matchedInputId: String?
        if let causedByInputId, let request = requestId(forInputId: causedByInputId) {
            matchedRequestId = request
            matchedInputId = causedByInputId
        } else if let causedByRequestId,
                  cloudDialogueFollowups.contains(where: { $0.requestId == causedByRequestId })
                    || cloudDialogueReceipts[causedByRequestId] != nil
                    || cloudDialogueSubmissions.contains(where: { $0.requestId == causedByRequestId }) {
            matchedRequestId = causedByRequestId
            // A lower-priority prefix must not bind a second, already identified request.
            let candidate = causedByInputId ?? deterministicInputId
            matchedInputId = cloudDialogueFollowups.first { $0.requestId == causedByRequestId }?.eventId
                ?? cloudDialogueReceipts[causedByRequestId]?.eventId
                ?? candidate.flatMap { requestId(forInputId: $0) == nil ? $0 : nil }
        } else if let deterministicInputId, let request = requestId(forInputId: deterministicInputId) {
            matchedRequestId = request
            matchedInputId = deterministicInputId
        } else {
            if causedByInputId == nil, causedByRequestId == nil, deterministicInputId == nil {
                markPendingFollowupsForReconciliation(workItemId: event.workItemId, topicId: event.topicId)
            }
            return
        }

        for idx in cloudDialogueFollowups.indices {
            let record = cloudDialogueFollowups[idx]
            guard record.requestId == matchedRequestId || (matchedInputId != nil && record.eventId == matchedInputId) else { continue }
            cloudDialogueFollowups[idx].eventId = record.eventId ?? matchedInputId
            cloudDialogueFollowups[idx].state = newState
            cloudDialogueFollowups[idx].needsReceiptReconciliation = false
            if event.outcomeUnknown == true { cloudDialogueFollowups[idx].isOutcomeUnknown = true }
            if let id = Self.nonEmptyTrimmed(event.conversationId) { cloudDialogueFollowups[idx].conversationId = id }
            if let id = Self.nonEmptyTrimmed(event.ledgerId) { cloudDialogueFollowups[idx].ledgerId = id }
        }
        if newState == .cancelled, matchedRequestId == cloudPersonaRequestID { endCloudPersonaStatus() }
        cloudDialogueReceipts[matchedRequestId]?.state = newState
        if let idx = cloudDialogueSubmissions.firstIndex(where: { $0.requestId == matchedRequestId }) {
            cloudDialogueSubmissions[idx].receipt?.state = newState
        }
    }

    func markPendingFollowupsForReconciliation(workItemId: String?, topicId: String?) {
        for idx in cloudDialogueFollowups.indices where cloudDialogueFollowups[idx].state == .received {
            let record = cloudDialogueFollowups[idx]
            if let workItemId {
                guard record.workItemId == workItemId else { continue }
            } else {
                guard record.topicId == topicId else { continue }
            }
            cloudDialogueFollowups[idx].needsReceiptReconciliation = true
        }
    }

    func conversationId(forWorkItemId id: String) -> String? {
        if let conversationId = cloudDialogueProgressByWorkItem[id]?.conversationId { return conversationId }
        if let receipt = cloudDialogueReceipts.values.first(where: { $0.workItemIds.contains(id) && $0.conversationId != nil }) {
            return receipt.conversationId
        }
        if let submission = cloudDialogueSubmissions.first(where: {
            $0.conversationId != nil && ($0.workItemId == id || $0.receipt?.workItemIds.contains(id) == true)
        }) { return submission.conversationId }
        if let event = cloudDialogueEvents.last(where: { $0.workItemId == id && $0.conversationId != nil }) {
            return event.conversationId
        }
        return cloudTasks.first { $0.workItemId == id }?.effectiveWorkItem?.conversationId
    }

    nonisolated static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    @discardableResult
    func applyReceipt(_ incoming: MacGatewayCloudDialogueReceipt, isRefresh: Bool = false) -> MacGatewayCloudDialogueReceipt {
        var receipt = incoming
        let submissionIndex = cloudDialogueSubmissions.firstIndex { $0.requestId == receipt.requestId }
        let submission = submissionIndex.map { cloudDialogueSubmissions[$0] }
        let followup = cloudDialogueFollowups.first { $0.requestId == receipt.requestId || $0.eventId == receipt.eventId }
        let target = submission?.workItemId ?? followup?.workItemId ?? receipt.workItemIds.first
        if receipt.outcomeUnknown == true, let target {
            markWorkItemOutcomeUnknown(target, receipt: receipt)
        }
        let needsRecovery = receipt.outcomeUnknown == true
            && (target.flatMap { cloudDialogueProgressByWorkItem[$0]?.needsOutcomeUnknownAction } ?? true)
        if let target, submission?.kind == .followupInput || (submission == nil && followup != nil) {
            receipt.state = upsertFollowupRecord(
                requestId: receipt.requestId, eventId: receipt.eventId, workItemId: target, topicId: receipt.topicId,
                text: submission?.text ?? followup?.text ?? "", state: receipt.state, lastError: nil, receiptChecked: isRefresh,
                isOutcomeUnknown: needsRecovery, conversationId: receipt.conversationId, ledgerId: receipt.ledgerId
            )
        }
        cloudDialogueReceipts[receipt.requestId] = receipt
        if receipt.requestId == cloudPersonaRequestID {
            cloudPersonaWorkItemID = target
            if receipt.state == .cancelled || needsRecovery {
                endCloudPersonaStatus()
            } else {
                for event in cloudDialogueEvents.reversed() {
                    if event.seq <= cloudPersonaStartCursor || cloudPersonaRequestID == nil { break }
                    settleCloudPersonaStatus(for: event)
                }
            }
        }
        if let idx = submissionIndex {
            cloudDialogueSubmissions[idx].receipt = receipt
            cloudDialogueSubmissions[idx].lastError = nil
            cloudDialogueSubmissions[idx].isConfirmedNotExecuted = false
            cloudDialogueSubmissions[idx].isOutcomeUnknown = needsRecovery
            if !isRefresh { cloudDialogueSubmissions[idx].updatedAt = Date() }
            if let original = cloudDialogueSubmissions[idx].retryOfWorkItemId {
                if var progress = cloudDialogueProgressByWorkItem[original], progress.needsOutcomeUnknownAction {
                    progress.outcomeUnknownResolution = .retried
                    progress.isStopRequested = false
                    cloudDialogueProgressByWorkItem[original] = progress
                    clearOutcomeUnknownFlagsForWorkItem(original, abandoned: false)
                    if selectedCloudDialogueWorkItemId == original { selectedCloudDialogueWorkItemId = nil }
                }
            } else if submission?.kind == .mainMessage, submission?.isUnifiedDelegation != true, cloudDialogueConversationId == nil {
                let userEvent = cloudDialogueEvents.first { $0.id == receipt.eventId && $0.kind == .userMessage }
                cloudDialogueConversationId = Self.nonEmptyTrimmed(receipt.conversationId ?? userEvent?.conversationId)
            }
        }
        if !isRefresh, let rev = receipt.soulRevision {
            let soulStore = boundSoulStore ?? .shared
            Task { @MainActor in await self.syncCloudSoulIfNeeded(observedRevision: rev, soulStore: soulStore) }
        }
        return receipt
    }

    func upsertSubmission(_ submission: MacGatewayCloudDialoguePersistedSubmission) {
        if let idx = cloudDialogueSubmissions.firstIndex(where: { $0.requestId == submission.requestId }) {
            var retry = submission
            retry.createdAt = cloudDialogueSubmissions[idx].createdAt ?? cloudDialogueSubmissions[idx].updatedAt
            cloudDialogueSubmissions[idx] = retry
        } else {
            cloudDialogueSubmissions.insert(submission, at: 0)
        }
    }

    func recordSubmissionError(requestId: String, error: String, isConfirmedNotExecuted: Bool = false) {
        if requestId == cloudPersonaRequestID { endCloudPersonaStatus() }
        if let idx = cloudDialogueSubmissions.firstIndex(where: { $0.requestId == requestId }) {
            cloudDialogueSubmissions[idx].lastError = error
            cloudDialogueSubmissions[idx].isConfirmedNotExecuted = isConfirmedNotExecuted
            cloudDialogueSubmissions[idx].updatedAt = Date()
        }
    }

    static func isReceiptNotFoundError(_ error: Error) -> Bool {
        guard case MacGatewayError.server(let message) = error else { return false }
        let normalized = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "receipt_not_found" || normalized == "not found" || normalized == "not_found" || normalized.contains("404")
    }

    static func isDeterministicNonExecutionError(_ error: Error) -> Bool {
        switch error {
        case MacGatewayError.unauthorized, MacGatewayError.forbidden, MacGatewayError.conflict, MacGatewayError.dialogueAttachmentsUnsupported:
            return true
        case MacGatewayError.server(let message):
            let normalized = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return ["invalid_request", "task_not_found", "task_terminal", "request_id_conflict", "not found", "not_found",
                    "invalid_attachment", "attachment_relay_not_found", "attachment_too_large", "payload_too_large"]
                .contains(normalized) || normalized.contains("404")
        default:
            return false
        }
    }

    @discardableResult
    func upsertFollowupRecord(
        requestId: String,
        eventId: String?,
        workItemId: String,
        topicId: String?,
        text: String,
        state: MacGatewayCloudDialogueReceiptState,
        lastError: String?,
        receiptChecked: Bool = false,
        isOutcomeUnknown: Bool? = nil,
        conversationId: String? = nil,
        ledgerId: String? = nil
    ) -> MacGatewayCloudDialogueReceiptState {
        // Legacy input events can arrive before the POST supplies their local requestId.
        var eventRecord: MacGatewayCloudDialogueFollowupRecord?
        if let eventId, let idx = cloudDialogueFollowups.firstIndex(where: { $0.requestId == "event:\(eventId)" }) {
            eventRecord = cloudDialogueFollowups.remove(at: idx)
        }
        let idx = cloudDialogueFollowups.firstIndex { $0.requestId == requestId }
        var record = idx.map { cloudDialogueFollowups[$0] } ?? eventRecord ?? MacGatewayCloudDialogueFollowupRecord(
            requestId: requestId, eventId: eventId, workItemId: workItemId, topicId: topicId,
            text: text, state: state, lastError: lastError
        )
        record.requestId = requestId
        record.eventId = eventId ?? record.eventId
        record.topicId = topicId ?? record.topicId
        if state != .received {
            record.state = state
        } else if record.state == .received, let eventRecord {
            record.state = eventRecord.state
        }
        record.needsReceiptReconciliation = record.state == .received && !receiptChecked
            && (record.needsReceiptReconciliation || eventRecord?.needsReceiptReconciliation == true)
        record.lastError = lastError
        if let isOutcomeUnknown { record.isOutcomeUnknown = isOutcomeUnknown }
        if let conversationId = Self.nonEmptyTrimmed(conversationId) { record.conversationId = conversationId }
        if let ledgerId = Self.nonEmptyTrimmed(ledgerId) { record.ledgerId = ledgerId }
        if let idx {
            cloudDialogueFollowups[idx] = record
        } else {
            cloudDialogueFollowups.append(record)
        }
        return record.state
    }

    var hasActiveCloudDialogueWork: Bool {
        let inactive = dialogueInactivity()
        return isAwaitingCloudMainReply(excluding: inactive.requests) ||
            !activeCloudDialogueWorkItemIds(excluding: inactive.work).isEmpty
    }

    var shouldSuspendCloudDialoguePollingInBackground: Bool {
        isAppInBackground && !hasActiveCloudDialogueWork && !hasActiveCloudTasks
    }

    var shouldPollCloudDialogue: Bool {
        guard !shouldSuspendCloudDialoguePollingInBackground else { return false }
        return isCloudMainDialogueSelected || hasActiveCloudDialogueWork
    }

    func currentCloudDialoguePollInterval() -> Duration {
        let steps = cloudDialoguePollStepDurations
        guard !steps.isEmpty else { return .seconds(1) }
        if hasActiveCloudDialogueWork || hasActiveCloudTasks {
            return steps[0]
        }
        let index = min(max(cloudDialogueIdlePollStreak, 0), steps.count - 1)
        return steps[index]
    }

    func resetCloudDialoguePollBackoff(restartIfSleeping: Bool = false) {
        let hadBackoff = cloudDialogueIdlePollStreak > 0
        cloudDialogueIdlePollStreak = 0
        if restartIfSleeping && hadBackoff && isCloudDialoguePollSleeping {
            stopCloudDialoguePolling()
            startCloudDialoguePollingIfNeeded()
        }
    }

    func startCloudDialoguePollingIfNeeded() {
        guard cloudDialoguePollTask == nil, client != nil, shouldPollCloudDialogue else { return }
        if endpointRole == .cloud && crossDeviceEventStreamState == .connected {
            return
        }
        cloudDialoguePollTask = Task { @MainActor [weak self] in
            defer {
                // stopCloudDialoguePolling already releases a cancelled handle. Its old
                // task may finish after a replacement has started and must not clear it.
                if !Task.isCancelled { self?.cloudDialoguePollTask = nil }
            }
            while !Task.isCancelled {
                guard let self, self.client != nil, self.shouldPollCloudDialogue else { break }
                let result = await self.pollCloudDialogueEvents()
                guard !Task.isCancelled, self.client != nil, self.shouldPollCloudDialogue else { break }
                let receivedNewEvents: Bool
                if case .success(let page) = result, !page.items.isEmpty {
                    receivedNewEvents = true
                } else {
                    receivedNewEvents = false
                }
                let sleepDuration: Duration
                if receivedNewEvents || self.hasActiveCloudDialogueWork || self.hasActiveCloudTasks {
                    self.cloudDialogueIdlePollStreak = 0
                    sleepDuration = self.currentCloudDialoguePollInterval()
                } else {
                    sleepDuration = self.currentCloudDialoguePollInterval()
                    let maxStreak = max(0, self.cloudDialoguePollStepDurations.count - 1)
                    if self.cloudDialogueIdlePollStreak < maxStreak {
                        self.cloudDialogueIdlePollStreak += 1
                    }
                }
                self.isCloudDialoguePollSleeping = true
                do {
                    try await Task.sleep(for: sleepDuration)
                } catch {
                    break
                }
                self.isCloudDialoguePollSleeping = false
            }
        }
    }

    func stopCloudDialoguePolling() {
        cloudDialoguePollTask?.cancel()
        cloudDialoguePollTask = nil
        isCloudDialoguePollSleeping = false
    }
}


import CryptoKit
import Foundation

/// Attached to the original journal record. No conversation history, credentials or
/// provider configuration are copied to the temporary session.
struct DesktopBackgroundWork: Codable, Equatable, Sendable {
    struct StageNotice: Codable, Equatable, Sendable {
        let id: UUID
        let text: String
    }

    let origin: UUID
    let request: String
    let deadline: Date
    let maxRounds: Int
    let tools: Bool
    var originMessageID: UUID?
    var requiresSourceAttachments: Bool?
    /// Persisted flag indicating untrusted external content (including `mcp_list(refresh=true)`) entered this background run (P1-6).
    var hasExternalTaint: Bool?
    var remainingMinutes: Int { max(1, Int(ceil(deadline.timeIntervalSinceNow / 60))) }
    var paused = false
    var checkpoint = ""
    var notes: [DesktopMessage] = []
    var pendingStageNotices: [StageNotice]?
    /// Maps idempotency keys (`call:<toolCallId>` and `sha:<contentDigest>`) to stable stage message IDs.
    var stageNoticeIDs: [String: UUID]?
    /// Preserved receipts for completed non-read-only tool calls across handoff and restart checkpoints.
    var sideEffectReceipts: [String]?
    var noticeID: UUID?
    var notice: String?
    var approvalID: String?
    var resultDelivered: Bool?
    var resumes = 0
    var savedCallIDs: Set<String> = []

    static func stageDigest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    mutating func clearApprovalNotice() {
        guard approvalID != nil else { return }
        approvalID = nil
        notice = nil
        noticeID = nil
    }

    static func redact(_ text: String) -> String {
        let masked = IOSCredentialRedactor.redactCredentials(text)
            .replacingOccurrences(of: #"(?i)("credential"\s*:\s*")([^"\\]|\\.)*""#, with: "$1[REDACTED]\"", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)syn_mcp_v1_[a-z0-9_-]+"#, with: "[REDACTED]", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)(["']?\bcredential\b["']?\s*[:=]\s*["']?)(?!\[REDACTED\])[^"'\s,;}\]]+"#,
                                  with: "$1[REDACTED]", options: .regularExpression)
        return DesktopHistoryRedaction.redact(masked)
    }

    static func excerpt(_ text: String, limit: Int = 4000) -> String {
        String(redact(text).prefix(limit))
    }

    static func output(_ turns: [DesktopMessage], excluding shown: [UUID: DesktopMessage] = [:]) -> String {
        var pieces: [String] = []
        for turn in turns where turn.role == .assistant {
            let previous = shown[turn.id]
            if !turn.text.isEmpty {
                var body = turn.plainDisplayText
                if let prefix = previous?.plainDisplayText, !prefix.isEmpty, body.hasPrefix(prefix) {
                    body = String(body.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if !body.isEmpty { pieces.append(body) }
            }
            let prior = Set(previous?.handoffArtifacts ?? [])
            pieces += turn.handoffArtifacts.filter { !prior.contains($0) }
        }
        return pieces.map(redact).joined(separator: "\n\n")
    }
}

extension DesktopAgentTask {
    // Save outcome, full result and retryable delivery ID in one journal transaction.
    mutating func settleBackground(result: String?, delivery: String? = nil) {
        guard var work = background else { return }
        work.clearApprovalNotice()
        if status == .interrupted {
            for i in transactions.indices where transactions[i].state == "waiting_user" {
                transactions[i].state = "finished"
                transactions[i].outcome = "interrupted"
            }
            if transactions.contains(where: { ["started", "outcome_unknown"].contains($0.state) }) {
                status = .outcomeUnknown
            }
        }
        let text: String
        switch status {
        case .completed:
            if delivery == "", let result, !result.isEmpty {
                resultText = result
                work.resultDelivered = true
                background = work
                return
            }
            text = (delivery ?? result).flatMap { $0.isEmpty ? nil : $0 } ?? "本轮已结束，未收到可展示的结果。"
        case .failed: text = "后台任务受阻，" + DesktopBackgroundWork.redact(error ?? "请查看任务记录。")
        case .outcomeUnknown: text = "后台任务「\(title)」缺少执行回执，已停止自动续跑。"
        case .cancelled:
            work.pendingStageNotices = nil
            text = "后台任务已停止。"
        default:
            background = work
            return
        }
        resultText = result?.isEmpty == false ? result : text
        work.noticeID = id
        work.notice = text.count > 4000 ? String(text.prefix(3900)) + "\n…完整结果见任务工作台「\(title)」。" : text
        work.resultDelivered = false
        if status != .completed { work.paused = false }
        background = work
    }
}

extension DesktopWorkspace {
    func transferableCall(_ active: ActiveGeneration) -> String? {
        guard canDetach(active), !detaching.contains(active.token),
              let source = handoffSource(active), !instruction(active, source).isEmpty,
              existingBackground(source.id) == nil,
              let task = agentTasks.records.first(where: { $0.responseID == active.initialAssistantID && $0.status == .running }),
              let call = agentTasks.transferableCalls[task.id], task.approval == nil, task.route == nil,
              task.transactions.filter({ $0.state == "started" }).map(\.id) == [call] else { return nil }
        return call
    }

    func handoffSource(_ active: ActiveGeneration) -> DesktopMessage? {
        conversations.first(where: { $0.id == active.conversationID })?.messages.first {
            $0.id == active.userMessageID && $0.role == .user && !$0.isHiddenFromTimeline && $0.botRelay == nil
        }
    }

    func instruction(_ active: ActiveGeneration, _ source: DesktopMessage) -> String {
        active.run.submittedText ?? source.orderedContentParts.compactMap {
            $0.kind == .text && !DesktopMessage.isAttachmentText($0.text) ? $0.text : nil
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func existingBackground(_ messageID: UUID) -> UUID? {
        agentTasks.records.first { $0.background?.originMessageID == messageID }?.id
    }

    func canDetach(_ active: ActiveGeneration) -> Bool {
        active.conversationID == resolvedMainConversationID && active.voiceCallID == nil &&
            active.roundtripId == nil && active.autoGreetContinuityId == nil && !active.isPluginWake &&
            active.acceptsComposerFollowups && active.userMessageID != nil && !active.generativeUiRepairAttempted &&
            active.run.permitsAutonomyOutput == nil &&
            !active.run.isStoppingOrFinished && !stoppingTaskIDs.contains(active.token) &&
            !isTerminating && !isStorageReadOnlyLegacyFallback && !instructionQueue.contains { $0.runID == active.token }
    }

    /// A send accepted before acknowledgement remains a foreground follow-up.
    /// Abort the transfer instead of moving the queue (which may contain quotes and attachments).
    @discardableResult
    func detachToBackground(_ token: UUID, fromTool: Bool = false,
                            startingCall: String? = nil, selectedCall: String? = nil) async throws -> UUID {
        guard let active = activeTasks[token], canDetach(active),
              selectedCall == nil || transferableCall(active) == selectedCall,
              let user = handoffSource(active), !instruction(active, user).isEmpty,
              existingBackground(user.id) == nil, detaching.insert(token).inserted else {
            throw DesktopRuntimeError.message("无法接管这轮任务，请先处理未送达的补充。")
        }
        defer { detaching.remove(token) }
        let existing = agentTasks.records.first {
            $0.responseID == active.initialAssistantID && ($0.status == .running || $0.status == .waiting)
        }
        guard !active.run.requiresAgentJournal || (existing != nil && active.run.moveToBackground != nil),
              !active.usesTools || existing != nil else {
            throw DesktopRuntimeError.message("工具任务还在启动，请稍后再试。")
        }
        let id = existing?.id ?? UUID()
        let inFlight = agentTasks.transferableCalls[id]
        let allowedCall = startingCall ?? inFlight
        let session = UUID()
        agentTasks.handoffs[id] = []
        defer { agentTasks.handoffs.removeValue(forKey: id)?.forEach { $0.resume() } }
        let work = DesktopBackgroundWork(origin: active.conversationID, request: DesktopBackgroundWork.redact(instruction(active, user)),
            deadline: DesktopAgentRunLimits.deadline(minutes: settings.agentRunMinutes, from: active.startedAt),
            maxRounds: settings.agentToolRoundLimit, tools: active.usesTools, originMessageID: user.id,
            requiresSourceAttachments: user.hasWorkAttachments)
        if existing == nil {
            _ = try await agentTasks.begin(id: id, conversationID: session, title: DesktopBackgroundWork.excerpt(work.request, limit: 100),
                responseID: active.initialAssistantID, source: .background, independentPolicy: true,
                cancel: { [run = active.run] in run.cancel() })
        }
        var transferred = false
        do {
            if active.usesTools {
                let directory = try await files.commandDirectory(conversationID: work.origin)
                try files.locations.bindExternal(directory, to: session)
            }
            let record = try await agentTasks.journal.change(id) { record in
                guard record.background == nil, record.route == nil, record.status == .running,
                      !record.transactions.contains(where: {
                          $0.state == "started" && $0.id != allowedCall && !(fromTool && $0.name == DesktopTaskWatchTool.name)
                      }) else {
                    throw DesktopRuntimeError.message("请等当前工具或审批结束后再转后台。")
                }
                var checkpoint = work
                let completed = record.transactions.filter { $0.state == "finished" }
                checkpoint.savedCallIDs = Set(completed.map(\.id))
                let sideEffects = completed.filter {
                    !["pure", "networkRead"].contains($0.effect) && $0.name != DesktopTaskWatchTool.name
                }
                if !sideEffects.isEmpty {
                    checkpoint.sideEffectReceipts = sideEffects.map {
                        "[\($0.id)] \(DesktopBackgroundWork.redact($0.name)) (args:\($0.argsDigest.prefix(12))) · \($0.outcome ?? "已执行")"
                    }
                }
                checkpoint.checkpoint = completed.suffix(10).map { "\($0.name) · \($0.outcome ?? "已执行")，勿重复调用" }.joined(separator: "\n")
                record.title = DesktopBackgroundWork.excerpt(work.request, limit: 100)
                record.conversationID = session
                record.executionSource = .background
                record.background = checkpoint
            }
            transferred = true
            #if DEBUG
            await beforeHandoffCommit?()
            #endif
            guard !Task.isCancelled, !agentTasks.isCancelled(id), let current = activeTasks[token], canDetach(current),
                  let index = conversations.firstIndex(where: { $0.id == work.origin }) else {
                throw DesktopRuntimeError.message("任务已停止、结束或收到追加，未转后台。")
            }
            try current.run.moveToBackground?(session)
            current.run.moveToBackground = nil
            agentTasks.publish(record)
            backgroundTokens[token] = id
            trackBackground(id, stream: current.run, consumer: current.task, deadline: work.deadline)
            Self.finishHandoffRows(current, in: &conversations[index].messages, moving: true)
            if !work.tools { backgroundResults[id] = current.ownedMessageIDs.compactMap { current.run.shownBeforeHandoff[$0] } }
            clearTask(token: token, conversationID: work.origin)
            persist(conversations[index])
            startNextQueuedNewTasks(preferredOwner: work.origin)
            return id
        } catch {
            files.locations.forget(session)
            if transferred {
                do {
                    let restored = try await agentTasks.journal.change(id) {
                        guard $0.conversationID == session else { throw CancellationError() }
                        $0.background = nil
                        $0.conversationID = work.origin
                        $0.executionSource = existing?.executionSource ?? .chat
                        if let existing { $0.title = existing.title } else { $0.responseID = nil }
                    }
                    agentTasks.publish(restored)
                } catch {
                    active.run.cancel()
                    throw DesktopRuntimeError.message("接管记录未能恢复，已停止执行，请核对任务。")
                }
            }
            if existing == nil { await agentTasks.finish(id, status: .cancelled) }
            throw error
        }
    }

    static func finishHandoffRows(_ active: ActiveGeneration, in messages: inout [DesktopMessage], moving: Bool = false) {
        let owned = Set(active.ownedMessageIDs)
        for i in messages.indices.reversed() where owned.contains(messages[i].id) && messages[i].role == .assistant {
            var reply = messages[i]
            reply.removeHandoffTools(known: active.run.handoffCallIDs, moving: moving)
            if reply.isEmptyHandoffSlot {
                if let previous = active.run.previousAssistant, reply.variantIDs.contains(previous.id) {
                    var restored = previous
                    restored.discardedCandidateID = reply.id
                    messages[i] = restored
                } else {
                    messages.remove(at: i)
                }
            } else {
                if reply.state == .streaming { reply.state = .complete }
                messages[i] = reply
                if moving { active.run.shownBeforeHandoff[reply.id] = reply }
            }
        }
    }

    private func trackBackground(_ id: UUID, stream: DesktopGeneration, consumer: Task<Void, Never>?, deadline: Date) {
        backgroundGenerations[id] = stream
        backgroundConsumers[id] = consumer
        backgroundDeadlines[id] = Task { [weak stream] in
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
            catch { return }
            stream?.cancel()
        }
    }

    func suspendBackgroundForTermination() async {
        for (id, stream) in backgroundGenerations where !stream.isStoppingOrFinished && !agentTasks.isCancelled(id) {
            suspendingBackground.insert(id)
            stream.cancel()
        }
        for consumer in Array(backgroundConsumers.values) { await consumer.value }
    }

    func consumeBackground(_ events: [DesktopProviderEvent], id: UUID, token: UUID) async {
        guard let stream = backgroundGenerations[id] else { return }
        var events = events
        if !stream.permitsOutput(events) {
            stream.cancel()
            backgroundResults[id] = nil
            events = [.cancelled]
        }
        for event in events {
            switch event {
            case let .snapshot(text, reasoning, _, _, tools):
                let responseID = agentTasks.records.first { $0.id == id }?.responseID ?? UUID()
                var message = DesktopMessage(id: responseID, role: .assistant, text: text)
                message.tools = tools
                message.reasoning = reasoning
                if !text.isEmpty || !tools.isEmpty { backgroundResults[id] = [message] }
            case .transcript(let turns):
                if turns.contains(where: { turn in
                    turn.role == .assistant && (!turn.text.isEmpty || !turn.images.isEmpty || !turn.videos.isEmpty ||
                        !turn.audios.isEmpty || !turn.parts.isEmpty || !turn.tools.isEmpty)
                }) { backgroundResults[id] = turns }
            case .complete, .failed, .cancelled:
                let suspended = suspendingBackground.remove(id) != nil
                let status: DesktopAgentStatus
                var error: String?
                let record = agentTasks.records.first { $0.id == id }
                let cached = backgroundResults.removeValue(forKey: id) ?? []
                let permitted = stream.permitsOutput([.transcript(cached)])
                switch event {
                case .complete: status = permitted ? .completed : .cancelled
                case .failed(let reason):
                    status = stream.hasUnknownToolOutcome ? .outcomeUnknown : .failed
                    error = DesktopBackgroundWork.redact(reason)
                default:
                    if stream.hasUnknownToolOutcome { status = .outcomeUnknown }
                    else if suspended { status = .interrupted }
                    else if let deadline = record?.background?.deadline, deadline <= Date() {
                        status = .failed
                        error = "已达任务时限。"
                    } else { status = .cancelled }
                }
                let output = permitted ? DesktopBackgroundWork.output(cached) : nil
                let delivery = !permitted || stream.shownBeforeHandoff.isEmpty ? nil :
                    DesktopBackgroundWork.output(cached, excluding: stream.shownBeforeHandoff)
                backgroundDeadlines.removeValue(forKey: id)?.cancel()
                await agentTasks.finish(id, status: status, error: error, result: output, delivery: delivery)
                backgroundGenerations[id] = nil
                backgroundTokens[token] = nil
                if let record, record.background?.tools == true, status != .interrupted {
                    files.locations.forget(record.conversationID)
                }
                if !isTerminating { await deliverBackgroundResult(id) }
                backgroundConsumers[id] = nil
                return
            }
        }
    }

    func postBackgroundStageUpdate(_ id: UUID, text rawText: String, callID: String? = nil) async throws -> (id: UUID, delivered: Bool) {
        guard let record = agentTasks.records.first(where: { $0.id == id }), let work = record.background,
              !isTerminating, !agentTasks.isCancelled(id),
              [.running, .waiting].contains(record.status) else {
            throw DesktopRuntimeError.message("当前后台任务未在运行，无法发送阶段汇报。")
        }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DesktopRuntimeError.message("阶段汇报内容不能为空。")
        }
        let sanitized = DesktopBackgroundWork.redact(trimmed)
        guard !sanitized.isEmpty else {
            throw DesktopRuntimeError.message("阶段汇报内容不能为空。")
        }
        if let stream = backgroundGenerations[id],
           !stream.permitsOutput([.snapshot(text: sanitized, reasoning: "")]) {
            throw DesktopRuntimeError.message("当前后台任务输出权限已失效，未发送阶段汇报。")
        }
        let normalizedCallKey = callID?.trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty == false ? "call:\(callID!.trimmingCharacters(in: .whitespacesAndNewlines))" : nil
        let contentKey = "sha:\(DesktopBackgroundWork.stageDigest(sanitized))"
        final class IDBox: @unchecked Sendable { var value: UUID? }
        let resolvedBox = IDBox()
        guard await agentTasks.updateBackground(id, { state in
            var map = state.stageNoticeIDs ?? [:]
            if let existing = normalizedCallKey.flatMap({ map[$0] })
                ?? map[contentKey]
                ?? state.pendingStageNotices?.first(where: { $0.text == sanitized })?.id {
                if let normalizedCallKey { map[normalizedCallKey] = existing }
                map[contentKey] = existing
                state.stageNoticeIDs = map
                resolvedBox.value = existing
                return
            }
            let noticeID = UUID()
            if let normalizedCallKey { map[normalizedCallKey] = noticeID }
            map[contentKey] = noticeID
            state.stageNoticeIDs = map
            var queue = state.pendingStageNotices ?? []
            queue.append(DesktopBackgroundWork.StageNotice(id: noticeID, text: sanitized))
            state.pendingStageNotices = queue
            resolvedBox.value = noticeID
        }), let noticeID = resolvedBox.value else {
            throw DesktopRuntimeError.message("未能保存阶段汇报记录。")
        }
        if work.paused {
            return (noticeID, false)
        }
        await deliverBackgroundStageNotices(id)
        let stillPending = agentTasks.records.first(where: { $0.id == id })?
            .background?.pendingStageNotices?.contains(where: { $0.id == noticeID }) == true
        return (noticeID, !stillPending)
    }

    func deliverBackgroundStageNotices(_ id: UUID) async {
        guard let item = agentTasks.records.first(where: { $0.id == id }),
              let work = item.background,
              let pending = work.pendingStageNotices, !pending.isEmpty else { return }
        if agentTasks.isCancelled(id) || item.status == .cancelled {
            _ = await agentTasks.updateBackground(id) { $0.pendingStageNotices = nil }
            return
        }
        guard !work.paused, backgroundDeliveries.insert(id).inserted else { return }
        defer { backgroundDeliveries.remove(id) }
        var deliveredIDs = Set<UUID>()
        var hadBlockedDelivery = false
        for notice in pending {
            guard !agentTasks.isCancelled(id) else {
                _ = await agentTasks.updateBackground(id) { $0.pendingStageNotices = nil }
                return
            }
            let ok = await postTaskBrief(id: notice.id, owner: work.origin, text: notice.text, valid: { [weak self] in
                guard let self, !self.agentTasks.isCancelled(id),
                      let current = self.agentTasks.records.first(where: { $0.id == id }),
                      current.status != .cancelled,
                      current.background?.paused != true else { return false }
                return current.background?.pendingStageNotices?.contains(where: { $0.id == notice.id }) == true
            })
            if ok {
                deliveredIDs.insert(notice.id)
            } else {
                hadBlockedDelivery = true
                break
            }
        }
        if !deliveredIDs.isEmpty {
            let sentIDs = deliveredIDs
            await agentTasks.updateBackground(id) { state in
                guard var queue = state.pendingStageNotices else { return }
                queue.removeAll { sentIDs.contains($0.id) }
                state.pendingStageNotices = queue.isEmpty ? nil : queue
            }
        }
        if hadBlockedDelivery,
           !agentTasks.isCancelled(id),
           agentTasks.records.first(where: { $0.id == id })?.status != .cancelled {
            scheduler?.taskWatches?.scheduleBrief()
        }
    }

    func deliverBackgroundResult(_ id: UUID) async {
        if !agentTasks.isCancelled(id),
           agentTasks.records.first(where: { $0.id == id })?.status != .cancelled {
            await deliverBackgroundStageNotices(id)
        } else if agentTasks.records.first(where: { $0.id == id })?.background?.pendingStageNotices?.isEmpty == false {
            _ = await agentTasks.updateBackground(id) { $0.pendingStageNotices = nil }
        }
        guard let item = agentTasks.records.first(where: { $0.id == id }), let work = item.background,
              work.approvalID == nil, let notice = work.noticeID, let text = work.notice, !work.paused,
              backgroundDeliveries.insert(id).inserted else { return }
        defer { backgroundDeliveries.remove(id) }
        if await postTaskBrief(id: notice, owner: work.origin, text: text, valid: { [weak self] in
            guard let current = self?.agentTasks.records.first(where: { $0.id == id }),
                  current.background?.noticeID == notice, current.background?.paused != true else { return false }
            return work.approvalID == nil || current.approval?.id == work.approvalID
        }) {
            await agentTasks.updateBackground(id) {
                if $0.noticeID == notice {
                    if $0.approvalID == nil { $0.resultDelivered = true }
                    $0.noticeID = nil
                    $0.notice = nil
                }
            }
        } else { scheduler?.taskWatches?.scheduleBrief() }
    }

    func controlBackground(_ id: UUID, action: DesktopTaskWatches.Control, text: String? = nil) async throws {
        if action == .stop,
           let cancelled = agentTasks.records.first(where: { $0.id == id && $0.background != nil && $0.status == .cancelled }),
           backgroundGenerations[cancelled.id] == nil {
            if cancelled.background?.pendingStageNotices?.isEmpty == false {
                _ = await agentTasks.updateBackground(id) { $0.pendingStageNotices = nil }
            }
            return
        }
        guard let record = agentTasks.records.first(where: { $0.id == id }), let work = record.background,
              !isTerminating,
              (action == .stop || work.origin == resolvedMainConversationID),
              [.running, .waiting, .interrupted].contains(record.status) || (work.paused && (work.noticeID != nil || work.pendingStageNotices?.isEmpty == false)) else {
            throw DesktopRuntimeError.message("找不到可操作的后台任务。")
        }
        if action == .stop {
            if let running = backgroundGenerations[id] {
                agentTasks.cancel(id)
                _ = await agentTasks.updateBackground(id) { $0.pendingStageNotices = nil }
                running.cancel()
            } else if record.status == .interrupted {
                agentTasks.cancel(id)
                _ = await agentTasks.updateBackground(id) { $0.pendingStageNotices = nil }
                await agentTasks.finish(id, status: .cancelled)
                files.locations.forget(record.conversationID)
                await deliverBackgroundResult(id)
            } else {
                await agentTasks.updateBackground(id) {
                    $0.paused = false
                    $0.noticeID = nil
                    $0.notice = nil
                    $0.pendingStageNotices = nil
                }
            }
            return
        }
        let note = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if action == .supplement {
            guard work.tools, (1...2000).contains(note.count), [.running, .waiting, .interrupted].contains(record.status) else {
                throw DesktopRuntimeError.message("仅进行中的工具任务可接收 1–2000 字定向补充。")
            }
            guard work.notes.count < 16 else { throw DesktopRuntimeError.message("待处理的补充已满，请稍后再发。") }
        }
        guard await agentTasks.updateBackground(id, { state in
            if action == .supplement && state.notes.count >= 16 {
                throw DesktopRuntimeError.message("待处理的补充已满，请稍后再发。")
            }
            switch action {
            case .pause: state.paused = true
            case .resume: state.paused = false
            case .supplement: state.notes.append(.init(role: .user, text: DesktopBackgroundWork.excerpt(note)))
            case .stop: break
            }
        }) else { throw DesktopRuntimeError.message("未能保存后台操作。") }
        if action == .resume {
            agentTasks.resumeBackground(id)
            if record.status == .interrupted { try await recoverBackground(id) }
            await deliverBackgroundResult(id)
        } else if action == .supplement {
            backgroundGenerations[id]?.onSupplement?()
        }
    }

    // Mixed input gets a fresh run containing only the quoted assignment. The original
    // provider keeps the chat and may finish it without waiting for a tool or approval.
    func startBackgroundFragment(_ fragment: String, active: ActiveGeneration, record: DesktopAgentTask,
                                 pendingCall: String? = nil, previousRead: String? = nil) async throws -> UUID {
        guard canDetach(active), let source = handoffSource(active), active.usesTools,
              !fragment.isEmpty, instruction(active, source).contains(fragment),
              record.status == .running, record.route == nil, record.background == nil,
              record.transactions.allSatisfy({
                  $0.name == DesktopTaskWatchTool.name || $0.id == pendingCall || active.run.handoffCallIDs.contains($0.id) ||
                  ($0.state == "finished" && ($0.id == previousRead || ["pure", "networkRead"].contains($0.effect)))
              }),
              fragment.count <= 4000, DesktopBackgroundWork.redact(fragment) == fragment,
              detaching.insert(active.token).inserted else {
            throw DesktopRuntimeError.message("无法单独交接这项工作，请核对原任务，不要重复派发。")
        }
        defer { detaching.remove(active.token) }
        if let existing = existingBackground(source.id) { return existing }
        let id = UUID(), session = UUID()
        let work = DesktopBackgroundWork(origin: active.conversationID, request: fragment,
            deadline: DesktopAgentRunLimits.deadline(minutes: settings.agentRunMinutes, from: active.startedAt),
            maxRounds: settings.agentToolRoundLimit, tools: true, originMessageID: source.id,
            requiresSourceAttachments: source.hasWorkAttachments)
        let directory = try await files.commandDirectory(conversationID: active.conversationID)
        try Task.checkCancellation()
        try files.locations.bindExternal(directory, to: session)
        do {
            let now = Date()
            let saved = try await agentTasks.journal.save(DesktopAgentTask(id: id, conversationID: session,
                title: String(fragment.prefix(100)), status: .interrupted, createdAt: now, updatedAt: now,
                responseID: UUID(), executionSource: .background, background: work))
            agentTasks.publish(saved)
            try Task.checkCancellation()
            guard let current = activeTasks[active.token], canDetach(current) else { throw CancellationError() }
            try await recoverBackground(id, initial: current)
            guard backgroundGenerations[id] != nil else { throw DesktopRuntimeError.message("后台任务未能启动。") }
            return id
        } catch {
            files.locations.forget(session)
            if agentTasks.records.contains(where: { $0.id == id && $0.status == .interrupted }) {
                await agentTasks.finish(id, status: .cancelled)
                await agentTasks.updateBackground(id) { $0.originMessageID = nil; $0.noticeID = nil; $0.notice = nil }
            }
            throw error
        }
    }

    func recoverBackground(_ id: UUID, initial: ActiveGeneration? = nil) async throws {
        guard let record = agentTasks.records.first(where: { $0.id == id }), let work = record.background,
              record.status == .interrupted, !work.paused, !isTerminating, work.origin == resolvedMainConversationID,
              backgroundGenerations[id] == nil else { return }
        let unknown = record.transactions.contains {
            $0.state == "started" || $0.state == "outcome_unknown" ||
                ($0.state == "finished" && $0.outcome != "interrupted" && $0.name != DesktopTaskWatchTool.name &&
                    !work.savedCallIDs.contains($0.id) && !["pure", "networkRead"].contains($0.effect))
        }
        guard !unknown, work.resumes < 3, Date() < work.deadline, (record.requestDigests?.count ?? 0) < work.maxRounds else {
            await agentTasks.finish(id, status: unknown ? .outcomeUnknown : .failed,
                                    error: unknown ? "上次操作结果待核对。" : "已达任务时限、轮数或重启恢复上限。")
            files.locations.forget(record.conversationID)
            return
        }
        guard !work.tools || agentTasks.toolsEnabled else {
            throw DesktopRuntimeError.message("后台任务已中断，请启用工具后恢复。")
        }
        var request = DesktopMessage(role: .user, text: work.request)
        var originMessage: DesktopMessage?
        if let originMsgID = work.originMessageID {
            originMessage = conversations.first { $0.id == work.origin }?.messages.first { $0.id == originMsgID }
            if originMessage == nil {
                originMessage = try? await storage.load(work.origin)?.messages.first { $0.id == originMsgID }
            }
        }
        if work.requiresSourceAttachments == true {
            guard let source = originMessage, source.role == .user, source.hasWorkAttachments else {
                throw DesktopRuntimeError.message("原任务附件不可用，请核对后再继续。")
            }
            request = try source.workRequest(work.request)
        }
        let configuration: DesktopProviderConfiguration
        let key: String
        if let initial {
            guard let config = initial.generativeUiConfiguration, let routeKey = initial.generativeUiApiKey else {
                throw DesktopRuntimeError.message("原任务的模型配置不可用。")
            }
            (configuration, key) = (config, routeKey)
        } else {
            (configuration, key) = try requestConfiguration(conversationID: work.origin,
                submission: request.workMediaForValidation, chatText: work.request)
        }
        var checkpointParts: [String] = []
        if let receipts = work.sideEffectReceipts, !receipts.isEmpty {
            checkpointParts.append("[已执行的副作用回执（重启后切勿重复执行；若状态不确定请先核对）]\n" + receipts.joined(separator: "\n"))
        }
        if !work.checkpoint.isEmpty {
            checkpointParts.append(work.checkpoint)
        }
        let combinedCheckpoint = checkpointParts.joined(separator: "\n\n")
        let history = [request] + (combinedCheckpoint.isEmpty ? [] :
            [DesktopMessage(role: .assistant, text: combinedCheckpoint)])
        let input = try requestMessages(history, conversationID: record.conversationID, historyIsCurrentTopic: true,
            configuration: configuration, continuityContext: initial != nil
                ? "仅执行本次委托。先发现工具，核对服务与授权，缺回执时不要重发。每完成一个有实质结果的阶段，可调用 task_watch(action=\"progress\", text=\"...\") 向主会话发一条完整消息；什么算阶段由你自己判断，零碎步骤不要刷，也不要按时间汇报。"
                : "续接原后台任务。已完成的步骤不可重复，缺回执时先核对。每完成一个有实质结果的阶段，可调用 task_watch(action=\"progress\", text=\"...\") 向主会话发一条完整消息；什么算阶段由你自己判断，零碎步骤不要刷。",
            toolsEnabled: work.tools, subagentsEnabled: work.tools && agentTasks.subagentsEnabled,
            schedulingAllowed: false, interactiveToolsAllowed: false)
        if initial == nil, !(await agentTasks.updateBackground(id, { $0.resumes += 1 })) { return }
        guard backgroundGenerations[id] == nil, !isTerminating, !agentTasks.isCancelled(id),
              agentTasks.records.contains(where: { $0.id == id && $0.status == .interrupted && $0.background?.paused == false })
        else { return }
        let directUserText = (originMessage?.role == .user && originMessage?.remoteSourceLabel == nil && originMessage?.botRelay == nil)
            ? originMessage?.text : nil
        let context = backgroundToolRunContext(
            sessionID: record.conversationID,
            originConversationID: work.origin,
            backgroundRunID: id,
            toolsEnabled: work.tools,
            toolRounds: work.maxRounds,
            runMinutes: work.remainingMinutes,
            taskTitle: record.title,
            directUserText: directUserText,
            storylineAnchor: originMessage,
            mediaSource: request.workMediaSource,
            persistTurns: { [weak self] turns in
                await self?.agentTasks.checkpointBackground(id, turns: turns) ?? false
            },
            drainSteer: { [weak self] in self?.agentTasks.backgroundNotes(id) ?? [] }
        )
        // Attachment loading can suspend. Only a fresh split still belongs to a foreground turn.
        if let initial {
            #if DEBUG
            await beforeHandoffCommit?()
            #endif
            guard !Task.isCancelled, let current = activeTasks[initial.token], canDetach(current) else {
                throw CancellationError()
            }
        }
        let stream = try provider.start(configuration: configuration, apiKey: key, messages: input,
            responseID: record.responseID ?? UUID(), context: context)
        let consumer = Task { [weak self] in
            if !work.tools {
                do { try await self?.agentTasks.reopenBackground(id, cancel: { stream.cancel() }) }
                catch { stream.cancel() }
            }
            for await _ in stream.signals { await self?.consumeBackground(stream.drain(), id: id, token: id) }
        }
        trackBackground(id, stream: stream, consumer: consumer, deadline: work.deadline)
    }

    func restoreBackgroundTasks() async {
        await agentTasks.waitUntilLoaded()
        for record in agentTasks.records where record.background != nil {
            if record.status == .interrupted {
                do { try await recoverBackground(record.id) }
                catch { errorMessage = error.localizedDescription }
            } else if record.status == .outcomeUnknown && record.background?.resultDelivered != true {
                await agentTasks.updateBackground(record.id) { work in
                    guard work.noticeID == nil else { return }
                    work.noticeID = record.id
                    work.notice = "后台任务「\(record.title)」缺少执行回执，已停止自动续跑。"
                }
            }
            await deliverBackgroundResult(record.id)
        }
    }
}

extension DesktopMessage {
    fileprivate var handoffArtifacts: [String] {
        var values = images.map(\.url) + videos.map(\.url) + audios.map(\.url)
        values += parts.compactMap(\.genUiSurfaceJSON)
        for tool in tools {
            values += tool.images.map(\.url) + tool.videos.map(\.url) + tool.audios.map(\.url)
            if let card = tool.genUiSurfaceJSON { values.append(card) }
        }
        return values
    }

    // Same document boundaries as DesktopMessageAttachments and DesktopChatSync.
    static func isAttachmentText(_ value: String?) -> Bool {
        guard let value else { return false }
        return value.hasPrefix("\n\n--- ") || value.hasPrefix("\n\n[原始文件：")
    }

    // Injected context adds text parts before the media. Use the original positions
    // for watch_video references, even when chat and task prompts differ.
    var workMediaSource: (id: String, positions: [Int])? {
        guard !videos.isEmpty || !audios.isEmpty else { return nil }
        return (id.uuidString.lowercased(), orderedContentParts.enumerated().compactMap {
            $0.element.kind == .audio || $0.element.kind == .video ? $0.offset : nil
        })
    }

    var hasWorkAttachments: Bool {
        !mediaForValidation.isEmpty || unsupportedPartCount > 0 || orderedContentParts.contains { Self.isAttachmentText($0.text) }
    }

    // A resumed watch can address local recordings through watch_video even
    // when the original chat model does not accept direct audio uploads.
    var workMediaForValidation: [DesktopMessageAttachment] {
        let urls = videos.map(\.url) + audios.map(\.url)
        return mediaForValidation.enumerated().map { index, item in
            guard urls.indices.contains(index), let url = Self.localWorkFile(urls[index]) else { return item }
            return DesktopMessageAttachment(name: item.name, mimeType: item.mimeType, kind: item.kind,
                                            localPath: url.path, byteCount: item.byteCount)
        }
    }

    private static func localWorkFile(_ raw: String) -> URL? {
        IOSConversationBlobResolver.resolvedFileURL(from: raw) ?? DesktopConversationBlobResolver.resolvedFileURL(from: raw)
    }

    func workRequest(_ fragment: String) throws -> DesktopMessage {
        guard unsupportedPartCount == 0, let canonicalJSON,
              var envelope = try JSONSerialization.jsonObject(with: Data(canonicalJSON.utf8)) as? [String: Any],
              var raw = envelope["parts"] as? [[String: Any]] else {
            throw DesktopRuntimeError.message("无法核对原附件，请在主聊确认。")
        }
        // Preserve the source ID and every part index used by watch_video.
        var inserted = false
        var result = self
        result.text = ""
        for i in raw.indices where raw[i]["type"] as? String == "text" {
            if !Self.isAttachmentText(raw[i]["text"] as? String) {
                raw[i] = ["type": "text", "text": inserted ? "" : fragment]
                inserted = true
            }
            result.text += raw[i]["text"] as? String ?? ""
        }
        guard inserted else { throw DesktopRuntimeError.message("原附件缺少可核对的委托。") }
        for i in raw.indices where ["video", "audio"].contains(raw[i]["type"] as? String ?? "") {
            guard let url = raw[i]["url"] as? String else { throw DesktopRuntimeError.message("原任务附件缺少地址。") }
            if let local = Self.localWorkFile(url) {
                guard FileManager.default.isReadableFile(atPath: local.path) else {
                    throw DesktopRuntimeError.message("原任务的音视频文件已不可用。")
                }
                raw[i]["url"] = local.absoluteString
            } else if url.hasPrefix(DesktopConversationBlobResolver.schemePrefix) {
                throw DesktopRuntimeError.message("原任务的音视频文件已不可用。")
            }
        }
        envelope["parts"] = raw
        result.canonicalJSON = String(decoding: try JSONSerialization.data(withJSONObject: envelope), as: UTF8.self)
        result.editableText = fragment
        result.parts = result.orderedContentParts
        return result
    }

    mutating func removeHandoffTools(inFlight: String? = nil, known: Set<String> = [], moving: Bool = false) {
        let hidden = Set(tools.compactMap { call -> String? in
            if known.contains(call.id) || call.id == inFlight || (moving && [.running, .pending].contains(call.status)) ||
                ((moving || !known.isEmpty) && DesktopTaskWatchTool.discovery.contains(call.name)) { return call.id }
            guard call.name == DesktopTaskWatchTool.name,
                  let input = try? JSONDecoder().decode(DesktopTaskWatchTool.Input.self, from: Data(call.input.utf8)),
                  input.action == "background" || input.action == "start" else { return nil }
            return call.id
        })
        guard !hidden.isEmpty else { return }
        tools.removeAll { hidden.contains($0.id) }
        parts.removeAll { $0.tool.map { hidden.contains($0.id) } == true }
        // Keep prior tool receipts and media metadata in a mixed assistant message.
        guard let raw = canonicalJSON,
              var message = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let original = message["parts"] as? [[String: Any]] else {
            canonicalJSON = nil
            return
        }
        message["parts"] = original.filter { part in
            guard part["type"] as? String == "tool", let id = part["toolCallId"] as? String else { return true }
            return !hidden.contains(id)
        }
        canonicalJSON = (try? JSONSerialization.data(withJSONObject: message)).map { String(decoding: $0, as: UTF8.self) }
    }

    var isEmptyHandoffSlot: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && tools.isEmpty && images.isEmpty &&
        videos.isEmpty && audios.isEmpty && unsupportedPartCount == 0 && parts.allSatisfy {
            $0.kind == .reasoning || ($0.kind == .text && $0.genUiSurfaceJSON == nil &&
                ($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}

import Foundation

/// Attached to the original journal record. No conversation history, credentials or
/// provider configuration are copied to the temporary session.
struct DesktopBackgroundWork: Codable, Equatable, Sendable {
    let origin: UUID
    let request: String
    let deadline: Date
    let maxRounds: Int
    let tools: Bool
    var paused = false
    var checkpoint = ""
    var notes: [DesktopMessage] = []
    var noticeID: UUID?
    var notice: String?
    var approvalID: String?
    var resultDelivered: Bool?
    var resumes = 0
    var savedCallIDs: Set<String> = []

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

    static func output(_ turns: [DesktopMessage]) -> String {
        var pieces: [String] = []
        for turn in turns where turn.role == .assistant {
            if !turn.text.isEmpty { pieces.append(turn.plainDisplayText) }
            pieces += turn.images.map(\.url) + turn.videos.map(\.url) + turn.audios.map(\.url)
            pieces += turn.parts.compactMap(\.genUiSurfaceJSON)
            for tool in turn.tools {
                pieces += tool.images.map(\.url) + tool.videos.map(\.url) + tool.audios.map(\.url)
                if let card = tool.genUiSurfaceJSON { pieces.append(card) }
            }
        }
        return pieces.map(redact).joined(separator: "\n\n")
    }
}

extension DesktopAgentTask {
    // Save outcome, full result and retryable delivery ID in one journal transaction.
    mutating func settleBackground(result: String?) {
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
            text = result.flatMap { $0.isEmpty ? nil : $0 } ?? "本轮已结束，未收到可展示的结果。"
        case .failed: text = "后台任务受阻，" + DesktopBackgroundWork.redact(error ?? "请查看任务记录。")
        case .outcomeUnknown: text = "后台任务「\(title)」缺少执行回执，已停止自动续跑。"
        case .cancelled: text = "后台任务已停止。"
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
    func detachToBackground(_ token: UUID, fromTool: Bool = false) async throws -> UUID {
        guard let active = activeTasks[token], canDetach(active),
              let user = conversations.first(where: { $0.id == active.conversationID })?.messages
                .first(where: { $0.id == active.userMessageID && $0.role == .user && !$0.isHiddenFromTimeline && $0.botRelay == nil }),
              !user.text.isEmpty, detaching.insert(token).inserted else {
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
        let session = UUID()
        agentTasks.handoffs[id] = []
        defer { agentTasks.handoffs.removeValue(forKey: id)?.forEach { $0.resume() } }
        let work = DesktopBackgroundWork(origin: active.conversationID, request: DesktopBackgroundWork.excerpt(user.text),
            deadline: DesktopAgentRunLimits.deadline(minutes: settings.agentRunMinutes, from: active.startedAt),
            maxRounds: settings.agentToolRoundLimit, tools: active.usesTools)
        if existing == nil {
            _ = try await agentTasks.begin(id: id, conversationID: session, title: DesktopBackgroundWork.excerpt(user.text, limit: 100),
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
                      !record.transactions.contains(where: { $0.state == "started" && !(fromTool && $0.name == DesktopTaskWatchTool.name) }) else {
                    throw DesktopRuntimeError.message("请等当前工具或审批结束后再转后台。")
                }
                var checkpoint = work
                let completed = record.transactions.filter { $0.state == "finished" }
                checkpoint.savedCallIDs = Set(completed.map(\.id))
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
            let owned = Set(current.ownedMessageIDs)
            var messages = conversations[index].messages
            var handoff = DesktopMessage(role: .assistant, text: "已转到后台，可在右栏查看进展。")
            handoff.createdAt = Date()
            if let tail = messages.lastIndex(where: { owned.contains($0.id) && $0.role == .assistant && $0.state == .streaming }) {
                let reply = messages[tail]
                if reply.text.isEmpty && reply.reasoning.isEmpty && reply.tools.isEmpty && reply.parts.isEmpty &&
                    reply.images.isEmpty && reply.videos.isEmpty && reply.audios.isEmpty && reply.unsupportedPartCount == 0 {
                    messages[tail] = handoff
                } else {
                    messages[tail].state = .complete
                    if !work.tools { backgroundResults[id] = [messages[tail]] }
                    messages.insert(handoff, at: tail + 1)
                }
            } else { messages.append(handoff) }
            conversations[index].messages = messages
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
                var message = DesktopMessage(role: .assistant, text: text)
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
                backgroundDeadlines.removeValue(forKey: id)?.cancel()
                await agentTasks.finish(id, status: status, error: error, result: output)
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

    func deliverBackgroundResult(_ id: UUID) async {
        guard let item = agentTasks.records.first(where: { $0.id == id }), let work = item.background,
              let notice = work.noticeID, let text = work.notice, !work.paused,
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
        guard let record = agentTasks.records.first(where: { $0.id == id }), let work = record.background,
              work.origin == resolvedMainConversationID, !isTerminating,
              [.running, .waiting, .interrupted].contains(record.status) || (work.paused && work.noticeID != nil) else {
            throw DesktopRuntimeError.message("找不到可操作的后台任务。")
        }
        if action == .stop {
            if let running = backgroundGenerations[id] {
                agentTasks.cancel(id)
                running.cancel()
            } else if record.status == .interrupted {
                agentTasks.cancel(id)
                await agentTasks.finish(id, status: .cancelled)
                files.locations.forget(record.conversationID)
                await deliverBackgroundResult(id)
            } else {
                await agentTasks.updateBackground(id) { $0.paused = false; $0.noticeID = nil; $0.notice = nil }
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

    func recoverBackground(_ id: UUID) async throws {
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
        let (configuration, key) = try requestConfiguration()
        let history = [DesktopMessage(role: .user, text: work.request)] + (work.checkpoint.isEmpty ? [] :
            [DesktopMessage(role: .assistant, text: work.checkpoint)])
        let input = try requestMessages(history, conversationID: record.conversationID, historyIsCurrentTopic: true,
            configuration: configuration, continuityContext: "续接原后台任务。已完成的步骤不可重复，缺回执时先核对。",
            toolsEnabled: work.tools, subagentsEnabled: false, schedulingAllowed: false, interactiveToolsAllowed: false)
        guard await agentTasks.updateBackground(id, { $0.resumes += 1 }),
              backgroundGenerations[id] == nil, !isTerminating, !agentTasks.isCancelled(id),
              agentTasks.records.contains(where: { $0.id == id && $0.status == .interrupted && $0.background?.paused == false })
        else { return }
        var context = DesktopRunContext(conversationID: record.conversationID, toolsEnabled: work.tools,
            approvalPolicy: .background, toolRounds: work.maxRounds,
            taskTitle: record.title, persistTurns: { [weak self] turns in
                await self?.agentTasks.checkpointBackground(id, turns: turns) ?? false
            }, drainSteer: { [weak self] in self?.agentTasks.backgroundNotes(id) ?? [] }, liveInterjections: true)
        context.restoringBackgroundID = id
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

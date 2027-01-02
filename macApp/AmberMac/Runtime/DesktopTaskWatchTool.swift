import Foundation

enum DesktopTaskWatchTool {
    static let name = "task_watch"
    static let discovery: Set<String> = ["tool_search", "tools_list", "mcp_list", "mcp_describe_tool"]
    static let declaration = DesktopToolDeclaration(name: name, description: """
        仅在用户明确委托耗时工作时使用。闲聊、咨询、讨论后台功能或快速问答不得交接。多轮 Synara MCP 或长等待在执行前单独调用 background，text 逐字摘录工作部分，不含聊天。混合输入只在主聊回答其余内容，禁止重复执行委托；纯工作在后台继续。不要为交接另发消息。
        跟进已有 Synara 工作项用 start 单独调用，binding.requirement 只填委托原话，混合输入照常回答聊天部分，不轮询。回执未核实不得声称接管或重派。
        binding 填本轮委托原话、已确认的 Hub 和子线程网关会话键（如 codex:…）、原工作项、目标版本、回归项及观察秒数。已配对 Synara 外部 MCP 时传 mcpServerID 和 projectID，hubID/threadIDs 填真实线程 ID。
        禁止虚构、重派或用消息正文充当验收。主会话新消息默认直接当普通聊天回答；仅当用户明确指向某个后台任务时才调用 status / supplement / pause / resume / stop。
        多项时按 taskID 定向，歧义才询问。普通任务补充只进后台。Synara 外部 MCP 的补充须逐次批准，原任务审批和取消在来源处理。
        重大取舍且可局部继续推进时，可用 decision 发出非阻塞决策提醒（写清问题、推荐和理由，注明 affectedPart 与 continuingPart），不替代正式审批卡；同一问题已答时直接返回已有答案。
        """, parametersJSON: #"""
        {"type":"object","properties":{"action":{"type":"string","enum":["background","start","status","pause","resume","stop","supplement","decision"]},
        "taskID":{"type":"string"},"text":{"type":"string"},
        "question":{"type":"string"},"options":{"type":"array","items":{"type":"string"}},
        "recommendation":{"type":"string"},"rationale":{"type":"string"},"decisionKey":{"type":"string"},
        "affectedPart":{"type":"string"},"continuingPart":{"type":"string"},
        "binding":{"type":"object","properties":{"requirement":{"type":"string"},"hubID":{"type":"string"},
        "mcpServerID":{"type":"string"},"projectID":{"type":"string"},"workItemID":{"type":"string"},"threadIDs":{"type":"array","items":{"type":"string"},"minItems":1,"maxItems":16},
        "targetVersion":{"type":"string"},"regression":{"type":"string"},"observationSeconds":{"type":"integer","minimum":1,"maximum":86400}},
        "required":["requirement","hubID","workItemID","threadIDs","targetVersion","regression","observationSeconds"],"additionalProperties":false}},
        "required":["action"],"additionalProperties":false}
        """#, needsApproval: false)

    /// Restricted schema exposed only to independent background runs so they can emit stage progress
    /// updates and non-blocking decision reminders without relaxing any approval boundaries or touching other tasks/watches.
    static let backgroundDecisionDeclaration = DesktopToolDeclaration(name: name, description: """
        后台任务可用两项汇报：
        1) 每完成一个有实质结果的阶段时，调用 action="progress" 并填写完整可读的 text，向主会话发一条独立消息；什么算一个阶段由你判断，零碎步骤不要刷，也不要按时间汇报。最终结论在任务结束时正常回复即可。
        2) 遇到重大取舍且可自行继续不依赖该决定的步骤时，调用 action="decision" 发出非阻塞拍板提醒（必须填写 question、recommendation、rationale，可选 options、decisionKey、affectedPart、continuingPart）。不替代正式审批卡；同一问题已答时直接返回已有答案。
        """, parametersJSON: #"""
        {"type":"object","properties":{"action":{"type":"string","enum":["decision","progress"]},
        "taskID":{"type":"string"},
        "text":{"type":"string"},
        "question":{"type":"string"},"options":{"type":"array","items":{"type":"string"}},
        "recommendation":{"type":"string"},"rationale":{"type":"string"},"decisionKey":{"type":"string"},
        "affectedPart":{"type":"string"},"continuingPart":{"type":"string"}},
        "required":["action"],"additionalProperties":false}
        """#, needsApproval: false)

    struct Input: Decodable {
        let action: String
        let taskID: UUID?
        let text: String?
        let binding: DesktopWatchBinding?
        var question: String? = nil
        var options: [String]? = nil
        var recommendation: String? = nil
        var rationale: String? = nil
        var decisionKey: String? = nil
        var affectedPart: String? = nil
        var continuingPart: String? = nil
    }
}

extension DesktopWorkspace {
    func attachTaskWatches(_ watches: DesktopTaskWatches) {
        guard let scheduler else { return }
        scheduler.taskWatches = watches
        watches.reschedule = { [weak scheduler] in scheduler?.watchScheduleChanged() }
        watches.permitted = { [weak self] owner in
            guard let self else { return false }
            return !isTerminating && agentTasks.toolsEnabled && plugins.isCoreEnabled(.taskBoard)
                && owner == resolvedMainConversationID && !isStorageReadOnlyLegacyFallback
        }
        watches.deliver = { [weak self, weak watches] item in
            guard let self, let id = item.pendingNotice else { return false }
            let title = Self.shortTaskTitle(from: item.binding.requirement)
            return await postTaskBrief(id: id, owner: item.originConversationID, text: "「\(title)」\(item.summary)") {
                watches?.watches.contains(item) == true
            }
        }
        watches.flushBackground = { [weak self] in
            guard let self else { return false }
            let pending = agentTasks.records.filter {
                $0.background?.paused != true && (
                    $0.background?.noticeID != nil
                        || ($0.status != .cancelled && !agentTasks.isCancelled($0.id)
                            && $0.background?.pendingStageNotices?.isEmpty == false)
                )
            }
            for item in pending { Task { await self.deliverBackgroundResult(item.id) } }
            return !pending.isEmpty
        }
        watches.onWatchFinished = { [weak self] id in
            self?.workDecisions.clearReminders(for: id)
        }
        watches.onSupplementSettled = { [weak self] watchID, supplementID, delivered, _ in
            guard let self else { return }
            if delivered {
                _ = self.workDecisions.confirmPendingApprovalDelivered(taskID: watchID, supplementID: supplementID)
            } else {
                self.workDecisions.revertPendingApproval(taskID: watchID, supplementID: supplementID)
            }
            self.cloudSelf?.macCloudBridge?.scheduleTasksSnapshotPush(delaySeconds: 0.2)
        }
    }

    func postTaskBrief(id: UUID, owner: UUID, text: String, valid: () -> Bool) async -> Bool {
        await loadConversation(owner)?.value
        guard !isTerminating, valid(),
              !chatSyncBusy(owner), !isStorageReadOnlyLegacyFallback,
              let index = conversations.firstIndex(where: { $0.id == owner }) else { return false }
        if conversations[index].messages.contains(where: { $0.id == id }) {
            if unsavedConversationIDs.contains(owner) { persist(conversations[index]) }
            await persistence?.value
            return !unsavedConversationIDs.contains(owner)
        }
        if hasOlderMessages(for: owner) {
            guard let stored = try? await storage.load(owner) else { return false }
            if stored.messages.contains(where: { $0.id == id }) { return true }
        }
        guard !isTerminating, valid(), !chatSyncBusy(owner),
              let index = conversations.firstIndex(where: { $0.id == owner }) else { return false }
        let message = DesktopMessage(id: id, role: .assistant, text: text, state: .complete)
        conversations[index].messages.append(message)
        conversations[index].updatedAt = Date()
        persist(conversations[index])
        await persistence?.value
        return !unsavedConversationIDs.contains(owner)
    }

    func watchInstruction(runID: UUID) -> String? {
        guard let record = agentTasks.records.first(where: { $0.id == runID }),
              let active = activeTasks.values.first(where: { $0.initialAssistantID == record.responseID }),
              let source = handoffSource(active) else { return nil }
        return instruction(active, source)
    }

    func runTaskWatch(_ input: DesktopTaskWatchTool.Input, owner: UUID, prompt: String, runID: UUID? = nil) async throws -> String {
        guard let service = scheduler?.taskWatches, service.permitted(owner) else {
            throw DesktopRuntimeError.message("盯守仅限本机主聊，请检查工具与任务看板权限。")
        }
        if input.action == "background" {
            guard let runID, let record = agentTasks.records.first(where: { $0.id == runID }),
                  let active = activeTasks.values.first(where: { $0.initialAssistantID == record.responseID }),
                  let source = handoffSource(active), active.conversationID == owner,
                  let work = input.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !work.isEmpty, instruction(active, source).contains(work)
            else { throw DesktopRuntimeError.message("请用 text 逐字指定本轮明确委托的工作。未接管。") }
            guard canDetach(active) else { throw DesktopRuntimeError.message("当前轮次不能转后台。") }
            if let id = existingBackground(source.id) {
                return try DesktopJSON.encode(["taskID": id.uuidString, "status": "已有记录，只答聊天，不重复执行。"])
            }
            if work != instruction(active, source) {
                let id = try await startBackgroundFragment(work, active: active, record: record)
                return try DesktopJSON.encode(["taskID": id.uuidString, "status": "独立任务已启动。只回答剩余聊天，不重复执行或播报交接。"])
            }
            let id = try await detachToBackground(active.token, fromTool: true)
            return try DesktopJSON.encode(["taskID": id.uuidString, "status": "已转后台，继续原委托，无需重新派工。"])
        }
        let local = agentTasks.records.filter { task in
            task.background?.origin == owner && (input.taskID == nil || task.id == input.taskID)
                && ([.running, .waiting, .interrupted].contains(task.status) || task.background?.paused == true)
        }
        let selected = service.watches.filter {
            $0.originConversationID == owner && (input.taskID == nil || input.taskID == $0.id)
        }
        var result: [DesktopTaskWatch]
        if input.action == "start" {
            let original = runID.map { watchInstruction(runID: $0) ?? "" } ?? prompt
            guard let binding = input.binding, original.contains(binding.requirement) else {
                throw DesktopRuntimeError.message("接管失败，缺少对应的本轮委托原话。未重派原任务。")
            }
            result = [try await service.start(binding, origin: owner, checkRemotelyInBackground: true)]
        } else if input.action == "status" {
            result = input.taskID != nil ? selected :
                selected.filter { !$0.phase.terminal } + selected.filter { $0.phase.terminal }.prefix(8)
        } else if input.action == "decision" {
            let live = selected.filter { !$0.phase.terminal }
            let currentRun: DesktopAgentTask? = runID.flatMap { rid in
                agentTasks.records.first {
                    $0.id == rid
                        && ($0.conversationID == owner || $0.background?.origin == owner)
                        && [.running, .waiting].contains($0.status)
                }
            }
            let targetTaskID: UUID
            if let requested = input.taskID {
                let ownedWatch = live.first { $0.id == requested }
                let ownedLocal = local.first { $0.id == requested }
                let ownedCurrent = currentRun?.id == requested ? currentRun : nil
                guard ownedWatch != nil || ownedLocal != nil || ownedCurrent != nil else {
                    throw DesktopRuntimeError.message("找不到属于当前会话的进行中任务，无法读取或发出决策提醒。")
                }
                targetTaskID = requested
            } else {
                var candidateIDs: [UUID] = []
                for id in live.map(\.id) + local.map(\.id) where !candidateIDs.contains(id) {
                    candidateIDs.append(id)
                }
                if candidateIDs.count > 1 {
                    throw DesktopRuntimeError.message("当前有多个进行中的任务，请用 status 核对后指定唯一 taskID。")
                } else if let single = candidateIDs.first {
                    targetTaskID = single
                } else if let current = currentRun {
                    targetTaskID = current.id
                } else {
                    throw DesktopRuntimeError.message("当前会话没有进行中的目标任务，请先提供有效的 taskID。")
                }
            }
            guard let rawQ = input.question?.trimmingCharacters(in: .whitespacesAndNewlines), !rawQ.isEmpty,
                  let rawRecommendation = input.recommendation?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRecommendation.isEmpty,
                  let rawRationale = input.rationale?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRationale.isEmpty else {
                throw DesktopRuntimeError.message("发出决策提醒必须提供非空的 question、recommendation 与 rationale。")
            }
            let workItemID = live.first(where: { $0.id == targetTaskID })?.binding.workItemID
            let outcome = workDecisions.raise(
                taskID: targetTaskID,
                workItemID: workItemID,
                explicitKey: input.decisionKey,
                question: rawQ,
                options: input.options ?? [],
                recommendation: rawRecommendation,
                rationale: rawRationale,
                affectedPart: input.affectedPart,
                continuingPart: input.continuingPart
            )
            cloudSelf?.macCloudBridge?.scheduleTasksSnapshotPush(delaySeconds: 0.2)
            switch outcome {
            case .alreadyAnswered(let prior):
                return try DesktopJSON.encode([
                    "status": "already_answered",
                    "decisionKey": prior.decisionKey,
                    "answer": prior.answer,
                    "answeredByDeviceID": prior.answeredByDeviceID
                ])
            case .alreadyActive(let existing):
                return try DesktopJSON.encode([
                    "status": existing.isDeferred ? "deferred" : "pending",
                    "decisionKey": existing.decisionKey
                ])
            case .created(let created):
                return try DesktopJSON.encode([
                    "status": "pending",
                    "decisionKey": created.decisionKey
                ])
            }
        } else {
            let live = selected.filter { !$0.phase.terminal }
            guard let action = DesktopTaskWatches.Control(rawValue: input.action), live.count + local.count == 1 else {
                throw DesktopRuntimeError.message("请用 status 查看并指定唯一的后台任务 ID。")
            }
            if let task = local.first {
                try await controlBackground(task.id, action: action, text: input.text)
                return try DesktopJSON.encode(["taskID": task.id.uuidString, "action": input.action])
            }
            guard let target = live.first else { throw DesktopRuntimeError.message("未找到盯守。") }
            try service.control(action, id: target.id, text: input.text)
            result = service.watches.filter { $0.id == target.id }
        }
        var rows = result.map { ["taskID": $0.id.uuidString, "requirement": $0.binding.requirement,
                                  "workItemID": $0.binding.workItemID, "status": $0.summary,
                                  "targetVersion": $0.binding.targetVersion, "regression": $0.binding.regression,
                                  "supplement": $0.supplementID == nil ? "无待处理补充" : "已有补充"] }
        if input.action == "status" {
            rows += local.prefix(16).map { ["taskID": $0.id.uuidString, "requirement": $0.title,
                                 "status": $0.background?.paused == true ? "已暂停" : $0.status.rawValue] }
        }
        return String(decoding: try JSONEncoder().encode(rows), as: UTF8.self)
    }
}

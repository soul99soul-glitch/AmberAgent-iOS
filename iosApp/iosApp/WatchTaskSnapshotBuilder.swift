import Foundation

enum WatchTaskSnapshotBuilder {
    static func idle(
        languageCode: String? = nil,
        now: Date = Date()
    ) -> WatchTaskSnapshot {
        var snapshot = WatchTaskSnapshot.idle
        snapshot.languageCode = languageCode
        snapshot.updatedAt = now
        return snapshot
    }

    static func make(
        runId: String,
        conversationId: String?,
        presentation: AgentActivityPresentation,
        summary: String? = nil,
        decision: WatchDecision? = nil,
        languageCode: String? = nil,
        now: Date = Date(),
        origin: WatchExecutionOrigin = .local,
        originName: String? = nil,
        needsAttention: Bool? = nil,
        headlineOverride: String? = nil,
        detailOverride: String? = nil
    ) -> WatchTaskSnapshot {
        let phase = presentation.phase.rawValue
        let stage = presentation.stage.rawValue
        let kind = presentation.kind.rawValue
        let headline = WatchTaskText.singleLine(headlineOverride, maxLength: 80)
            ?? presentation.kind.localizedTitle(languageCode: languageCode)
        let detail = detailOverride ?? presentation.stage.localizedTitle(languageCode: languageCode)
        let metricText = presentation.metric.localizedShortText(languageCode: languageCode)
        let clippedSummary = WatchTaskText.clipped(summary, maxLength: 280)
        var visibleDecision = decision
        if visibleDecision?.blocksWatchApproval == true {
            // Hard L3 redline gate: never project an approve option to Watch.
            visibleDecision?.options.removeAll { $0.style == .approve }
            visibleDecision?.localApprovalOnly = true
        }
        if conversationId == nil, origin == .local {
            visibleDecision?.options.removeAll { $0.style == .openOnPhone }
        }

        var actions: [WatchAction] = []
        if let decision = visibleDecision {
            switch decision.type {
            case .approval:
                // Keep the action projection in lockstep with the options on
                // the decision card. In particular, a phone-only or L3 approval
                // must never leave a stale approve action in the snapshot.
                if !decision.blocksWatchApproval,
                   decision.options.contains(where: { $0.style == .approve }) {
                    actions.append(.approve)
                }
                if decision.options.contains(where: { $0.style == .deny }) {
                    actions.append(.deny)
                }
            case .askUser:
                if decision.options.contains(where: { $0.style == .choice }) {
                    actions.append(.choose)
                }
                if decision.allowsVoice,
                   decision.options.contains(where: { $0.style == .dictate }) {
                    actions.append(.dictate)
                }
            case .voiceReply:
                if decision.allowsVoice,
                   decision.options.contains(where: { $0.style == .dictate }) {
                    actions.append(.dictate)
                }
            }
        }
        if presentation.phase == .running
            || presentation.phase == .reconnecting
            || (presentation.phase == .waitingForUser
                && !isPhoneOnlyDecision(visibleDecision)) {
            actions.append(.cancel)
        }
        if presentation.phase == .failed,
           presentation.retryable == true,
           conversationId != nil {
            actions.append(.retry)
        }
        // A decision card already owns its single open-on-phone affordance.
        // For ordinary states, keep the state-changing primary action first.
        if (conversationId != nil || origin != .local), visibleDecision == nil {
            actions.append(.openOnPhone)
        }

        var seen = Set<WatchAction>()
        actions = actions.filter { seen.insert($0).inserted }

        let resolvedNeedsAttention = needsAttention
            ?? (presentation.phase == .waitingForUser || visibleDecision != nil)

        return WatchTaskSnapshot(
            runId: runId,
            languageCode: languageCode,
            conversationId: conversationId,
            kind: kind,
            phase: phase,
            stage: stage,
            headline: headline,
            detail: WatchTaskText.singleLine(detail, maxLength: 80),
            summary: clippedSummary,
            metricText: metricText,
            decision: visibleDecision,
            actions: actions,
            updatedAt: now,
            isStale: false,
            origin: origin,
            originName: WatchTaskText.singleLine(originName, maxLength: 40),
            needsAttention: resolvedNeedsAttention
        )
    }

    static func remoteSnapshot(
        from task: WatchRemoteTaskProjection,
        languageCode: String? = nil
    ) -> WatchTaskSnapshot {
        let presentation: AgentActivityPresentation
        switch task.phase {
        case "waitingForUser":
            presentation = .waitingForUser(kind: .workflow)
        case "completed":
            presentation = AgentActivityPresentation(
                kind: .workflow,
                phase: .completed,
                stage: .completed,
                action: .viewResult
            )
        case "failed":
            presentation = .failed(retryable: false)
        case "cancelled":
            presentation = AgentActivityPresentation(
                kind: .workflow,
                phase: .cancelled,
                stage: .cancelled,
                action: nil
            )
        default:
            presentation = AgentActivityPresentation(
                kind: .workflow,
                phase: .running,
                stage: .runningTool,
                action: nil
            )
        }
        let decision = task.decision.map { remoteDecision(from: $0, languageCode: languageCode) }
        var snapshot = make(
            runId: task.runId,
            conversationId: task.conversationId,
            presentation: presentation,
            summary: task.summary,
            decision: decision,
            languageCode: languageCode,
            now: task.updatedAt,
            origin: task.origin,
            originName: task.hostName,
            needsAttention: task.needsAttention,
            headlineOverride: task.headline,
            detailOverride: task.detail
        )
        // Remote board sessions without a cancellable workItemId cannot be cancelled from Watch.
        if !task.canCancel {
            snapshot.actions.removeAll { $0 == .cancel }
        }
        return snapshot
    }

    /// Maximum length of an approval body that can be read in full on Apple Watch.
    static let maxWatchReadableApprovalLength = 220

    /// Returns true only when the full approval text is non-empty, short enough to
    /// read completely on Watch, free of truncation ellipses, and free of control chars.
    static func isReadableInFullOnWatch(_ text: String?) -> Bool {
        guard let text else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= maxWatchReadableApprovalLength,
              !trimmed.contains("..."),
              !trimmed.contains("…") else {
            return false
        }
        for scalar in trimmed.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar),
               scalar != "\n" && scalar != "\r" && scalar != "\t" {
                return false
            }
        }
        return true
    }

    static func allowsRemoteApprovalOnWatch(_ remote: WatchRemotePendingDecision) -> Bool {
        guard case .approval = remote.kind else { return false }
        guard remote.riskLevel != .high,
              !remote.localApprovalOnly,
              remote.isBodyComplete else {
            return false
        }
        return isReadableInFullOnWatch(remote.body)
    }

    static func remoteDecision(
        from remote: WatchRemotePendingDecision,
        languageCode: String? = nil
    ) -> WatchDecision {
        switch remote.kind {
        case .approval:
            let blocksApproval = remote.riskLevel == .high || remote.localApprovalOnly
            let allowsWatchApproval = allowsRemoteApprovalOnWatch(remote)
            let displayBody: String
            if allowsWatchApproval || blocksApproval {
                displayBody = remote.body
            } else {
                displayBody = localized(
                    "内容无法在手表完整显示，请去 iPhone 处理。",
                    languageCode: languageCode
                )
            }
            return approvalDecision(
                id: remote.id,
                title: remote.title,
                body: displayBody,
                risk: blocksApproval ? .high : remote.riskLevel,
                allowsWatchApproval: allowsWatchApproval,
                localApprovalOnly: blocksApproval,
                origin: remote.origin,
                languageCode: languageCode
            )
        case .askUser(let options):
            var decision = askUserDecision(
                from: WatchAskUserRequest(
                    id: remote.id,
                    question: remote.body,
                    options: options
                ),
                languageCode: languageCode
            )
            decision.origin = remote.origin
            return decision
        }
    }

    /// Builds a minimal, Watch-safe list of agents (active/waiting local runs,
    /// Cloud/Mac remote tasks, and recent local sessions). L3 approval payloads
    /// and credentials are never included.
    static func buildAgentSummaries(
        localSnapshot: WatchTaskSnapshot?,
        localApprovalPrompt: ChatToolApprovalPrompt? = nil,
        localTitle: String? = nil,
        remoteTasks: [WatchRemoteTaskProjection],
        recentConversations: [WatchRecentConversation],
        assistantName: String,
        languageCode: String? = nil,
        maxCount: Int = 8
    ) -> [WatchAgentSummary] {
        var agents: [WatchAgentSummary] = []
        var coveredLocalConversations = Set<String>()
        var seenIds = Set<String>()

        if let local = localSnapshot, local.isActive {
            let status: WatchAgentStatus = switch local.phase {
            case "waitingForUser": .waiting
            case "running", "reconnecting": .working
            case "failed": .failed
            default: local.decision != nil ? .waiting : .idle
            }
            let name = WatchTaskText.singleLine(localTitle, maxLength: 40)
                ?? WatchTaskText.singleLine(local.headline, maxLength: 40)
                ?? assistantName
            var agentDecision: WatchDecision?
            var requiresPhone = false
            var excerpt: String

            if let decision = local.decision {
                if decision.type == .approval {
                    let promptAllows = localApprovalPrompt.map { allowsApprovalOnWatch($0) } ?? decision.canApproveOnWatch
                    if decision.blocksWatchApproval {
                        // Never transmit L3 approval payloads in the agent overview.
                        agentDecision = nil
                        requiresPhone = true
                        excerpt = localized("高危操作，请去 iPhone 处理", languageCode: languageCode)
                    } else if !decision.canApproveOnWatch || !promptAllows {
                        agentDecision = nil
                        requiresPhone = true
                        excerpt = localized("内容无法在手表完整显示，请去 iPhone 处理。", languageCode: languageCode)
                    } else {
                        agentDecision = decision
                        excerpt = decision.body
                    }
                } else if isPhoneOnlyDecision(decision) {
                    agentDecision = nil
                    requiresPhone = true
                    excerpt = decision.body
                } else {
                    agentDecision = decision
                    excerpt = WatchTaskText.clipped(decision.body, maxLength: 160) ?? decision.body
                }
            } else {
                excerpt = WatchTaskText.clipped(local.summary ?? local.detail, maxLength: 160)
                    ?? localized("点按查看详情", languageCode: languageCode)
            }

            let id = local.conversationId.map { "local:\($0.lowercased())" } ?? "local:run:\(local.runId)"
            if let convId = local.conversationId?.lowercased(), !convId.isEmpty {
                coveredLocalConversations.insert(convId)
            }
            if seenIds.insert(id).inserted {
                agents.append(WatchAgentSummary(
                    id: id,
                    name: name,
                    origin: .local,
                    status: status,
                    updatedAt: local.updatedAt,
                    excerpt: excerpt,
                    runId: local.runId,
                    conversationId: local.conversationId,
                    workItemId: nil,
                    decision: agentDecision,
                    requiresPhoneAction: requiresPhone ? true : nil,
                    canReply: !requiresPhone
                ))
            }
        }

        for task in remoteTasks {
            let status: WatchAgentStatus = switch task.phase {
            case "waitingForUser": .waiting
            case "running", "reconnecting": task.needsAttention ? .waiting : .working
            case "failed": .failed
            default: task.decision != nil ? .waiting : .idle
            }
            let name = WatchTaskText.singleLine(task.headline, maxLength: 40)
                ?? WatchTaskText.singleLine(task.hostName, maxLength: 40)
                ?? task.origin.localizedTitle(languageCode: languageCode)
            var agentDecision: WatchDecision?
            var requiresPhone = false
            var excerpt: String

            if let remotePending = task.decision {
                switch remotePending.kind {
                case .approval:
                    let isL3 = remotePending.riskLevel == .high || remotePending.localApprovalOnly
                    if isL3 {
                        // L3 approvals are never transmitted to Watch in the agent list.
                        agentDecision = nil
                        requiresPhone = true
                        excerpt = localized("高危操作，请去 iPhone 处理", languageCode: languageCode)
                    } else if !allowsRemoteApprovalOnWatch(remotePending) {
                        agentDecision = nil
                        requiresPhone = true
                        excerpt = localized("内容无法在手表完整显示，请去 iPhone 处理。", languageCode: languageCode)
                    } else {
                        let built = remoteDecision(from: remotePending, languageCode: languageCode)
                        agentDecision = built
                        excerpt = built.body
                    }
                case .askUser:
                    let built = remoteDecision(from: remotePending, languageCode: languageCode)
                    agentDecision = built
                    excerpt = WatchTaskText.clipped(built.body, maxLength: 160) ?? task.detail ?? ""
                }
            } else {
                excerpt = WatchTaskText.clipped(task.summary ?? task.detail, maxLength: 160)
                    ?? localized("点按口述回复", languageCode: languageCode)
            }

            let id = task.runId
            if seenIds.insert(id).inserted {
                agents.append(WatchAgentSummary(
                    id: id,
                    name: name,
                    origin: task.origin,
                    status: status,
                    updatedAt: task.updatedAt,
                    excerpt: excerpt,
                    runId: task.runId,
                    conversationId: task.conversationId,
                    workItemId: task.workItemId,
                    decision: agentDecision,
                    requiresPhoneAction: requiresPhone ? true : nil,
                    canReply: !requiresPhone
                ))
            }
        }

        for conv in recentConversations {
            let normalizedConv = conv.id.lowercased()
            guard !coveredLocalConversations.contains(normalizedConv) else { continue }
            let id = "local:\(normalizedConv)"
            guard seenIds.insert(id).inserted else { continue }
            let name = WatchTaskText.singleLine(conv.title, maxLength: 40) ?? assistantName
            let excerpt = WatchTaskText.clipped(conv.preview, maxLength: 160)
                ?? localized("点按口述回复", languageCode: languageCode)
            agents.append(WatchAgentSummary(
                id: id,
                name: name,
                origin: .local,
                status: .idle,
                updatedAt: conv.updatedAt,
                excerpt: excerpt,
                runId: conv.runId,
                conversationId: conv.id,
                workItemId: nil,
                decision: nil,
                requiresPhoneAction: nil,
                canReply: true
            ))
        }

        agents.sort { lhs, rhs in
            if lhs.status.sortPriority != rhs.status.sortPriority {
                return lhs.status.sortPriority < rhs.status.sortPriority
            }
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.id < rhs.id
        }

        return Array(agents.prefix(maxCount))
    }

    static func decision(
        from prompt: ChatToolApprovalPrompt,
        languageCode: String? = nil
    ) -> WatchDecision {
        switch prompt {
        case .memory(let request):
            return approvalDecision(
                id: request.id,
                title: request.title,
                body: body(
                    primary: request.contentPreview,
                    fallback: request.reason,
                    chips: [request.action, request.scope, request.kind].compactMap { $0 },
                    languageCode: languageCode
                ),
                risk: .medium,
                languageCode: languageCode
            )
        case .search(let request):
            let allowsApproval = allowsApprovalOnWatch(prompt)
            return approvalDecision(
                id: request.id,
                title: request.title,
                body: allowsApproval
                    ? searchApprovalBody(request, languageCode: languageCode)
                    : localized(
                        "目标、服务或发送内容无法在手表完整显示，请在 iPhone 查看。",
                        languageCode: languageCode
                    ),
                risk: .medium,
                allowsWatchApproval: allowsApproval,
                languageCode: languageCode
            )
        case .webMount(let request):
            return approvalDecision(
                id: request.id,
                title: request.title,
                body: body(
                    primary: "\(request.siteName) · \(request.host)",
                    fallback: request.reason,
                    chips: [request.toolName],
                    languageCode: languageCode
                ),
                risk: .high,
                languageCode: languageCode
            )
        case .workspace(let request):
            return approvalDecision(
                id: request.id,
                title: request.title,
                body: body(
                    primary: request.target,
                    fallback: request.reason,
                    chips: [request.action, request.toolName],
                    languageCode: languageCode
                ),
                risk: request.isWrite ? .high : .medium,
                languageCode: languageCode
            )
        case .ish(let request):
            return approvalDecision(
                id: request.id,
                title: request.title,
                body: body(
                    primary: request.commandPreview,
                    fallback: request.reason,
                    chips: [request.mode.rawValue, request.filename],
                    languageCode: languageCode
                ),
                risk: .high,
                languageCode: languageCode
            )
        case .mcp(let request):
            let decisionBody: String
            if let preview = request.skillImportPreview {
                decisionBody = skillImportBody(preview, languageCode: languageCode)
            } else if let preview = request.soulImportPreview {
                decisionBody = body(
                    primary: "\(String(preview.baseHash.prefix(10))) → \(String(preview.candidateHash.prefix(10)))",
                    fallback: preview.afterSummary,
                    chips: ["SOUL.md", "\(preview.changedLineCount) 行"],
                    languageCode: languageCode
                )
            } else if let preview = request.mcpImportPreview {
                decisionBody = body(
                    primary: "\(preview.skillName) · \(preview.servers.count) 个服务",
                    fallback: preview.servers.map(\.name).joined(separator: "、"),
                    chips: preview.servers.prefix(3).map(\.name),
                    languageCode: languageCode
                )
            } else {
                decisionBody = body(
                    primary: "\(request.serverName).\(request.toolName)",
                    fallback: request.reason,
                    chips: [WatchTaskText.singleLine(request.argumentsPreview, maxLength: 80)].compactMap { $0 },
                    languageCode: languageCode
                )
            }
            return approvalDecision(
                id: request.id,
                title: request.title,
                body: decisionBody,
                risk: .high,
                languageCode: languageCode
            )
        case .council(let request):
            return approvalDecision(
                id: request.id,
                title: request.title,
                body: body(
                    primary: request.objectivePreview,
                    fallback: request.reason,
                    chips: request.maxSeats.map {
                        [localized("席位", languageCode: languageCode) + " \($0)"]
                    } ?? [],
                    languageCode: languageCode
                ),
                risk: .medium,
                languageCode: languageCode
            )
        case .askUser(let request):
            return askUserDecision(
                from: WatchAskUserRequest(
                    id: request.id,
                    question: request.question,
                    options: request.options
                ),
                languageCode: languageCode
            )
        case .recipe(let request):
            // Wave B2: recipe 审批（mutation step / recipe_import）。
            let decisionBody: String
            switch request.payload {
            case .step(let payload):
                decisionBody = body(
                    primary: "\(localized("步骤", languageCode: languageCode)) \(payload.stepId) → \(payload.tool)",
                    fallback: request.reason,
                    chips: [request.recipeName, "v\(request.recipeVersion)"],
                    languageCode: languageCode
                )
            case .pluginInvocation(let payload):
                decisionBody = body(
                    primary: payload.toolId,
                    fallback: request.reason,
                    chips: [request.recipeName, "v\(request.recipeVersion)", payload.handler],
                    languageCode: languageCode
                )
            case .recipeImport(let payload):
                decisionBody = body(
                    primary: payload.description,
                    fallback: request.reason,
                    chips: [
                        request.recipeName,
                        "v\(request.recipeVersion)",
                        payload.mutationKind == .new
                            ? localized("新建", languageCode: languageCode)
                            : localized("更新", languageCode: languageCode),
                    ],
                    languageCode: languageCode
                )
            }
            return approvalDecision(
                id: request.id,
                title: request.title,
                body: decisionBody,
                risk: .high,
                languageCode: languageCode
            )
        }
    }

    /// Hard gate shared by the Watch snapshot projection and the phone-side
    /// resolver. Only a complete, read-only search/web-read request can be
    /// approved on the Watch. Callers on the phone must repeat this check
    /// immediately before resolving the approval; hiding a button is not a
    /// security boundary.
    static func allowsApprovalOnWatch(_ prompt: ChatToolApprovalPrompt) -> Bool {
        guard case .search(let request) = prompt else { return false }
        return completeSearchApprovalDetails(for: request) != nil
    }

    /// A durable side-effect result can survive a process death without an
    /// authoritative answer. The Watch may only hand the user back to the
    /// original iPhone conversation in that state; it must not expose a
    /// cancel/approve/retry affordance that could be mistaken for a decision.
    static func outcomeUnknownDecision(
        id: String,
        languageCode: String? = nil
    ) -> WatchDecision {
        WatchDecision(
            id: id,
            type: .voiceReply,
            title: localized("结果待核实", languageCode: languageCode),
            body: localized(
                "操作结果尚未确认，请在原 iPhone 对话中核实。",
                languageCode: languageCode
            ),
            options: [
                WatchDecisionOption(
                    id: "open-phone",
                    title: localized("在 iPhone 核实", languageCode: languageCode),
                    style: .openOnPhone
                )
            ],
            riskLevel: .high,
            allowsVoice: false
        )
    }

    static func isPhoneOnlyDecision(_ decision: WatchDecision?) -> Bool {
        guard let decision,
              !decision.allowsVoice,
              decision.options.count == 1,
              decision.options.first?.style == .openOnPhone else {
            return false
        }
        return true
    }

    static func askUserDecision(
        from request: WatchAskUserRequest,
        languageCode: String? = nil
    ) -> WatchDecision {
        let question = request.question
        let questionIsComplete = !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && question.count <= 2_000
        let optionsAreComplete = request.options.count <= 6
            && request.options.allSatisfy { option in
                option.count <= 500
            }
        let isComplete = questionIsComplete && optionsAreComplete
        let options = isComplete
            ? request.options.enumerated().map { index, title in
                WatchDecisionOption(
                    id: "choice-\(index)",
                    title: title,
                    style: .choice
                )
            }
            : []
        var allOptions = Array(options)
        allOptions.append(
            WatchDecisionOption(
                id: "skip",
                title: localized("跳过", languageCode: languageCode),
                style: .deny
            )
        )
        if isComplete {
            allOptions.append(
                WatchDecisionOption(
                    id: "dictate",
                    title: localized("语音回答", languageCode: languageCode),
                    style: .dictate
                )
            )
        }
        allOptions.append(
            WatchDecisionOption(
                id: "open-phone",
                title: localized("在 iPhone 回答", languageCode: languageCode),
                style: .openOnPhone
            )
        )

        return WatchDecision(
            id: request.id,
            type: isComplete && options.isEmpty ? .voiceReply : .askUser,
            title: localized("需要你的回答", languageCode: languageCode),
            body: isComplete
                ? question
                : localized("问题无法在手表完整显示，请在 iPhone 回答。", languageCode: languageCode),
            options: allOptions,
            riskLevel: .low,
            allowsVoice: isComplete
        )
    }

    private static func approvalDecision(
        id: String,
        title: String,
        body: String,
        risk: WatchRiskLevel,
        allowsWatchApproval: Bool = false,
        localApprovalOnly: Bool = false,
        origin: WatchExecutionOrigin? = nil,
        languageCode: String?
    ) -> WatchDecision {
        let effectiveLocalOnly = localApprovalOnly || risk == .high
        let effectiveAllowsWatchApproval = allowsWatchApproval && !effectiveLocalOnly
        var options = [
            WatchDecisionOption(
                id: "deny",
                title: localized("拒绝", languageCode: languageCode),
                style: .deny
            )
        ]
        if effectiveAllowsWatchApproval {
            options.append(
                WatchDecisionOption(
                    id: "approve",
                    title: localized("允许", languageCode: languageCode),
                    style: .approve
                )
            )
        }
        let openTitle: String
        if !effectiveAllowsWatchApproval {
            openTitle = localized("去 iPhone 处理", languageCode: languageCode)
        } else {
            openTitle = localized("在 iPhone 查看", languageCode: languageCode)
        }
        options.append(
            WatchDecisionOption(
                id: "open-phone",
                title: openTitle,
                style: .openOnPhone
            )
        )

        return WatchDecision(
            id: id,
            type: .approval,
            title: WatchTaskText.singleLine(
                localizedApprovalTitle(title, languageCode: languageCode),
                maxLength: 40
            )
                ?? localized("等待确认", languageCode: languageCode),
            body: body,
            options: options,
            riskLevel: risk,
            allowsVoice: false,
            localApprovalOnly: effectiveLocalOnly,
            origin: origin
        )
    }

    private static func completeSearchApprovalDetails(
        for request: SearchToolApprovalRequest
    ) -> (target: String, providerName: String, providerType: String)? {
        guard request.toolName == "search_web" || request.toolName == "scrape_web" else {
            return nil
        }
        guard let target = completeDisplayValue(request.target, maxLength: 180),
              let providerName = completeDisplayValue(request.providerName, maxLength: 80),
              let providerType = completeDisplayValue(request.providerType, maxLength: 80) else {
            return nil
        }

        // `none` is the failover marker used when no search service is
        // configured. It is a valid diagnostic value, not an executable
        // service that can be approved on the Watch.
        guard providerType.caseInsensitiveCompare("none") != .orderedSame,
              providerName.caseInsensitiveCompare("没有可用搜索服务") != .orderedSame else {
            return nil
        }

        if request.toolName == "scrape_web" {
            // Reuse the execution parser so the Watch gate cannot approve a
            // URL that the phone would later reject (credentials, loopback,
            // private hosts, and unsupported schemes).
            guard (try? IOSSearchExecutor.allowedPublicHTTPURL(from: target)) != nil else {
                return nil
            }
        }

        return (target, providerName, providerType)
    }

    private static func completeDisplayValue(_ value: String, maxLength: Int) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= maxLength,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil,
              !trimmed.contains("..."),
              !trimmed.contains("…") else {
            return nil
        }
        return trimmed
    }

    private static func searchApprovalBody(
        _ request: SearchToolApprovalRequest,
        languageCode: String?
    ) -> String {
        guard let details = completeSearchApprovalDetails(for: request) else {
            return localized(
                "目标、服务或发送内容无法在手表完整显示，请在 iPhone 查看。",
                languageCode: languageCode
            )
        }
        let targetLabel = request.toolName == "scrape_web"
            ? localized("目标地址", languageCode: languageCode)
            : localized("发送内容", languageCode: languageCode)
        return [
            "\(targetLabel)：\(details.target)",
            "\(localized("服务", languageCode: languageCode))：\(details.providerName)",
            "\(localized("服务类型", languageCode: languageCode))：\(details.providerType)",
        ].joined(separator: "\n")
    }

    private static func localizedApprovalTitle(_ title: String, languageCode: String?) -> String {
        switch title {
        case "保存记忆", "更新记忆", "删除记忆", "修改记忆",
             "在本地 WebMount 完成后继续", "清除 WebMount Session", "执行 WebMount 前台动作",
             "修改 Workspace", "读取 Workspace", "读取网页", "执行网络搜索",
             "交接到 iSH", "执行内置 iSH", "执行 Remote SSH",
             "启动 Remote SSH 作业", "停止 Remote SSH 作业",
             "启动内置 iSH 作业", "停止内置 iSH 作业",
             "更新核心指令", "导入技能", "导入 MCP", "试穿主题", "确认扩展操作",
             "执行 MCP 工具", "启动模型议会", "调度子代理", "执行 Recipe 步骤", "导入 Recipe":
            return localized(title, languageCode: languageCode)
        default:
            return title
        }
    }

    private static func body(
        primary: String?,
        fallback: String,
        chips: [String],
        languageCode: String?
    ) -> String {
        let primaryLine = WatchTaskText.singleLine(primary, maxLength: 120)
        let fallbackLine = WatchTaskText.singleLine(fallback, maxLength: 120)
        let chipLine = WatchTaskText.singleLine(
            chips
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " · "),
            maxLength: 80
        )
        return [primaryLine, chipLine, fallbackLine]
            .compactMap { $0 }
            .first ?? localized("需要你在手表上确认这一步。", languageCode: languageCode)
    }

    private static func skillImportBody(
        _ preview: McpSkillImportPreview,
        languageCode: String?
    ) -> String {
        let action = preview.mutationKind == .new
            ? localized("新建", languageCode: languageCode)
            : localized("更新", languageCode: languageCode)
        let skillName = WatchTaskText.singleLine(preview.skillName, maxLength: 28)
            ?? localized("未命名 Skill", languageCode: languageCode)
        let baseHash = preview.baseHash.map { String($0.prefix(8)) }
            ?? localized("无", languageCode: languageCode)
        let candidateHash = String(preview.candidateHash.prefix(8))
        let changedFiles = localized(
            "文件变更（%lld 个文件）",
            defaultValue: "\(preview.changedFiles.count) 处变更",
            languageCode: languageCode,
            arguments: [Int64(preview.changedFiles.count)]
        )
        return "\(action) \(skillName) · \(changedFiles) · \(baseHash)→\(candidateHash)"
    }

    private static func localized(
        _ key: String,
        defaultValue: String? = nil,
        languageCode: String?,
        arguments: [CVarArg] = []
    ) -> String {
        guard let languageCode else { return defaultValue ?? key }
        if arguments.isEmpty {
            return WatchTaskLocalization.string(
                key,
                defaultValue: defaultValue ?? key,
                languageCode: languageCode
            )
        }
        return WatchTaskLocalization.formatted(
            key,
            defaultValue: defaultValue ?? key,
            arguments: arguments,
            languageCode: languageCode
        )
    }
}

struct WatchAskUserRequest: Equatable, Sendable {
    let id: String
    let question: String
    let options: [String]
}

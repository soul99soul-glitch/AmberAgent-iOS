import Foundation
@preconcurrency import Shared

// MARK: - 1. Verbal Approval & ask_user Decision Matching

/// Snapshot of a pending interactive gate (tool approval or `ask_user` question)
/// observed from `ChatConversationRunState` while a voice call is active.
enum VoicePendingInteraction: Equatable, Sendable {
    case approval(Approval)
    case askUser(AskUser)

    struct Approval: Equatable, Sendable {
        let id: String
        let category: ChatRunApprovalSession.Category
        let title: String
        let summary: String
        let isHighRisk: Bool
        let allowsVerbalApprove: Bool
        let requestRunId: String?
        let crossDeviceApprovalId: String?

        init(
            id: String,
            category: ChatRunApprovalSession.Category,
            title: String,
            summary: String,
            isHighRisk: Bool,
            allowsVerbalApprove: Bool,
            requestRunId: String?,
            crossDeviceApprovalId: String? = nil
        ) {
            self.id = id
            self.category = category
            self.title = title
            self.summary = summary
            self.isHighRisk = isHighRisk
            self.allowsVerbalApprove = allowsVerbalApprove
            self.requestRunId = requestRunId
            self.crossDeviceApprovalId = crossDeviceApprovalId
        }
    }

    struct AskUser: Equatable, Sendable {
        let id: String
        let question: String
        let options: [String]
        let crossDeviceApprovalId: String?

        init(
            id: String,
            question: String,
            options: [String],
            crossDeviceApprovalId: String? = nil
        ) {
            self.id = id
            self.question = question
            self.options = options
            self.crossDeviceApprovalId = crossDeviceApprovalId
        }
    }

    var crossDeviceApprovalId: String? {
        switch self {
        case .approval(let item): return item.crossDeviceApprovalId
        case .askUser(let item): return item.crossDeviceApprovalId
        }
    }

    static func fromCrossDevice(_ item: IOSPendingApprovalItem) -> VoicePendingInteraction {
        if item.isAskUser {
            return .askUser(AskUser(
                id: item.sourceKey,
                question: item.question ?? item.detail,
                options: item.options ?? [],
                crossDeviceApprovalId: item.sourceKey
            ))
        }
        let highRisk = item.isHighRiskOrL3
        return .approval(Approval(
            id: item.sourceKey,
            category: .mcp,
            title: item.displayToolName,
            summary: item.displayDetail,
            isHighRisk: highRisk,
            allowsVerbalApprove: !item.requiresLocalApproval && !highRisk,
            requestRunId: nil,
            crossDeviceApprovalId: item.sourceKey
        ))
    }

    var id: String {
        switch self {
        case .approval(let item): return "approval:\(item.category):\(item.id)"
        case .askUser(let item): return "askUser:\(item.id)"
        }
    }

    var shortBannerLabel: String {
        switch self {
        case .approval(let item):
            return item.isHighRisk ? "待确认（高风险）：\(item.title)" : "待确认：\(item.title)"
        case .askUser(let item):
            let clipped = String(item.question.prefix(36))
            return "待回答：\(clipped)"
        }
    }

    /// Concise spoken prompt injected into realtime sideband or spoken by cascaded TTS.
    func spokenAnnouncementPrompt() -> String {
        switch self {
        case .approval(let item):
            let title = VoiceMilestoneThrottle.isInternal(item.title) ? "这项操作" : item.title
            let detail = item.summary.isEmpty || VoiceMilestoneThrottle.isInternal(item.summary)
                ? title : "\(title)（\(item.summary)）"
            if !item.allowsVerbalApprove {
                return "当前有一项需要你在屏幕上手动处理的安全确认：\(detail)。口头无法直接批准，你可以说“拒绝”取消，或者在屏幕上查看确认。"
            }
            if item.isHighRisk {
                return "现在需要你确认一项高风险操作：\(detail)。为安全起见，请明确说“确认执行”来批准，或者说“拒绝”取消，也可以直接在屏幕上点。"
            }
            return "现在需要你确认一下：\(detail)。同意的话直接说“好的”或“批准”，不同意说“拒绝”。"
        case .askUser(let item):
            let cleanQuestion = VoiceDualTrackFormatter.stripFormatting(item.question)
            if item.options.isEmpty {
                return "有个问题需要你确认：\(cleanQuestion)。你可以直接口头回答。"
            }
            let renderedOptions = item.options.prefix(5).enumerated().map { idx, opt in
                "第\(idx + 1)项，\(VoiceDualTrackFormatter.stripFormatting(opt))"
            }.joined(separator: "；")
            return "有个问题需要你选一下：\(cleanQuestion)。选项有：\(renderedOptions)。你可以直接说选第几项，或者直接说出你的想法。"
        }
    }

    /// Resolves the highest-priority pending gate from a conversation state.
    @MainActor
    static func extract(from state: ChatConversationRunState) -> VoicePendingInteraction? {
        if let ask = state.pendingAskUser {
            return .askUser(AskUser(
                id: ask.id,
                question: ask.question,
                options: ask.options
            ))
        }
        if let mcp = state.pendingMcpApproval {
            let highRisk = mcp.isHighRiskLocalMutation
                || mcp.isDestructiveAppleAction
                || mcp.isDestructiveLocalMutation
                || mcp.skillImportPreview != nil
                || mcp.soulImportPreview != nil
                || mcp.mcpImportPreview != nil
                || mcp.themePackPreview != nil
                || (!mcp.isAppleCapability && mcp.serverName != "local")
            let detail = mcp.displayToolName
            return .approval(Approval(
                id: mcp.id,
                category: .mcp,
                title: mcp.title,
                summary: detail,
                isHighRisk: highRisk,
                allowsVerbalApprove: mcp.toolName != "phone_act",
                requestRunId: nil
            ))
        }
        if let ish = state.pendingIshHandoffApproval {
            let highRisk = !ish.allowsApprove
                || ish.requiresForegroundApproval
                || ish.mode != .handoff
            let preview = String(ish.commandPreview.trimmingCharacters(in: .whitespacesAndNewlines).prefix(48))
            return .approval(Approval(
                id: ish.id,
                category: .ish,
                title: ish.title,
                summary: preview,
                isHighRisk: highRisk,
                allowsVerbalApprove: ish.allowsApprove && !ish.requiresForegroundApproval,
                requestRunId: ish.runId
            ))
        }
        if let workspace = state.pendingWorkspaceApproval {
            return .approval(Approval(
                id: workspace.id,
                category: .workspace,
                title: workspace.title,
                summary: String(workspace.target.prefix(48)),
                isHighRisk: workspace.isWrite,
                allowsVerbalApprove: true,
                requestRunId: nil
            ))
        }
        if let webMount = state.pendingWebMountApproval {
            let highRisk = webMount.requiresHumanHandoff || webMount.toolName == "wm_clear_session"
            return .approval(Approval(
                id: webMount.id,
                category: .webMount,
                title: webMount.title,
                summary: webMount.siteName.isEmpty ? webMount.host : webMount.siteName,
                isHighRisk: highRisk,
                allowsVerbalApprove: !webMount.requiresHumanHandoff,
                requestRunId: webMount.runId
            ))
        }
        if let memory = state.pendingMemoryApproval {
            let highRisk = memory.action == "delete" || memory.action == "remove"
            let preview = String((memory.contentPreview ?? "").prefix(48))
            return .approval(Approval(
                id: memory.id,
                category: .memory,
                title: memory.title,
                summary: preview,
                isHighRisk: highRisk,
                allowsVerbalApprove: true,
                requestRunId: nil
            ))
        }
        if let search = state.pendingSearchApproval {
            return .approval(Approval(
                id: search.id,
                category: .search,
                title: search.title,
                summary: String(search.target.prefix(48)),
                isHighRisk: false,
                allowsVerbalApprove: true,
                requestRunId: nil
            ))
        }
        if let recipe = state.pendingRecipeApproval {
            let recipeDetail = recipe.recipeName.isEmpty ? recipe.reason : recipe.recipeName
            return .approval(Approval(
                id: recipe.id,
                category: .recipe,
                title: recipe.title,
                summary: String(recipeDetail.prefix(48)),
                isHighRisk: true,
                allowsVerbalApprove: true,
                requestRunId: nil
            ))
        }
        if let council = state.pendingCouncilApproval {
            return .approval(Approval(
                id: council.id,
                category: .council,
                title: council.title,
                summary: String(council.objectivePreview.prefix(48)),
                isHighRisk: false,
                allowsVerbalApprove: true,
                requestRunId: nil
            ))
        }
        return nil
    }
}

/// Pure, high-confidence verbal matcher for tool approvals and `ask_user` prompts.
/// Never auto-approves ambiguous utterances or high-risk destructive mutations without
/// explicit confirmation.
enum VoiceInteractiveDecisionMatcher {
    enum MatchResult: Equatable, Sendable {
        case approve
        case deny
        /// High-risk approval received an initial soft/normal "yes" and requires explicit second confirmation.
        case needsHighRiskSecondConfirmation(reprompt: String)
        /// Approval cannot be verbally granted (e.g. foreground-only host key trust).
        case requiresScreenApproval(notice: String)
        /// Matched option index (0-based) and canonical option text for `ask_user`.
        case selectOption(index: Int, value: String)
        /// Freeform answer text for `ask_user`.
        case freeformAnswer(String)
        /// Utterance was ambiguous, hesitant, or unrelated; reprompt verbally without mutating state.
        case ambiguous(reprompt: String)
    }

    private static let hesitationTokens: [String] = [
        "等等", "等一下", "先等等", "我想想", "让我想想", "不太确定", "不确定", "不一定", "还没决定",
        "再看看", "我看一眼", "犹豫", "说不准", "可能吧", "也许", "大概", "差不多吧",
        "wait", "hold on", "let me think", "not sure", "maybe", "hmm"
    ]

    private static let denyExactTokens: Set<String> = [
        "拒绝", "不同意", "不批准", "不允许", "不行", "不要", "别", "别执行",
        "别做", "别删", "别改", "取消", "算了", "不用了", "停止", "先别",
        "跳过", "不选", "否", "no", "nope", "deny", "reject", "cancel", "stop", "skip"
    ]

    private static let denySubstrings: [String] = [
        "拒绝", "不同意", "不批准", "不允许", "不要执行", "别执行", "别删", "不要删",
        "取消这个", "取消操作", "先别做", "先别改", "先别发", "先别执行", "算了别",
        "do not", "don't", "reject", "deny", "cancel it"
    ]

    private static let approveExactTokens: Set<String> = [
        "同意", "批准", "允许", "确认", "确定", "好的", "好", "好呀", "好啊", "好嘞",
        "可以", "行", "行吧", "没问题", "执行", "执行吧", "继续", "通过", "准了",
        "批准吧", "同意吧", "允许吧", "确认吧", "继续吧", "帮我执行", "好的 批准吧",
        "yes", "yep", "yeah", "approve", "approved", "allow", "confirm", "confirmed", "ok", "okay", "go ahead"
    ]

    private static let strongHighRiskConfirmPhrases: Set<String> = [
        "确认执行", "确定执行", "确认批准", "确定批准", "确认删除", "确定删除",
        "确认修改", "确定修改", "我确认执行", "我确认删除", "我确认修改", "确认继续", "明确同意", "确认操作",
        "confirm execute", "confirm approval", "confirm delete", "i confirm"
    ]

    static func match(
        utterance rawUtterance: String,
        interaction: VoicePendingInteraction,
        awaitingHighRiskConfirmation: Bool = false
    ) -> MatchResult {
        let normalized = normalize(rawUtterance)
        guard !normalized.isEmpty else {
            return .ambiguous(reprompt: "我没太听清，请再说一次你的决定。")
        }

        switch interaction {
        case .approval(let approval):
            return matchApproval(
                normalized: normalized,
                raw: rawUtterance.trimmingCharacters(in: .whitespacesAndNewlines),
                approval: approval,
                awaitingHighRiskConfirmation: awaitingHighRiskConfirmation
            )
        case .askUser(let ask):
            return matchAskUser(
                normalized: normalized,
                raw: rawUtterance.trimmingCharacters(in: .whitespacesAndNewlines),
                ask: ask
            )
        }
    }

    private static func matchApproval(
        normalized: String,
        raw: String,
        approval: VoicePendingInteraction.Approval,
        awaitingHighRiskConfirmation: Bool
    ) -> MatchResult {
        if isHesitationOrQuestion(normalized: normalized, raw: raw) {
            return .ambiguous(reprompt: "你听起来还在考虑，我先不执行「\(approval.title)」。决定好了直接说“同意”或“拒绝”，也可以在屏幕上确认。")
        }
        if isExplicitDeny(normalized) {
            return .deny
        }

        // 3. Check explicit strong confirmation vs ordinary approval.
        let isStrongConfirm = strongHighRiskConfirmPhrases.contains(normalized)
        let isOrdinaryApprove = isStrongConfirm || approveExactTokens.contains(normalized)

        guard isOrdinaryApprove else {
            return .ambiguous(reprompt: "刚才这句不太确定是同意还是拒绝。关于「\(approval.title)」，请直接说“批准”或“拒绝”。")
        }

        // 4. Foreground-only approvals can never be granted verbally.
        guard approval.allowsVerbalApprove else {
            return .requiresScreenApproval(notice: "「\(approval.title)」涉及敏感安全验证，无法通过口头批准，请在屏幕上查看并手动确认，或者说“拒绝”取消。")
        }

        // 5. High-risk safety red line: never approve on a single casual "好/可以";
        // require explicit strong phrase OR second-pass confirmation after verbal repeat.
        if approval.isHighRisk {
            if isStrongConfirm {
                return .approve
            }
            if awaitingHighRiskConfirmation {
                // Even on the second turn, require an explicit confirmation word (not a casual filler like "嗯").
                let explicitSecondTurnWords: Set<String> = [
                    "确认", "确定", "批准", "同意", "允许", "执行", "执行吧", "确认执行",
                    "yes", "confirm", "approve"
                ]
                if explicitSecondTurnWords.contains(normalized) {
                    return .approve
                }
            }
            let detail = approval.summary.isEmpty ? approval.title : "\(approval.title)（\(approval.summary)）"
            return .needsHighRiskSecondConfirmation(
                reprompt: "再跟你确认一次，\(detail) 属于高风险操作。确认要执行的话请明确说“确认执行”，或者说“拒绝”取消。"
            )
        }

        return .approve
    }

    private static func matchAskUser(
        normalized: String,
        raw: String,
        ask: VoicePendingInteraction.AskUser
    ) -> MatchResult {
        if isHesitationOrQuestion(normalized: normalized, raw: raw) {
            return .ambiguous(reprompt: "不着急，想好了直接告诉我你的选择。")
        }

        if !ask.options.isEmpty {
            var choice = normalized
            if choice.hasSuffix("吧") { choice.removeLast() }
            if let index = matchOptionIndex(normalized: choice), ask.options.indices.contains(index) {
                return .selectOption(index: index, value: ask.options[index])
            }

            if let prefix = ["我选", "就选", "选择", "我想选", "选", "就", "i choose "].first(where: { choice.hasPrefix($0) }) {
                choice = choice.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            }
            if let index = matchOptionIndex(normalized: choice), ask.options.indices.contains(index) {
                return .selectOption(index: index, value: ask.options[index])
            }
            let labels = ask.options.map(normalize)
            let exactMatches = labels.indices.filter { labels[$0] == choice }
            if exactMatches.count == 1, let only = exactMatches.first {
                return .selectOption(index: only, value: ask.options[only])
            }
            if labels.contains(where: { !$0.isEmpty && (choice.contains($0) || $0.hasPrefix(choice)) })
                || choice.range(of: #"第[一二三四五六七八九十两0-9]|(?:^|\s)(?:\d+|[a-z]|first|second|third|fourth|fifth|option\b)(?:$|\s)"#, options: .regularExpression) != nil
                || normalized.hasPrefix("选") || normalized.hasPrefix("我选") {
                return .ambiguous(reprompt: "刚才没能确定你选哪一项，请直接说选第几项。")
            }
        }

        // Reject tiny meaningless fillers as freeform answers.
        let meaninglessFillers: Set<String> = ["嗯", "嗯嗯", "啊", "哦", "噢", "呃", "额", "um", "uh", "hmm"]
        if meaninglessFillers.contains(normalized) || normalized.count < 2 {
            return .ambiguous(reprompt: "我没听清你的回答，请具体说一下你的选择或想法。")
        }

        return .freeformAnswer(raw)
    }

    private static func isExplicitDeny(_ normalized: String) -> Bool {
        if denyExactTokens.contains(normalized) {
            return true
        }
        return denySubstrings.contains { normalized.hasPrefix($0) }
    }

    private static func isHesitationOrQuestion(normalized: String, raw: String) -> Bool {
        if raw.contains("?") || raw.contains("？") || normalized.hasSuffix("吗") || normalized.hasSuffix("么") {
            return true
        }
        return hesitationTokens.contains { normalized.contains($0) }
    }

    private static func matchOptionIndex(normalized: String) -> Int? {
        // The voice prompt reads out at most five options.
        let patterns: [(Int, [String])] = [
            (0, ["第一个", "第一项", "第一条", "第一", "第1个", "第1项", "第1", "选1", "选一", "选a", "选项1", "选项一", "选项a", "1", "a", "first", "option 1", "option a"]),
            (1, ["第二个", "第二项", "第二条", "第二", "第2个", "第2项", "第2", "选2", "选二", "选两", "选b", "选项2", "选项二", "选项b", "2", "b", "second", "option 2", "option b"]),
            (2, ["第三个", "第三项", "第三条", "第三", "第3个", "第3项", "第3", "选3", "选三", "选c", "选项3", "选项三", "选项c", "3", "c", "third", "option 3", "option c"]),
            (3, ["第四个", "第四项", "第四条", "第四", "第4个", "第4项", "第4", "选4", "选四", "选d", "选项4", "选项四", "选项d", "4", "d", "fourth", "option 4", "option d"]),
            (4, ["第五个", "第五项", "第五条", "第五", "第5个", "第5项", "第5", "选5", "选五", "选e", "选项5", "选项五", "选项e", "5", "e", "fifth", "option 5", "option e"]),
        ]

        return patterns.first { $0.1.contains(normalized) }?.0
    }

    private static func normalize(_ raw: String) -> String {
        let trimSet = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(.symbols)
        let stripped = raw
            .replacingOccurrences(of: #"[，。！？、；：""''（）\(\)\[\]【】,\.!?;:]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: trimSet)
            .lowercased()
        return stripped
    }
}

// MARK: - 2. Dual-Track Delivery Formatter (Spoken Summary + Screen Rich Content)

struct VoiceDualTrackResult: Equatable, Sendable {
    let spokenSummary: String
    let hasRichScreenContent: Bool
}

/// Keeps complete Markdown, code blocks, links, and structured lists in the main chat timeline
/// while distilling 1–2 natural spoken sentences for the voice channel.
enum VoiceDualTrackFormatter {
    static let defaultMaxSpokenChars = 130
    private static let bareURLPattern = #"(?i)(?:https?://|www\.)[^\s，。！？；：、<>()]+"#

    static func format(
        _ rawText: String,
        producedVisibleTimelineReply: Bool = true,
        speakFullProse: Bool = true,
        maxSpokenChars: Int = defaultMaxSpokenChars
    ) -> VoiceDualTrackResult {
        let trimmed = SpeechTextNormalizer.assistantReply(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return VoiceDualTrackResult(spokenSummary: "已完成处理。", hasRichScreenContent: false)
        }

        let lines = trimmed.components(separatedBy: .newlines)
        var fence = ChatStreamingMarkdownFenceState()
        let hasCodeBlock = lines.contains { fence.consumesCodeLine($0) }
        let hasURL = trimmed.range(of: bareURLPattern, options: .regularExpression) != nil
        let hasMarkdownLink = trimmed.range(of: #"\[[^\]]+\]\([^)]+\)"#, options: .regularExpression) != nil
        let hasMarkdownTable = trimmed.contains("|") && ChatStreamingMarkdownBlockParser.containsTable(in: trimmed)
        let hasHeading = trimmed.range(of: #"(?m)^ {0,3}#{1,6}\s+"#, options: .regularExpression) != nil
        let listLineCount = lines.filter { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return t.hasPrefix("- ") || t.hasPrefix("* ") || t.hasPrefix("+ ") || t.hasPrefix("• ")
                || t.range(of: #"^\d+[\.\)、]\s+"#, options: .regularExpression) != nil
        }.count
        let hasLongList = listLineCount >= 3

        let stripped = stripFormatting(trimmed)
        let hasRichContent = hasCodeBlock || hasURL || hasMarkdownLink || hasMarkdownTable || hasHeading || hasLongList
        let shouldCondenseLongProse = !speakFullProse && producedVisibleTimelineReply && stripped.count > maxSpokenChars
        let needsSummary = hasRichContent || shouldCondenseLongProse

        var spoken = needsSummary
            ? extractConciseSentences(from: stripped, maxChars: maxSpokenChars, isRichContent: true)
            : stripped
        if spoken.isEmpty {
            if hasCodeBlock {
                spoken = "代码已经整理好了。"
            } else if hasURL || hasMarkdownLink {
                spoken = "相关链接和资料已经整理好了。"
            } else if hasMarkdownTable || hasLongList {
                spoken = "详细清单已经整理好了。"
            } else {
                spoken = "处理完成了。"
            }
        }

        if needsSummary && producedVisibleTimelineReply {
            let alreadyMentionsScreen = spoken.contains("对话里")
                || spoken.contains("文字记录")
                || spoken.contains("发在屏幕")
                || spoken.contains("发到对话")
                || spoken.contains("发给你了")
            if !alreadyMentionsScreen {
                let tailHint: String
                if hasCodeBlock {
                    tailHint = "完整代码我发在对话里了。"
                } else if hasURL || hasMarkdownLink {
                    tailHint = "具体链接和详情我发在对话里了。"
                } else {
                    tailHint = "完整内容我发在对话里了。"
                }
                spoken = appendSentence(spoken, suffix: tailHint)
            }
        }

        return VoiceDualTrackResult(
            spokenSummary: spoken,
            hasRichScreenContent: hasRichContent
        )
    }

    /// Formats a main-brain delegation payload sent back over Codex Realtime Sideband.
    static func formatForRealtimeDelegation(
        _ rawText: String,
        producedVisibleTimelineReply: Bool
    ) -> String {
        let trimmed = SpeechTextNormalizer.assistantReply(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "已完成处理。" }
        let result = format(trimmed, producedVisibleTimelineReply: producedVisibleTimelineReply)
        if !producedVisibleTimelineReply && !result.hasRichScreenContent { return trimmed }
        if result.hasRichScreenContent && producedVisibleTimelineReply {
            return "【主脑已完成，完整图文/代码/链接已展示在屏幕对话中，请只用1到2句自然口语口播以下核心结论，不要逐条念列表或网址】\n\(result.spokenSummary)"
        }
        return result.spokenSummary
    }

    /// Strips fenced code blocks, Markdown syntax, tables, bare URLs, and citation tags.
    static func stripFormatting(_ raw: String) -> String {
        var text = SpeechTextNormalizer.assistantReply(raw)

        if text.contains("|") {
            text = ChatStreamingMarkdownBlockParser.blocks(in: text).compactMap {
                if case .text(let prose) = $0.kind { return prose }
                return nil
            }.joined(separator: "\n")
        }
        var fenceState = ChatStreamingMarkdownFenceState()
        text = text.components(separatedBy: .newlines).filter { !fenceState.consumesCodeLine($0) }.joined(separator: "\n")
        // Remove internal memory citation tags.
        text = text.replacingOccurrences(of: #"<amber-mem-cite>.*?</amber-mem-cite>"#, with: "", options: .regularExpression)
        // Convert Markdown images ![alt](url) -> alt (or empty)
        text = text.replacingOccurrences(of: #"!\[([^\]]*)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        // Convert Markdown links [label](url) -> label
        text = text.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        // Strip bare URLs
        text = text.replacingOccurrences(of: bareURLPattern, with: "", options: .regularExpression)
        // Strip Markdown table lines & horizontal rules
        let lines = text.components(separatedBy: .newlines).compactMap { rawLine -> String? in
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.range(of: #"^[-*_]{3,}$"#, options: .regularExpression) != nil { return nil }
            // Strip heading markers (#), blockquotes (>), and list bullets
            var cleaned = trimmed.replacingOccurrences(of: #"^#{1,6}\s*"#, with: "", options: .regularExpression)
            cleaned = cleaned.replacingOccurrences(of: #"^>\s*"#, with: "", options: .regularExpression)
            cleaned = cleaned.replacingOccurrences(of: #"^[-*+•]\s+"#, with: "", options: .regularExpression)
            cleaned = cleaned.replacingOccurrences(of: #"^\d+[\.\)、]\s+"#, with: "", options: .regularExpression)
            // Strip inline emphasis & code ticks
            cleaned = cleaned.replacingOccurrences(of: #"[`*_~]"#, with: "", options: .regularExpression)
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? nil : cleaned
        }

        let joined = lines.joined(separator: "。")
        return joined
            .replacingOccurrences(of: #"([。！？!?\.])\s*。"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractConciseSentences(from cleanText: String, maxChars: Int, isRichContent: Bool) -> String {
        guard !cleanText.isEmpty else { return "" }
        guard isRichContent || cleanText.count > maxChars else { return cleanText }

        // Split by sentence terminators and take up to 2 crisp sentences within budget.
        var sentences: [String] = []
        var current = ""
        let terminators: Set<Character> = ["。", "！", "？", "!", "?"]
        for ch in cleanText {
            current.append(ch)
            if terminators.contains(ch) {
                let s = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { sentences.append(s) }
                current = ""
            }
        }
        let remainder = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remainder.isEmpty { sentences.append(remainder) }

        var chosen = ""
        for sentence in sentences.prefix(2) {
            if chosen.isEmpty {
                chosen = sentence
            } else if chosen.count + sentence.count <= maxChars {
                chosen += sentence
            } else {
                break
            }
        }

        if chosen.count > maxChars {
            let prefix = String(chosen.prefix(max(12, maxChars - 1)))
                .trimmingCharacters(in: CharacterSet(charactersIn: "，,、；;：: "))
            return prefix + "…"
        }
        return chosen
    }

    private static func appendSentence(_ base: String, suffix: String) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return suffix }
        let last = trimmed.last
        let hasTerminator = last == "。" || last == "！" || last == "？" || last == "." || last == "!" || last == "?" || last == "…"
        return hasTerminator ? "\(trimmed)\(suffix)" : "\(trimmed)。\(suffix)"
    }
}

// MARK: - 3. Active Delegation Three-State Router & Milestone Throttle

/// Routes a user utterance arriving while a long background delegation is in flight:
/// - `cancel`: explicitly abort the running task
/// - `steer`: modify/refine/supplement the running task without dropping prior context
/// - `sideChat`: casual chatter that must NOT cancel or disrupt the running background task
enum VoiceActiveDelegationRoute: Equatable, Sendable {
    case cancel
    case steer(instruction: String)
    case sideChat
}

enum VoiceActiveDelegationRouter {
    private static let cancelPhrases: [String] = [
        "取消任务", "别查了", "不用查了", "别弄了", "不用做了", "停止任务",
        "算了别", "先别做了", "中止任务", "停掉", "别跑了", "先停一下",
        "cancel task", "stop the task", "abort", "never mind stop"
    ]

    private static let steerPrefixes: [String] = [
        "不是这个", "不是这家", "不对", "弄错了", "点错了", "返回一下", "去搜", "换一家", "选第", "重新找", "别选", "我要的是",
        "补充一下", "补充", "改成", "换用", "换成", "改为", "不要用",
        "别用", "只看", "只要", "加上", "再加", "帮我加", "其实我要", "其实不用",
        "顺带", "另外帮我", "还要", "记得", "注意", "限制在", "重点看", "优先看",
        "also", "actually", "change it to", "instead", "add ", "only show", "focus on", "make sure"
    ]

    private static let steerKeywords: [String] = [
        "改成", "换成", "改为", "顺便把", "再补充", "多加一个", "去掉", "过滤",
        "筛选", "排除", "只要", "只看", "别忘", "加上", "改一下", "调整一下", "优先选",
        "instead of", "switch to", "filter by", "exclude"
    ]

    private static let statusQuestions: [String] = [
        "到哪一步", "到哪了", "现在在干嘛", "在做什么", "有进展吗", "进度呢", "进展如何",
        "怎么样了", "好了吗", "还要多久", "进度怎么样", "进度如何", "弄好了没", "找到没", "找到了吗",
        "any progress", "how much longer", "how's it going"
    ]

    static func isProgressQuestion(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return statusQuestions.contains(where: lowered.contains)
    }

    static func route(utterance rawUtterance: String) -> VoiceActiveDelegationRoute {
        let trimmed = rawUtterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .sideChat }
        let lowered = trimmed.lowercased()
        if isProgressQuestion(lowered) {
            return .sideChat
        }

        // 1. Explicit stop / cancel.
        if !lowered.contains("?"), !lowered.contains("？"), !lowered.hasSuffix("吗"),
           VoiceBargeInPolicy.isExplicitStopCommand(trimmed) || cancelPhrases.contains(where: { lowered.hasPrefix($0) }) {
            return .cancel
        }

        // 2. Pure backchannels ("嗯", "好的", "ok") -> never interrupt background task.
        if VoiceBargeInPolicy.isLightweightBackchannel(trimmed) {
            return .sideChat
        }

        // 3. Explicit mid-flight steer / refinement directives.
        if steerPrefixes.contains(where: { lowered.hasPrefix($0) })
            || steerKeywords.contains(where: { lowered.contains($0) }) {
            return .steer(instruction: trimmed)
        }

        return .sideChat
    }
}

/// Throttles and deduplicates background task milestone announcements (>= 6 seconds apart)
/// while filtering generic low-signal status noise.
struct VoiceMilestoneThrottle: Sendable {
    let minIntervalSeconds: TimeInterval
    private(set) var lastBroadcastAt: Date?
    private var broadcastMessages: Set<String> = []

    private static let noisyStatusLines: Set<String> = [
        "正在思考", "正在思考…", "正在处理任务", "正在处理任务…",
        "正在由 amber 主脑处理任务", "正在由 amber 主脑处理任务…",
        "正在为你查一下", "正在为你查一下…"
    ]

    static func isInternal(_ text: String) -> Bool {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        return text.localizedCaseInsensitiveContains("<think>") || noisyStatusLines.contains(line)
            || ["正在思考", "思考中", "正在调用", "调用工具", "正在使用工具", "正在转交", "正在由 amber 主脑", "正在交给 amber 主脑", "正在处理任务", "thinking...", "calling tool"].contains(where: line.hasPrefix)
            || line.range(of: #"[a-z][a-z0-9]*_[a-z0-9_]+|^tool\s*[:：]|^mcp[.:]"#, options: .regularExpression) != nil
    }

    init(minIntervalSeconds: TimeInterval = 6.0) {
        self.minIntervalSeconds = max(1.0, minIntervalSeconds)
    }

    mutating func reset() {
        lastBroadcastAt = nil
        broadcastMessages.removeAll()
    }

    /// Marks the start of a delegation so instant short tasks do not emit noisy milestones
    /// before the minimum throttle interval has elapsed.
    mutating func markTaskStarted(now: Date = Date()) {
        lastBroadcastAt = now
        broadcastMessages.removeAll()
    }

    /// Returns a concise milestone message if eligible for light vocal broadcast, otherwise `nil`.
    mutating func accept(status rawStatus: String?, now: Date = Date()) -> String? {
        guard let rawStatus else { return nil }
        let trimmed = rawStatus.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let normalized = trimmed
            .trimmingCharacters(in: CharacterSet(charactersIn: ".。… "))
            .lowercased()
        guard !normalized.isEmpty, !Self.isInternal(normalized) else {
            return nil
        }

        guard !broadcastMessages.contains(normalized) else { return nil }
        if let lastBroadcastAt, now.timeIntervalSince(lastBroadcastAt) < minIntervalSeconds {
            return nil
        }

        self.lastBroadcastAt = now
        broadcastMessages.insert(normalized)
        return String(trimmed.prefix(64))
    }
}

// MARK: - 6. Cross-Device Host Intent Router (Per-Delegation, Non-Mutating)

struct VoiceHostAvailability: Equatable, Sendable {
    let hasMac: Bool
    let hasCloud: Bool

    @MainActor
    static func fromSharedGateway(_ gateway: MacGatewayStore = .shared) -> VoiceHostAvailability {
        VoiceHostAvailability(
            hasMac: gateway.hasMacConnection,
            hasCloud: gateway.hasCloudConnection
        )
    }
}

struct VoiceHostRoutingDecision: Equatable, Sendable {
    let target: AmberComposerExecutionTarget
    let useCloudMainDialogue: Bool
    let didOverride: Bool
    let requestedTarget: AmberComposerExecutionTarget?
    let unavailableNotice: String?
}

/// Resolves per-delegation execution host (`local` / `mac` / `cloud`) from explicit verbal naming
/// without ever mutating persisted `MacGatewayStore` host selection.
enum VoiceHostIntentRouter {
    private static let macPatterns: [String] = [
        "让imac", "让 imac", "用imac", "用 imac", "在imac", "在 imac", "交给imac", "交给 imac", "imac帮我", "imac 帮我",
        "让mac", "让 mac", "用mac", "用 mac", "去mac", "去 mac", "在mac", "在 mac",
        "叫mac", "叫 mac", "转给mac", "转给 mac", "交给mac", "交给 mac", "mac帮我", "mac 帮我",
        "让电脑", "在电脑上", "用电脑", "去电脑", "到电脑上", "叫电脑", "交给电脑",
        "on my mac", "on mac", "ask mac", "use mac", "run on mac"
    ]

    private static let cloudPatterns: [String] = [
        "去云端", "让云端", "用云端", "在云端", "转给云端", "交给云端", "云端帮我", "云端跑",
        "用服务器", "去服务器", "在服务器上", "交给服务器",
        "on cloud", "in the cloud", "use cloud", "run on cloud"
    ]

    private static let localPatterns: [String] = [
        "在本机", "用本机", "让本机", "本机帮我", "本机跑", "本地跑", "在本地",
        "操作当前iphone", "操作当前 iphone", "操作我的iphone", "操作我的 iphone", "操作手机", "操作这台手机",
        "在这台iphone", "在这台 iphone", "用这台手机", "用当前iphone", "用当前 iphone", "在我的手机上",
        "用手机", "在手机上", "在iphone上", "在 iphone 上", "手机帮我",
        "locally", "on this phone", "on iphone", "on local"
    ]

    static func resolve(
        utterance: String,
        defaultTarget: AmberComposerExecutionTarget,
        defaultCloudMainDialogue: Bool,
        availability: VoiceHostAvailability
    ) -> VoiceHostRoutingDecision {
        let lowered = utterance
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let configuredTarget = defaultCloudMainDialogue ? .cloud : defaultTarget
        let fallback = AmberHostSwitcherPillPolicy.normalizedTarget(
            configuredTarget, cloudPaired: availability.hasCloud, macPaired: availability.hasMac
        )
        let requested = detectExplicitTarget(in: lowered)
        let intended = requested ?? configuredTarget
        let pairedTarget = AmberHostSwitcherPillPolicy.normalizedTarget(
            intended, cloudPaired: availability.hasCloud, macPaired: availability.hasMac
        )
        let target = pairedTarget == intended ? pairedTarget : fallback
        return VoiceHostRoutingDecision(
            target: target,
            useCloudMainDialogue: target == .cloud && defaultCloudMainDialogue,
            didOverride: target != fallback,
            requestedTarget: requested,
            unavailableNotice: pairedTarget == intended ? nil
                : "当前没有配对\(intended.shortTitle)，这次先在\(target.shortTitle)帮你处理。"
        )
    }

    private static func detectExplicitTarget(in lowered: String) -> AmberComposerExecutionTarget? {
        guard !lowered.isEmpty else { return nil }
        // Pick the earliest explicit mention if multiple appear.
        var earliest: (target: AmberComposerExecutionTarget, offset: Int)?

        func scan(_ patterns: [String], target: AmberComposerExecutionTarget) {
            for pattern in patterns {
                guard let range = lowered.range(of: pattern) else { continue }
                let preceding = lowered[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                let negations = ["不", "别", "不要", "不用", "无需", "避免", "禁止", "not", "don't", "never"]
                guard !negations.contains(where: { preceding.hasSuffix($0) }) else { continue }
                let offset = lowered.distance(from: lowered.startIndex, to: range.lowerBound)
                if let earliest, earliest.offset <= offset { continue }
                earliest = (target, offset)
            }
        }

        scan(macPatterns, target: .mac)
        scan(cloudPatterns, target: .cloud)
        scan(localPatterns, target: .local)
        return earliest?.target
    }
}

// MARK: - 5. Reconnect Continuation State Snapshot

/// Preserves pending approval / `ask_user` and in-flight delegation summaries across
/// automatic reconnects so the reconnected realtime session seamlessly continues.
struct VoiceReconnectPendingStateSummary: Equatable, Sendable {
    let pendingInteractionPrompt: String?
    let activeDelegationPrompt: String?
    let recentTurnHighlights: [String]

    var isEmpty: Bool {
        pendingInteractionPrompt == nil && activeDelegationPrompt == nil && recentTurnHighlights.isEmpty
    }

    func formattedContextBlock() -> String? {
        var lines: [String] = []
        if !recentTurnHighlights.isEmpty {
            lines.append("近期通话要点：" + recentTurnHighlights.joined(separator: "；"))
        }
        if let active = activeDelegationPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !active.isEmpty {
            lines.append("后台仍在执行的任务：\(String(active.prefix(120)))（请继续跟进，不要重复发起）。")
        }
        if let pending = pendingInteractionPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !pending.isEmpty {
            lines.append("当前正等待用户口头确认/回答：\(String(pending.prefix(160)))")
        }
        guard !lines.isEmpty else { return nil }
        return lines.joined(separator: "\n")
    }
}

import Foundation

enum TaskInboxEntryKind: String, Equatable, Sendable {
    case personalTodo
    case personalSuggestion
    case personalDone
    case intentCandidate
    case externalTask
}

enum TaskInboxStatusTone: String, Equatable, Sendable {
    case neutral
    case running
    case attention
    case failed
    case done
}

struct TaskInboxEntry: Identifiable, Equatable {
    let id: String
    let rawId: String
    let kind: TaskInboxEntryKind
    let title: String
    let subtitle: String?
    let statusBadge: String?
    let statusTone: TaskInboxStatusTone
    let sourceLabel: String?
    let conversationId: String?
    let pinned: Bool
    let completed: Bool
    let canToggleComplete: Bool
    let sortTimestampMs: Int64
    let todoItem: PersonalTodoItem?
    let intentCandidate: AmberIntentCandidate?
    let unifiedTask: AmberUnifiedTaskItem?

    var isExternal: Bool {
        kind == .externalTask
    }
}

struct TaskInboxProjection: Equatable {
    static let recentDoneCompactLimit = 3
    static let suggestedDisplayLimit = 5

    let activeItems: [TaskInboxEntry]
    let suggestedItems: [TaskInboxEntry]
    let recentDoneItems: [TaskInboxEntry]
    let badgeCount: Int
    let needsAttentionCount: Int
    let completedExternalIdsToDismiss: Set<String>
    let hasCompletedToClear: Bool

    var isEmpty: Bool {
        activeItems.isEmpty && suggestedItems.isEmpty && recentDoneItems.isEmpty
    }
}

enum PersonalTasksInboxBuilder {
    private nonisolated static let uuidExactRegex = try! NSRegularExpression(
        pattern: #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#
    )
    private nonisolated static let uuidInlineRegex = try! NSRegularExpression(
        pattern: #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#
    )
    private nonisolated static let internalIdRegex = try! NSRegularExpression(
        pattern: #"^(?:work|task|run|conv|msg|subagent)[_:-][a-zA-Z0-9_-]{6,}$"#,
        options: [.caseInsensitive]
    )
    private nonisolated static let placeholderTitles: Set<String> = [
        "生成回复",
        "generate reply",
        "generating reply",
        "generation",
        "reply",
    ]
    private nonisolated static let rawDebugNoiseTokens: [String] = [
        "socket timeout",
        "timeout has expired",
        "[url=",
        "http://",
        "https://",
        "exception",
        "stacktrace",
        "generation ·",
        "terminal ·",
        "cleanup",
        "可取消:",
        "可取消：",
        "java.",
        "kotlin.",
        "kotlinx.",
        "nsurlerror",
        "nserror",
    ]

    nonisolated static func isPlaceholderTaskTitle(_ raw: String?) -> Bool {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return true }
        if placeholderTitles.contains(trimmed.lowercased()) { return true }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        if uuidExactRegex.firstMatch(in: trimmed, range: range) != nil { return true }
        if internalIdRegex.firstMatch(in: trimmed, range: range) != nil { return true }
        return false
    }

    nonisolated static func sanitizeExternalDisplayText(_ raw: String?, maxLength: Int = 96) -> String? {
        guard let raw else { return nil }
        let collapsed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard !collapsed.isEmpty else { return nil }
        let lower = collapsed.lowercased()
        if rawDebugNoiseTokens.contains(where: { lower.contains($0) }) { return nil }
        let range = NSRange(collapsed.startIndex..., in: collapsed)
        if uuidInlineRegex.firstMatch(in: collapsed, range: range) != nil { return nil }
        let stripped = AgentNoteMarkdownFormatter.stripMarkdownSyntax(collapsed)
        guard !stripped.isEmpty else { return nil }
        if stripped.count <= maxLength {
            return stripped
        }
        return String(stripped.prefix(max(1, maxLength - 1))).trimmingCharacters(in: .whitespaces) + "…"
    }

    nonisolated static func resolveReadableConversationSource(
        conversationId: String?,
        mainConversationId: String,
        specialistBots: [SpecialistBot],
        fallbackLabel: String? = nil
    ) -> String? {
        if let cleanConv = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanConv.isEmpty {
            if let bot = specialistBots.first(where: {
                $0.conversationId.caseInsensitiveCompare(cleanConv) == .orderedSame
            }) {
                return bot.name
            }
            if !mainConversationId.isEmpty,
               mainConversationId.caseInsensitiveCompare(cleanConv) == .orderedSame {
                return "主对话"
            }
        }
        if let fallback = fallbackLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !fallback.isEmpty,
           !isPlaceholderTaskTitle(fallback) {
            return fallback
        }
        return nil
    }

    nonisolated static func formatRelativeTaskTime(
        timestampMs: Int64,
        nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
    ) -> String {
        guard timestampMs > 0 else { return "" }
        let diff = max(0, nowMs - timestampMs)
        switch diff {
        case ..<60_000:
            return "刚刚"
        case ..<3_600_000:
            return "\(diff / 60_000) 分钟前"
        case ..<86_400_000:
            return "\(diff / 3_600_000) 小时前"
        case ..<172_800_000:
            return "昨天"
        case ..<(7 * 86_400_000):
            return "\(diff / 86_400_000) 天前"
        default:
            let date = Date(timeIntervalSince1970: TimeInterval(timestampMs) / 1_000)
            let comps = Calendar.current.dateComponents([.month, .day], from: date)
            return "\(comps.month ?? 1)/\(comps.day ?? 1)"
        }
    }

    private nonisolated static func validConversationId(_ raw: String?) -> String? {
        guard let clean = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else {
            return nil
        }
        return UUID(uuidString: clean) != nil ? clean.lowercased() : nil
    }

    private nonisolated static let threeDaysMs: Int64 = 3 * 86_400_000
    private nonisolated static let sevenDaysMs: Int64 = 7 * 86_400_000

    /// Pure projection shared by the Action Inbox panel and the bottom bar Tasks badge so completing
    /// or swiping left to delete any item immediately updates the badge and persists across restarts.
    static func buildProjection(
        todoState: PersonalTodoState,
        intentCandidates: [AmberIntentCandidate] = [],
        unifiedGroups: AmberUnifiedTaskBuilder.Groups = .init(),
        mainConversationId: String = "",
        specialistBots: [SpecialistBot] = [],
        nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
    ) -> TaskInboxProjection {
        var activeList: [TaskInboxEntry] = []
        var suggestedList: [TaskInboxEntry] = []
        var doneList: [TaskInboxEntry] = []
        var completedExternalIds = Set<String>()
        var hasPersonalCompletedItems = false
        var hiddenFailureCount = 0

        let dismissedSet = todoState.dismissedExternalSet
        let completedSet = todoState.completedExternalSet
        let pinnedSet = todoState.pinnedExternalSet
        let threeDayCutoffMs = nowMs - threeDaysMs
        let sevenDayCutoffMs = nowMs - sevenDaysMs

        var activeTodoFingerprints = Set<String>()

        // 1. Personal todos, proactive suggestions, and recorded recap items.
        for item in todoState.items where !item.archived {
            guard !isPlaceholderTaskTitle(item.title) else { continue }
            let validConvId = validConversationId(item.conversationId)
            let resolvedSource = resolveReadableConversationSource(
                conversationId: validConvId,
                mainConversationId: mainConversationId,
                specialistBots: specialistBots,
                fallbackLabel: item.sourceLabel
            )
            if item.isDoneBucket {
                hasPersonalCompletedItems = true
                let doneTimestampMs = item.completedAtMs ?? item.updatedAtMs
                guard item.pinned || doneTimestampMs >= sevenDayCutoffMs else { continue }
                let rawSummary = item.resultSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? item.note
                    : item.resultSummary
                let summary = rawSummary.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
                doneList.append(
                    TaskInboxEntry(
                        id: "todo:\(item.id)",
                        rawId: item.id,
                        kind: .personalDone,
                        title: item.title,
                        subtitle: summary,
                        statusBadge: nil,
                        statusTone: .done,
                        sourceLabel: resolvedSource,
                        conversationId: validConvId,
                        pinned: item.pinned,
                        completed: true,
                        canToggleComplete: true,
                        sortTimestampMs: doneTimestampMs,
                        todoItem: item,
                        intentCandidate: nil,
                        unifiedTask: nil
                    )
                )
            } else if item.kind == .suggested {
                guard item.updatedAtMs >= sevenDayCutoffMs else { continue }
                suggestedList.append(
                    TaskInboxEntry(
                        id: "todo:\(item.id)",
                        rawId: item.id,
                        kind: .personalSuggestion,
                        title: item.title,
                        subtitle: item.note.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank,
                        statusBadge: nil,
                        statusTone: .neutral,
                        sourceLabel: resolvedSource,
                        conversationId: validConvId,
                        pinned: item.pinned,
                        completed: false,
                        canToggleComplete: true,
                        sortTimestampMs: item.updatedAtMs,
                        todoItem: item,
                        intentCandidate: nil,
                        unifiedTask: nil
                    )
                )
            } else {
                let todoFp = TaskCaptureContract.fingerprint(item.title)
                if !todoFp.isEmpty {
                    activeTodoFingerprints.insert(todoFp)
                }
                activeList.append(
                    TaskInboxEntry(
                        id: "todo:\(item.id)",
                        rawId: item.id,
                        kind: .personalTodo,
                        title: item.title,
                        subtitle: item.note.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank,
                        statusBadge: nil,
                        statusTone: .neutral,
                        sourceLabel: resolvedSource,
                        conversationId: validConvId,
                        pinned: item.pinned,
                        completed: false,
                        canToggleComplete: true,
                        sortTimestampMs: item.updatedAtMs,
                        todoItem: item,
                        intentCandidate: nil,
                        unifiedTask: nil
                    )
                )
            }
        }

        // 2. Casual intent candidates captured from chat ("为你发现").
        for candidate in intentCandidates where candidate.status == .pending {
            guard !isPlaceholderTaskTitle(candidate.title) else { continue }
            let candidateFp = TaskCaptureContract.fingerprint(candidate.title)
            if !candidateFp.isEmpty, activeTodoFingerprints.contains(candidateFp) {
                continue
            }
            let extKey = "intent:\(candidate.id)"
            guard !dismissedSet.contains(extKey) else { continue }
            let createdMs = Int64((candidate.createdAt.timeIntervalSince1970 * 1_000).rounded())
            guard createdMs >= sevenDayCutoffMs else { continue }
            let validConvId = validConversationId(candidate.conversationId)
            let resolvedSource = resolveReadableConversationSource(
                conversationId: validConvId,
                mainConversationId: mainConversationId,
                specialistBots: specialistBots,
                fallbackLabel: "对话发现"
            )
            suggestedList.append(
                TaskInboxEntry(
                    id: extKey,
                    rawId: candidate.id,
                    kind: .intentCandidate,
                    title: candidate.title,
                    subtitle: sanitizeExternalDisplayText(candidate.sourceQuote, maxLength: 96),
                    statusBadge: nil,
                    statusTone: .neutral,
                    sourceLabel: resolvedSource,
                    conversationId: validConvId,
                    pinned: pinnedSet.contains(extKey),
                    completed: false,
                    canToggleComplete: true,
                    sortTimestampMs: createdMs,
                    todoItem: nil,
                    intentCandidate: candidate,
                    unifiedTask: nil
                )
            )
        }

        // 3. External delegated / background / sub-agent tasks (excluding scheduled monitors which live in Settings -> 主动任务与定时).
        let externalTasks = unifiedGroups.needsAttention + unifiedGroups.running + unifiedGroups.recent
        var seenExternalIds = Set<String>()
        for task in externalTasks {
            let extId = task.id
            guard seenExternalIds.insert(extId).inserted else { continue }
            guard !dismissedSet.contains(extId) else { continue }
            guard !isPlaceholderTaskTitle(task.title) else { continue }
            guard task.phase != .scheduled else { continue }

            let isNaturallyCompleted = task.phase == .completed
            let isUserCompleted = completedSet.contains(extId)
            let isCompleted = isNaturallyCompleted || isUserCompleted
            let isCancelled = task.phase == .cancelled
            let isPinned = pinnedSet.contains(extId)
            let tsMs = Int64((task.updatedAt.timeIntervalSince1970 * 1_000).rounded())
            let terminalTimestampMs = task.terminalAt.map { Int64(($0.timeIntervalSince1970 * 1_000).rounded()) } ?? tsMs

            let sourceLabel: String = {
                switch task.source {
                case .cloudTask, .cloudDialogueWorkItem:
                    return "云端"
                case .gatewayBoardItem, .gatewaySchedule:
                    return "Mac"
                case .localSubAgent:
                    return "子代理"
                case .executionRecord:
                    return "本机"
                case .wakeTask:
                    return "定时"
                }
            }()

            let convId: String? = {
                switch task.destination {
                case .subAgentConversation(let id), .wakeConversation(let id):
                    return validConversationId(id)
                default:
                    return nil
                }
            }()

            if isCompleted || isCancelled {
                if !isCancelled {
                    completedExternalIds.insert(extId)
                }
                guard terminalTimestampMs >= (isCancelled ? sevenDayCutoffMs : threeDayCutoffMs) else { continue }
                let cleanResult = sanitizeExternalDisplayText(task.resultText ?? task.subtitle)
                doneList.append(
                    TaskInboxEntry(
                        id: extId,
                        rawId: extId,
                        kind: .externalTask,
                        title: task.title.trimmingCharacters(in: .whitespacesAndNewlines),
                        subtitle: cleanResult,
                        statusBadge: isCancelled ? task.statusText : nil,
                        statusTone: isCancelled ? .neutral : .done,
                        sourceLabel: sourceLabel,
                        conversationId: convId,
                        pinned: isPinned,
                        completed: !isCancelled,
                        canToggleComplete: !isCancelled && !isNaturallyCompleted,
                        sortTimestampMs: terminalTimestampMs,
                        todoItem: nil,
                        intentCandidate: nil,
                        unifiedTask: task
                    )
                )
            } else {
                let isFailed = task.phase == .timedOutOrFailedTerminal
                    || (task.phase == .needsAttention && (task.statusText.contains("失败") || task.statusText.contains("超时") || task.statusText.contains("中断")))
                let isTerminalFailure = isFailed && (task.phase.isRecentTerminal || task.terminalAt != nil)
                if isTerminalFailure && terminalTimestampMs < sevenDayCutoffMs {
                    hiddenFailureCount += 1
                    continue
                }
                let isBlocked = task.phase == .needsAttention && !isFailed

                let badge: String
                let tone: TaskInboxStatusTone
                let subtitle: String?
                if isFailed {
                    badge = "未能完成"
                    tone = .failed
                    subtitle = "未能完成 · 可点此查看或左滑清理"
                } else if isBlocked {
                    badge = "待确认"
                    tone = .attention
                    subtitle = sanitizeExternalDisplayText(task.decisionPrompt) ?? "等你确认一下 · 点此查看"
                } else {
                    badge = "进行中"
                    tone = .running
                    subtitle = sanitizeExternalDisplayText(task.subtitle) ?? "正在处理中…"
                }

                activeList.append(
                    TaskInboxEntry(
                        id: extId,
                        rawId: extId,
                        kind: .externalTask,
                        title: task.title.trimmingCharacters(in: .whitespacesAndNewlines),
                        subtitle: subtitle,
                        statusBadge: badge,
                        statusTone: tone,
                        sourceLabel: sourceLabel,
                        conversationId: convId,
                        pinned: isPinned,
                        completed: false,
                        canToggleComplete: true,
                        sortTimestampMs: isTerminalFailure ? terminalTimestampMs : tsMs,
                        todoItem: nil,
                        intentCandidate: nil,
                        unifiedTask: task
                    )
                )
            }
        }

        let sortEntries: (TaskInboxEntry, TaskInboxEntry) -> Bool = { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned && !rhs.pinned }
            if lhs.sortTimestampMs != rhs.sortTimestampMs { return lhs.sortTimestampMs > rhs.sortTimestampMs }
            return lhs.id < rhs.id
        }

        let sortedActive = activeList.sorted(by: sortEntries)
        let sortedSuggested = Array(suggestedList.sorted(by: sortEntries).prefix(TaskInboxProjection.suggestedDisplayLimit))
        let sortedDone = doneList.sorted(by: sortEntries)
        let attentionCount = sortedActive.filter { $0.statusTone == .attention || $0.statusTone == .failed }.count

        return TaskInboxProjection(
            activeItems: sortedActive,
            suggestedItems: sortedSuggested,
            recentDoneItems: sortedDone,
            badgeCount: sortedActive.count + hiddenFailureCount,
            needsAttentionCount: attentionCount + hiddenFailureCount,
            completedExternalIdsToDismiss: completedExternalIds,
            hasCompletedToClear: hasPersonalCompletedItems || !completedExternalIds.isEmpty
        )
    }

    @MainActor
    static func liveProjection(
        todoStore: PersonalTodoStore = .shared,
        intentInboxStore: AmberIntentInboxStore = .shared,
        gateway: MacGatewayStore = .shared,
        subAgentStore: IOSSubAgentActivityStore = .shared,
        taskStore: IOSAdvancedTaskStore = .shared,
        wakeStore: IOSWakeTaskStore = .shared,
        hubStore: AmberHubStore = .shared,
        specialistBotStore: SpecialistBotStore = .shared
    ) -> TaskInboxProjection {
        let unifiedGroups = AmberUnifiedTaskBuilder.buildTasks(
            gateway: gateway,
            subAgentStore: subAgentStore,
            taskStore: taskStore,
            wakeStore: wakeStore,
            hubStore: hubStore,
            filterHubId: nil
        )
        return buildProjection(
            todoState: todoStore.state,
            intentCandidates: intentInboxStore.pendingCandidates,
            unifiedGroups: unifiedGroups,
            mainConversationId: specialistBotStore.mainConversationId ?? "",
            specialistBots: specialistBotStore.bots
        )
    }

    @MainActor
    static func liveBadgeCounts(
        todoStore: PersonalTodoStore = .shared,
        gateway: MacGatewayStore = .shared,
        subAgentStore: IOSSubAgentActivityStore = .shared,
        taskStore: IOSAdvancedTaskStore = .shared,
        wakeStore: IOSWakeTaskStore = .shared
    ) -> AmberUnifiedTaskBuilder.BadgeCounts {
        let excludedExternal = todoStore.state.dismissedExternalSet.union(todoStore.state.completedExternalSet)
        var counts = AmberUnifiedTaskBuilder.badgeCounts(
            gateway: gateway,
            subAgentStore: subAgentStore,
            taskStore: taskStore,
            wakeStore: wakeStore,
            excludingExternalIds: excludedExternal,
            includeScheduled: false
        )
        let activePersonalTodos = todoStore.list().filter {
            !$0.isDoneBucket && $0.kind == .todo && !isPlaceholderTaskTitle($0.title)
        }.count
        counts.active += activePersonalTodos
        return counts
    }
}

import Foundation

/// Execution host route for the main conversation.
/// Specialist bots always stay strictly `.local` and never leak into the cloud host.
enum DesktopChatHostRoute: String, Codable, Equatable, Sendable {
    case local
    case cloud
}

/// Queued asynchronous cross-bot relay turn waiting for the target conversation to become idle.
struct DesktopPendingBotDispatch {
    let id: UUID
    let targetConversationID: UUID
    let text: String
    let relay: DesktopBotRelayMetadata
    let onCompleted: @MainActor (String?, UUID?) async -> Void
}

@MainActor final class DesktopWorkspaceBotDispatcher: DesktopBotMessageDispatcher {
    weak var workspace: DesktopWorkspace?

    init(workspace: DesktopWorkspace? = nil) {
        self.workspace = workspace
    }

    func isRunning(conversationID: UUID) -> Bool {
        guard let workspace else { return false }
        return workspace.isConversationGenerating(conversationID)
            || !(workspace.botDispatchQueues[conversationID]?.isEmpty ?? true)
    }

    func dispatchAsync(
        targetConversationID: UUID,
        text: String,
        relay: DesktopBotRelayMetadata,
        onCompleted: @escaping @MainActor (String?, UUID?) async -> Void
    ) async -> DesktopBotDispatchResult {
        guard let workspace else {
            return DesktopBotDispatchResult(dispatched: false, status: "error", error: "工作区已释放。")
        }
        return await workspace.dispatchBotRelayMessage(
            targetConversationID: targetConversationID,
            text: text,
            relay: relay,
            onCompleted: onCompleted
        )
    }
}

extension DesktopWorkspace {
    // MARK: - Active Specialist Bot & Host Isolation

    var activeSpecialistBot: DesktopSpecialistBot? {
        specialistBots.find(conversationID: selectedID)
    }

    var isViewingSpecialistBot: Bool {
        activeSpecialistBot != nil
    }

    /// Effective execution host route: specialist bots always run locally;
    /// main conversations retain the user's `preferredMainHost`.
    var activeHostRoute: DesktopChatHostRoute {
        isViewingSpecialistBot ? .local : preferredMainHost
    }

    var specialistBotConversationIDs: Set<UUID> {
        Set(specialistBots.bots.map(\.conversationID))
    }

    var resolvedMainConversationID: UUID? {
        let botIDs = specialistBotConversationIDs
        if let last = lastMainConversationID,
           !botIDs.contains(last),
           summaries.contains(where: { $0.id == last }) || conversations.contains(where: { $0.id == last }) {
            return last
        }
        if let selected = selectedID, !botIDs.contains(selected) {
            return selected
        }
        if let firstMain = summaries.first(where: { !botIDs.contains($0.id) })?.id {
            return firstMain
        }
        return conversations.first(where: { !botIDs.contains($0.id) })?.id
    }

    func setPreferredMainHost(_ host: DesktopChatHostRoute) {
        preferredMainHost = host
        if host == .cloud, !isViewingSpecialistBot {
            cloudDialoguePresented = true
        } else if host == .local {
            cloudDialoguePresented = false
        }
    }

    func setCloudDialoguePresented(_ presented: Bool) {
        if presented && isViewingSpecialistBot {
            // Switching to cloud dialogue returns to main session without mixing cloud host into a specialist bot.
            selectMainConversation()
        }
        cloudDialoguePresented = presented
        if !isViewingSpecialistBot {
            preferredMainHost = presented ? .cloud : .local
        }
    }

    // MARK: - Specialist Bot CRUD & Navigation

    @discardableResult
    func ensureSpecialistBotConversation(_ bot: DesktopSpecialistBot) -> UUID {
        let convID = bot.conversationID
        if !conversations.contains(where: { $0.id == convID }) && !summaries.contains(where: { $0.id == convID }) {
            let conversation = DesktopConversation(id: convID, title: bot.name)
            conversations.append(conversation)
            persist(conversation)
        }
        return convID
    }

    @discardableResult
    func createSpecialistBot(
        name: String,
        rolePrompt: String,
        avatarEmoji: String = DesktopSpecialistBotStore.defaultAvatarEmoji,
        tagline: String = "",
        selectImmediately: Bool = true
    ) throws -> DesktopSpecialistBot {
        let bot = try specialistBots.create(
            name: name,
            rolePrompt: rolePrompt,
            avatarEmoji: avatarEmoji,
            tagline: tagline
        )
        ensureSpecialistBotConversation(bot)
        refreshSidebar()
        if selectImmediately {
            selectSpecialistBot(bot.id)
        }
        return bot
    }

    @discardableResult
    func updateSpecialistBot(
        id: String,
        name: String? = nil,
        avatarEmoji: String? = nil,
        tagline: String? = nil,
        rolePrompt: String? = nil
    ) throws -> DesktopSpecialistBot? {
        let updated = try specialistBots.update(
            id: id,
            name: name,
            avatarEmoji: avatarEmoji,
            tagline: tagline,
            rolePrompt: rolePrompt
        )
        if let updated {
            if let idx = conversations.firstIndex(where: { $0.id == updated.conversationID }),
               conversations[idx].title != updated.name {
                conversations[idx].title = updated.name
                persistMetadata(conversations[idx])
            } else if let sIdx = summaries.firstIndex(where: { $0.id == updated.conversationID }),
                      summaries[sIdx].title != updated.name {
                summaries[sIdx].title = updated.name
                persistMetadata(summaries[sIdx])
            }
            refreshSidebar()
        }
        return updated
    }

    func selectSpecialistBot(_ botID: String) {
        guard let bot = specialistBots.find(id: botID) else { return }
        if !isViewingSpecialistBot, let current = selectedID {
            lastMainConversationID = current
        }
        // Specialist bots never inherit the cloud host overlay.
        if cloudDialoguePresented {
            cloudDialoguePresented = false
        }
        let convID = ensureSpecialistBotConversation(bot)
        activeSurface = .chat
        select(convID)
        specialistBots.setActiveViewedConversation(convID)
    }

    func selectMainConversation() {
        specialistBots.setActiveViewedConversation(nil)
        activeSurface = .chat
        if let mainID = resolvedMainConversationID {
            select(mainID)
        } else {
            createConversation()
        }
    }

    func deleteSpecialistBot(id: String) throws {
        guard let existing = specialistBots.find(id: id) else { return }
        let convID = existing.conversationID
        let wasViewing = selectedID == convID

        // Cancel any active generation and queued bot dispatches on this bot's conversation.
        botDispatchQueues[convID] = nil
        if generatingConversationIDs.contains(convID) {
            stop(convID)
            clearGeneration(for: convID)
        }
        botCompletionCallbacks = botCompletionCallbacks.filter { activeTasks[$0.key]?.conversationID != convID }

        _ = try specialistBots.delete(id: id)

        if wasViewing {
            selectMainConversation()
        }

        // Remove the orphaned bot conversation from memory & storage.
        if summaries.contains(where: { $0.id == convID }) {
            delete(convID)
        } else {
            conversations.removeAll { $0.id == convID }
            refreshSidebar()
        }
    }

    // MARK: - Bot Relay Async Dispatch & Per-Target Queue

    func dispatchBotRelayMessage(
        targetConversationID: UUID,
        text: String,
        relay: DesktopBotRelayMetadata,
        onCompleted: @escaping @MainActor (String?, UUID?) async -> Void
    ) async -> DesktopBotDispatchResult {
        if let bot = specialistBots.find(conversationID: targetConversationID) {
            ensureSpecialistBotConversation(bot)
        } else if !conversations.contains(where: { $0.id == targetConversationID }),
                  summaries.contains(where: { $0.id == targetConversationID }) {
            await loadConversation(targetConversationID)?.value
        }

        guard conversations.contains(where: { $0.id == targetConversationID }) else {
            return DesktopBotDispatchResult(dispatched: false, status: "error", error: "目标会话不可用。")
        }

        // Per-target FIFO queue: if the target conversation is busy or already has queued bot messages, enqueue.
        let targetBusy = isConversationGenerating(targetConversationID)
            || !(botDispatchQueues[targetConversationID]?.isEmpty ?? true)
            || !canStartNewTaskImmediately(in: targetConversationID)
            || hasBackgroundWriter(targetConversationID)
            || mutatingBranchConversationIDs.contains(targetConversationID)

        if targetBusy {
            let item = DesktopPendingBotDispatch(
                id: UUID(),
                targetConversationID: targetConversationID,
                text: text,
                relay: relay,
                onCompleted: onCompleted
            )
            botDispatchQueues[targetConversationID, default: []].append(item)
            return DesktopBotDispatchResult(dispatched: true, status: "queued")
        }

        return startBotRelayGeneration(
            targetConversationID: targetConversationID,
            text: text,
            relay: relay,
            onCompleted: onCompleted
        )
    }

    @discardableResult
    private func startBotRelayGeneration(
        targetConversationID: UUID,
        text: String,
        relay: DesktopBotRelayMetadata,
        onCompleted: @escaping @MainActor (String?, UUID?) async -> Void
    ) -> DesktopBotDispatchResult {
        guard let index = conversations.firstIndex(where: { $0.id == targetConversationID }) else {
            return DesktopBotDispatchResult(dispatched: false, status: "error", error: "目标会话不可用。")
        }
        do {
            let request = try requestConfiguration(conversationID: targetConversationID)
            var message = try provider.userMessage(id: UUID(), text: text, attachments: [])
            let convString = targetConversationID.uuidString.lowercased()
            message.originRef = DesktopMessageOriginRef(
                conversationId: convString,
                originLedgerId: "local:\(convString)",
                eventId: message.id.uuidString.lowercased()
            )
            message.botRelay = relay
            conversations[index].messages.append(message)
            conversations[index].updatedAt = Date()
            persist(conversations[index])

            let taskTitle = "协作 · \(relay.fromName)"
            let tokenBefore = Set(activeTasks.keys)
            startGeneration(
                conversationID: targetConversationID,
                configuration: request.0,
                apiKey: request.1,
                triggerUserMessageID: message.id,
                taskTitle: taskTitle,
                statusInput: text
            )
            if let startedToken = activeTasks.keys.first(where: { !tokenBefore.contains($0) }) {
                botCompletionCallbacks[startedToken] = onCompleted
                return DesktopBotDispatchResult(dispatched: true, status: "dispatched")
            }
            return DesktopBotDispatchResult(dispatched: false, status: "error", error: "无法启动目标会话生成。")
        } catch {
            return DesktopBotDispatchResult(dispatched: false, status: "error", error: error.localizedDescription)
        }
    }

    func handleBotTurnFinished(
        conversationID: UUID,
        token: UUID,
        terminal: DesktopMessageState,
        assistantMessageID: UUID?,
        replyText: String?
    ) {
        let callback = botCompletionCallbacks.removeValue(forKey: token)

        if terminal == .complete,
           let cleanReply = replyText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cleanReply.isEmpty {
            if specialistBots.find(conversationID: conversationID) != nil {
                specialistBots.recordIncomingReply(
                    conversationID: conversationID,
                    preview: cleanReply,
                    messageID: assistantMessageID?.uuidString.lowercased()
                )
            }
        }

        if let callback {
            let finalText = terminal == .complete ? replyText : nil
            Task { @MainActor in
                await callback(finalText, assistantMessageID)
            }
        }

        drainNextBotDispatch(for: conversationID)
    }

    func drainNextBotDispatch(for conversationID: UUID) {
        guard var queue = botDispatchQueues[conversationID], !queue.isEmpty else { return }
        guard !isConversationGenerating(conversationID),
              canStartNewTaskImmediately(in: conversationID),
              !hasBackgroundWriter(conversationID),
              !mutatingBranchConversationIDs.contains(conversationID) else { return }
        let next = queue.removeFirst()
        if queue.isEmpty {
            botDispatchQueues.removeValue(forKey: conversationID)
        } else {
            botDispatchQueues[conversationID] = queue
        }
        let result = startBotRelayGeneration(
            targetConversationID: next.targetConversationID,
            text: next.text,
            relay: next.relay,
            onCompleted: next.onCompleted
        )
        if !result.dispatched {
            Task { @MainActor in
                await next.onCompleted(nil, nil)
            }
            drainNextBotDispatch(for: conversationID)
        }
    }

    // MARK: - Local Agent Message Reaction (`react_to_message`)

    /// Attaches or removes a local agent emoji reaction on a USER message in `conversationID`.
    /// - Enforces user-message-only targeting (rejects assistant/system/tool targets).
    /// - Deduplicates identical emoji (returns `applied: true, changed: false` without bumping seq).
    /// - Persists atomically via `persist(_:)`.
    @discardableResult
    func applyLocalAgentReaction(
        conversationID: UUID,
        targetMessageID: String? = nil,
        emoji rawEmoji: String?,
        updatedAtMs: Int64 = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
    ) -> DesktopLocalMessageReactionResult {
        let normalizedEmoji = rawEmoji?.trimmingCharacters(in: .whitespacesAndNewlines)
        let emoji = (normalizedEmoji?.isEmpty == false) ? normalizedEmoji : nil
        if let emoji, !DesktopMessageReactionConstants.regularWhitelist.contains(emoji) {
            return DesktopLocalMessageReactionResult(applied: false, error: "unsupported_emoji")
        }

        guard let convIndex = conversations.firstIndex(where: { $0.id == conversationID }) else {
            return DesktopLocalMessageReactionResult(applied: false, error: "conversation_not_found")
        }

        let normalizedTarget = targetMessageID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let msgIndex: Int?
        if let normalizedTarget, !normalizedTarget.isEmpty {
            let lower = normalizedTarget.lowercased()
            msgIndex = conversations[convIndex].messages.lastIndex(where: { msg in
                msg.id.uuidString.lowercased() == lower
                    || msg.originRef?.eventId.lowercased() == lower
            })
        } else {
            msgIndex = conversations[convIndex].messages.lastIndex(where: { $0.role == .user })
        }

        guard let msgIndex else {
            return DesktopLocalMessageReactionResult(applied: false, error: "message_not_found")
        }

        let targetMessage = conversations[convIndex].messages[msgIndex]
        guard targetMessage.role == .user else {
            return DesktopLocalMessageReactionResult(applied: false, error: "user_message_only")
        }

        let actor = DesktopMessageReactionConstants.actorAgent
        let existing = targetMessage.reactions[actor]
        if existing?.emoji == emoji {
            return DesktopLocalMessageReactionResult(
                applied: true,
                messageID: targetMessage.id.uuidString.lowercased(),
                emoji: emoji,
                changed: false
            )
        }

        let targetRef = targetMessage.resolvedOrigin(in: conversationID)
        let nextSeq = max(existing?.seq ?? 0, reactionLedger.currentSeq(for: targetRef, actor: actor)) + 1
        let applied = reactionLedger.apply(
            reactionEventId: nil,
            target: targetRef,
            actor: actor,
            emoji: emoji,
            seq: nextSeq,
            updatedAtMs: updatedAtMs,
            sourceLedgerId: targetRef.originLedgerId
        )
        guard applied else {
            return DesktopLocalMessageReactionResult(applied: false, error: "reaction_rejected")
        }

        conversations[convIndex].messages[msgIndex].originRef = targetRef
        conversations[convIndex].messages[msgIndex].reactions[actor] = reactionLedger.reactions(for: targetRef)[actor]
        if let emoji {
            animatedReactionKeys.insert("\(targetRef.canonicalKey)|\(actor)|\(nextSeq)|\(emoji)")
        }
        persist(conversations[convIndex])
        return DesktopLocalMessageReactionResult(
            applied: true,
            messageID: targetMessage.id.uuidString.lowercased(),
            emoji: emoji,
            changed: true
        )
    }
}

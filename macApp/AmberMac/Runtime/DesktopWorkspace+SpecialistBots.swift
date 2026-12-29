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

    var executionRecordIDs: Set<UUID> {
        var ids = dialogueRunConversationIDs.union(macDialogue?.executionConversationIDs ?? [])
        for task in scheduler?.tasks ?? [] where task.output == .newConversation {
            ids.formUnion(task.recentRuns.compactMap(\.conversationID))
            if let active = scheduledRunTaskConversations[task.id] { ids.insert(active) }
        }
        return ids
    }

    var recoveryMaterialIDs: Set<UUID> {
        get { Set((settings.defaults.stringArray(forKey: "desktop.recoveryMaterialIDs") ?? []).compactMap(UUID.init(uuidString:))) }
        set { settings.defaults.set(newValue.map(\.uuidString).sorted(), forKey: "desktop.recoveryMaterialIDs") }
    }

    private var mainExclusions: Set<UUID> {
        specialistBotConversationIDs.union(externalConversationIDs).union(archivedConversationIDs).union(executionRecordIDs).union(recoveryMaterialIDs)
    }

    var resolvedMainConversationID: UUID? {
        let excluded = mainExclusions
        if let main = primaryConversationID, !excluded.contains(main),
           summaries.contains(where: { $0.id == main }) || conversations.contains(where: { $0.id == main }) {
            return main
        }
        return summaries.first { !excluded.contains($0.id) }?.id
            ?? conversations.first { !excluded.contains($0.id) }?.id
    }

    // One migration per local library. Keep old rows, sync keys and per-message identities intact.
    func restorePrimaryConversation() async {
        let excluded = mainExclusions
        let candidates = summaries.filter { !excluded.contains($0.id) }
        if let raw = settings.defaults.string(forKey: Self.primaryConversationKey),
           let id = UUID(uuidString: raw), candidates.contains(where: { $0.id == id }) {
            primaryConversationID = id
            return
        }
        let synced = candidates.count > 1 ? await storage.syncedConversationIDs() : []
        primaryConversationID = candidates.filter { synced.contains($0.id) }
            .max { $0.updatedAt.timeIntervalSince($1.updatedAt) < 0 }?.id ?? candidates.first?.id
    }

    func isChatDestination(_ id: UUID) -> Bool {
        id == resolvedMainConversationID || specialistBots.find(conversationID: id)?.archived == false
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
        guard !isStorageReadOnlyLegacyFallback else { return bot.conversationID }
        let convID = bot.conversationID
        if !conversations.contains(where: { $0.id == convID }) && !summaries.contains(where: { $0.id == convID }) {
            let conversation = DesktopConversation(id: convID, title: bot.name)
            insertLoadedConversation(conversation)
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
        avatar: DesktopBotAvatarChange = .unchanged,
        selectImmediately: Bool = true
    ) throws -> DesktopSpecialistBot {
        guard !isStorageReadOnlyLegacyFallback else { throw DesktopRuntimeError.message(Self.readOnlyMessage) }
        let bot = try specialistBots.create(
            name: name,
            rolePrompt: rolePrompt,
            avatarEmoji: avatarEmoji,
            tagline: tagline,
            avatar: avatar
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
        rolePrompt: String? = nil,
        avatar: DesktopBotAvatarChange = .unchanged
    ) throws -> DesktopSpecialistBot? {
        guard !isStorageReadOnlyLegacyFallback else { throw DesktopRuntimeError.message(Self.readOnlyMessage) }
        let updated = try specialistBots.update(
            id: id,
            name: name,
            avatarEmoji: avatarEmoji,
            tagline: tagline,
            rolePrompt: rolePrompt,
            avatar: avatar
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
        guard let bot = specialistBots.find(id: botID), !bot.archived else { return }
        select(ensureSpecialistBotConversation(bot))
    }

    func selectMainConversation() {
        showMainConversation(resolvedMainConversationID)
    }

    private func showMainConversation(_ id: UUID?) {
        if let id {
            select(id)
        } else {
            createConversation()
        }
        cloudDialoguePresented = preferredMainHost == .cloud
    }

    func deleteSpecialistBot(id: String) throws {
        guard !isStorageReadOnlyLegacyFallback else { throw DesktopRuntimeError.message(Self.readOnlyMessage) }
        guard let existing = specialistBots.find(id: id) else { return }
        let convID = existing.conversationID
        guard !isLoading, !mutatingBranchConversationIDs.contains(convID), !hasBackgroundWriter(convID) else {
            throw DesktopRuntimeError.message("这条对话仍在运行或保存，请稍后再删除专职 Bot。")
        }
        let wasViewing = selectedID == convID
        let mainID = wasViewing ? resolvedMainConversationID : nil
        let hasConversation = summaries.contains { $0.id == convID }
        _ = try specialistBots.delete(id: id, deferAvatarCleanup: hasConversation)

        if hasConversation {
            delete(convID, onStorageSuccess: {
                self.specialistBots.removeUnusedAvatar(existing.avatarAsset)
            }, onStorageFailure: {
                try self.specialistBots.restore(existing)
            })
        }
        // The deleted bot must leave the candidate list before resolving an empty workspace.
        if wasViewing { showMainConversation(mainID) }
    }

    // MARK: - Bot Relay Async Dispatch & Per-Target Queue

    func dispatchBotRelayMessage(
        targetConversationID: UUID,
        text: String,
        relay: DesktopBotRelayMetadata,
        onCompleted: @escaping @MainActor (String?, UUID?) async -> Void
    ) async -> DesktopBotDispatchResult {
        guard !isStorageReadOnlyLegacyFallback else { return DesktopBotDispatchResult(dispatched: false, status: "error", error: Self.readOnlyMessage) }
        if let bot = specialistBots.find(conversationID: targetConversationID) {
            guard !bot.archived else {
                return DesktopBotDispatchResult(dispatched: false, status: "error", error: "专职 Bot 已归档。")
            }
            ensureSpecialistBotConversation(bot)
        }
        await loadConversation(targetConversationID)?.value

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

        drainReadyBotDispatches(preferredOwner: conversationID)
    }

    /// A finished run frees a global slot as well as its own conversation.
    func drainReadyBotDispatches(preferredOwner: UUID) {
        drainNextBotDispatch(for: preferredOwner)
        for owner in Array(botDispatchQueues.keys) where owner != preferredOwner {
            drainNextBotDispatch(for: owner)
        }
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
        guard !isStorageReadOnlyLegacyFallback else { return DesktopLocalMessageReactionResult(applied: false, error: Self.readOnlyMessage) }
        let normalizedEmoji = rawEmoji?.trimmingCharacters(in: .whitespacesAndNewlines)
        let emoji = (normalizedEmoji?.isEmpty == false) ? normalizedEmoji : nil
        if let emoji, !DesktopMessageReactionConstants.isAgentEmoji(emoji) {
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
        guard targetMessage.role == .user, targetMessage.botRelay == nil else {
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
        animatedReactionSequences[targetRef.canonicalKey, default: [:]][actor] = emoji == nil ? nil : nextSeq
        persist(conversations[convIndex])
        return DesktopLocalMessageReactionResult(
            applied: true,
            messageID: targetMessage.id.uuidString.lowercased(),
            emoji: emoji,
            changed: true
        )
    }
}

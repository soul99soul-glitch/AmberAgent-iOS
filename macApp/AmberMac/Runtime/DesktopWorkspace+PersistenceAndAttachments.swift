import AppKit
import Foundation
import Observation
@preconcurrency import GatewayCore

extension DesktopWorkspace {
    /// Produces a summary once an idle conversation approaches the model window, so the next turn starts
    /// from a compacted history instead of relying on the budget fit. The user's manual control
    /// (「压缩上下文」/「恢复完整上下文」) keeps working exactly as before.
    func scheduleAutomaticCompaction(owner: UUID) {
        guard !isStorageReadOnlyLegacyFallback else { return }
        guard !generatingConversationIDs.contains(owner), !isLoading, !mutatingBranchConversationIDs.contains(owner),
              !isManagingBackup, !hasBackgroundWriter(owner), !insights.activeOwners.contains(owner),
              // A conversation that is not durably saved must not start another model call on top of it.
              !unsavedConversationIDs.contains(owner), !unsavedMetadataIDs.contains(owner),
              !agentTasks.records.contains(where: { $0.conversationID == owner && $0.approval != nil }),
              let conversation = conversations.first(where: { $0.id == owner }),
              let boundary = DesktopContextBudget.compactionBoundary(insights.currentTopic(conversation.messages, owner: owner)),
              autoCompaction.mayCompact(owner) else { return }
        // Measure what the next request would actually send: after a compaction that is the summary plus the
        // uncovered tail, so the same stored history does not trigger a fresh full summary every turn.
        guard DesktopContextBudget.needsCompaction(
            insights.prepare(messages: conversation.messages, conversationID: owner),
            model: settings.selectedProvider?.selectedModel, extraText: settings.systemPrompt) else { return }
        // Nothing new to fold in: the existing summary already covers everything the boundary would.
        let covered = insights.value(.compact, for: conversation)?.sourceMessageIDs.count ?? 0
        guard boundary + insights.topicPrefix(owner).count > covered else { return }
        do {
            let request = try requestConfiguration(.compaction)
            // Snapshot the checkpoint count *before* the attempt: "is there a summary?" is true forever once one
            // exists, which made a failed retry look successful and defeated the cooldown.
            let before = insights.checkpointCount(owner)
            insights.generate(.compact, conversation: conversation, configuration: request.0,
                apiKey: request.1, provider: provider) { [weak self] ids in
                self?.conversations.first(where: { $0.id == owner })?.messages.map(\.id) == ids
            }
            // A failed attempt cools down instead of firing again on every following turn.
            Task { [weak self] in
                await self?.insights.waitUntilIdle(owner)
                guard let self else { return }
                let after = self.insights.checkpointCount(owner)
                self.autoCompaction.record(owner,
                    succeeded: DesktopAutoCompactionOutcome(before: before, after: after).succeeded)
            }
        } catch {
            // No auxiliary model configured: the request budget still protects the next turn.
        }
    }

    func delete(_ id: UUID, onStorageSuccess: (@MainActor () -> Void)? = nil,
                onStorageFailure: (@MainActor () throws -> Void)? = nil) {
        guard allowConversationWrite() else { return }
        guard !mutatingBranchConversationIDs.contains(id) else {
            recordError("正在保存消息更改，请稍候再删除会话。", owner: id); return
        }
        guard let summary = summaries.first(where: { $0.id == id }) else { return }
        if dialogueRunConversationIDs.contains(id) {
            recordError("请先停止正在这条会话中执行的 Mac 委派任务。", owner: id); return
        }
        if imageGeneration.ownerID == id { imageGeneration.cancel() }
        agentTasks.revokeSessionTrust(for: id)
        for record in agentTasks.records where record.background?.origin == id {
            if let running = backgroundGenerations[record.id] {
                agentTasks.cancel(record.id)
                running.cancel()
            } else if [.running, .waiting].contains(record.status) {
                agentTasks.cancel(record.id)
            } else if record.status == .interrupted {
                let recordID = record.id
                agentTasks.cancel(recordID)
                Task { @MainActor [agentTasks] in
                    await agentTasks.finish(recordID, status: .cancelled, error: "原会话已删除，后台任务已停止。", notify: false)
                }
            }
        }
        scheduledGenerations[id]?.cancel()
        queuedRequestTasks[id]?.task.cancel()
        queuedRequestTasks[id] = nil
        readySupplementRuns[id] = nil
        botDispatchQueues[id] = nil
        if generatingConversationIDs.contains(id) {
            stop(id)
            clearGeneration(for: id)
        }
        supplementTargets[id] = nil
        for item in attachmentTasks.values where item.owner == id { item.task.cancel() }
        titles.cancel(id)
        recipes.cancel(conversationID: id)
        collaborations.cancel(parentConversationID: id)
        let recoverable = conversations.first { $0.id == id }
        let savedWindow = conversationWindows[id]
        let savedDraft = selectedID == id ? draft : drafts[id]
        let savedAttachments = selectedID == id ? pendingAttachments : attachments[id]
        let savedQueue = instructionQueue.filter { $0.conversationID == id }
        summaries.removeAll { $0.id == id }
        removeLoadedConversation(id)
        drafts[id] = nil
        attachments[id] = nil
        attachmentDraftAnchors[id] = nil
        instructionQueue.removeAll { $0.conversationID == id }
        refreshSidebar()
        if selectedID == id {
            selectedID = nil
            reloadFiles()
            draft = ""
            pendingAttachments = []
            errorMessage = nil
            if let next = visibleFallbackConversationID { select(next) }
        }
        drainReadyBotDispatches(preferredOwner: id)
        enqueue {
            do {
                var cleanupFailed = false
                do { try await self.storage.delete(id) }
                catch DesktopConversationDeletionError.interactionCleanupFailed { cleanupFailed = true }
                onStorageSuccess?()
                if self.archivedConversationIDs.contains(id) { self.archivedConversationIDs.remove(id) }
                self.unsavedConversationIDs.remove(id)
                self.unsavedMetadataIDs.remove(id)
                self.durableConversationIDs.remove(id)
                self.conversationErrors[id] = nil
                self.fileErrors[id] = nil
                self.fileReadFailures.remove(id)
                DesktopContinuityContextRecord.remove(for: id, defaults: self.cloudSelf?.defaults ?? .standard)
                DesktopHandoffSourcePointer.remove(for: id, defaults: self.cloudSelf?.defaults ?? .standard)
                self.pendingAutoGreetByConversation[id] = nil
                self.insights.remove(id)
                self.boost.forget(id)
                await self.cloudSelf?.refreshCollabUnread(afterDeleting: id)
                await self.intelligentUIHost.removeConversation(id)
                if !self.artifactShelf.removeConversation(id) { cleanupFailed = true }
                do { try await self.files.removeConversation(id) }
                catch { cleanupFailed = true }
                if cleanupFailed {
                    self.recordError("会话已删除，部分相关资料清理失败，请检查文件夹权限。", owner: nil)
                }
            } catch {
                do {
                    try onStorageFailure?()
                } catch {
                    self.recordError("无法恢复专职 Bot 设置。请检查磁盘或文件权限。", owner: self.selectedID)
                }
                if let recoverable {
                    self.conversationWindows[id] = savedWindow
                    self.insertLoadedConversation(recoverable)
                }
                self.summaries = DesktopConversationSummary.ordered(self.summaries + [summary])
                self.refreshSidebar()
                self.drafts[id] = savedDraft
                self.attachments[id] = savedAttachments
                let restoredIDs = Set(recoverable?.messages.map(\.id) ?? [])
                for var item in savedQueue {
                    if item.status == .delivering {
                        item.status = restoredIDs.contains(item.id) ? .awaitingSave : .pending
                    }
                    self.instructionQueue.append(item)
                }
                if self.selectedID == nil { self.select(id) }
                self.recordError("删除失败，会话已恢复。请检查磁盘或文件权限后重试。", owner: id)
            }
        }
    }

    func rename(_ id: UUID, title: String) {
        guard allowConversationWrite() else { return }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let index = summaries.firstIndex(where: { $0.id == id }) else { return }
        summaries[index].title = title
        if let full = conversations.firstIndex(where: { $0.id == id }) { conversations[full].title = title }
        let renamed = summaries[index]
        if !normalizedSearch.isEmpty { scheduleSearch() } else { refreshSidebar() }
        persistMetadata(renamed)
    }

    func togglePin(_ id: UUID) {
        guard allowConversationWrite() else { return }
        guard let index = summaries.firstIndex(where: { $0.id == id }) else { return }
        let value = !summaries[index].isPinned
        summaries[index].isPinned = value
        if let full = conversations.firstIndex(where: { $0.id == id }) { conversations[full].isPinned = value }
        let summary = summaries[index]
        summaries = DesktopConversationSummary.ordered(summaries)
        refreshSidebar()
        persistMetadata(summary)
    }

    func persist(_ value: DesktopConversation, streamingCheckpoint: Bool = false) {
        guard !isStorageReadOnlyLegacyFallback else { return }
        if streamingCheckpoint {
            guard lastStreamingCheckpoints[value.id] != value else { return }
            lastStreamingCheckpoints[value.id] = value
        } else {
            lastStreamingCheckpoints[value.id] = nil
        }
        noteConversationHistory(value, edited: !streamingCheckpoint)
        updateSummary(value)
        let capturedWindowStartSeq = windowStartSeq(for: value.id)
        let projections = collabWrites[value.id] ?? []
        enqueue(ownerID: value.id) {
            var value = value
            for projection in projections { projection.merge(into: &value) }
            let savedWindow = try await self.storage.saveWindow(value, windowStartSeq: capturedWindowStartSeq)
            let saved = savedWindow.conversation
            guard let index = self.conversations.firstIndex(where: { $0.id == value.id }) else { return }
            self.applySavedWindow(savedWindow, for: value.id)
            self.durableConversationIDs.insert(value.id)
            // Keep first-match semantics from the old linear searches without paying O(N²)
            // when a long conversation is checkpointed during streaming.
            var previousByID: [UUID: DesktopMessage] = [:]
            previousByID.reserveCapacity(value.messages.count)
            for message in value.messages where previousByID[message.id] == nil {
                previousByID[message.id] = message
            }
            var savedByID: [UUID: DesktopMessage] = [:]
            savedByID.reserveCapacity(saved.messages.count)
            for message in saved.messages where savedByID[message.id] == nil {
                savedByID[message.id] = message
            }
            let durableIDs = Set(savedByID.keys)
            // Only the first durable acknowledgement adds a live follow-up to the handoff request.
            for item in self.instructionQueue where item.conversationID == value.id && item.kind == .supplement
                && durableIDs.contains(item.id) {
                guard let active = self.activeTasks[item.runID], active.ownedMessageIDs.contains(item.id),
                      let source = self.handoffSource(active) else { continue }
                active.run.submittedText = [self.instruction(active, source), item.text].joined(separator: "\n")
            }
            self.instructionQueue.removeAll { $0.conversationID == value.id && durableIDs.contains($0.id) }
            // The saved full document is the next base; newer visible messages remain owned by their run.
            if let canonical = saved.canonicalJSON { self.conversations[index].canonicalJSON = canonical }
            for messageIndex in self.conversations[index].messages.indices {
                let current = self.conversations[index].messages[messageIndex]
                guard let previous = previousByID[current.id], current == previous,
                      let actual = savedByID[current.id] else { continue }
                var reconciled = current
                reconciled.canonicalJSON = actual.canonicalJSON
                reconciled.unsupportedPartCount = actual.unsupportedPartCount
                reconciled.nodeID = actual.nodeID
                reconciled.variantIDs = actual.variantIDs
                reconciled.editableTextPartIndex = actual.editableTextPartIndex
                reconciled.editableText = actual.editableText
                reconciled.estimatedTokens = actual.estimatedTokens
                reconciled.images = actual.images
                reconciled.videos = actual.videos
                reconciled.audios = actual.audios
                reconciled.tools = actual.tools
                reconciled.parts = actual.parts
                if current != reconciled { self.conversations[index].messages[messageIndex] = reconciled }
            }
            self.updateSummary(self.conversations[index])
        }
    }

    func persistMetadata(_ value: DesktopConversation) {
        noteConversationHistory(value)
        updateSummary(value)
        persistMetadata(DesktopConversationSummary(value))
    }

    func persistMetadata(_ value: DesktopConversationSummary) {
        enqueue(ownerID: value.id, kind: .metadata) {
            try await self.storage.updateMetadata(value.id, title: value.title, isPinned: value.isPinned)
            if !self.normalizedSearch.isEmpty { self.scheduleSearch() }
        }
    }

    func enqueue(ownerID: UUID? = nil, kind: WriteKind = .messages,
        _ action: @escaping @MainActor () async throws -> Void) {
        guard !isStorageReadOnlyLegacyFallback else { return }
        if let ownerID { pendingConversationWrites[ownerID, default: 0] += 1 }
        let previous = persistence
        persistence = Task { [weak self] in
            defer {
                if let self, let ownerID, let count = pendingConversationWrites[ownerID] {
                    pendingConversationWrites[ownerID] = count > 1 ? count - 1 : nil
                    #if !AMBER_MAC_PREVIEW && canImport(Shared)
                    if count == 1, !unsavedConversationIDs.contains(ownerID) { autonomy?.didPersist(ownerID) }
                    #endif
                    evictInactiveConversations()
                }
            }
            await previous?.value
            do {
                try await action()
                if let ownerID {
                    if kind == .metadata { self?.unsavedMetadataIDs.remove(ownerID) }
                    else { self?.unsavedConversationIDs.remove(ownerID) }
                    if let self, !unsavedConversationIDs.contains(ownerID), !unsavedMetadataIDs.contains(ownerID),
                       conversationErrors[ownerID] == Self.saveFailureMessage {
                        conversationErrors[ownerID] = nil
                        if selectedID == ownerID, errorMessage == Self.saveFailureMessage { errorMessage = nil }
                    }
                }
            } catch {
                if let ownerID {
                    if kind == .metadata { self?.unsavedMetadataIDs.insert(ownerID) }
                    else {
                        self?.unsavedConversationIDs.insert(ownerID)
                        self?.lastStreamingCheckpoints[ownerID] = nil
                        if let self {
                            let submitted = Set(conversations.first(where: { $0.id == ownerID })?.messages.map(\.id) ?? [])
                            for index in instructionQueue.indices where instructionQueue[index].conversationID == ownerID
                                && submitted.contains(instructionQueue[index].id) {
                                instructionQueue[index].status = .awaitingSave
                            }
                        }
                    }
                }
                self?.recordError(Self.saveFailureMessage, owner: ownerID)
            }
        }
    }

    func recordError(_ message: String, owner: UUID?) {
        if let owner { conversationErrors[owner] = message }
        if owner == nil || selectedID == owner { errorMessage = message }
    }

    func conversationError(for owner: UUID) -> String? { conversationErrors[owner] }

    // App termination awaits the same serialized writer used by stream checkpoints.
    func flush() async -> Bool {
        for task in Array(fileTasks.values) { await task.value }
        return await flushConversationWrites()
    }

    func flushConversationWrites() async -> Bool {
        for token in Array(stoppingTaskIDs) {
            await activeTasks[token]?.task?.value
        }
        for owner in Array(stoppingConversationIDs) {
            for task in activeTasks(in: owner) {
                await task.task?.value
            }
        }
        for entry in Array(queuedRequestTasks.values) { await entry.task.value }
        for item in Array(attachmentTasks.values) { await item.task.value }
        for task in Array(collaborationSaveTasks.values) { await task.value }
        for task in Array(branchMutationTasks.values) { await task.value }
        await persistence?.value
        let pending = conversations.filter { unsavedConversationIDs.contains($0.id) }
        for conversation in pending { persist(conversation) }
        let metadata = summaries.filter { unsavedMetadataIDs.contains($0.id) }
        for summary in metadata { persistMetadata(summary) }
        await persistence?.value
        try? await intelligentUIStateStore.flush()
        return unsavedConversationIDs.isEmpty && unsavedMetadataIDs.isEmpty
    }
    func waitUntilLoaded() async { await loadingTask?.value }

    var canAcceptAttachments: Bool {
        !isStorageReadOnlyLegacyFallback && !isLoading && !isLoadingSelectedConversation && !selectedConversationUnavailable
            && !isSelectedConversationMutatingBranch && !isManagingBackup
    }

    /// Handles ⌘V / Paste from the given pasteboard when it carries file URLs or image data.
    /// Returns `true` when the pasteboard contained an attachment payload (even if rejected due to current state),
    /// or `false` when it only carries plain text so the text editor can paste normally.
    @discardableResult
    func pasteFromPasteboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        let urls = DesktopPasteboardImport.fileURLs(from: pasteboard)
        if !urls.isEmpty {
            guard canAcceptAttachments else { return true }
            addAttachments(urls)
            return true
        }
        if let image = DesktopPasteboardImport.imagePayload(from: pasteboard) {
            guard canAcceptAttachments else { return true }
            addImageAttachment(data: image.data, name: image.name)
            return true
        }
        return false
    }

    @discardableResult
    func dropFiles(_ urls: [URL]) -> Bool {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty, canAcceptAttachments else { return false }
        addAttachments(files)
        return true
    }

    @discardableResult
    func addAttachments(_ urls: [URL]) -> Task<Void, Never>? {
        importAttachments {
            var documents: [DesktopImportedDocument] = []
            for url in urls { documents.append(try await DesktopDocumentImport.read(url)) }
            return documents
        }
    }

    @discardableResult
    func addImageAttachment(data: Data, name: String = "剪贴板图片.png") -> Task<Void, Never>? {
        importAttachments { [try await DesktopDocumentImport.readImageData(data, name: name)] }
    }

    func importAttachments(_ read: @escaping @Sendable () async throws -> [DesktopImportedDocument]) -> Task<Void, Never>? {
        guard !isLoading, !selectedConversationUnavailable else { return nil }
        if selectedID == nil { createConversation() }
        guard let owner = selectedID else { return nil }
        let anchorDraft = selectedID == owner ? draft : (drafts[owner] ?? "")
        let token = UUID()
        attachmentLoadCounts[owner, default: 0] += 1
        let task = Task {
            defer {
                attachmentLoadCounts[owner, default: 1] -= 1
                if attachmentLoadCounts[owner] == 0 { attachmentLoadCounts[owner] = nil }
                attachmentTasks[token] = nil
            }
            var copied = false
            do {
                let imported = try await read()
                guard summaries.contains(where: { $0.id == owner }) else { return }
                let beforeCopy = selectedID == owner ? pendingAttachments : attachments[owner] ?? []
                try validateAttachmentBudget(beforeCopy + imported)
                for document in imported {
                    try Task.checkCancellation()
                    if let source = document.sourceURL { _ = try await files.importFile(conversationID: owner, from: source); copied = true }
                    else if let url = document.image?.dataURL, let comma = url.firstIndex(of: ","),
                            let data = Data(base64Encoded: String(url[url.index(after: comma)...])) {
                        _ = try await files.importData(conversationID: owner, name: document.name, data: data)
                        copied = true
                    }
                }
                guard summaries.contains(where: { $0.id == owner }) else { return }
                let existing = selectedID == owner ? pendingAttachments : attachments[owner] ?? []
                let result = existing + imported
                try validateAttachmentBudget(result)
                for document in imported where document.kind == .image {
                    attachmentDraftAnchors[owner, default: [:]][document.id] = anchorDraft
                }
                if selectedID == owner { reloadFiles() }
                attachments[owner] = result
                if selectedID == owner { pendingAttachments = result }
            } catch is CancellationError { }
            catch {
                let message = error.localizedDescription + (copied ? " 已导入的文件仍保存在会话工作区中。" : "")
                recordError(message, owner: owner)
                if copied, selectedID == owner { reloadFiles() }
            }
        }
        attachmentTasks[token] = (owner, task)
        return task
    }

    func validateAttachmentBudget(_ documents: [DesktopImportedDocument]) throws {
        guard documents.count <= 8,
              documents.reduce(0, { $0 + $1.byteCount }) <= 64 * 1_024 * 1_024,
              documents.reduce(0, { $0 + $1.text.utf8.count }) <= 2_000_000 else {
            throw DesktopRuntimeError.message("一次最多添加 8 个附件，文件总计不超过 64 MB，提取文字不超过 2 MB。")
        }
    }

    func addGeneratedImageAttachments(_ documents: [DesktopImportedDocument], to owner: UUID) throws {
        guard !isManagingBackup else { throw DesktopRuntimeError.message("备份或恢复进行中，请完成后再加入附件。") }
        guard summaries.contains(where: { $0.id == owner }) else {
            throw DesktopRuntimeError.message("原会话已删除，生成的图片未加入附件。")
        }
        let existing = selectedID == owner ? pendingAttachments : attachments[owner] ?? []
        var ids = Set(existing.map(\.id))
        let result = existing + documents.filter { ids.insert($0.id).inserted }
        try validateAttachmentBudget(result)
        attachments[owner] = result
        if selectedID == owner { pendingAttachments = result; reloadFiles() }
    }

    func generateImages(ownerID: UUID, prompt: String, aspectRatio: IOSImageAspectRatio = .square,
                        count: Int = 1, style: String = "", sourceImageURL: String? = nil) async throws -> [DesktopGeneratedImageArtifact] {
        guard plugins.isCoreEnabled(.imageGeneration) else {
            throw DesktopRuntimeError.message("图片生成核心插件已停用，请先在设置 → 插件中启用。")
        }
        guard !isManagingBackup else { throw DesktopRuntimeError.message("备份或恢复进行中，请完成后再生成图片。") }
        guard summaries.contains(where: { $0.id == ownerID }) else {
            throw DesktopRuntimeError.message("原会话已删除，无法开始生成图片。")
        }
        return try await imageGeneration.generate(ownerID: ownerID, prompt: prompt,
            aspectRatio: aspectRatio, count: count, style: style, sourceImageURL: sourceImageURL)
    }

    func retryGeneratedImageSaving(ownerID: UUID) async throws -> [DesktopGeneratedImageArtifact] {
        guard !isManagingBackup else { throw DesktopRuntimeError.message("备份或恢复进行中，请完成后再保存图片。") }
        guard summaries.contains(where: { $0.id == ownerID }) else {
            throw DesktopRuntimeError.message("原会话已删除，无法保存生成的图片。")
        }
        return try await imageGeneration.retrySaving(ownerID: ownerID)
    }

    func removeAttachment(_ id: UUID) {
        pendingAttachments.removeAll { $0.id == id }
        if let selectedID {
            attachments[selectedID] = pendingAttachments
            attachmentDraftAnchors[selectedID]?[id] = nil
        }
    }

    @discardableResult
    func reloadFiles() -> Task<Void, Never>? {
        fileStatusMessage = nil
        filesToken = UUID()
        let token = filesToken
        filePreviewToken = UUID()
        filePreview = nil
        filePreviewErrorMessage = nil
        isLoadingFilePreview = false
        selectedFiles = []
        selectedFilesTruncated = false
        fileErrorMessage = nil
        guard let owner = selectedID else { isLoadingFiles = false; return nil }
        fileErrorMessage = fileErrors[owner]
        isLoadingFiles = true
        return Task {
            do {
                let listing = try await files.listing(conversationID: owner)
                guard selectedID == owner, filesToken == token else { return }
                selectedFiles = listing.files
                selectedFilesTruncated = listing.truncated
                if fileReadFailures.remove(owner) != nil { recordFileError(nil, owner: owner) }
            } catch {
                guard selectedID == owner, filesToken == token else { return }
                recordFileError("读取工作区文件失败。请重试或检查文件夹权限。", owner: owner, isRead: true)
            }
            guard selectedID == owner, filesToken == token else { return }
            isLoadingFiles = false
        }
    }

}

// MARK: - Agent lifecycle actions on existing workspace records

@MainActor extension DesktopWorkspace {
    var archivedConversationIDs: Set<UUID> {
        get { Set((settings.defaults.stringArray(forKey: "desktop.conversations.archived") ?? []).compactMap(UUID.init(uuidString:))) }
        set { settings.defaults.set(newValue.map(\.uuidString).sorted(), forKey: "desktop.conversations.archived") }
    }

    var visibleFallbackConversationID: UUID? {
        resolvedMainConversationID
    }

    func manageExtendedData(domain: String, action: String, arguments: [String: Any]) async throws -> [String: Any] {
        let action = domain == "schedule" && action == "get" ? "read" : action
        let id = (arguments["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let values = arguments["values"] as? [String: Any] ?? [:]
        let unsupported: [String: Any] = ["ok": false, "status": "unsupported", "domain": domain, "action": action]
        let missing: [String: Any] = ["ok": false, "status": "not_found"]
        let invalid: [String: Any] = ["ok": false, "status": "invalid_arguments"]
        let success: [String: Any] = ["ok": true, "id": id]
        let limit = min(100, max(1, arguments["limit"] as? Int ?? 50))
        let state = arguments["state"] as? String ?? "active"
        guard ["active", "archived", "all"].contains(state),
              arguments["values"] == nil || arguments["values"] is [String: Any] else { return invalid }
        if !["list", "read"].contains(action), isStorageReadOnlyLegacyFallback {
            throw DesktopRuntimeError.message(Self.readOnlyMessage)
        }
        let owner = (arguments["_owner"] as? String).flatMap(UUID.init(uuidString:))
        let title = ((values["title"] ?? values["name"]) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        func text(_ value: String) -> String {
            if value.contains("PRIVATE KEY-----") { return DesktopHistoryRedaction.mask }
            return DesktopPluginHistory.redact(DesktopMacDialogueCoordinator.redact(value))
        }
        func export(_ contents: String, fallback: String) async throws -> [String: Any] {
            guard let owner, !specialistBotConversationIDs.contains(owner), !externalConversationIDs.contains(owner)
                else { return invalid }
            let path = values["path"] as? String ?? fallback
            let file = try await files.write(conversationID: owner, path: path, data: Data(text(contents).utf8), overwrite: false)
            if owner == selectedID { _ = reloadFiles() }
            return ["ok": true, "id": id, "path": file.id, "bytes": file.byteCount]
        }
        switch domain {
        case "conversation":
            let excluded = specialistBotConversationIDs.union(externalConversationIDs).union(executionRecordIDs)
            let archived = archivedConversationIDs
            func summary(_ item: DesktopConversationSummary) -> [String: Any] {
                ["id": item.id.uuidString, "title": text(item.title), "pinned": item.isPinned,
                 "archived": archived.contains(item.id), "count": item.messageCount]
            }
            if action == "list" {
                let matches = summaries.filter { !excluded.contains($0.id) && (state == "all" || archived.contains($0.id) == (state == "archived")) }
                return ["ok": true, "items": matches.prefix(limit).map(summary), "total": matches.count]
            }
            guard let target = UUID(uuidString: id), !excluded.contains(target),
                  let current = summaries.first(where: { $0.id == target }) else { return missing }
            if action == "read" { return ["ok": true, "item": summary(current)] }
            if action == "export" {
                let snapshot: DesktopConversation
                if conversations.contains(where: { $0.id == target }) {
                    snapshot = try await completeConversationSnapshot(for: target)
                } else if let stored = try await storage.load(target) { snapshot = stored }
                else { return missing }
                return try await export(DesktopConversationExport.markdown(snapshot), fallback: "conversation-\(id).md")
            }
            guard !isLoading, !isManagingBackup, !isStorageReadOnlyLegacyFallback, !mutatingBranchConversationIDs.contains(target)
                else { return ["ok": false, "status": "busy"] }
            switch action {
            case "archive", "unarchive":
                let archive = action == "archive"
                if archive && target == resolvedMainConversationID { return unsupported }
                if archive {
                    archivedConversationIDs.insert(target)
                    agentTasks.revokeSessionTrust(for: target)
                    for record in agentTasks.records where record.background?.origin == target {
                        if let running = backgroundGenerations[record.id] {
                            agentTasks.cancel(record.id)
                            running.cancel()
                        } else if [.running, .waiting].contains(record.status) {
                            agentTasks.cancel(record.id)
                        } else if record.status == .interrupted {
                            let recordID = record.id
                            agentTasks.cancel(recordID)
                            Task { @MainActor [agentTasks] in
                                await agentTasks.finish(recordID, status: .cancelled, error: "原会话已归档，后台任务已停止。", notify: false)
                            }
                        }
                    }
                } else { archivedConversationIDs.remove(target) }
                refreshSidebar()
                return ["ok": archivedConversationIDs.contains(target) == archive, "id": id, "archived": archivedConversationIDs.contains(target)]
            case "rename":
                guard let title, (1...200).contains(title.count) else { return invalid }
                rename(target, title: title)
            case "pin", "unpin":
                if current.isPinned != (action == "pin") { togglePin(target) }
            case "delete":
                guard target != resolvedMainConversationID else { return unsupported }
                guard target != owner, !generatingConversationIDs.contains(target), !hasBackgroundWriter(target) else {
                    return ["ok": false, "status": "busy"]
                }
                delete(target)
            default: return unsupported
            }
            await persistence?.value
            let saved = try await storage.listSummaries().first { $0.id == target }
            if action == "delete" { return saved == nil && !summaries.contains(where: { $0.id == target }) ? success : ["ok": false, "status": "failed"] }
            guard let saved, !unsavedMetadataIDs.contains(target),
                  action == "rename" ? saved.title == title : saved.isPinned == (action == "pin") else {
                return ["ok": false, "status": "failed"]
            }
            return ["ok": true, "item": summary(saved)]
        case "inbox":
            guard let macDialogue else { return unsupported }
            let letters = macDialogue.inboxLetters(archived: state == "archived" || action == "unarchive",
                                                   includeAll: state == "all" || action != "list")
            func envelope(_ letter: DesktopExternalLetter) -> [String: Any] {
                ["id": letter.id, "sender": text(letter.sender), "role": "external_agent",
                 "read": letter.isRead, "pending": letter.pending, "resolved": letter.resolved, "archived": letter.archived]
            }
            if action == "list" { return ["ok": true, "items": letters.prefix(limit).map(envelope), "total": letters.count] }
            guard let letter = letters.first(where: { $0.id == id }) else { return missing }
            if action == "read" {
                var item = envelope(letter)
                item["text"] = text(letter.text)
                item["reply"] = letter.reply.map(text)
                return ["ok": true, "item": item]
            }
            guard ["mark_read", "resolve", "archive", "unarchive"].contains(action) else { return unsupported }
            try macDialogue.updateInboxLetter(id: id, action: action)
            return success
        case "artifact":
            guard let owner, !specialistBotConversationIDs.contains(owner), !externalConversationIDs.contains(owner) else { return invalid }
            let pins = artifactShelf.pins(for: owner)
            func metadata(_ pin: DesktopPinnedSnippet) -> [String: Any] {
                ["id": pin.id.uuidString, "kind": pin.kind.rawValue, "name": text(pin.displayName ?? pin.codeLanguage ?? pin.kind.rawValue)]
            }
            if action == "list" { return ["ok": true, "items": pins.prefix(limit).map(metadata), "total": pins.count] }
            guard let target = UUID(uuidString: id), let pin = pins.first(where: { $0.id == target }) else { return missing }
            switch action {
            case "read": return ["ok": true, "item": metadata(pin), "text": text(pin.text)]
            case "export": return try await export(pin.text, fallback: "artifact-\(id).txt")
            case "rename":
                guard let title, (1...120).contains(title.count) else { return invalid }
                try artifactShelf.updateSnippet(target, in: owner, name: title)
            case "delete": try artifactShelf.updateSnippet(target, in: owner, name: nil)
            default: return unsupported
            }
            return success
        case "recipe":
            let store = recipes.store
            if action == "list" {
                let items: [[String: Any]] = store.recipes.map { ["id": $0.id, "enabled": $0.enabled, "version": text($0.manifest.version)] }
                return ["ok": true, "items": Array(items.prefix(limit)), "total": items.count]
            }
            guard let current = store.recipes.first(where: { $0.id == id }) else { return missing }
            switch action {
            case "read": return ["ok": true, "id": id, "version": text(current.manifest.version), "enabled": current.enabled]
            case "update":
                guard let json = values["json"] as? String, !json.isEmpty else { return invalid }
                try store.saveRecipe(name: id, json: json)
            case "enable", "disable": try store.setEnabled(id, enabled: action == "enable")
            case "rollback": try store.rollbackRecipe(name: id)
            case "delete":
                try store.deleteRecipe(name: id)
                return ["ok": !store.recipes.contains { $0.id == id }, "id": id, "status": "deleted"]
            default: return unsupported
            }
            guard let saved = store.recipes.first(where: { $0.id == id }) else { return missing }
            return ["ok": true, "id": id, "enabled": saved.enabled, "version": text(saved.manifest.version)]
        case "schedule":
            guard let scheduler else { return unsupported }
            await scheduler.waitUntilLoaded()
            if action == "list" {
                let items: [[String: Any]] = try scheduler.tasks.map {
                    try $0.styleInfo().merging(["id": $0.id.uuidString, "enabled": $0.enabled, "name": text($0.name)]) { _, new in new }
                }
                return ["ok": true, "items": Array(items.prefix(limit)), "total": items.count]
            }
            guard let target = UUID(uuidString: id), let task = scheduler.tasks.first(where: { $0.id == target }) else { return missing }
            switch action {
            case "read":
                return try task.styleInfo(detail: true).merging(["ok": true, "id": id, "name": text(task.name),
                    "enabled": task.enabled, "rule": DesktopScheduleText.rule(task), "prompt": text(task.prompt)]) { _, new in new }
            case "update", "enable", "disable":
                var update: [String: Any] = action == "update" ? values : ["enabled": action == "enable"]
                let fields = ScheduledCardEdit.keys.union(["name", "prompt", "rule", "hour", "minute", "weekdays", "interval_minutes", "at", "use_tools", "enabled"])
                guard !update.isEmpty, Set(update.keys).isSubset(of: fields),
                      ["enabled", "use_tools"].allSatisfy({ update[$0] == nil || update[$0] is Bool }) else { return invalid }
                update["id"] = id
                _ = try await DesktopScheduleTools.perform("schedule_update", arguments: update, scheduler: scheduler)
                guard let saved = scheduler.tasks.first(where: { $0.id == target }) else { return missing }
                return try saved.styleInfo().merging(["ok": true, "id": id, "name": text(saved.name), "enabled": saved.enabled, "rule": DesktopScheduleText.rule(saved)]) { _, new in new }
            case "run_now":
                guard !task.approval.autoApproveHighRisk, !task.approval.autoApproveOrdinary, task.approval.delegated == nil else {
                    return ["ok": false, "status": "requires_user_action"]
                }
                if let error = scheduler.runNow(target) { throw DesktopRuntimeError.message(error) }
                return ["ok": true, "id": id, "status": "started"]
            case "delete":
                guard !task.hasUnattendedAutoOrDelegatedApproval else {
                    return ["ok": false, "status": "requires_user_action"]
                }
                await scheduler.delete(target)
                return scheduler.tasks.contains(where: { $0.id == target }) ? ["ok": false, "status": "failed"] : success
            default: return unsupported
            }
        case "storyline":
            guard let cloudSelf, cloudSelf.connection != nil, let client = cloudSelf.activeCloudClient else { return unsupported }
            if ["update", "unmute", "resume"].contains(action) {
                // Muting erases the search text. A resume must supply fresh public keywords.
                let original = conversations.first { $0.id == owner }?.messages.last { $0.role == .user }?.text
                    .filter { !$0.isWhitespace } ?? ""
                guard !id.isEmpty, let patch = values as? [String: String], !patch.isEmpty,
                      action == "update" || patch.count == 2,
                      patch.allSatisfy({ key, value in
                          ["questionSummary", "searchQuery"].contains(key) &&
                              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                              value.count <= 240 && text(value) == value &&
                              IOSCredentialRedactor.redactCredentials(value) == value &&
                              (original.isEmpty || !value.filter { !$0.isWhitespace }.contains(original))
                      }), arguments["revision"] == nil || arguments["revision"] is Int64 else { return invalid }
                let result = try await client.editStoryline(id: id, action: action, values: patch,
                                                            revision: arguments["revision"] as? Int64)
                guard client === cloudSelf.activeCloudClient else { throw CancellationError() }
                let refreshed: Bool
                do { try await cloudSelf.refreshStorylines(); refreshed = true }
                catch { refreshed = false }
                return ["ok": true, "id": result.id, "status": result.status, "revision": result.revision,
                        "refreshed": refreshed]
            }
            guard ["list", "read"].contains(action) else { return unsupported }
            try await cloudSelf.refreshStorylines()
            let lines = cloudSelf.storylines.filter { action == "list" || $0.id == id }
            if lines.isEmpty && action == "read" { return missing }
            let items: [[String: Any]] = lines.map { ["id": $0.id, "state": text($0.currentState), "canManage": $0.canManage == true] }
            return ["ok": true, "items": Array(items.prefix(limit)), "total": items.count]
        default: return unsupported
        }
    }
}

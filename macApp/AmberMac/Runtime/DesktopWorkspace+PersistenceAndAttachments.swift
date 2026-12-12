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
              let boundary = DesktopContextBudget.compactionBoundary(conversation.messages),
              autoCompaction.mayCompact(owner) else { return }
        // Measure what the next request would actually send: after a compaction that is the summary plus the
        // uncovered tail, so the same stored history does not trigger a fresh full summary every turn.
        guard DesktopContextBudget.needsCompaction(
            insights.prepare(messages: conversation.messages, conversationID: owner),
            model: settings.selectedProvider?.selectedModel, extraText: settings.systemPrompt) else { return }
        // Nothing new to fold in: the existing summary already covers everything the boundary would.
        let covered = insights.value(.compact, for: conversation)?.sourceMessageIDs.count ?? 0
        guard boundary + (insights.unloadedPrefixIDs[owner]?.count ?? 0) > covered else { return }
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

    func delete(_ id: UUID, onStorageFailure: (@MainActor () throws -> Void)? = nil) {
        guard allowConversationWrite() else { return }
        guard !mutatingBranchConversationIDs.contains(id) else {
            recordError("正在保存消息更改，请稍候再删除会话。", owner: id); return
        }
        guard let summary = summaries.first(where: { $0.id == id }) else { return }
        if dialogueRunConversationIDs.contains(id) {
            recordError("请先停止正在这条会话中执行的 Mac 委派任务。", owner: id); return
        }
        if imageGeneration.ownerID == id { imageGeneration.cancel() }
        scheduledGenerations[id]?.cancel()
        queuedRequestTasks[id]?.task.cancel()
        queuedRequestTasks[id] = nil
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
            if let next = summaries.first?.id { select(next) }
        }
        drainReadyBotDispatches(preferredOwner: id)
        enqueue {
            do {
                var cleanupFailed = false
                do { try await self.storage.delete(id) }
                catch DesktopConversationDeletionError.interactionCleanupFailed { cleanupFailed = true }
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
                self.instructionQueue.append(contentsOf: savedQueue)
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
        enqueue(ownerID: value.id) {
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
            && selectedSupplementTask == nil && !isSelectedConversationMutatingBranch && !isManagingBackup
    }

    /// Handles ⌘V / Paste from the given pasteboard when it carries file URLs or image data.
    /// Returns `true` when the pasteboard contained an attachment payload (even if rejected due to current state),
    /// or `false` when it only carries plain text so the text editor can paste normally.
    @discardableResult
    func pasteFromPasteboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        let urls = DesktopPasteboardImport.fileURLs(from: pasteboard)
        if !urls.isEmpty {
            guard canAcceptAttachments else {
                if selectedSupplementTask != nil {
                    recordError("补充运行中任务仅支持纯文本，请取消选中补充目标后再粘贴文件。", owner: selectedID)
                }
                return true
            }
            addAttachments(urls)
            return true
        }
        if let image = DesktopPasteboardImport.imagePayload(from: pasteboard) {
            guard canAcceptAttachments else {
                if selectedSupplementTask != nil {
                    recordError("补充运行中任务仅支持纯文本，请取消选中补充目标后再粘贴图片。", owner: selectedID)
                }
                return true
            }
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
                        count: Int = 1, style: String = "") async throws -> [DesktopGeneratedImageArtifact] {
        guard plugins.isCoreEnabled(.imageGeneration) else {
            throw DesktopRuntimeError.message("图片生成核心插件已停用，请先在设置 → 插件中启用。")
        }
        guard !isManagingBackup else { throw DesktopRuntimeError.message("备份或恢复进行中，请完成后再生成图片。") }
        guard summaries.contains(where: { $0.id == ownerID }) else {
            throw DesktopRuntimeError.message("原会话已删除，无法开始生成图片。")
        }
        return try await imageGeneration.generate(ownerID: ownerID, prompt: prompt,
            aspectRatio: aspectRatio, count: count, style: style)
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

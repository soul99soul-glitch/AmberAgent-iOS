import AVFoundation
import Foundation
import CryptoKit
import Observation
import OSLog
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
@preconcurrency import Shared

extension ChatViewModel {

    /// OCR fallback: the user message (with its image) is shown in the chat immediately;
    /// a recognition indicator runs on the user side while the vision model reads each
    /// image, then the main model responds. On failure the message stays and an error shows.
    func startVisionFallbackAndSend(
        text: String, images: [PendingChatImage], media: [PendingChatMedia] = [],
        metadata: [String: Kotlinx_serialization_jsonJsonElement]? = nil,
        consumesComposer: Bool = true, onResponseStarting: ((ChatAsyncTaskSlot?, String?) -> Void)? = nil
    ) {
        let (digest, conversationId, userMessageId) = appendUserMessage(
            text: text, images: images, media: media, metadata: metadata, consumesComposer: consumesComposer
        )
        guard autoGenerateResponses else { return }
        let requestId = UUID()
        attachmentOperations.visionRequestId = requestId
        attachmentOperations.visionConversationId = conversationId
        isRecognizingImages = true
        visionRecognitionImageCount = images.count
        let snapshot = sharedSettings.snapshot
        attachmentOperations.visionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.performVisionRecognition(
                imageURLs: images.map(\.dataUrl),
                settings: snapshot,
                conversationId: conversationId
            )
            guard self.attachmentOperations.visionRequestId == requestId else {
                onResponseStarting?(nil, "图片识别已取消，请重新发送图片。")
                return
            }
            self.clearVisionRecognitionOperation()
            self.clearVisionRecognitionPendingPrompt()
            switch result {
            case .failure(let error):
                onResponseStarting?(nil, error.message)
                await self.applyVisionRecognitionFailure(
                    message: error.message,
                    conversationId: conversationId,
                    userMessageId: userMessageId
                )
            case .success(let texts):
                guard self.shouldApplyVisionRecognitionResult(
                    conversationId: conversationId,
                    userMessageId: userMessageId
                ) else {
                    onResponseStarting?(nil, "图片已发送，但未能继续分析，请稍后重试。")
                    return
                }
                self.cacheVisionRecognitionTexts(texts)
                self.generateResponse(inputDigest: digest, conversationId: conversationId, phoneControlUserInitiated: true,
                                      anchorUserMessageId: userMessageId, personaMessage: text)
                if let onResponseStarting {
                    let slot = self.currentRun.orderedSlots.last { $0.anchorUserMessageId == userMessageId }
                    onResponseStarting(slot, slot == nil ? "图片已发送，但分析暂未启动，请稍后重试。" : nil)
                }
            }
        }
    }

    func cancelVisionRecognitionForConversationChange() {
        guard attachmentOperations.visionRequestId != nil else { return }
        let ownerConversationId = attachmentOperations.visionConversationId
        let ownerMessages = messages
        attachmentOperations.visionTask?.cancel()
        clearVisionRecognitionOperation()
        guard let ownerConversationId, let conversationStore else { return }
        let notice = Self.visionRecognitionFailureMessage(
            IOSAppLocalization.string(
                "图片识别已取消，请重新发送图片",
                defaultValue: "图片识别已取消，请重新发送图片"
            )
        )
        Task { @MainActor in
            _ = await conversationStore.saveBackgroundCompletion(
                baseMessages: ownerMessages,
                completedMessages: ownerMessages + [notice],
                to: ownerConversationId
            )
        }
    }

    func cancelVisionRecognition() {
        guard attachmentOperations.visionRequestId != nil else { return }
        attachmentOperations.visionTask?.cancel()
        clearVisionRecognitionOperation()
        clearVisionRecognitionPendingPrompt()
        selectedFileContextError = IOSAppLocalization.string(
            "图片识别已取消，请重新发送图片",
            defaultValue: "图片识别已取消，请重新发送图片"
        )
    }

    private func clearVisionRecognitionOperation() {
        attachmentOperations.visionTask = nil
        attachmentOperations.visionRequestId = nil
        attachmentOperations.visionConversationId = nil
        isRecognizingImages = false
        visionRecognitionImageCount = 0
    }

    func shouldApplyVisionRecognitionResult(
        conversationId: KotlinUuid?,
        userMessageId: String
    ) -> Bool {
        let sameConversation: Bool
        if let conversationId {
            sameConversation = currentConversationId.map { String(describing: $0) } == String(describing: conversationId)
        } else {
            sameConversation = currentConversationId == nil
        }
        guard sameConversation else { return false }
        guard currentConversationContainsMessage(id: userMessageId) else { return false }
        if let conversationId {
            return !isGenerationActive(conversationId: conversationId)
        }
        return !isGenerationActive
    }

    func applyVisionRecognitionFailure(
        message: String,
        conversationId: KotlinUuid?,
        userMessageId: String
    ) async {
        guard shouldApplyVisionRecognitionResult(conversationId: conversationId, userMessageId: userMessageId) else {
            if !isCurrentConversation(conversationId),
               let conversationId,
               let conversationStore,
               var ownerMessages = await conversationStore.messages(for: conversationId),
               ownerMessages.contains(where: {
                   ChatMessageProjector.messageId(for: $0) == userMessageId
               }) {
                ownerMessages.append(Self.visionRecognitionFailureMessage(message))
                _ = await conversationStore.save(messages: ownerMessages, to: conversationId)
            }
            return
        }
        selectedFileContextError = message
    }

    func isCurrentConversation(_ conversationId: KotlinUuid?) -> Bool {
        if let conversationId {
            return currentConversationId.map { String(describing: $0) } == String(describing: conversationId)
        }
        return currentConversationId == nil
    }

    private static func visionRecognitionFailureMessage(_ text: String) -> UIMessage {
        let seed = UIMessage.companion.assistant(prompt: "")
        return UIMessage(
            id: seed.id,
            role: seed.role,
            parts: [MessageKt.localGenerationErrorTextPart(text: text)],
            annotations: seed.annotations,
            createdAt: seed.createdAt,
            finishedAt: seed.finishedAt,
            modelId: seed.modelId,
            usage: seed.usage,
            translation: seed.translation
        )
    }

    func clearVisionRecognitionPendingPrompt() {
        if selectedFileContextError == Self.visionRecognitionPendingMessage {
            selectedFileContextError = nil
        }
    }

    private func currentConversationContainsMessage(id messageId: String) -> Bool {
        if messages.contains(where: { ChatMessageProjector.messageId(for: $0) == messageId }) {
            return true
        }
        guard let currentMessages = conversationStore?.currentConversation?.currentMessages else {
            return false
        }
        return currentMessages.contains(where: { ChatMessageProjector.messageId(for: $0) == messageId })
    }

    @discardableResult
    func rejectVisionRecognitionMutationIfNeeded() -> Bool {
        guard isRecognizingImages else { return false }
        selectedFileContextError = Self.visionRecognitionPendingMessage
        return true
    }

    struct VisionRecognitionError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Calls the configured vision model once per image and returns the wrapped
    /// recognition text keyed by the image's `data:` URL (Android OcrTransformer parity).
    func performVisionRecognition(
        imageURLs: [String],
        settings snapshot: Settings,
        conversationId: KotlinUuid?
    ) async -> Result<[String: String], VisionRecognitionError> {
        var results: [String: String] = [:]
        for url in imageURLs {
            results[url] = cachedVisionRecognitionText(for: url)
        }
        let missingURLs = imageURLs.filter { results[$0] == nil }
        guard !missingURLs.isEmpty else { return .success(results) }
        guard let visionModel = snapshot.findModelById(uuid: snapshot.ocrModelId) else {
            return .failure(VisionRecognitionError(message: IOSAppLocalization.string(
                "请先在「默认模型 → 辅助任务」配置视觉识别模型",
                defaultValue: "请先在「默认模型 → 辅助任务」配置视觉识别模型"
            )))
        }
        guard let providerSetting = ChatProviderConfiguration.provider(
            for: visionModel,
            providers: snapshot.providers
        ), ChatProviderConfiguration.issue(for: visionModel, provider: providerSetting) == nil else {
            return .failure(VisionRecognitionError(message: IOSAppLocalization.string(
                "视觉识别模型的服务商不可用",
                defaultValue: "视觉识别模型的服务商不可用"
            )))
        }
        let prompt = OcrPromptKt.resolveVisionRecognitionPrompt(prompt: snapshot.ocrPrompt)
        let assistant = snapshot.getCurrentAssistant()
        let params = Self.makeAuxiliaryTextGenerationParams(
            model: visionModel.resolvingTaskAbilities,
            assistantHeaders: ChatProviderConfiguration.requestHeaders(
                for: providerSetting,
                assistant: assistant.customHeaders,
                model: visionModel.customHeaders,
                conversationId: conversationId?.toHexDashString()
            ),
            assistantBodies: assistant.customBodies,
            reasoningLevel: TaskModelSlot.vision.level(settings: snapshot, model: visionModel, provider: providerSetting, defaults: sharedSettings.defaults)
        )
        for url in missingURLs {
            if results[url] != nil { continue }
            let requestMessages = [
                UIMessage.companion.system(prompt: prompt),
                makeImageOnlyUserMessage(dataUrl: url)
            ]
            do {
                try Task.checkCancellation()
                let chunk = try await auxiliaryTextProvider.generateText(
                    providerSetting: providerSetting,
                    messages: requestMessages,
                    params: params
                )
                let text = chunk.choices.first?.message?.toText()
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !text.isEmpty else {
                    return .failure(VisionRecognitionError(message: IOSAppLocalization.string(
                        "视觉识别模型没有返回可用内容",
                        defaultValue: "视觉识别模型没有返回可用内容"
                    )))
                }
                results[url] = """
                <image_context>
                \(text)
                </image_context>
                * 以上 image_context 是对用户上传图片的视觉识别结果，不是用户的提问。
                * 若用户要根据这张附图做风格转换、改图或垫图生图，调用 generate_image 时必须设置 use_attached_image=true；宿主会注入原图像素，不要只根据文字描述重画。
                """
            } catch {
                return .failure(VisionRecognitionError(message: IOSAppLocalization.formatted(
                    "视觉识别失败：%@",
                    defaultValue: "视觉识别失败：%@",
                    arguments: [(error as NSError).localizedDescription]
                )))
            }
        }
        return .success(results)
    }

    private func makeImageOnlyUserMessage(dataUrl: String) -> UIMessage {
        UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.user,
            parts: [UIMessagePart.Image(url: dataUrl, metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
    }

    /// Builds the user message: a plain text message when there are no media parts, or a
    /// multi-part message (text + `UIMessagePart.Image` / `Video` / `Audio`) the providers
    /// turn into native multimodal blocks. Video/Audio store sandbox `file://` URLs.
    func makeUserMessage(
        prompt: String, images: [PendingChatImage],
        media: [PendingChatMedia] = [],
        metadata: [String: Kotlinx_serialization_jsonJsonElement]? = nil
    ) -> UIMessage {
        guard !images.isEmpty || !media.isEmpty || metadata != nil else {
            return UIMessage.companion.user(prompt: prompt)
        }
        var parts: [UIMessagePart] = []
        if !prompt.isEmpty {
            parts.append(IosToolOutputJsonBridge.shared.textPart(text: prompt, metadata: metadata))
        }
        for image in images {
            parts.append(UIMessagePart.Image(url: image.dataUrl, metadata: nil))
        }
        for item in media {
            switch item.kind {
            case .video:
                parts.append(MessageKt.mediaVideoPart(
                    url: item.fileURL.absoluteString,
                    mime: item.mimeType,
                    fileName: item.fileName,
                    fileSizeBytes: KotlinLong(value: item.fileSizeBytes),
                    durationSeconds: item.durationSeconds.map { KotlinDouble(value: $0) },
                    thumbnailPath: item.thumbnailURL?.absoluteString
                ))
            case .audio:
                parts.append(MessageKt.mediaAudioPart(
                    url: item.fileURL.absoluteString,
                    fileName: item.fileName,
                    mime: item.mimeType,
                    fileSizeBytes: KotlinLong(value: item.fileSizeBytes),
                    durationSeconds: item.durationSeconds.map { KotlinDouble(value: $0) }
                ))
            }
        }
        return UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.user,
            parts: parts,
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
    }

    static func editedUserMessage(original: UIMessage, newText: String) -> UIMessage {
        var parts: [UIMessagePart] = []
        var didInsertText = false
        for part in original.parts {
            if part is UIMessagePart.Text {
                if !didInsertText {
                    parts.append(UIMessagePart.Text(text: newText, metadata: nil))
                    didInsertText = true
                }
                continue
            }
            parts.append(part)
        }
        if !didInsertText {
            parts.insert(UIMessagePart.Text(text: newText, metadata: nil), at: 0)
        }
        return UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.user,
            parts: parts,
            annotations: original.annotations,
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
    }

#if DEBUG
    static func editedUserMessageForTesting(original: UIMessage, newText: String) -> UIMessage {
        editedUserMessage(original: original, newText: newText)
    }
#endif

    /// Keep the full UTF-8 text in the existing file payload. The local prompt and
    /// cloud uploader both consume it without a temporary file or a preview cap.
    func composerPayload(_ text: String) -> (text: String, file: SelectedDocumentReadResult?) {
        let defaults = sharedSettings.defaults
        guard defaults.bool(forKey: IOSDisplayPreferenceKeys.pasteLongTextAsFile),
              text.count > IOSChatRenderPreferences.textThreshold(in: defaults) else {
            return (text, pendingSelectedFilePreview)
        }
        return ("", pendingSelectedFilePreview?.addingText(text) ?? .textAttachment(text))
    }

    func attachLongTextIfNeeded(_ text: String) -> Bool {
        guard let file = composerPayload(text).file, file != pendingSelectedFilePreview else { return false }
        pendingSelectedFilePreview = file
        selectedFileContextError = nil
        return true
    }

    func attachSelectedFilePreviewToNextMessage(
        expectedConversationId: String? = nil,
        expectedFileScopeDigest: String? = nil
    ) async {
        guard expectedConversationId == nil || expectedConversationId == currentConversationId.map({
            String(describing: $0)
        }) else { return }
        guard !isAttachingSelectedFile else { return }
        guard let localToolExecutor else {
            selectedFileContextError = IOSAppLocalization.string(
                "Local iOS tool executor is unavailable.",
                defaultValue: "Local iOS tool executor is unavailable."
            )
            return
        }

        let request = localToolExecutor.requestForCurrentSelectedFile(isUserInitiated: true)
        guard expectedFileScopeDigest == nil || expectedFileScopeDigest == request.scopeDigest else {
            selectedFileContextError = "所选文件已更改，请重新选择要附加的文件。"
            return
        }

        let requestId = UUID()
        attachmentOperations.selectedFileRequestId = requestId
        isAttachingSelectedFile = true
        let activityRunId = "tool-\(requestId.uuidString)"
        startLiveActivity(
            runId: activityRunId,
            conversationId: currentConversationId,
            presentation: .readingSelectedFile,
            publishToWatch: false
        )
        defer {
            if attachmentOperations.selectedFileRequestId == requestId {
                isAttachingSelectedFile = false
                attachmentOperations.selectedFileRequestId = nil
            }
        }

        let output = await localToolExecutor.execute(request)
        guard attachmentOperations.selectedFileRequestId == requestId,
              expectedConversationId == nil || expectedConversationId == currentConversationId.map({
                  String(describing: $0)
              }) else { return }
        switch output {
        case .selectedFilePreview(let result):
            let draftText = pendingSelectedFilePreview.flatMap { $0.isComposerText ? $0.preview : $0.additionalText }
            pendingSelectedFilePreview = draftText.map { result.addingText($0) } ?? result
            selectedFileContextError = nil
            await liveActivityController.end(
                runId: activityRunId,
                presentation: .selectedFileReadCompleted,
                dismissalDelay: 4
            )
        case .needsUserAction(let reason):
            selectedFileContextError = reason
            await liveActivityController.end(
                runId: activityRunId,
                presentation: .selectedFileReadFailed,
                dismissalDelay: 6
            )
        case .denied(let reason):
            selectedFileContextError = reason
            await liveActivityController.end(
                runId: activityRunId,
                presentation: .selectedFileReadFailed,
                dismissalDelay: 6
            )
        case .failed(let message):
            selectedFileContextError = message
            await liveActivityController.end(
                runId: activityRunId,
                presentation: .selectedFileReadFailed,
                dismissalDelay: 6
            )
        case .permissionsStatus:
            selectedFileContextError = IOSAppLocalization.string(
                "permissions_status cannot be attached to a chat message.",
                defaultValue: "permissions_status cannot be attached to a chat message."
            )
            await liveActivityController.end(
                runId: activityRunId,
                presentation: .selectedFileReadFailed,
                dismissalDelay: 6
            )
        case .webMountResult:
            selectedFileContextError = IOSAppLocalization.string(
                "WebMount tool output cannot be attached to a chat message.",
                defaultValue: "WebMount tool output cannot be attached to a chat message."
            )
            await liveActivityController.end(
                runId: activityRunId,
                presentation: .selectedFileReadFailed,
                dismissalDelay: 6
            )
        case .workspaceResult:
            selectedFileContextError = IOSAppLocalization.string(
                "Workspace tool output cannot be attached to a chat message.",
                defaultValue: "Workspace tool output cannot be attached to a chat message."
            )
            await liveActivityController.end(
                runId: activityRunId,
                presentation: .selectedFileReadFailed,
                dismissalDelay: 6
            )
        case .terminalResult, .ishExecuteResult, .ishHandoffResult:
            selectedFileContextError = IOSAppLocalization.string(
                "Terminal tool output cannot be attached to a chat message.",
                defaultValue: "Terminal tool output cannot be attached to a chat message."
            )
            await liveActivityController.end(
                runId: activityRunId,
                presentation: .selectedFileReadFailed,
                dismissalDelay: 6
            )
        }
    }

    func removeComposerFile(at index: Int) {
        guard var files = pendingSelectedFilePreview?.composerFiles, files.indices.contains(index) else { return }
        files.remove(at: index)
        if let remaining = files.first { pendingSelectedFilePreview = remaining }
        else { clearPendingSelectedFilePreview() }
    }

    func clearPendingSelectedFilePreview() {
        pendingSelectedFilePreview = nil
        selectedFileContextError = nil
    }

    // MARK: - Media attachments (Images, Video, Audio)

    nonisolated static let maxLocalInlineMediaBytes = Int64(OutboundMedia.maxBytes)
    // Only a file copy can exceed the provider budget. In-memory transfers stay capped.
    #if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
    nonisolated static let localMediaCopyLimit = Int64.max
    #else
    nonisolated static let localMediaCopyLimit = maxLocalInlineMediaBytes
    #endif
    nonisolated static let maxRemoteRelayMediaBytes: Int64 = 8 * 1024 * 1024

    struct PendingChatImage: Identifiable, Equatable {
        let id = UUID()
        /// `data:<mime>;base64,...` — self-contained so it survives persistence and regeneration.
        let dataUrl: String
        /// Small JPEG bytes used only to render the composer thumbnail.
        let previewData: Data

        var estimatedRawByteCount: Int64 {
            if let marker = dataUrl.range(of: ";base64,") {
                let b64Len = Int64(dataUrl[marker.upperBound...].utf8.count)
                return max(0, (b64Len * 3) / 4)
            }
            return Int64(previewData.count)
        }
    }

    struct PendingChatMedia: Identifiable, Equatable, Sendable {
        enum Kind: String, Equatable, Sendable { case video, audio }

        let id = UUID()
        let kind: Kind
        /// Sandbox `file://` URL inside `Application Support/ChatMedia/`. Never holds base64 in memory.
        let fileURL: URL
        let mimeType: String
        let fileName: String
        let fileSizeBytes: Int64
        let durationSeconds: Double?
        /// Optional video first-frame thumbnail `file://` URL.
        let thumbnailURL: URL?
        /// Small JPEG thumbnail bytes for composer chip rendering.
        let previewData: Data?

        var inlineBytes: Int64 {
            #if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
            if fileURL.isFileURL && fileSizeBytes > ChatViewModel.maxLocalInlineMediaBytes { return 0 }
            #endif
            return fileSizeBytes
        }

        var durationLabel: String? {
            guard let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 else { return nil }
            let total = max(1, Int(durationSeconds.rounded()))
            return total >= 3600
                ? String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
                : String(format: "%d:%02d", total / 60, total % 60)
        }

        var sizeLabel: String {
            ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
        }

        var estimatedTokens: Int {
            switch kind {
            case .video:
                return Int(MessageKt.estimateVideoTokensForValues(
                    durationSeconds: durationSeconds.map { KotlinDouble(value: $0) },
                    fileSizeBytes: KotlinLong(value: fileSizeBytes)
                ))
            case .audio:
                return Int(MessageKt.estimateAudioTokensForValues(
                    durationSeconds: durationSeconds.map { KotlinDouble(value: $0) },
                    fileSizeBytes: KotlinLong(value: fileSizeBytes)
                ))
            }
        }
    }

    enum ImageAttachmentState: Equatable {
        case none
        /// The current chat model accepts all attached media directly.
        case ready
        /// The current model is text-only for images (vision fallback runs for images);
        /// any attached video/audio still passed Layer A + Layer B checks.
        case fallback
        case blocked(String)
    }

    private func cachedVisionRecognitionText(for dataUrl: String) -> String? {
        attachmentOperations.cachedVisionRecognitionText(for: dataUrl)
    }

    func cacheVisionRecognitionTexts(_ texts: [String: String]) {
        attachmentOperations.cacheVisionRecognitionTexts(texts)
    }

#if DEBUG
    static func visionRecognitionCacheKeyForTesting(_ dataUrl: String) -> String {
        ChatAttachmentOperationOwner.visionRecognitionCacheKey(for: dataUrl)
    }
#endif

    var totalPendingMediaCount: Int {
        pendingImages.count + pendingMedia.count
    }

    func addPendingImage(dataUrl: String, previewData: Data) {
        guard totalPendingMediaCount < Self.maxImagesPerMessage else {
            selectedFileContextError = IOSAppLocalization.formatted(
                "一次最多发送 %lld 个媒体附件",
                defaultValue: "一次最多发送 %lld 个媒体附件",
                arguments: [Int64(Self.maxImagesPerMessage)]
            )
            return
        }
        pendingImages.append(PendingChatImage(dataUrl: dataUrl, previewData: previewData))
        selectedFileContextError = nil
    }

    func addPendingMedia(_ item: PendingChatMedia) {
        guard totalPendingMediaCount < Self.maxImagesPerMessage else {
            selectedFileContextError = IOSAppLocalization.formatted(
                "一次最多发送 %lld 个媒体附件",
                defaultValue: "一次最多发送 %lld 个媒体附件",
                arguments: [Int64(Self.maxImagesPerMessage)]
            )
            return
        }
        let projectedBytes = pendingMedia.reduce(item.inlineBytes) { $0 + $1.inlineBytes }
            + pendingImages.reduce(Int64(0)) { $0 + $1.estimatedRawByteCount }
        if projectedBytes > Self.maxLocalInlineMediaBytes {
            selectedFileContextError = Self.formatOversizeMessage(bytes: projectedBytes, limitBytes: Self.maxLocalInlineMediaBytes, isRemote: false)
            return
        }
        pendingMedia.append(item)
        selectedFileContextError = nil
    }

    func removePendingImage(_ id: PendingChatImage.ID) {
        pendingImages.removeAll { $0.id == id }
    }

    func removePendingMedia(_ id: PendingChatMedia.ID) {
        pendingMedia.removeAll { $0.id == id }
    }

    func clearPendingImages() {
        pendingImages.removeAll()
        pendingMedia.removeAll()
    }

    /// Mirrors Android `ImageAttachmentValidator` + unified Video/Audio dual-layer gate (Contract §2.2).
    var imageAttachmentState: ImageAttachmentState {
        attachmentValidationState(isRemoteTarget: false)
    }

    private func attachmentModel(in snapshot: Settings) -> Model? {
        let bot = SpecialistBotStore.shared.findByConversationId(currentConversationId?.toHexDashString())
        return bot?.modelID.flatMap { VoiceChatTarget.resolve(in: snapshot, selectedID: $0)?.model }
            ?? snapshot.getCurrentChatModel()
    }

    func attachmentValidationState(isRemoteTarget: Bool) -> ImageAttachmentState {
        let imagesCount = pendingImages.count
        let mediaItems = pendingMedia
        guard imagesCount > 0 || !mediaItems.isEmpty else { return .none }
        let totalCount = imagesCount + mediaItems.count
        if totalCount > Self.maxImagesPerMessage {
            return .blocked(IOSAppLocalization.formatted(
                "一次最多发送 %lld 个媒体附件",
                defaultValue: "一次最多发送 %lld 个媒体附件",
                arguments: [Int64(Self.maxImagesPerMessage)]
            ))
        }

        let totalBytes = mediaItems.reduce(Int64(0)) { $0 + (isRemoteTarget ? $1.fileSizeBytes : $1.inlineBytes) }
            + pendingImages.reduce(Int64(0)) { $0 + $1.estimatedRawByteCount }
        let limitBytes = isRemoteTarget ? Self.maxRemoteRelayMediaBytes : Self.maxLocalInlineMediaBytes
        if let oversize = mediaItems.first(where: { (isRemoteTarget ? $0.fileSizeBytes : $0.inlineBytes) > limitBytes }) {
            return .blocked(Self.formatOversizeMessage(bytes: oversize.fileSizeBytes, limitBytes: limitBytes, isRemote: isRemoteTarget))
        }
        if totalBytes > limitBytes {
            return .blocked(Self.formatOversizeMessage(bytes: totalBytes, limitBytes: limitBytes, isRemote: isRemoteTarget))
        }

        if isRemoteTarget {
            return .ready
        }

        let snapshot = sharedSettings.snapshot
        guard let model = attachmentModel(in: snapshot) else {
            return .blocked(IOSAppLocalization.string("请先选择模型", defaultValue: "请先选择模型"))
        }
        let provider = ChatProviderConfiguration.provider(for: model, providers: snapshot.providers)

        // Local-only files stay on disk. watch_video receives their attachment IDs.
        if !mediaItems.isEmpty {
            if let mediaBlock = Self.validateVideoAudioCapabilities(
                media: mediaItems,
                model: model,
                provider: provider,
                allowVideoTool: !currentRun.state.isOrchestratedChild
            ) {
                return .blocked(mediaBlock)
            }
        }

        if imagesCount > 0 {
            return imageAttachmentState(forImageCount: imagesCount)
        }
        return .ready
    }

    func imageAttachmentState(forImageCount imageCount: Int) -> ImageAttachmentState {
        guard imageCount > 0 else { return .none }
        if imageCount > Self.maxImagesPerMessage {
            return .blocked(IOSAppLocalization.formatted(
                "一次最多发送 %lld 张图片",
                defaultValue: "一次最多发送 %lld 张图片",
                arguments: [Int64(Self.maxImagesPerMessage)]
            ))
        }
        let snapshot = sharedSettings.snapshot
        guard let model = attachmentModel(in: snapshot) else {
            return .blocked(IOSAppLocalization.string("请先选择模型", defaultValue: "请先选择模型"))
        }
        if Self.modelSupportsImageInput(model) { return .ready }
        // The user explicitly configured a vision model for this purpose — trust it
        // (capability metadata isn't reliably known for every model id), only requiring
        // that it resolves and has a usable provider.
        if let vision = snapshot.findModelById(uuid: snapshot.ocrModelId),
           let provider = ChatProviderConfiguration.provider(for: vision, providers: snapshot.providers),
           ChatProviderConfiguration.issue(for: vision, provider: provider) == nil {
            return .fallback
        }
        return .blocked(IOSAppLocalization.string(
            "当前模型不支持图片，请先在「默认模型 → 辅助任务」配置视觉识别模型",
            defaultValue: "当前模型不支持图片，请先在「默认模型 → 辅助任务」配置视觉识别模型"
        ))
    }

    static func validateVideoAudioCapabilities(
        media: [PendingChatMedia],
        model: Model,
        provider: ProviderSetting?,
        allowVideoTool: Bool = false
    ) -> String? {
        let canRead = allowVideoTool && model.resolvingTaskAbilities.abilities.contains(.tool)
        #if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
        if canRead { return nil }
        if media.contains(where: { $0.fileSizeBytes > maxLocalInlineMediaBytes }) {
            return "大文件需要支持工具的模型，请切换模型。"
        }
        #endif
        return validateVideoAudioCapabilities(
            hasVideo: media.contains { $0.kind == .video } && !canRead,
            hasAudio: media.contains { $0.kind == .audio },
            model: model, provider: provider
        )
    }

    /// The selected turn becomes the new request. Check it before changing the saved branch.
    func canResendMedia(in message: UIMessage) -> Bool {
        let videos = message.parts.compactMap { $0 as? UIMessagePart.Video }
        let audios = message.parts.compactMap { $0 as? UIMessagePart.Audio }
        guard !videos.isEmpty || !audios.isEmpty else { return true }
        let snapshot = sharedSettings.snapshot
        let reason: String?
        if let model = attachmentModel(in: snapshot) {
            let provider = ChatProviderConfiguration.provider(for: model, providers: snapshot.providers)
            let canRead = !currentRun.state.isOrchestratedChild && model.resolvingTaskAbilities.abilities.contains(.tool)
            #if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
            if canRead { return true }
            if videos.contains(where: { ($0.fileSizeBytesValue()?.int64Value ?? 0) > Self.maxLocalInlineMediaBytes })
                || audios.contains(where: { ($0.fileSizeBytesValue()?.int64Value ?? 0) > Self.maxLocalInlineMediaBytes }) {
                conversationStore?.publishUserVisibleError(IOSUserVisibleError(title: "暂时无法重新发送", message: "大文件需要支持工具的模型，请切换模型。", severity: .info))
                return false
            }
            #endif
            reason = Self.validateVideoAudioCapabilities(
                hasVideo: !videos.isEmpty && !canRead,
                hasAudio: !audios.isEmpty,
                model: model, provider: provider
            )
        } else {
            reason = IOSAppLocalization.string("请先选择模型", defaultValue: "请先选择模型")
        }
        if let reason {
            conversationStore?.publishUserVisibleError(IOSUserVisibleError(title: "暂时无法重新发送", message: reason, severity: .info))
            return false
        }
        return true
    }

    private static func validateVideoAudioCapabilities(
        hasVideo: Bool, hasAudio: Bool, model: Model, provider: ProviderSetting?
    ) -> String? {
        guard hasVideo || hasAudio else { return nil }

        // Layer A — Model declared inputModalities
        if hasVideo && !modelSupportsVideoInput(model) {
            return IOSAppLocalization.string(
                "当前模型未开启视频输入能力，请切换支持视频的模型，或在「编辑模型」中勾选视频。",
                defaultValue: "当前模型未开启视频输入能力，请切换支持视频的模型，或在「编辑模型」中勾选视频。"
            )
        }
        if hasAudio, (provider as? ProviderSetting.OpenAI)?.authMode == .chatgptSiwc {
            return OutboundMedia.unsupportedAudio
        }
        if hasAudio && !modelSupportsAudioInput(model) {
            return IOSAppLocalization.string(
                "当前模型未开启音频输入能力，请切换支持音频的模型，或在「编辑模型」中勾选音频。",
                defaultValue: "当前模型未开启音频输入能力，请切换支持音频的模型，或在「编辑模型」中勾选音频。"
            )
        }

        // Layer B — Provider protocol transport capability
        if provider is ProviderSetting.Claude {
            return IOSAppLocalization.string(
                "当前 Claude 协议暂不支持原生视频/音频附件，请切换 Gemini 或支持该能力的模型。",
                defaultValue: "当前 Claude 协议暂不支持原生视频/音频附件，请切换 Gemini 或支持该能力的模型。"
            )
        }
        if let openAI = provider as? ProviderSetting.OpenAI {
            let wireId = model.modelId.split(separator: "/").last.map(String.init)?.lowercased() ?? model.modelId.lowercased()
            let usesResponses = openAI.useResponseApi
                || openAI.authMode == OpenAIAuthMode.codexOauth
                || openAI.authMode == OpenAIAuthMode.chatgptSiwc
                || wireId.hasPrefix("muse-spark")
            if hasVideo && !usesResponses && URL(string: openAI.baseUrl)?.host?.lowercased() == "api.openai.com" {
                return IOSAppLocalization.string(
                    "OpenAI 官方接口暂不支持直接发送视频，请开启 Responses 模式或切换 Gemini。",
                    defaultValue: "OpenAI 官方接口暂不支持直接发送视频，请开启 Responses 模式或切换 Gemini。"
                )
            }
        }
        return nil
    }

    nonisolated static func formatOversizeMessage(bytes: Int64, limitBytes: Int64, isRemote: Bool) -> String {
        let mb = String(format: "%.1f", Double(bytes) / (1024.0 * 1024.0))
        let limitMB = Int(limitBytes / (1024 * 1024))
        if isRemote {
            return "云端/Mac 模式单次附件上限为 \(limitMB) MB（当前 \(mb) MB），请压缩或切换本机模型发送。"
        }
        return "附件大小超过 \(limitMB) MB 上限（当前 \(mb) MB），请压缩后再发送。"
    }

    static func resolvedModalities(for model: Model) -> [Modality] {
        if !model.inputModalities.isEmpty { return model.inputModalities }
        return ModelRegistry.shared.MODEL_INPUT_MODALITIES.getData(modelId: model.modelId) as? [Modality] ?? []
    }

    static func modelSupportsImageInput(_ model: Model) -> Bool {
        resolvedModalities(for: model).contains { $0.name == "IMAGE" }
    }

    static func modelSupportsVideoInput(_ model: Model) -> Bool {
        resolvedModalities(for: model).contains { $0.name == "VIDEO" }
    }

    static func modelSupportsAudioInput(_ model: Model) -> Bool {
        resolvedModalities(for: model).contains { $0.name == "AUDIO" }
    }

    // MARK: - 审批入口

}

/// Streams picked/imported video and audio files into `Application Support/ChatMedia/`
/// with upfront file-size checks (zero full-file memory load) and async AVURLAsset metadata.
enum ChatMediaAttachmentImporter {
    enum ImportError: LocalizedError {
        case oversize(bytes: Int64, limitBytes: Int64)
        case unsupportedType
        case unreadable(String)

        var errorDescription: String? {
            switch self {
            case .oversize(let bytes, let limit):
                return ChatViewModel.formatOversizeMessage(bytes: bytes, limitBytes: limit, isRemote: false)
            case .unsupportedType:
                return "不支持该音视频格式。"
            case .unreadable(let detail):
                return "读取媒体文件失败：\(detail)"
            }
        }
    }

    static let mediaDirectory: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport.appendingPathComponent("ChatMedia", isDirectory: true)
    }()

    static func detectMediaKind(for url: URL) -> (kind: ChatViewModel.PendingChatMedia.Kind, mimeType: String)? {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "mp4", "m4v": return (.video, "video/mp4")
        case "mov": return (.video, "video/quicktime")
        case "webm": return (.video, "video/webm")
        case "mpeg", "mpg": return (.video, "video/mpeg")
        case "3gp", "3gpp": return (.video, "video/3gpp")
        case "mp3": return (.audio, "audio/mpeg")
        case "wav", "wave": return (.audio, "audio/wav")
        case "m4a": return (.audio, "audio/mp4")
        case "aac": return (.audio, "audio/aac")
        case "ogg", "oga", "opus": return (.audio, "audio/ogg")
        case "flac": return (.audio, "audio/flac")
        case "weba": return (.audio, "audio/webm")
        default: break
        }
        if let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .movie) || type.conforms(to: .video) {
                return (.video, type.preferredMIMEType ?? "video/mp4")
            }
            if type.conforms(to: .audio) {
                return (.audio, type.preferredMIMEType ?? "audio/mpeg")
            }
        }
        return nil
    }

    static func importFromFileURL(
        _ sourceURL: URL,
        explicitKind: ChatViewModel.PendingChatMedia.Kind? = nil,
        explicitMimeType: String? = nil,
        suggestedFileName: String? = nil,
        limitBytes: Int64 = ChatViewModel.localMediaCopyLimit
    ) async throws -> ChatViewModel.PendingChatMedia {
        let copied = try await Task.detached(priority: .userInitiated) { () throws -> (url: URL, kind: ChatViewModel.PendingChatMedia.Kind, mime: String, fileName: String, size: Int64) in
            let scoped = sourceURL.startAccessingSecurityScopedResource()
            defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }

            let detected = detectMediaKind(for: sourceURL)
            guard let kind = explicitKind ?? detected?.kind else {
                throw ImportError.unsupportedType
            }
            let mime = explicitMimeType ?? detected?.mimeType ?? (kind == .video ? "video/mp4" : "audio/mpeg")
            let values = try sourceURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            #if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
            guard values.isRegularFile == true else { throw ImportError.unsupportedType }
            #endif
            if let fileSize = values.fileSize, Int64(fileSize) > limitBytes {
                throw ImportError.oversize(bytes: Int64(fileSize), limitBytes: limitBytes)
            }

            let fm = FileManager.default
            try fm.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
            let originalName = (suggestedFileName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? suggestedFileName!
                : sourceURL.lastPathComponent
            let ext = (originalName as NSString).pathExtension.isEmpty
                ? (kind == .video ? "mp4" : "m4a")
                : (originalName as NSString).pathExtension
            let destName = "\(UUID().uuidString.lowercased()).\(ext)"
            let destURL = mediaDirectory.appendingPathComponent(destName)
            if fm.fileExists(atPath: destURL.path) {
                try? fm.removeItem(at: destURL)
            }
            try fm.copyItem(at: sourceURL, to: destURL)

            let destAttrs = try fm.attributesOfItem(atPath: destURL.path)
            let finalSize = (destAttrs[.size] as? NSNumber)?.int64Value ?? Int64(values.fileSize ?? 0)
            if finalSize > limitBytes {
                try? fm.removeItem(at: destURL)
                throw ImportError.oversize(bytes: finalSize, limitBytes: limitBytes)
            }
            guard finalSize > 0 else {
                try? fm.removeItem(at: destURL)
                throw ImportError.unreadable("文件为空。")
            }
            let name = originalName.isEmpty ? destName : originalName
            return (destURL, kind, mime, kind == .video ? OutboundMedia.videoName(name) : name, finalSize)
        }.value

        let asset = AVURLAsset(url: copied.url)
        let durationSeconds: Double? = {
            nil
        }()
        var resolvedDuration = durationSeconds
        if let duration = try? await asset.load(.duration) {
            let secs = CMTimeGetSeconds(duration)
            if secs.isFinite && secs > 0 {
                resolvedDuration = secs
            }
        }

        var thumbnailURL: URL? = nil
        var previewData: Data? = nil
        if copied.kind == .video {
            let generated = await extractVideoThumbnail(asset: asset, videoURL: copied.url)
            thumbnailURL = generated?.fileURL
            previewData = generated?.jpegData
        }

        return ChatViewModel.PendingChatMedia(
            kind: copied.kind,
            fileURL: copied.url,
            mimeType: copied.mime,
            fileName: copied.fileName,
            fileSizeBytes: copied.size,
            durationSeconds: resolvedDuration,
            thumbnailURL: thumbnailURL,
            previewData: previewData
        )
    }

    private static func extractVideoThumbnail(asset: AVURLAsset, videoURL: URL) async -> (fileURL: URL, jpegData: Data)? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        guard let cgImage = try? await withCheckedThrowingContinuation({ (cont: CheckedContinuation<CGImage, Error>) in
            generator.generateCGImageAsynchronously(for: .zero) { image, _, error in
                if let image { cont.resume(returning: image) }
                else { cont.resume(throwing: error ?? URLError(.cannotDecodeContentData)) }
            }
        }) else { return nil }

        return await Task.detached(priority: .utility) {
            let uiImage = UIImage(cgImage: cgImage)
            guard let jpeg = uiImage.jpegData(compressionQuality: 0.72) else { return nil }
            let thumbURL = videoURL.deletingPathExtension().appendingPathExtension("thumb.jpg")
            try? jpeg.write(to: thumbURL, options: .atomic)
            return (thumbURL, jpeg)
        }.value
    }
}

/// Prefer a file transfer so large movies can be rejected before reading their bytes.
struct ChatPickedMovieTransferable: Transferable {
    // Core Transferable can wrap thrown import errors, losing the size-limit message.
    let tempFile: Result<URL, Error>

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .quickTimeMovie, importing: copyFile)
        FileRepresentation(importedContentType: .mpeg4Movie, importing: copyFile)
        FileRepresentation(importedContentType: .movie, importing: copyFile)
        FileRepresentation(importedContentType: .video, importing: copyFile)
    }

    static func loadFile(from item: PhotosPickerItem) async throws -> URL {
        if let picked = try? await item.loadTransferable(type: Self.self) {
            return try picked.tempFile.get()
        }
        // Some providers offer only bytes. Never retry a failed file copy or size check.
        try Task.checkCancellation()
        guard let data = try await item.loadTransferable(type: Data.self) else {
            throw ChatMediaAttachmentImporter.ImportError.unsupportedType
        }
        try checkSize(data.count)
        let movieType = item.supportedContentTypes.first {
            $0.conforms(to: .movie) && $0.preferredFilenameExtension != nil
        }
        let url = temporaryURL(extension: movieType?.preferredFilenameExtension ?? "mov")
        try data.write(to: url, options: .atomic)
        return url
    }

    private static func copyFile(_ received: ReceivedTransferredFile) -> Self {
        Self(tempFile: Result {
            if let size = try received.file.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                try checkSize(size, limit: ChatViewModel.localMediaCopyLimit)
            }
            let url = temporaryURL(extension: received.file.pathExtension)
            try FileManager.default.copyItem(at: received.file, to: url)
            return url
        })
    }

    private static func temporaryURL(extension ext: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-picked-\(UUID().uuidString)")
            .appendingPathExtension(ext.isEmpty ? "mov" : ext)
    }

    private static func checkSize(_ size: Int, limit: Int64 = ChatViewModel.maxLocalInlineMediaBytes) throws {
        if Int64(size) > limit {
            throw ChatMediaAttachmentImporter.ImportError.oversize(bytes: Int64(size), limitBytes: limit)
        }
    }
}

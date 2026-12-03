import AVFoundation
import SwiftUI
import Shared
import UIKit
import UniformTypeIdentifiers
import PhotosUI

extension ChatView {

    func handleSelectedFileImport(_ result: Result<[URL], Error>) {
        let selectionConversationId = attachmentPickerState.fileImporterConversationId
        attachmentPickerState.fileImporterConversationId = nil
        guard selectionConversationId == currentConversationIdString else { return }
        guard let documentStore else {
            viewModel.selectedFileContextError = IOSAppLocalization.string(
                "文件选择器未连接。",
                defaultValue: "文件选择器未连接。"
            )
            return
        }

        switch result {
        case .success(let urls):
            guard let url = urls.first else {
                let message = IOSAppLocalization.string("没有选择文件。", defaultValue: "没有选择文件。")
                documentStore.recordSelectionError(message)
                viewModel.selectedFileContextError = message
                return
            }
            // A selected-file grant is singleton state. Keep this whole path
            // (grant -> Workspace copy -> preview attach) exclusive so a
            // second picker result cannot replace the grant mid-import.
            guard !attachmentPickerState.isProcessingSelectedFile else { return }
            attachmentPickerState.isProcessingSelectedFile = true
            let selectedGrant = documentStore.registerPickedFile(url)
            Task { @MainActor in
                defer { attachmentPickerState.isProcessingSelectedFile = false }
                var workspaceImportError: String?
                do {
                    _ = try await workspaceStore.importFile(url: url, source: "chat_picker")
                } catch {
                    workspaceImportError = error.localizedDescription
                }
                guard selectionConversationId == currentConversationIdString else { return }
                await viewModel.attachSelectedFilePreviewToNextMessage(
                    expectedConversationId: selectionConversationId,
                    expectedFileScopeDigest: selectedGrant.scopeDigest
                )
                if let workspaceImportError, viewModel.selectedFileContextError == nil {
                    viewModel.selectedFileContextError = IOSAppLocalization.formatted(
                        "已附加到本条消息，但未保存到 Workspace：%@",
                        defaultValue: "已附加到本条消息，但未保存到 Workspace：%@",
                        arguments: [workspaceImportError]
                    )
                }
            }
        case .failure(let error):
            let message = IOSAppLocalization.formatted(
                "文件选择失败：%@",
                defaultValue: "文件选择失败：%@",
                arguments: [error.localizedDescription]
            )
            documentStore.recordSelectionError(message)
            viewModel.selectedFileContextError = message
        }
    }

    // MARK: - Attachment panel actions

    func presentFileImporter() {
        guard !attachmentPickerState.isProcessingSelectedFile else {
            viewModel.selectedFileContextError = "正在读取已选文件，请完成后再选择。"
            return
        }
        let selectionConversationId = currentConversationIdString
        if documentStore != nil {
            attachmentPickerState.fileImporterConversationId = selectionConversationId
            attachmentPickerState.isImportingSelectedFile = true
        } else {
            Task {
                await viewModel.attachSelectedFilePreviewToNextMessage(
                    expectedConversationId: selectionConversationId
                )
            }
        }
    }

    func presentPhotosPicker() {
        attachmentPickerState.photoSelection = imagePickerSelection()
        attachmentPickerState.isPhotoPickerPresented = true
    }

    func presentCamera() {
        guard attachmentPickerState.cameraSelection == nil else { return }
        let selection = imagePickerSelection()
        attachmentPickerState.cameraSelection = selection
        Task { @MainActor in
            guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
                attachmentPickerState.cameraSelection = nil
                reportImagePickerError("此设备不支持相机。", for: selection)
                return
            }
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            let authorized = status == .notDetermined
                ? await AVCaptureDevice.requestAccess(for: .video) : status == .authorized
            guard attachmentPickerState.cameraSelection == selection else { return }
            guard imagePickerSelectionIsCurrent(selection), authorized else {
                attachmentPickerState.cameraSelection = nil
                if !authorized { reportImagePickerError("请在系统设置中允许 Amber 使用相机。", for: selection) }
                return
            }
            attachmentPickerState.isCameraPresented = true
        }
    }

    func handlePhotoPickerSelection(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty, let selection = attachmentPickerState.photoSelection else { return }
        attachmentPickerState.photoSelection = nil
        attachmentPickerState.photoPickerItems = []
        let previousTask = attachmentPickerState.imageAttachmentTask
        let task = Task { @MainActor in
            await previousTask?.value
            guard !Task.isCancelled, imagePickerSelectionIsCurrent(selection) else { return }
            var failedImageCount = 0
            var images: [ChatViewModel.PendingChatImage] = []
            for item in items {
                let encoded: (dataUrl: String, previewData: Data)?
                do {
                    if let data = try await item.loadTransferable(type: Data.self) {
                        encoded = await ChatImageEncoder.decodeAndEncodeOffMain(data)
                    } else {
                        encoded = nil
                    }
                } catch {
                    encoded = nil
                }
                guard !Task.isCancelled, imagePickerSelectionIsCurrent(selection) else { return }
                guard let encoded else {
                    failedImageCount += 1
                    continue
                }
                images.append(ChatViewModel.PendingChatImage(dataUrl: encoded.dataUrl, previewData: encoded.previewData))
            }
            deliverPickedImages(images, for: selection)
            if failedImageCount > 0 {
                let message = IOSAppLocalization.formatted(
                    "有 %lld 张图片处理失败。",
                    defaultValue: "有 %lld 张图片处理失败。",
                    arguments: [Int64(failedImageCount)]
                )
                reportImagePickerError(message, for: selection)
            }
        }
        attachmentPickerState.imageAttachmentTask = task
    }

    func handleCameraImageSelection(_ image: UIImage?, for selection: ChatAttachmentPickerState.ImageSelection?) {
        guard let selection, attachmentPickerState.cameraSelection == selection else { return }
        attachmentPickerState.cameraSelection = nil
        attachmentPickerState.isCameraPresented = false
        guard let image else { return }
        let previousTask = attachmentPickerState.imageAttachmentTask
        let task = Task { @MainActor in
            await previousTask?.value
            guard !Task.isCancelled, imagePickerSelectionIsCurrent(selection) else { return }
            let encoded = await ChatImageEncoder.encodeOffMain(image)
            guard !Task.isCancelled, imagePickerSelectionIsCurrent(selection) else { return }
            guard let encoded else {
                reportImagePickerError(IOSAppLocalization.string(
                    "图片处理失败。",
                    defaultValue: "图片处理失败。"
                ), for: selection)
                return
            }
            let captured = ChatViewModel.PendingChatImage(dataUrl: encoded.dataUrl, previewData: encoded.previewData)
            deliverPickedImages([captured], for: selection)
        }
        attachmentPickerState.imageAttachmentTask = task
    }

    private func imagePickerSelection() -> ChatAttachmentPickerState.ImageSelection {
        .init(conversationId: currentConversationIdString, voiceCallId: voiceCallSession.imageHandoffCallId)
    }

    private func imagePickerSelectionIsCurrent(_ selection: ChatAttachmentPickerState.ImageSelection) -> Bool {
        selection.conversationId == currentConversationIdString &&
            (selection.voiceCallId == nil || selection.voiceCallId == voiceCallSession.imageHandoffCallId)
    }

    private func deliverPickedImages(_ images: [ChatViewModel.PendingChatImage], for selection: ChatAttachmentPickerState.ImageSelection) {
        if let callId = selection.voiceCallId {
            voiceCallSession.submitCallImages(images, expectedCallId: callId)
        } else {
            for image in images { viewModel.addPendingImage(dataUrl: image.dataUrl, previewData: image.previewData) }
        }
    }

    private func reportImagePickerError(_ message: String, for selection: ChatAttachmentPickerState.ImageSelection) {
        guard imagePickerSelectionIsCurrent(selection) else { return }
        if selection.voiceCallId != nil {
            voiceCallSession.reportImageHandoffError(message)
        } else {
            viewModel.selectedFileContextError = message
        }
    }

}

import SwiftUI

struct DesktopMessageActionItems: View {
    let message: DesktopMessage
    let speech: DesktopSpeechPlayer
    let mutationsDisabled: Bool
    let isPinned: Bool
    let onTogglePin: () -> Void
    let onCopy: (() -> Void)?
    let onReply: (() -> Void)?
    let onToggleReaction: ((String) -> Void)?
    let onExport: () -> Void
    let onShare: () -> Void
    let onEdit: () -> Void
    let onRegenerate: () -> Void
    let onDelete: () -> Void
    let onSpeechError: (String) -> Void

    init(
        message: DesktopMessage,
        speech: DesktopSpeechPlayer,
        mutationsDisabled: Bool,
        isPinned: Bool,
        onTogglePin: @escaping () -> Void,
        onCopy: (() -> Void)? = nil,
        onReply: (() -> Void)? = nil,
        onToggleReaction: ((String) -> Void)? = nil,
        onExport: @escaping () -> Void,
        onShare: @escaping () -> Void,
        onEdit: @escaping () -> Void,
        onRegenerate: @escaping () -> Void,
        onDelete: @escaping () -> Void,
        onSpeechError: @escaping (String) -> Void
    ) {
        self.message = message
        self.speech = speech
        self.mutationsDisabled = mutationsDisabled
        self.isPinned = isPinned
        self.onTogglePin = onTogglePin
        self.onCopy = onCopy
        self.onReply = onReply
        self.onToggleReaction = message.role == .assistant ? onToggleReaction : nil
        self.onExport = onExport
        self.onShare = onShare
        self.onEdit = onEdit
        self.onRegenerate = onRegenerate
        self.onDelete = onDelete
        self.onSpeechError = onSpeechError
    }

    var body: some View {
        Group {
            let readableText = message.plainDisplayText
            let hasReadableText = !readableText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if let onCopy, hasReadableText || !message.images.isEmpty {
                Button(hasReadableText ? "复制消息" : "复制图片", systemImage: "doc.on.doc", action: onCopy)
            }
            if let onReply, message.role == .user || message.role == .assistant {
                Button("引用回复", systemImage: "arrowshape.turn.up.left", action: onReply)
            }
            if let onToggleReaction {
                let currentEmoji = message.reactions[DesktopMessageReactionConstants.actorUser]?.emoji
                Menu("表情回应", systemImage: "face.smiling") {
                    ForEach(DesktopMessageReactionConstants.regularWhitelist, id: \.self) { emoji in
                        Button {
                            onToggleReaction(emoji)
                        } label: {
                            Text(currentEmoji == emoji ? "\(emoji) 撤回" : emoji)
                        }
                    }
                }
            }
            if message.role == .user || message.role == .assistant, !readableText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if speech.isSpeaking && speech.currentMessageID == message.id {
                    Button("停止朗读", systemImage: "speaker.slash") { speech.stop(messageID: message.id) }
                } else {
                    Button("朗读消息", systemImage: "speaker.wave.2") {
                        if !speech.speak(text: readableText, messageID: message.id) {
                            onSpeechError(speech.error ?? "无法开始朗读，请检查系统声音。")
                        }
                    }.disabled(speech.isReservedForCall)
                }
            }
            if !readableText.isEmpty {
                Button(isPinned ? "从产物架移除" : "固定到产物架", systemImage: isPinned ? "pin.slash" : "pin", action: onTogglePin)
                Button("导出此消息…", systemImage: "square.and.arrow.down", action: onExport)
                Button("分享…", systemImage: "square.and.arrow.up", action: onShare)
            }
            if message.canEdit {
                Button("编辑并重新发送…", systemImage: "pencil", action: onEdit)
                    .disabled(mutationsDisabled)
            }
            if message.role == .assistant {
                Button("重新生成", systemImage: "arrow.clockwise", action: onRegenerate)
                    .disabled(mutationsDisabled)
            }
            Divider()
            Button("删除消息…", systemImage: "trash", role: .destructive, action: onDelete)
                .disabled(mutationsDisabled)
        }
    }
}

struct DesktopMessageEditor: View {
    let followingCount: Int
    let canSubmit: Bool
    let multiSegmentNotice: String?
    let onSubmit: (String) async -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var isSubmitting = false
    @State private var submissionError: String?

    init(
        initialText: String,
        followingCount: Int,
        canSubmit: Bool,
        multiSegmentNotice: String? = nil,
        onSubmit: @escaping (String) async -> String?
    ) {
        self.followingCount = followingCount
        self.canSubmit = canSubmit
        self.multiSegmentNotice = multiSegmentNotice
        self.onSubmit = onSubmit
        _text = State(initialValue: initialText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("编辑并重新发送").font(DesktopTheme.serif(size: 22, weight: .semibold))
            Text(followingCount > 0
                 ? "重新发送将移除这条消息之后的 \(followingCount) 条消息，并根据修改后的内容重新回复。"
                 : "Amber 将根据修改后的内容重新回复。")
                .font(.system(size: 13))
                .foregroundStyle(DesktopTheme.inkTertiary)
                .fixedSize(horizontal: false, vertical: true)
            if let multiSegmentNotice, !multiSegmentNotice.isEmpty {
                Text(multiSegmentNotice)
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextEditor(text: $text)
                .font(.system(size: 14))
                .desktopEditor()
                .frame(minHeight: 180, idealHeight: 240)
                .accessibilityLabel("编辑消息内容")
                .accessibilityIdentifier("message-edit-input")
                .disabled(isSubmitting)
            if let submissionError {
                Text(submissionError)
                    .font(.system(size: 13)).foregroundStyle(DesktopTheme.danger)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("message-edit-error")
            }
            HStack {
                if !canSubmit && !isSubmitting {
                    Text("请回到原会话，并等待当前操作完成。")
                        .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                }
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    .disabled(isSubmitting)
                Button(action: submit) {
                    HStack(spacing: 6) {
                        if isSubmitting { ProgressView().controlSize(.mini) }
                        Text(isSubmitting ? "正在保存…" : "重新发送")
                    }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .help("重新发送 ⌘Return")
                .disabled(isSubmitting || !canSubmit || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 560)
        .interactiveDismissDisabled(isSubmitting)
    }

    private func submit() {
        guard !isSubmitting, canSubmit, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        isSubmitting = true
        submissionError = nil
        let submittedText = text
        Task { @MainActor in
            let error = await onSubmit(submittedText)
            isSubmitting = false
            if let error { submissionError = error }
            else { dismiss() }
        }
    }
}

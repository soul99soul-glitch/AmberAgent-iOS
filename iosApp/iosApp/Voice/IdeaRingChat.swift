import SwiftUI

/// Keep the subscription alive across screens, but bind input only to a visible chat.
struct IdeaRingChatBinding: View {
    let chat: ChatView
    @Environment(\.scenePhase) private var scenePhase
    @State private var owner = UUID()
    private let session = IdeaRingSession.shared

    // The composer itself uses an empty key until the first conversation is persisted.
    private var bindingKey: String? {
        // Bind before CoreBluetooth can deliver the first notification. begin() checks the link.
        guard scenePhase != .background, chat.router.isShowingChat,
              !chat.collapsesComposerForDuetPanel, !chat.voiceCallSession.isActive else { return nil }
        return chat.currentConversationIdString ?? ""
    }

    var body: some View {
        Color.clear
            .onAppear { session.resume() }
            .onDisappear { session.dictation.detach(owner, enteringBackground: scenePhase == .background) }
            .onChange(of: bindingKey, initial: true) { _, conversation in
                session.dictation.detach(owner, enteringBackground: scenePhase == .background)
                guard let conversation else { return }
                IdeaRingDelivery.shared.restorePendingDraft(in: chat.viewModel)
                session.dictation.attach(Self.composer(chat: chat, router: chat.router, owner: owner, conversation: conversation))
            }
    }

    static func composer(chat: ChatView, router: RouterPath, owner: UUID, conversation: String) -> IdeaRingDictation.Composer {
        let model = chat.viewModel
        let editor = chat.composerInputController
        return .init(owner: owner, read: {
            guard router.isShowingChat, (chat.currentConversationIdString ?? "") == conversation,
                  !chat.collapsesComposerForDuetPanel, !model.currentConversationIsOrchestratedChild else { return nil }
            let target = chat.ringSendTarget
            let composing = editor.textView?.markedTextRange != nil
            let text = composing ? (editor.currentText() ?? model.inputText) : model.inputText
            let reason: IdeaRingDictation.DraftOnly?
            if !model.pendingImages.isEmpty || !model.pendingMedia.isEmpty ||
                model.pendingSelectedFilePreview != nil || model.isAttachingSelectedFile { reason = .attachments }
            else if composing { reason = .composing }
            else if UIApplication.shared.applicationState != .active { reason = .inactive }
            else if chat.hasPendingComposerGate { reason = .approval }
            else if router.hasPendingShortcutSubmission { reason = .shortcut }
            else if target.destination.role != nil && chat.composerState.isSubmittingCloudDialogue { reason = .remoteBusy }
            else { reason = nil }
            return .init(conversation: conversation, text: text, target: target, draftOnly: reason)
        }, apply: { text, send in
            if send { chat.submitCommittedComposerMessage(text, fromRing: true) }
            else { model.inputText = text }
        })
    }
}

struct IdeaRingStatusBar: View {
    private let dictation = IdeaRingSession.shared.dictation

    var body: some View {
        if let error = dictation.error, dictation.phase == .idle {
            Text("IdeaRing · \(error)").font(.subheadline).foregroundStyle(AmberTheme.muted)
        } else if !dictation.inCall && dictation.phase != .idle {
            HStack(spacing: 8) {
                Image(systemName: "waveform").foregroundStyle(AmberTheme.accent)
                switch dictation.phase {
                case .listening: Text("IdeaRing 收音中")
                case .transcribing: Text("IdeaRing 转写中")
                case .idle: EmptyView()
                }
                Spacer(minLength: 0)
                Button("取消") { dictation.cancel() }.frame(minHeight: 44)
            }
            .font(.subheadline)
            .padding(.horizontal, 12)
            .background(AmberTheme.surface, in: Capsule())
        }
    }
}

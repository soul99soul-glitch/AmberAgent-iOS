import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DesktopComposer: View {
    @Bindable var workspace: DesktopWorkspace
    var focusRequest: Int = 0
    var onOpenCollaborations: () -> Void = {}
    var onOpenPersona: () -> Void = {}
    var onOpenCommandPalette: () -> Void = {}
    @Environment(\.colorScheme) private var scheme
    @FocusState private var inputFocused: Bool
    @State private var fileDropTargeted = false
    @State private var previewedAttachment: DesktopImportedDocument?
    @State private var queuePresented = false
    @State private var optionsPresented = false
    @State private var confirmingFullAutomation = false
    @State private var pasteKeyMonitor: Any?
    @State private var callPendingDocument: DesktopImportedDocument?
    @State private var isPickingCallDocument = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if workspace.voiceCall.keepsCallSurfaceVisible {
                DesktopVoiceCallTalkBar(
                    session: workspace.voiceCall,
                    ttsLevelMeter: workspace.speech.levelMeter,
                    pendingDocument: callPendingDocument,
                    isPickingDocument: isPickingCallDocument,
                    onPickFile: pickCallReadingFile,
                    onClearPendingDocument: { callPendingDocument = nil }
                )
                .dropDestination(for: URL.self) { urls, _ in
                    guard let first = urls.first(where: \.isFileURL) else { return false }
                    loadCallReadingDocument(from: first)
                    return true
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
            VStack(alignment: .leading, spacing: 8) {
                if workspace.selectedConversationActiveTasks.count >= 2 {
                    activeTasksBar
                }
                if !workspace.selectedQueuedMessages.isEmpty {
                    queuedInstructions
                }
                if !matchingSlashCommands.isEmpty || showsBoostSlashCommand {
                    slashCommandBar
                }
                twoLayerComposerTray
            }
            .dropDestination(for: URL.self) { urls, _ in
                workspace.dropFiles(urls)
            } isTargeted: { fileDropTargeted = $0 }
            }
        }
        .frame(maxWidth: DesktopTheme.contentWidth)
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity)
        // The composer, not the sidebar search, owns first focus at launch.
        .onAppear {
            inputFocused = true
            installPasteKeyMonitor()
        }
        .onDisappear { removePasteKeyMonitor() }
        .onChange(of: focusRequest) { inputFocused = true }
        .onChange(of: workspace.selectedID) {
            inputFocused = true
            queuePresented = false
            optionsPresented = false
        }
        .onChange(of: workspace.selectedQueuedMessages.isEmpty) { _, empty in if empty { queuePresented = false } }
        .alert("开启全自动工具执行？", isPresented: $confirmingFullAutomation) {
            Button("取消", role: .cancel) {}
            Button("开启全自动", role: .destructive) { setToolPolicy(.automatic) }
        } message: {
            Text("终端、删除文件及外部 MCP 等高风险工具也会自动批准。此设置对后续对话生效。")
        }
        .sheet(item: $previewedAttachment) { document in
            DesktopAttachmentPreview(document: document)
        }
        .onChange(of: workspace.voiceCall.isActive) { _, active in
            if !active { callPendingDocument = nil }
        }
    }

    private func pickCallReadingFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = ["md", "markdown", "txt"].compactMap { UTType(filenameExtension: $0) }
        panel.prompt = "选择"
        panel.message = "选择 Markdown（.md）或 TXT 文件在通话中分段朗读"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadCallReadingDocument(from: url)
    }

    private func loadCallReadingDocument(from url: URL) {
        guard !isPickingCallDocument, let callID = workspace.voiceCall.activeCallID,
              ["md", "markdown", "txt"].contains(url.pathExtension.lowercased()) else { return }
        isPickingCallDocument = true
        Task { @MainActor in
            defer { isPickingCallDocument = false }
            do {
                let doc = try await DesktopDocumentImport.read(url)
                guard workspace.voiceCall.activeCallID == callID else { return }
                callPendingDocument = doc
            } catch {
                guard workspace.voiceCall.activeCallID == callID else { return }
                workspace.recordError(error.localizedDescription, owner: workspace.voiceCall.callOwnerID)
            }
        }
    }

    private var shortcut: DesktopSendShortcut { workspace.settings.sendShortcut }

    private var matchingSlashCommands: [DesktopPluginSlashCommandEntry] {
        let trimmed = workspace.draft.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("/"), !trimmed.contains("\n") else { return [] }
        let query = trimmed.lowercased()
        return workspace.plugins.activeSlashCommands.filter { cmd in
            query == "/" || cmd.slash.lowercased().hasPrefix(query) || cmd.title.lowercased().contains(String(query.dropFirst()))
        }
    }

    /// 内置 `/boost`：只有会话选中 DeepSeek 模型时才进入补全。
    private var showsBoostSlashCommand: Bool {
        let trimmed = workspace.draft.trimmingCharacters(in: .whitespaces)
        guard workspace.isBoostAvailable, trimmed.hasPrefix("/"), !trimmed.contains("\n") else { return false }
        let query = trimmed.lowercased()
        return query == "/" || DesktopDeepSeekBoost.slash.hasPrefix(query)
    }

    private var slashCommandBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "bolt.horizontal.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(DesktopTheme.accent)
                Text(matchingSlashCommands.isEmpty ? "斜杠指令" : "插件斜杠指令")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                Spacer()
                Text(matchingSlashCommands.isEmpty ? "回车切换" : "点击填入对话")
                    .font(.system(size: 10.5))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }
            .padding(.horizontal, 8)

            if showsBoostSlashCommand { boostSlashRow }

            ForEach(matchingSlashCommands) { cmd in
                Button {
                    workspace.draft = cmd.promptTemplate
                    workspace.agentTasks.toolsEnabled = true
                    inputFocused = true
                } label: {
                    slashCommandRow(symbol: cmd.symbol, slash: cmd.slash, title: cmd.title,
                        trailing: cmd.pluginName, trailingAccent: false)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(6)
        .background(DesktopTheme.paperSide, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(DesktopTheme.hairline))
    }

    private var boostSlashRow: some View {
        let enabled = workspace.boost.isEnabled(workspace.selectedID)
        return Button {
            workspace.toggleBoost()
            workspace.draft = ""
            inputFocused = true
        } label: {
            slashCommandRow(symbol: "flame", slash: DesktopDeepSeekBoost.slash,
                title: enabled ? "关闭 DeepSeek 专属提示词" : "开启 DeepSeek 专属提示词",
                trailing: enabled ? "已开启" : "DeepSeek 专属", trailingAccent: enabled)
        }
        .buttonStyle(.plain)
        .help("把固定的一段提示词追加到本会话 system 末尾，只对 DeepSeek 模型生效；再次输入 /boost 关闭。")
        .accessibilityLabel("DeepSeek Boost")
    }

    private func slashCommandRow(symbol: String, slash: String, title: String, trailing: String,
        trailingAccent: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 12))
                .foregroundStyle(DesktopTheme.accent)
                .frame(width: 18)
            Text(slash)
                .font(.system(size: 12, design: .monospaced).weight(.semibold))
                .foregroundStyle(DesktopTheme.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(DesktopTheme.honeySoft, in: RoundedRectangle(cornerRadius: 4))
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(DesktopTheme.ink)
                .lineLimit(1)
            Spacer()
            Text(trailing)
                .font(.system(size: 11))
                .foregroundStyle(trailingAccent ? DesktopTheme.accentInk : DesktopTheme.inkTertiary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 7))
        .contentShape(RoundedRectangle(cornerRadius: 7))
    }

    private var placeholder: String {
        if let supplement = workspace.selectedSupplementTask {
            return "向任务「\(supplement.title)」补充说明（下次推理边界消费）…"
        }
        let targetName = workspace.activeSpecialistBot?.name
            ?? (workspace.agentSoul.isDefault ? "Amber" : workspace.agentSoul.displayName)
        switch workspace.composerMode {
        case .chat:
            return workspace.isSelectedConversationAtConcurrencyLimit
                ? "向 \(targetName) 发送新问题（超出并发上限时自动排队）…"
                : "向 \(targetName) 发送消息…"
        case .council:
            return "写下要议会讨论的问题，主持人会安排席位…"
        }
    }

    private var sendHelpText: String {
        if let supplement = workspace.selectedSupplementTask {
            return "补充任务「\(supplement.title)」 \(shortcut.sendLabel) · 下次推理边界消费"
        }
        if workspace.composerMode == .chat {
            return workspace.isSelectedConversationAtConcurrencyLimit
                ? "加入并发排队 \(shortcut.sendLabel) · 空出槽位后自动执行"
                : "发送消息 \(shortcut.sendLabel)"
        }
        return "发起\(workspace.composerMode.title) \(shortcut.sendLabel)"
    }

    private var footerHintText: String {
        if let supplement = workspace.selectedSupplementTask {
            return "已选补充「\(supplement.title)」 · \(shortcut.sendLabel) 提交补充 · 点击取消恢复新问题"
        }
        if workspace.isSelectedConversationAtConcurrencyLimit {
            return "并发已达上限（\(workspace.maxConcurrentTasks)） · \(shortcut.sendLabel) 排队新任务"
        }
        if workspace.isSelectedConversationGenerating {
            return "\(shortcut.sendLabel) 发送新问题（点击任务「补充」可追加说明） · \(shortcut.newlineLabel) 换行"
        }
        return "\(shortcut.sendLabel) 发送 · \(shortcut.newlineLabel) 换行"
    }

    private var activeTasksBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(workspace.selectedConversationActiveTasks, id: \.token) { task in
                let isSelected = workspace.selectedSupplementRunID == task.token
                let isStopping = workspace.isTaskStopping(task.token)
                let toolHeadline = workspace.activeToolHeadlines[task.token]
                HStack(spacing: 8) {
                    DesktopPulse()
                    Text(task.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                        .lineLimit(1)
                    DesktopPacedInlineStatusText(
                        active: !isStopping,
                        rawStatus: toolHeadline.map { "· \($0)" },
                        fallbackStatus: "· 正在琢磨…",
                        inactiveText: "· 正在停止…"
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(toolHeadline != nil ? DesktopTheme.inkSecondary : DesktopTheme.inkTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    Spacer(minLength: 6)
                    if !isStopping {
                        Button {
                            workspace.toggleSupplementTarget(task.token)
                            inputFocused = true
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "plus.bubble")
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text(isSelected ? "已选补充" : "补充")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(isSelected ? DesktopTheme.accent : DesktopTheme.inkSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                isSelected ? DesktopTheme.honeySoft : DesktopTheme.paper.opacity(0.75),
                                in: Capsule()
                            )
                        }
                        .buttonStyle(.plain)
                        .help(isSelected ? "取消选中补充此任务（恢复为发送新问题）" : "选中此任务进行补充，将在下次推理边界消费")

                        Button {
                            workspace.stopTask(task.token)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "stop.fill")
                                    .font(.system(size: 9, weight: .bold))
                                Text("停止")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(DesktopTheme.danger)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(DesktopTheme.danger.opacity(0.1), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("仅停止任务「\(task.title)」")
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(
                    isSelected ? DesktopTheme.honeySoft.opacity(0.6) : DesktopTheme.paperDeep,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(isSelected ? DesktopTheme.accent.opacity(0.45) : DesktopTheme.hairline, lineWidth: 0.75)
                )
            }
        }
    }

    private func submit() {
        if workspace.toggleBoostFromDraft() { inputFocused = true; return }
        if workspace.composerMode == .chat { workspace.send() } else { workspace.sendCollaboration() }
    }

    private enum ToolPolicy: String, CaseIterable {
        case off = "关闭"
        case ask = "需要时询问"
        case ordinary = "普通工具自动批准"
        case automatic = "全自动"

        var shortTitle: String {
            switch self {
            case .off: "工具关闭"
            case .ask: "需确认"
            case .ordinary: "自动批准"
            case .automatic: "工具全自动"
            }
        }

        var symbolName: String {
            switch self {
            case .off: "nosign"
            case .ask: "shield"
            case .ordinary: "checkmark.shield"
            case .automatic: "exclamationmark.shield"
            }
        }
    }

    private var toolPolicy: ToolPolicy {
        let tasks = workspace.agentTasks
        if !tasks.toolsEnabled { return .off }
        if tasks.autoApproveHighRisk { return .automatic }
        return tasks.autoApprove ? .ordinary : .ask
    }

    private func setToolPolicy(_ policy: ToolPolicy) {
        let tasks = workspace.agentTasks
        if policy != .off {
            tasks.autoApprove = policy == .ordinary || policy == .automatic
            tasks.autoApproveHighRisk = policy == .automatic
        }
        tasks.toolsEnabled = policy != .off
    }

    private var hasDraftInput: Bool {
        !workspace.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !workspace.pendingAttachments.isEmpty
    }

    private var showsStopPrimaryAction: Bool {
        workspace.isSelectedConversationGenerating && !hasDraftInput
    }

    // MARK: - Two-Layer Desktop Composer Tray

    private var twoLayerComposerTray: some View {
        let outerShape = RoundedRectangle(cornerRadius: 21, style: .continuous)
        return VStack(spacing: 0) {
            upperInputCard
                .padding(.top, 3)
                .padding(.horizontal, 3)
            lowerStatusFooterBar
        }
        .background(DesktopTheme.paperSide.opacity(scheme == .dark ? 0.92 : 0.85), in: outerShape)
        .overlay {
            outerShape
                .strokeBorder(
                    inputFocused || fileDropTargeted ? DesktopTheme.honeyEdge : DesktopTheme.hairlineStrong,
                    lineWidth: inputFocused || fileDropTargeted ? 1 : 0.75
                )
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(scheme == .dark ? 0.22 : 0.035), radius: 10, y: 2)
    }

    private var upperInputCard: some View {
        let cardShape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        let hasHeaderContent = !workspace.pendingAttachments.isEmpty || workspace.pendingReplyTo != nil || workspace.isReadingAttachments
        return VStack(alignment: .leading, spacing: 0) {
            if !workspace.pendingAttachments.isEmpty {
                attachmentList
                    .padding(.horizontal, 12)
                    .padding(.top, 11)
                    .padding(.bottom, 2)
            }
            if workspace.isReadingAttachments {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("正在读取附件…")
                }
                .font(.caption)
                .foregroundStyle(DesktopTheme.inkSecondary)
                .padding(.horizontal, 14)
                .padding(.top, workspace.pendingAttachments.isEmpty ? 10 : 4)
            }
            if let pendingReply = workspace.pendingReplyTo {
                pendingReplyBar(pendingReply)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
            }
            TextField("", text: $workspace.draft, prompt: Text(placeholder).foregroundStyle(DesktopTheme.inkTertiary), axis: .vertical)
                .font(.system(size: 14.5))
                .foregroundStyle(DesktopTheme.ink)
                .lineSpacing(4)
                .textFieldStyle(.plain)
                .lineLimit(1...8)
                .focused($inputFocused)
                .accessibilityIdentifier("message-input")
                .onKeyPress(.return, phases: .down) { event in
                    // ⌘Return always sends (button shortcut). Here: the configured send key, otherwise a newline.
                    guard !event.modifiers.contains(.command),
                          let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                          !editor.hasMarkedText() else { return .ignored }
                    let shift = event.modifiers.contains(.shift)
                    let sends = switch workspace.settings.sendShortcut {
                    case .commandReturn: false
                    case .returnKey: !shift
                    case .shiftReturn: shift
                    }
                    if sends {
                        if workspace.toggleBoostFromDraft() { inputFocused = true; return .handled }
                        if !sendDisabled { submit() }
                        return .handled
                    }
                    editor.insertText("\n", replacementRange: editor.selectedRange())
                    return .handled
                }
                .padding(.horizontal, 14)
                .padding(.top, hasHeaderContent ? 8 : 13)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, minHeight: 38, alignment: .topLeading)
                .help(footerHintText + " · / 斜杠指令 · ⌘K 命令面板")
                .onPasteCommand(of: [.image, .fileURL]) { _ in pasteAttachments() }

            HStack(alignment: .center, spacing: 8) {
                optionsButton
                if workspace.plugins.isCoreEnabled(.collaborations), workspace.composerMode != .chat {
                    Button {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            workspace.composerMode = .chat
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: workspace.composerMode.symbol)
                                .font(.system(size: 10.5, weight: .medium))
                            Text(workspace.composerMode.title)
                                .font(.system(size: 11.5, weight: .medium))
                            Image(systemName: "xmark")
                                .font(.system(size: 8.5, weight: .semibold))
                                .opacity(0.7)
                        }
                        .foregroundStyle(DesktopTheme.accentInk)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(DesktopTheme.honeySoft, in: Capsule())
                        .overlay(Capsule().strokeBorder(DesktopTheme.honeyEdge, lineWidth: 0.6))
                    }
                    .buttonStyle(.plain)
                    .help("点击切回普通对话")
                }
                if workspace.isBoostActive {
                    Button {
                        workspace.toggleBoost()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "flame.fill")
                                .font(.system(size: 10, weight: .medium))
                            Text("Boost")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(DesktopTheme.accentInk)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(DesktopTheme.honeySoft, in: Capsule())
                        .overlay(Capsule().strokeBorder(DesktopTheme.honeyEdge, lineWidth: 0.6))
                    }
                    .buttonStyle(.plain)
                    .help("DeepSeek Boost 已开启，点击关闭")
                }
                Spacer(minLength: 8)
                if workspace.isSelectedConversationMutatingBranch {
                    ProgressView().controlSize(.small)
                        .frame(width: 30, height: 30)
                        .help("正在保存…")
                        .accessibilityLabel("正在保存")
                } else {
                    voiceCallButton
                    primarySendOrStopButton
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
            .padding(.top, 2)
            .animation(.easeOut(duration: 0.16), value: showsStopPrimaryAction)
        }
        .background(DesktopTheme.card, in: cardShape)
        .overlay {
            cardShape
                .strokeBorder(DesktopTheme.hairline, lineWidth: 0.75)
                .allowsHitTesting(false)
        }
    }

    private func pendingReplyBar(_ pendingReply: DesktopReplyTo) -> some View {
        HStack(alignment: .center, spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(DesktopTheme.accent)
                .frame(width: 3, height: 26)
            VStack(alignment: .leading, spacing: 1.5) {
                Text(pendingReply.role == "user" ? "引用你的原消息" : "引用 Amber 的回复")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                Text(pendingReply.preview.isEmpty ? "原消息不可用" : pendingReply.preview)
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button {
                workspace.cancelReplyDraft()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }
            .buttonStyle(.plain)
            .help("取消引用")
            .accessibilityLabel("取消引用")
            .accessibilityIdentifier("cancel-reply-draft")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(DesktopTheme.paperSide, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DesktopTheme.hairline, lineWidth: 0.75))
        .accessibilityIdentifier("composer-reply-draft-bar")
    }

    private var voiceCallButton: some View {
        Button {
            Task { await workspace.voiceCall.startCall(workspace: workspace) }
        } label: {
            Image(systemName: "waveform")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(DesktopTheme.inkSecondary)
                .frame(width: 30, height: 30)
                .background(DesktopTheme.paperSide, in: Circle())
                .overlay(Circle().strokeBorder(DesktopTheme.hairline, lineWidth: 0.75))
        }
        .buttonStyle(DesktopPressButtonStyle())
        .help("发起语音通话（\(workspace.settings.voiceSettings.callEngineMode.title)）")
        .accessibilityLabel("发起语音通话")
        .accessibilityIdentifier("start-voice-call")
    }

    @ViewBuilder
    private var primarySendOrStopButton: some View {
        if showsStopPrimaryAction {
            Button { workspace.stop() } label: {
                RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                    .fill(DesktopTheme.paper)
                    .frame(width: 9.5, height: 9.5)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(DesktopTheme.ink))
            }
            .buttonStyle(DesktopPressButtonStyle())
            .help(workspace.selectedSupplementTask.map { "停止任务「\($0.title)」 ⌘." } ?? "停止当前生成 ⌘.")
            .accessibilityLabel("停止生成")
            .accessibilityIdentifier("stop-generation")
            .keyboardShortcut(".", modifiers: .command)
        } else {
            Button { submit() } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(!sendDisabled ? DesktopTheme.paper : DesktopTheme.inkTertiary.opacity(0.65))
                    .frame(width: 30, height: 30)
                    .background(
                        Circle().fill(!sendDisabled ? DesktopTheme.ink : DesktopTheme.paperDeep)
                    )
            }
            .buttonStyle(DesktopPressButtonStyle())
            .disabled(sendDisabled)
            .help(sendHelpText)
            .accessibilityLabel(workspace.selectedSupplementTask != nil ? "发送任务补充" : (workspace.composerMode == .chat ? "发送消息" : "发起\(workspace.composerMode.title)"))
            .accessibilityIdentifier("send-message")
            .keyboardShortcut(.return, modifiers: .command)
            .background {
                if workspace.isSelectedConversationGenerating {
                    Button("") { workspace.stop() }
                        .keyboardShortcut(".", modifiers: .command)
                        .frame(width: 0, height: 0)
                        .opacity(0)
                        .accessibilityHidden(true)
                }
            }
        }
    }

    private var lowerStatusFooterBar: some View {
        HStack(alignment: .center, spacing: 10) {
            toolPolicyFooterMenu
            if workspace.plugins.isCoreEnabled(.collaborations), workspace.agentTasks.subagentsEnabled {
                Text("· 子代理")
                    .font(.system(size: 11.5))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .lineLimit(1)
                    .help("允许主助手按需委派子代理协作")
            }
            Spacer(minLength: 12)
            HStack(alignment: .center, spacing: 10) {
                inlineModelPicker
                if workspace.isThinkingLevelAvailable {
                    thinkingLevelMenu
                }
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
    }

    private var toolPolicyFooterMenu: some View {
        let isFullAuto = toolPolicy == .automatic
        let tint: Color = isFullAuto ? DesktopTheme.accent : (toolPolicy == .off ? DesktopTheme.inkTertiary : DesktopTheme.inkSecondary)
        return Menu {
            Picker("工具权限", selection: Binding(
                get: { toolPolicy },
                set: { policy in
                    if policy == .automatic && toolPolicy != .automatic {
                        confirmingFullAutomation = true
                    } else {
                        setToolPolicy(policy)
                    }
                }
            )) {
                ForEach(ToolPolicy.allCases, id: \.self) { policy in
                    Text(policy.rawValue).tag(policy)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 4.5) {
                Image(systemName: toolPolicy.symbolName)
                    .font(.system(size: 11.5, weight: .medium))
                Text(toolPolicy.shortTitle)
                    .font(.system(size: 12, weight: isFullAuto ? .medium : .regular))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .opacity(0.7)
            }
            .foregroundStyle(tint)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .tint(tint)
        .disabled(workspace.isSelectedConversationMutatingBranch)
        .help("工具执行权限：\(toolPolicy.rawValue)（点击切换）")
        .accessibilityLabel("工具执行权限")
        .accessibilityValue(toolPolicy.rawValue)
        .accessibilityIdentifier("composer-tool-policy")
    }

    private var optionsButton: some View {
        Button {
            optionsPresented.toggle()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(optionsPresented ? DesktopTheme.accentInk : DesktopTheme.inkSecondary)
                .frame(width: 30, height: 30)
                .background(
                    optionsPresented ? DesktopTheme.honeySoft : DesktopTheme.paperSide,
                    in: Circle()
                )
                .overlay(
                    Circle().strokeBorder(
                        optionsPresented ? DesktopTheme.honeyEdge : DesktopTheme.hairline,
                        lineWidth: 0.75
                    )
                )
        }
        .buttonStyle(DesktopPressButtonStyle())
        .help("添加附件、插件指令与对话选项")
        .accessibilityLabel("附件和对话选项")
        .accessibilityIdentifier("composer-options")
        .popover(isPresented: $optionsPresented, arrowEdge: .top) {
            composerOptions
        }
    }

    private var composerOptions: some View {
        VStack(alignment: .leading, spacing: 11) {
            Button {
                optionsPresented = false
                DesktopFileActions.addAttachments(workspace)
            } label: {
                Label("添加附件…", systemImage: "paperclip")
            }
            .disabled(!workspace.canAcceptAttachments || workspace.isReadingAttachments)
            .help(workspace.selectedSupplementTask != nil ? "补充运行中任务仅支持纯文本" : "添加图片、PDF、文档或代码文件")
            if !workspace.plugins.activeSlashCommands.isEmpty || workspace.isBoostAvailable {
                Button {
                    optionsPresented = false
                    if workspace.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        workspace.draft = "/"
                    }
                    inputFocused = true
                } label: {
                    Label("斜杠指令…", systemImage: "bolt.horizontal")
                }
            }
            Divider()
            if workspace.plugins.isCoreEnabled(.collaborations) {
                @Bindable var tasks = workspace.agentTasks
                Toggle("允许子代理", isOn: $tasks.subagentsEnabled)
                    .disabled(workspace.isSelectedConversationMutatingBranch)
                HStack {
                    Text("发送方式")
                    Spacer()
                    modeMenu
                }
            }
            if workspace.isBoostAvailable {
                Toggle("Boost", isOn: Binding(
                    get: { workspace.isBoostActive },
                    set: { _ in workspace.toggleBoost() }
                ))
                .help("DeepSeek 深度思考模式")
            }
            Divider()
            Button {
                optionsPresented = false
                onOpenPersona()
            } label: {
                Label("形象人设…", systemImage: "person.crop.circle")
            }
            Button {
                optionsPresented = false
                onOpenCommandPalette()
            } label: {
                Label("命令面板…", systemImage: "command")
            }
            .help("⌘K")
        }
        .padding(15)
        .frame(width: 248)
        .background(DesktopTheme.card)
        .buttonStyle(.borderless)
    }

    private var modeMenu: some View {
        Menu {
            ForEach(DesktopComposerMode.allCases) { mode in
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { workspace.composerMode = mode }
                } label: {
                    Label { Text(mode.title); Text(mode.detail) } icon: { Image(systemName: mode.symbol) }
                }
            }
            Divider()
            Button("协作详细设置…", systemImage: "slider.horizontal.3") { onOpenCollaborations() }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: workspace.composerMode.symbol).font(.system(size: 11.5))
                Text(workspace.composerMode.title).font(.system(size: 12.5, weight: workspace.composerMode == .chat ? .regular : .medium))
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).opacity(0.65)
            }
            .foregroundStyle(workspace.composerMode == .chat ? DesktopTheme.inkSecondary : DesktopTheme.accentInk)
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background {
                if workspace.composerMode != .chat {
                    DesktopTheme.glow(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }
            .contentTransition(.opacity)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        // Borderless menu labels take the tint, not foregroundStyle; chat mode stays neutral.
        .tint(workspace.composerMode == .chat ? DesktopTheme.inkSecondary : DesktopTheme.accentInk)
        .disabled(workspace.isSelectedConversationGenerating || workspace.isSelectedConversationMutatingBranch || workspace.composerRunID != nil)
        .help("选择发送方式：普通对话或模型议会")
        .accessibilityLabel("发送方式")
        .accessibilityValue(workspace.composerMode.title)
    }

    private var inlineModelPicker: some View {
        let currentModel = workspace.settings.selectedProvider?.selectedModel
        let compactName = DesktopComposerModelPresentation.compactDisplayName(for: currentModel)
        return Menu {
            Picker("服务商与模型", selection: Binding(
                get: { workspace.settings.selectedModelID },
                set: { if let id = $0 { workspace.settings.selectModel(id) } })) {
                if workspace.settings.selectedModelID == nil { Text("选择模型").tag(Optional<UUID>.none) }
                ForEach(workspace.settings.modelSelections(including: workspace.settings.selectedModelID)) { model in
                    let label = model.isRoutingGroup
                        ? "\(model.providerName) · \(model.modelName)（路由组）"
                        : "\(model.providerName) · \(model.modelName)"
                    Text(label).tag(Optional(model.id))
                        .help(model.modelID)
                }
            }
            .pickerStyle(.inline)
            Divider()
            SettingsLink { Label("管理服务商…", systemImage: "slider.horizontal.3") }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: currentModel?.isRoutingGroup == true ? "point.3.connected.trianglepath.dotted" : "sparkle")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DesktopTheme.accent.opacity(0.88))
                Text(compactName)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 220, alignment: .leading)
                    .foregroundStyle(DesktopTheme.inkSecondary)
            }
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .tint(DesktopTheme.inkSecondary)
        .help(inlineModelHelpText)
        .accessibilityLabel("选择模型")
        .accessibilityValue(currentModel?.displayName ?? "未选择")
        .accessibilityIdentifier("composer-model")
    }

    private var inlineModelHelpText: String {
        if let provider = workspace.settings.selectedProvider,
           let model = provider.selectedModel {
            return "当前服务商与模型：\(provider.name) · \(model.displayName)（\(model.modelID)）· 点击切换"
        }
        return "快速切换当前对话模型"
    }

    private var thinkingLevelMenu: some View {
        let level = workspace.selectedThinkingLevel
        let active = level.isEnabled
        let label = DesktopComposerModelPresentation.compactThinkingLabel(for: level)
        let bars = DesktopComposerModelPresentation.thinkingSignalBars(for: level)
        return Menu {
            Picker("思考等级", selection: Binding(
                get: { workspace.selectedThinkingLevel },
                set: { workspace.setThinkingLevel($0) }
            )) {
                ForEach(workspace.supportedThinkingLevels) { option in
                    Text("\(DesktopComposerModelPresentation.compactThinkingLabel(for: option))  ·  \(option.title)").tag(option)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                Text(label)
                    .font(.system(size: 12, weight: active ? .medium : .regular))
                    .lineLimit(1)
                    .foregroundStyle(active ? DesktopTheme.inkSecondary : DesktopTheme.inkTertiary)
                DesktopThinkingSignalBars(litCount: bars, active: active)
            }
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .tint(active ? DesktopTheme.inkSecondary : DesktopTheme.inkTertiary)
        .disabled(workspace.isSelectedConversationGenerating || workspace.isSelectedConversationMutatingBranch)
        .help(thinkingLevelHelpText)
        .accessibilityLabel("思考等级")
        .accessibilityValue(level.rawValue)
        .accessibilityIdentifier("composer-thinking")
    }

    private var thinkingLevelHelpText: String {
        let level = workspace.selectedThinkingLevel
        let options = workspace.supportedThinkingLevels.map(\.rawValue).joined(separator: " / ")
        let head = level.isEnabled
            ? "思考等级：\(level.rawValue)（\(level.title)）。模型回答前的推理深度，越高越慢、消耗越多。"
            : "思考等级：off（已关闭推理思考）。"
        return head + "当前模型可选：\(options)。点击切换；按模型分别记住。/boost 只追加提示词，不改变此等级。"
    }

    private var sendDisabled: Bool {
        workspace.isStorageReadOnlyLegacyFallback || workspace.isLoading || workspace.isLoadingSelectedConversation || workspace.selectedConversationUnavailable
            || workspace.isSelectedConversationMutatingBranch || workspace.isReadingAttachments
            || (workspace.selectedSupplementTask != nil && (!workspace.pendingAttachments.isEmpty || workspace.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            || (workspace.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && workspace.pendingAttachments.isEmpty)
    }

    private var attachmentList: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(workspace.pendingAttachments) { attachment in
                    attachmentChip(attachment)
                }
            }
            .animation(.easeOut(duration: 0.18), value: workspace.pendingAttachments.map(\.id))
        }
        .scrollIndicators(.hidden)
    }

    private var queuedInstructions: some View {
        let newTaskCount = workspace.selectedQueuedMessages.filter { $0.kind == .newTask }.count
        let supplementCount = workspace.selectedQueuedMessages.filter { $0.kind == .supplement }.count
        let summaryLabel: String = {
            if newTaskCount > 0 && supplementCount > 0 {
                return "排队任务 \(newTaskCount) · 待补充 \(supplementCount)"
            } else if newTaskCount > 0 {
                return "排队等待执行 · \(newTaskCount)（并发上限 \(workspace.maxConcurrentTasks)）"
            } else {
                return "待补充指令 · \(supplementCount)（下次推理消费）"
            }
        }()
        return HStack(spacing: 8) {
            Button { queuePresented.toggle() } label: {
                HStack(spacing: 6) {
                    Label(summaryLabel, systemImage: "text.line.first.and.arrowtriangle.forward")
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                }
            }
            .buttonStyle(DesktopQuietButtonStyle())
            .help("查看排队任务或待补充指令、撤回或重试保存")
            Spacer()
            if workspace.selectedQueuedMessages.contains(where: { $0.status == .awaitingSave }) {
                Text("已提交，待保存").foregroundStyle(DesktopTheme.accent)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(DesktopTheme.inkSecondary)
        .padding(.horizontal, 10).frame(height: 28)
        .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 6))
        .popover(isPresented: $queuePresented) { queueDetails }
    }

    private var queueDetails: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("排队与补充 · \(workspace.selectedQueuedMessages.count)").font(.headline)
                Spacer()
                Button("完成") { queuePresented = false }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(workspace.selectedQueuedMessages) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(item.kind == .newTask ? "新任务排队（超出并发上限）" : "补充任务\(item.targetTitle.map { " · \($0)" } ?? "")")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(item.kind == .newTask ? DesktopTheme.inkSecondary : DesktopTheme.accentInk)
                                Spacer()
                            }
                            HStack(alignment: .top, spacing: 8) {
                                Text(item.text.isEmpty ? item.attachments.map(\.name).joined(separator: "、") : item.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                switch item.status {
                                case .delivering:
                                    Text("提交中").foregroundStyle(.secondary)
                                case .awaitingSave:
                                    VStack(alignment: .trailing, spacing: 3) {
                                        Text("已提交，待保存").foregroundStyle(.secondary)
                                        Button("重试保存") { workspace.retryQueuedMessageSave() }
                                            .buttonStyle(.borderless)
                                    }
                                case .pending:
                                    Button("撤回") { workspace.withdrawQueuedInstruction(item.id) }
                                        .buttonStyle(.borderless)
                                        .help("将这条消息恢复到草稿")
                                }
                            }
                        }
                        .padding(9)
                        .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
            if workspace.canStartNewTaskImmediately(in: workspace.selectedID ?? UUID())
                && workspace.selectedQueuedMessages.contains(where: { $0.status == .pending }) {
                HStack {
                    Text("队列已保留，可发送或撤回。")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("发送队列") { workspace.sendQueuedInstructions() }
                        .disabled(workspace.isSelectedConversationMutatingBranch || workspace.isManagingBackup)
                }
            }
        }
        .font(.callout)
        .padding(16).frame(width: 420, height: 320)
    }

    @ViewBuilder
    private func attachmentChip(_ attachment: DesktopImportedDocument) -> some View {
        if let thumbData = attachment.image?.thumbnailData, let nsImage = NSImage(data: thumbData) {
            ZStack(alignment: .topTrailing) {
                Button { previewedAttachment = attachment } label: {
                    Image(nsImage: nsImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 54, height: 54)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 0.75)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("预览附件 \(attachment.name)")

                Button { workspace.removeAttachment(attachment.id) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.white)
                        .frame(width: 17, height: 17)
                        .background(Color.black.opacity(0.68), in: Circle())
                }
                .buttonStyle(.plain)
                .padding(3.5)
                .accessibilityLabel("移除附件 \(attachment.name)")
            }
            .transition(.opacity)
            .help(attachment.name)
        } else if attachment.kind == .video {
            ZStack(alignment: .topTrailing) {
                Button { previewedAttachment = attachment } label: {
                    ZStack(alignment: .bottomLeading) {
                        if let thumbData = attachment.mediaThumbnailData, let nsImage = NSImage(data: thumbData) {
                            Image(nsImage: nsImage)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 72, height: 54)
                                .clipped()
                        } else {
                            DesktopTheme.paperSide
                                .frame(width: 72, height: 54)
                        }
                        Color.black.opacity(0.24)
                            .frame(width: 72, height: 54)
                        Image(systemName: "play.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 72, height: 54)
                        Text(attachment.durationSeconds.map(DesktopMediaURLResolver.formatDuration)
                             ?? ByteCountFormatter.string(fromByteCount: Int64(attachment.byteCount), countStyle: .file))
                            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1.5)
                            .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
                            .padding(4)
                    }
                    .frame(width: 72, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 0.75)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("预览视频 \(attachment.name)")

                Button { workspace.removeAttachment(attachment.id) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.white)
                        .frame(width: 17, height: 17)
                        .background(Color.black.opacity(0.68), in: Circle())
                }
                .buttonStyle(.plain)
                .padding(3.5)
                .accessibilityLabel("移除视频 \(attachment.name)")
            }
            .transition(.opacity)
            .help(attachment.name)
        } else if attachment.kind == .audio {
            HStack(spacing: 6) {
                Button { previewedAttachment = attachment } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(DesktopTheme.accent)
                        Text(attachment.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 150)
                        if let duration = attachment.durationSeconds {
                            Text(DesktopMediaURLResolver.formatDuration(duration))
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(DesktopTheme.inkTertiary)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("预览音频 \(attachment.name)")
                Button { workspace.removeAttachment(attachment.id) } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("移除音频 \(attachment.name)")
            }
            .font(.system(size: 12))
            .foregroundStyle(DesktopTheme.inkSecondary)
            .padding(.leading, 8).padding(.trailing, 6)
            .frame(height: 32)
            .background(DesktopTheme.paperSide, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(DesktopTheme.hairline, lineWidth: 0.75))
            .transition(.opacity)
            .help(attachment.name)
        } else {
            HStack(spacing: 6) {
                Button { previewedAttachment = attachment } label: {
                    HStack(spacing: 6) {
                        DesktopAttachmentThumbnail(document: attachment)
                        Text(attachment.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 200)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("预览附件 \(attachment.name)")
                Button { workspace.removeAttachment(attachment.id) } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("移除附件 \(attachment.name)")
            }
            .font(.system(size: 12))
            .foregroundStyle(DesktopTheme.inkSecondary)
            .padding(.leading, 8).padding(.trailing, 6)
            .frame(height: 32)
            .background(DesktopTheme.paperSide, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(DesktopTheme.hairline, lineWidth: 0.75))
            .transition(.opacity)
            .help(attachment.name)
        }
    }

    private func pasteAttachments() {
        _ = workspace.pasteFromPasteboard()
    }

    /// `NSTextView` (the field editor for `TextField`) intercepts `paste:` and either beeps when the pasteboard
    /// holds only an image or pastes the filename string when Finder copied a file. Intercepting ⌘V before
    /// `performKeyEquivalent` routes file URLs and images into the attachment pipeline while leaving plain text untouched.
    private func installPasteKeyMonitor() {
        guard pasteKeyMonitor == nil else { return }
        pasteKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard DesktopPasteboardImport.isPasteShortcut(
                modifierFlags: event.modifierFlags,
                charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                keyCode: event.keyCode
            ) else { return event }
            guard workspace.activeSurface == .chat else { return event }
            let firstResponder = NSApp.keyWindow?.firstResponder
            if let editor = firstResponder as? NSTextView {
                guard inputFocused, !editor.hasMarkedText() else { return event }
            }
            if workspace.pasteFromPasteboard() {
                inputFocused = true
                return nil
            }
            return event
        }
    }

    private func removePasteKeyMonitor() {
        if let monitor = pasteKeyMonitor {
            NSEvent.removeMonitor(monitor)
            pasteKeyMonitor = nil
        }
    }
}

/// Delicate 4-bar ascending signal meter beside the thinking-level label in the composer footer.
private struct DesktopThinkingSignalBars: View {
    let litCount: Int
    let active: Bool

    private static let heights: [CGFloat] = [4, 6.5, 9, 11.5]

    var body: some View {
        HStack(alignment: .bottom, spacing: 1.8) {
            ForEach(0..<4, id: \.self) { idx in
                let isLit = active && idx < litCount
                RoundedRectangle(cornerRadius: 0.8, style: .continuous)
                    .fill(isLit ? DesktopTheme.inkSecondary : DesktopTheme.hairlineStrong)
                    .frame(width: 2, height: Self.heights[idx])
            }
        }
        .frame(height: 12, alignment: .bottom)
        .accessibilityHidden(true)
    }
}

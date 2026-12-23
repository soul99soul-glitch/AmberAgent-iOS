import SwiftUI

/// Warm paper "动态" Markdown sticky-note wall:
/// - Zero settings forms or toggles in the main view (only a quiet Settings icon button in the header)
/// - Full-width editorial Focus Postcard for the top pinned / unread note
/// - 2-column staggered warm paper sticky-note waterfall below
/// - Click opens a detail sheet reusing `DesktopMarkdown` with "接着聊", "置顶 / 取消置顶", and "知道了"
/// - Strictly no Sparkles / star icons anywhere.
struct DesktopNotesWallView: View {
    @Bindable var workspace: DesktopWorkspace
    var onFocusComposer: () -> Void = {}

    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedNoteID: String?
    @State private var noteToContinue: DesktopNotesWallEntry?

    private var projection: DesktopNotesWallProjection {
        workspace.notesWallProjection()
    }

    var body: some View {
        let current = projection
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle().fill(DesktopTheme.hairline).frame(height: 1)

            if current.isEmpty && workspace.cloudSelf?.storylines.isEmpty != false {
                emptyState
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let cloud = workspace.cloudSelf, !cloud.storylines.isEmpty {
                            DesktopStorylineShelf(store: cloud)
                        }
                        if let focus = current.focusNote {
                            FocusPostcardView(
                                entry: focus,
                                colorScheme: colorScheme,
                                onTap: { openDetail(focus) }
                            )
                        }

                        if !current.gridNotes.isEmpty {
                            let columns = distributeIntoTwoColumns(current.gridNotes)
                            HStack(alignment: .top, spacing: 12) {
                                LazyVStack(spacing: 12) {
                                    ForEach(columns.left) { entry in
                                        StickyGridCardView(
                                            entry: entry,
                                            colorScheme: colorScheme,
                                            onTap: { openDetail(entry) }
                                        )
                                    }
                                }
                                .frame(maxWidth: .infinity)

                                LazyVStack(spacing: 12) {
                                    ForEach(columns.right) { entry in
                                        StickyGridCardView(
                                            entry: entry,
                                            colorScheme: colorScheme,
                                            onTap: { openDetail(entry) }
                                        )
                                    }
                                }
                                .frame(maxWidth: .infinity)
                            }
                        }
                    }
                    .frame(maxWidth: 760, alignment: .leading)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
            }
        }
        .background(DesktopTheme.paper)
        .task(id: workspace.cloudSelf?.dialogueSession.map(ObjectIdentifier.init)) {
            await workspace.cloudSelf?.refreshProactiveSummary()
            await workspace.cloudSelf?.dialogueSession?.refreshProactiveCards()
        }
        .sheet(isPresented: Binding(
            get: { selectedNoteID != nil && projection.findById(selectedNoteID) != nil },
            set: { if !$0 { selectedNoteID = nil } }
        ), onDismiss: {
            if let noteToContinue {
                self.noteToContinue = nil
                workspace.continueNoteInChat(noteToContinue)
                onFocusComposer()
            }
        }) {
            if let entry = projection.findById(selectedNoteID) {
                DesktopNoteDetailSheet(
                    entry: entry, session: workspace.cloudSelf?.dialogueSession,
                    fontFamily: workspace.settings.messageFontFamily,
                    fontSize: workspace.settings.messageFontSize,
                    onContinueInChat: {
                        noteToContinue = entry
                        selectedNoteID = nil
                    },
                    onTogglePin: { try togglePin(entry) },
                    onArchive: {
                        try archiveEntry(entry)
                        selectedNoteID = nil
                    },
                    onDismiss: {
                        selectedNoteID = nil
                    }
                )
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("动态")
                    .font(DesktopTheme.serif(size: 22, weight: .semibold))
                    .foregroundStyle(DesktopTheme.ink)
                Text("便签、定时结果与主动发现")
                    .font(.system(size: 12.5))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }
            Spacer()
            SettingsLink {
                Image(systemName: "gearshape")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(DesktopQuietButtonStyle())
            .help("前往设置管理主动提醒与定时任务")
            .accessibilityLabel("主动与定时设置")
        }
        .padding(.horizontal, 28)
        .padding(.top, 20)
        .padding(.bottom, 16)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            ZStack {
                Circle()
                    .fill(DesktopTheme.honeySoft)
                    .frame(width: 48, height: 48)
                Image(systemName: "note.text")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(DesktopTheme.accent)
            }
            Text("便签墙还是空的")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(DesktopTheme.ink)
            Text("Amber 与专职 Bot 留给你的发现、本机定时任务结果以及云端主动提醒，都会以卡片形式贴在这里。")
                .font(.system(size: 13))
                .foregroundStyle(DesktopTheme.inkTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            SettingsLink {
                Text("前往主动与定时设置")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(DesktopTheme.accentInk)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(DesktopTheme.honeySoft, in: Capsule())
                    .overlay(Capsule().strokeBorder(DesktopTheme.honeyEdge, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    private func openDetail(_ entry: DesktopNotesWallEntry) {
        if !entry.read {
            if entry.isCloudCard {
                _ = try? workspace.agentNotes.markCloudCardRead(signalId: entry.rawId)
            } else {
                _ = try? workspace.agentNotes.markRead(id: entry.rawId)
            }
        }
        selectedNoteID = entry.id
    }

    private func togglePin(_ entry: DesktopNotesWallEntry) throws {
        if entry.isCloudCard {
            _ = try workspace.agentNotes.toggleCloudCardPinned(signalId: entry.rawId)
        } else {
            _ = try workspace.agentNotes.togglePinned(id: entry.rawId)
        }
    }

    private func archiveEntry(_ entry: DesktopNotesWallEntry) throws {
        if entry.isCloudCard {
            _ = try workspace.agentNotes.archiveCloudCard(signalId: entry.rawId)
        } else {
            _ = try workspace.agentNotes.archive(id: entry.rawId)
        }
    }

    /// Balances notes into 2 staggered columns by estimated card height while preserving reading order.
    private func distributeIntoTwoColumns(_ notes: [DesktopNotesWallEntry]) -> (left: [DesktopNotesWallEntry], right: [DesktopNotesWallEntry]) {
        var left: [DesktopNotesWallEntry] = []
        var right: [DesktopNotesWallEntry] = []
        var leftWeight = 0
        var rightWeight = 0
        for note in notes {
            let weight = 80 + min(note.title.count, 50) + min(note.body.count, 160)
            if leftWeight <= rightWeight {
                left.append(note)
                leftWeight += weight
            } else {
                right.append(note)
                rightWeight += weight
            }
        }
        return (left, right)
    }
}

// MARK: - Focus Postcard & Sticky Grid Card

private struct FocusPostcardView: View {
    let entry: DesktopNotesWallEntry
    let colorScheme: ColorScheme
    let onTap: () -> Void
    @State private var hovering = false
    @State private var previewCache = DesktopNoteMarkdownPreview.CardCache()

    private var fillColor: Color {
        if colorScheme == .dark {
            return Color(red: 0.16, green: 0.145, blue: 0.12)
        }
        return Color(red: 0.975, green: 0.945, blue: 0.895)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let relTime = DesktopTaskInboxBuilder.formatRelativeTime(timestampMs: entry.createdAtMs)
        let preview = previewCache.preview(entry.body, scheme: colorScheme)

        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    NoteAuthorAvatarView(isMainPersona: entry.isMainPersona, emoji: entry.authorAvatarEmoji, size: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.authorName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(DesktopTheme.ink)
                            .lineLimit(1)
                        if !relTime.isEmpty {
                            Text(relTime)
                                .font(.system(size: 11.5))
                                .foregroundStyle(DesktopTheme.inkTertiary)
                        }
                    }
                    Spacer()
                    if let key = entry.pixelHelperKey { DesktopPixelHelperBadge(identity: key) }
                    if entry.pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(DesktopTheme.accent)
                            .accessibilityLabel("已置顶")
                    }
                    if !entry.read {
                        Circle()
                            .fill(DesktopTheme.accent)
                            .frame(width: 7, height: 7)
                            .accessibilityLabel("未读")
                    }
                }

                if !entry.title.isEmpty {
                    Text(entry.title)
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                        .lineLimit(2)
                }

                if !entry.body.isEmpty && preview.plain != entry.title {
                    if !preview.styled.characters.isEmpty {
                        Text(preview.styled)
                            .font(.system(size: 13))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                            .lineSpacing(3.5)
                            .lineLimit(3)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fillColor, in: shape)
            .overlay(shape.strokeBorder(hovering ? DesktopTheme.accent.opacity(0.45) : DesktopTheme.honeyEdge, lineWidth: 0.85))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct StickyGridCardView: View {
    let entry: DesktopNotesWallEntry
    let colorScheme: ColorScheme
    let onTap: () -> Void
    @State private var hovering = false
    @State private var previewCache = DesktopNoteMarkdownPreview.CardCache()

    private var fillColor: Color {
        let bucket = abs(entry.id.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }) % 4
        if colorScheme == .dark {
            switch bucket {
            case 0: return Color(red: 0.135, green: 0.128, blue: 0.115)
            case 1: return Color(red: 0.145, green: 0.135, blue: 0.120)
            case 2: return Color(red: 0.155, green: 0.132, blue: 0.118)
            default: return Color(red: 0.130, green: 0.140, blue: 0.128)
            }
        } else {
            switch bucket {
            case 0: return Color(red: 0.995, green: 0.980, blue: 0.945)
            case 1: return Color(red: 0.968, green: 0.950, blue: 0.912)
            case 2: return Color(red: 0.985, green: 0.948, blue: 0.922)
            default: return Color(red: 0.950, green: 0.960, blue: 0.930)
            }
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let relTime = DesktopTaskInboxBuilder.formatRelativeTime(timestampMs: entry.createdAtMs)
        let preview = previewCache.preview(entry.body, scheme: colorScheme)
        let borderColor = (entry.pinned || !entry.read || hovering) ? DesktopTheme.honeyEdge : DesktopTheme.hairline

        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    NoteAuthorAvatarView(isMainPersona: entry.isMainPersona, emoji: entry.authorAvatarEmoji, size: 22)
                    Text(entry.authorName)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if let key = entry.pixelHelperKey { DesktopPixelHelperBadge(identity: key) }
                    if entry.pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(DesktopTheme.accent)
                            .accessibilityLabel("已置顶")
                    }
                    if !entry.read {
                        Circle()
                            .fill(DesktopTheme.accent)
                            .frame(width: 6, height: 6)
                            .accessibilityLabel("未读")
                    }
                }

                if !entry.title.isEmpty {
                    Text(entry.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                        .lineLimit(2)
                }

                if !entry.body.isEmpty && preview.plain != entry.title {
                    if !preview.styled.characters.isEmpty {
                        Text(preview.styled)
                            .font(.system(size: 12.5))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                            .lineSpacing(3)
                            .lineLimit(4)
                    }
                }

                if !relTime.isEmpty {
                    Text(relTime)
                        .font(.system(size: 10.5))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .padding(.top, 2)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fillColor, in: shape)
            .overlay(shape.strokeBorder(borderColor, lineWidth: 0.75))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

// MARK: - Full Markdown Detail Sheet

private struct DesktopNoteDetailSheet: View {
    let entry: DesktopNotesWallEntry
    let session: DesktopCloudDialogueSession?
    let fontFamily: DesktopMessageFontFamily
    let fontSize: Double
    let onContinueInChat: () -> Void
    let onTogglePin: () throws -> Void
    let onArchive: () throws -> Void
    let onDismiss: () -> Void
    @State private var showsSaveError = false

    var body: some View {
        let relTime = DesktopTaskInboxBuilder.formatRelativeTime(timestampMs: entry.createdAtMs)

        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                NoteAuthorAvatarView(isMainPersona: entry.isMainPersona, emoji: entry.authorAvatarEmoji, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.authorName)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                    if !relTime.isEmpty {
                        Text(relTime)
                            .font(.system(size: 12))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }
                }
                Spacer()
                if entry.pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(DesktopTheme.accent)
                }
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(DesktopQuietButtonStyle())
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("关闭")
            }

            Rectangle().fill(DesktopTheme.hairline).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !entry.title.isEmpty {
                        Text(entry.title)
                            .font(DesktopTheme.serif(size: 19, weight: .semibold))
                            .foregroundStyle(DesktopTheme.ink)
                            .textSelection(.enabled)
                    }
                    let event = entry.cloudCard.flatMap { session?.proactiveVoiceEvent($0.eventId) }
                    let clip = event.flatMap { session?.voiceClips[$0.id] }
                    if let clip {
                        DesktopVoiceBubble(clip: clip) {
                            DesktopMarkdown(text: clip.transcript, fontFamily: fontFamily, fontSize: fontSize, maxWidth: 540)
                        }
                    }
                    let body = event.flatMap { session?.displayBody($0) } ?? entry.body
                    if !body.isEmpty && body != entry.title {
                        DesktopMarkdown(
                            text: body,
                            fontFamily: fontFamily,
                            fontSize: fontSize,
                            maxWidth: 540
                        )
                    }
                }
                .task(id: entry.id) {
                    if let id = entry.cloudCard?.eventId, let event = session?.proactiveVoiceEvent(id) {
                        await session?.prepareVoice(event)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            }

            Rectangle().fill(DesktopTheme.hairline).frame(height: 1)

            HStack(spacing: 10) {
                Button(action: onContinueInChat) {
                    HStack(spacing: 6) {
                        Image(systemName: "bubble.left")
                            .font(.system(size: 12, weight: .semibold))
                        Text("接着聊")
                    }
                }
                .buttonStyle(.desktopProminent)

                Button(entry.pinned ? "取消置顶" : "置顶") { save(onTogglePin) }
                    .buttonStyle(.desktopActionPill)

                Spacer()

                Button("知道了") { save(onArchive) }
                    .buttonStyle(.desktopActionPill)
            }
        }
        .padding(24)
        .frame(width: 600, height: 500)
        .background(DesktopTheme.paper)
        .tint(DesktopTheme.accent)
        .alert("无法保存便签更改", isPresented: $showsSaveError) {
            Button("确定", role: .cancel) {}
        } message: {
            Text("请检查本机便签数据文件与磁盘空间后重试。")
        }
    }

    private func save(_ change: () throws -> Void) {
        do {
            try change()
        } catch {
            showsSaveError = true
        }
    }
}

private struct NoteAuthorAvatarView: View {
    let isMainPersona: Bool
    let emoji: String?
    let size: CGFloat

    var body: some View {
        if isMainPersona {
            DesktopAmberEmblem(size: size)
        } else {
            ZStack {
                Circle()
                    .fill(DesktopTheme.honeySoft)
                    .frame(width: size, height: size)
                Circle()
                    .strokeBorder(DesktopTheme.honeyEdge, lineWidth: 0.75)
                    .frame(width: size, height: size)
                Text(emoji?.isEmpty == false ? emoji! : DesktopSpecialistBotStore.defaultAvatarEmoji)
                    .font(.system(size: size * 0.54))
            }
        }
    }
}

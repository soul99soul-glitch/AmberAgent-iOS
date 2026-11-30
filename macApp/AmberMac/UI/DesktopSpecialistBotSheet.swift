import SwiftUI

enum DesktopSpecialistBotEditorMode: Identifiable, Equatable {
    case create
    case edit(DesktopSpecialistBot)

    var id: String {
        switch self {
        case .create: "create"
        case .edit(let bot): "edit-\(bot.id)"
        }
    }
}

/// Lightweight sheet for creating, editing, or deleting an on-device Specialist Bot.
struct DesktopSpecialistBotEditorSheet: View {
    @Bindable var workspace: DesktopWorkspace
    let mode: DesktopSpecialistBotEditorMode
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var name: String = ""
    @State private var avatarEmoji: String = DesktopSpecialistBotStore.defaultAvatarEmoji
    @State private var tagline: String = ""
    @State private var rolePrompt: String = ""
    @State private var errorMessage: String?
    @State private var confirmsDelete = false

    private static let emojiPresets = ["🤖", "💰", "📅", "📚", "✍️", "🔍", "🛠️", "🧠", "💡", "🎯", "🐑", "🎨"]

    private var editingBot: DesktopSpecialistBot? {
        if case .edit(let bot) = mode { return bot }
        return nil
    }

    private var isValidDraft: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !rolePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(editingBot == nil ? "新建专职 Bot" : "编辑专职 Bot")
                        .font(DesktopTheme.serif(size: 20, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                    Text("独立会话与职责提示词，不混用主化身人设，共享全局核心记忆与本机工具。")
                        .font(.system(size: 12.5))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
                Spacer()
            }

            // Avatar Emoji Row
            VStack(alignment: .leading, spacing: 8) {
                Text("头像 Emoji")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                HStack(spacing: 8) {
                    ZStack {
                        Circle()
                            .fill(DesktopTheme.paperDeep)
                            .frame(width: 34, height: 34)
                        Circle()
                            .strokeBorder(DesktopTheme.honeyEdge, lineWidth: 1)
                            .frame(width: 34, height: 34)
                        Text(DesktopSpecialistBotStore.normalizeEmoji(avatarEmoji))
                            .font(.system(size: 17))
                    }
                    TextField("Emoji", text: $avatarEmoji)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 64)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(Self.emojiPresets, id: \.self) { preset in
                                Button {
                                    avatarEmoji = preset
                                } label: {
                                    Text(preset)
                                        .font(.system(size: 15))
                                        .frame(width: 28, height: 28)
                                        .background(
                                            avatarEmoji == preset ? DesktopTheme.honeySoft : DesktopTheme.paperDeep,
                                            in: Circle()
                                        )
                                        .overlay(
                                            Circle().strokeBorder(
                                                avatarEmoji == preset ? DesktopTheme.accent.opacity(0.6) : DesktopTheme.hairline,
                                                lineWidth: 0.75
                                            )
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            // Name & Optional Tagline
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("名称")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                    TextField("例如：管钱助手、日程助理", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("specialist-bot-name-input")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("一句话定位（选填）")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                    TextField("例如：只看账单与消费返现", text: $tagline)
                        .textFieldStyle(.roundedBorder)
                }
            }

            // Role Prompt Editor
            VStack(alignment: .leading, spacing: 6) {
                Text("职责说明与口吻（rolePrompt）")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                TextEditor(text: $rolePrompt)
                    .font(.system(size: 13.5))
                    .desktopEditor()
                    .frame(minHeight: 160, idealHeight: 200)
                    .accessibilityIdentifier("specialist-bot-prompt-input")
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .font(.system(size: 12.5))
                    .foregroundStyle(DesktopTheme.danger)
            }

            HStack {
                if editingBot != nil {
                    Button("删除 Bot", role: .destructive) {
                        confirmsDelete = true
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(DesktopTheme.danger)
                }
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(editingBot == nil ? "创建" : "保存") {
                    save()
                }
                .buttonStyle(.desktopProminent)
                .disabled(!isValidDraft)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(24)
        .frame(width: 560)
        .background(DesktopTheme.background(colorScheme))
        .onAppear {
            if let bot = editingBot {
                name = bot.name
                avatarEmoji = bot.avatarEmoji
                tagline = bot.tagline
                rolePrompt = bot.rolePrompt
            }
        }
        .confirmationDialog("删除专职 Bot？", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let bot = editingBot {
                    do {
                        try workspace.deleteSpecialistBot(id: bot.id)
                        dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            if let bot = editingBot {
                Text("将移除专职 Bot「\(bot.name)」及其独立会话；若当前正在查看该 Bot，会自动回到主对话。")
            }
        }
    }

    private func save() {
        errorMessage = nil
        do {
            if let bot = editingBot {
                _ = try workspace.updateSpecialistBot(
                    id: bot.id,
                    name: name,
                    avatarEmoji: avatarEmoji,
                    tagline: tagline,
                    rolePrompt: rolePrompt
                )
            } else {
                _ = try workspace.createSpecialistBot(
                    name: name,
                    rolePrompt: rolePrompt,
                    avatarEmoji: avatarEmoji,
                    tagline: tagline,
                    selectImmediately: true
                )
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

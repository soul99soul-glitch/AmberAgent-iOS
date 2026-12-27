import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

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
    @State private var avatarChange: DesktopBotAvatarChange = .unchanged
    @State private var pickingFile = false
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var loadingAvatar = false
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
                    Text("每个 Bot 有自己的对话和职责，可以使用你的核心记忆和本机工具。")
                        .font(.system(size: 12.5))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
                Spacer()
            }

            HStack(spacing: 12) {
                if case .replace(let image) = avatarChange {
                    Image(decorative: image.poster, scale: 1).resizable().scaledToFill()
                        .frame(width: 52, height: 52).clipShape(Circle())
                } else {
                    DesktopBotAvatar(emoji: avatarEmoji, asset: savedAvatar, size: 52)
                }
                PhotosPicker(selection: $selectedPhoto, matching: .images, preferredItemEncoding: .current) {
                    Label("相册", systemImage: "photo")
                }
                Button("选取文件…") { pickingFile = true }
                if hasImage {
                    Button("恢复默认") { avatarChange = .clear; errorMessage = nil }
                }
                if loadingAvatar { ProgressView().controlSize(.small) }
            }
            .disabled(loadingAvatar)
            .fileImporter(isPresented: $pickingFile, allowedContentTypes: [.image]) { result in
                switch result {
                case .success(let url):
                    importAvatar { try DesktopAvatarImport(url: url) }
                case .failure(let error):
                    errorMessage = error.localizedDescription
                }
            }
            .onChange(of: selectedPhoto) { _, item in
                guard let item else { return }
                selectedPhoto = nil
                importAvatar {
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        throw DesktopRuntimeError.message("无法从相册读取这张图片。")
                    }
                    return try DesktopAvatarImport(data: data)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(hasImage ? "备用 Emoji" : "头像 Emoji")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                HStack(spacing: 8) {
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
                Text("职责与说话口吻")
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
                .disabled(!isValidDraft || loadingAvatar)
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

    private var savedAvatar: DesktopAvatarAsset? {
        guard case .unchanged = avatarChange else { return nil }
        return editingBot?.avatarAsset
    }

    private var hasImage: Bool {
        if case .replace = avatarChange { return true }
        return savedAvatar != nil
    }

    private func importAvatar(_ read: @escaping @Sendable () async throws -> DesktopAvatarImport) {
        loadingAvatar = true
        errorMessage = nil
        Task {
            defer { loadingAvatar = false }
            do {
                let image = try await Task.detached(priority: .userInitiated) { try await read() }.value
                avatarChange = .replace(image)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func save() {
        errorMessage = nil
        do {
            if let bot = editingBot {
                guard try workspace.updateSpecialistBot(
                    id: bot.id,
                    name: name,
                    avatarEmoji: avatarEmoji,
                    tagline: tagline,
                    rolePrompt: rolePrompt,
                    avatar: avatarChange
                ) != nil else { throw DesktopRuntimeError.message("这位专职 Bot 已移除。") }
            } else {
                _ = try workspace.createSpecialistBot(
                    name: name,
                    rolePrompt: rolePrompt,
                    avatarEmoji: avatarEmoji,
                    tagline: tagline,
                    avatar: avatarChange,
                    selectImmediately: true
                )
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

import SwiftUI

/// Native SwiftUI sheet for creating, editing, or deleting an on-device Specialist Bot.
struct SpecialistBotEditorSheet: View {
    let bot: SpecialistBot?
    var store: SpecialistBotStore = .shared
    let onSaved: (SpecialistBot) -> Void
    var canDelete: () -> Bool
    var onDeleted: ((SpecialistBot) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var avatarEmoji: String
    @State private var tagline: String
    @State private var instructions: String
    @State private var errorMessage: String?
    @State private var showingDeleteConfirm = false

    private var isEditing: Bool { bot != nil }

    init(
        bot: SpecialistBot?,
        store: SpecialistBotStore = .shared,
        onSaved: @escaping (SpecialistBot) -> Void,
        canDelete: @escaping () -> Bool = { true },
        onDeleted: ((SpecialistBot) -> Void)? = nil
    ) {
        self.bot = bot
        self.store = store
        self.onSaved = onSaved
        self.canDelete = canDelete
        self.onDeleted = onDeleted
        _name = State(initialValue: bot?.name ?? "")
        _avatarEmoji = State(initialValue: bot?.avatarEmoji ?? SpecialistBotStore.defaultAvatarEmoji)
        _tagline = State(initialValue: bot?.tagline ?? "")
        _instructions = State(initialValue: bot?.instructions ?? "")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    emojiSection
                    identitySection
                    instructionsSection

                    if let errorMessage, !errorMessage.isEmpty {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(AmberTheme.accentRed)
                            .padding(.horizontal, 4)
                    }

                    if isEditing {
                        deleteSection
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .background(AmberTheme.background.ignoresSafeArea())
            .navigationTitle(
                IOSAppLocalization.string(
                    isEditing ? "编辑专职 Bot" : "新建专职 Bot",
                    defaultValue: isEditing ? "编辑专职 Bot" : "新建专职 Bot"
                )
            )
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(IOSAppLocalization.string("取消", defaultValue: "取消")) {
                        dismiss()
                    }
                    .foregroundStyle(AmberTheme.foreground2)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(
                        IOSAppLocalization.string(
                            isEditing ? "保存" : "创建",
                            defaultValue: isEditing ? "保存" : "创建"
                        )
                    ) {
                        saveBot()
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(AmberTheme.accent)
                    .accessibilityIdentifier("specialistBot.editor.save")
                }
            }
            .confirmationDialog(
                "删除「\(bot?.name ?? "")」？",
                isPresented: $showingDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("删除专职 Bot", role: .destructive) {
                    deleteBot()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除后将返回主化身对话，原有历史聊天记录会保留在历史存档中。")
            }
        }
    }

    private var emojiSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(IOSAppLocalization.string("头像图标", defaultValue: "头像图标"))
                .font(.footnote.weight(.medium))
                .foregroundStyle(AmberTheme.muted)
                .padding(.horizontal, 4)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5), spacing: 10) {
                ForEach(SpecialistBotStore.presetEmojis, id: \.self) { preset in
                    let isSelected = avatarEmoji.trimmingCharacters(in: .whitespacesAndNewlines) == preset
                    Button {
                        avatarEmoji = preset
                        errorMessage = nil
                    } label: {
                        Text(preset)
                            .font(.system(size: 22))
                            .frame(width: 44, height: 44)
                            .background(
                                isSelected ? AmberTheme.accent.opacity(0.14) : AmberTheme.surface,
                                in: Circle()
                            )
                            .overlay {
                                Circle()
                                    .stroke(isSelected ? AmberTheme.accent : AmberTheme.borderSoft, lineWidth: isSelected ? 1.5 : 0.8)
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var identitySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(IOSAppLocalization.string("名称与定位", defaultValue: "名称与定位"))
                .font(.footnote.weight(.medium))
                .foregroundStyle(AmberTheme.muted)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    TextField("🤖", text: $avatarEmoji)
                        .font(.title3)
                        .multilineTextAlignment(.center)
                        .frame(width: 44, height: 36)
                        .background(AmberTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .onChange(of: avatarEmoji) { _, newValue in
                            if newValue.count > 8 {
                                avatarEmoji = String(newValue.prefix(8))
                            }
                            errorMessage = nil
                        }

                    TextField(
                        IOSAppLocalization.string("名称（如：管钱助手、英语陪练）", defaultValue: "名称（如：管钱助手、英语陪练）"),
                        text: $name
                    )
                    .font(.body)
                    .foregroundStyle(AmberTheme.foreground)
                    .onChange(of: name) { _, newValue in
                        if newValue.count > SpecialistBotStore.maxNameLength {
                            name = String(newValue.prefix(SpecialistBotStore.maxNameLength))
                        }
                        errorMessage = nil
                    }
                    .accessibilityIdentifier("specialistBot.editor.name")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)

                Divider().padding(.leading, 14)

                TextField(
                    IOSAppLocalization.string("一句话定位（选填）", defaultValue: "一句话定位（选填）"),
                    text: $tagline
                )
                .font(.subheadline)
                .foregroundStyle(AmberTheme.foreground)
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .onChange(of: tagline) { _, newValue in
                    if newValue.count > SpecialistBotStore.maxTaglineLength {
                        tagline = String(newValue.prefix(SpecialistBotStore.maxTaglineLength))
                    }
                    errorMessage = nil
                }
            }
            .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(AmberTheme.borderSoft, lineWidth: 0.75)
            }
        }
    }

    private var instructionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(IOSAppLocalization.string("专职职责与人设提示词", defaultValue: "专职职责与人设提示词"))
                .font(.footnote.weight(.medium))
                .foregroundStyle(AmberTheme.muted)
                .padding(.horizontal, 4)

            ZStack(alignment: .topLeading) {
                if instructions.isEmpty {
                    Text(
                        IOSAppLocalization.string(
                            "描述这个专职 Bot 负责的事情、边界与说话口吻；它会隔离主化身人设，但保留底层执行守则与全局核心记忆。",
                            defaultValue: "描述这个专职 Bot 负责的事情、边界与说话口吻；它会隔离主化身人设，但保留底层执行守则与全局核心记忆。"
                        )
                    )
                    .font(.subheadline)
                    .foregroundStyle(AmberTheme.muted)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 14)
                    .allowsHitTesting(false)
                }
                TextEditor(text: $instructions)
                    .font(.subheadline)
                    .foregroundStyle(AmberTheme.foreground)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 140)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .onChange(of: instructions) { _, newValue in
                        if newValue.count > SpecialistBotStore.maxInstructionsLength {
                            instructions = String(newValue.prefix(SpecialistBotStore.maxInstructionsLength))
                        }
                        errorMessage = nil
                    }
                    .accessibilityIdentifier("specialistBot.editor.instructions")
            }
            .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(AmberTheme.borderSoft, lineWidth: 0.75)
            }
        }
    }

    private var deleteSection: some View {
        Button(role: .destructive) {
            showingDeleteConfirm = true
        } label: {
            Text(IOSAppLocalization.string("删除这个专职 Bot", defaultValue: "删除这个专职 Bot"))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AmberTheme.accentRed)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(AmberTheme.accentRed.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.top, 4)
        .accessibilityIdentifier("specialistBot.editor.delete")
    }

    private func saveBot() {
        do {
            let saved: SpecialistBot?
            if let bot {
                saved = try store.update(
                    id: bot.id,
                    name: name,
                    avatarEmoji: avatarEmoji,
                    tagline: tagline,
                    instructions: instructions
                )
            } else {
                saved = try store.create(
                    name: name,
                    instructions: instructions,
                    avatarEmoji: avatarEmoji,
                    tagline: tagline
                )
            }
            if let saved {
                dismiss()
                onSaved(saved)
            } else {
                errorMessage = "未找到该专职 Bot，请关闭后重试。"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteBot() {
        guard let bot else { return }
        guard canDelete() else {
            errorMessage = IOSAppLocalization.string(
                "请等待当前会话操作完成后再删除。",
                defaultValue: "请等待当前会话操作完成后再删除。"
            )
            return
        }
        do {
            if let removed = try store.delete(id: bot.id) {
                dismiss()
                onDeleted?(removed)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

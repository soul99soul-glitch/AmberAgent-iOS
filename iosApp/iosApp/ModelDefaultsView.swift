import SwiftUI
import Shared

struct ModelDefaultOption: Identifiable {
    let id: String
    let providerName: String
    let modelId: String
    let displayName: String

    var title: String {
        displayName.isEmpty ? modelId : displayName
    }

    var menuTitle: String {
        "\(providerName) · \(title)"
    }
}

struct ModelDefaultsView: View {
    @Bindable var settingsStore: SettingsStore
    let sharedSettings: IOSSharedSettingsStore
    let providerRegistry: ProviderRegistryStore?
    @AppStorage(TaskModelSlot.automationModelKey) private var automationModelID = ""
    @AppStorage(TaskModelSlot.voiceModelKey) private var voiceModelID = ""
    @Environment(\.dismiss) private var dismiss

    init(
        settingsStore: SettingsStore,
        sharedSettings: IOSSharedSettingsStore,
        providerRegistry: ProviderRegistryStore? = nil
    ) {
        self.settingsStore = settingsStore
        self.sharedSettings = sharedSettings
        self.providerRegistry = providerRegistry
    }

    var body: some View {
        ZStack {
            AmberTheme.background.ignoresSafeArea()

            VStack(spacing: 0) {
                header

                ScrollView {
                    VStack(spacing: 0) {
                        intro
                        chatSection
                        auxiliarySection
                    }
                    .padding(.bottom, 36)
                }
                .scrollIndicators(.hidden)
            }
        }
        .defaultAppStorage(sharedSettings.defaults)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
    }

    private var header: some View {
        HStack {
            AmberGlassCircleButton(systemImage: "chevron.left", accessibilityLabel: "返回设置", size: 44, symbolSize: 20) {
                dismiss()
            }

            Spacer()

            Text("默认模型")
                .font(.title2.weight(.bold))
                .foregroundStyle(AmberTheme.foreground)

            Spacer()

            Color.clear
                .frame(width: 44, height: 44)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 10)
    }

    private var intro: some View {
        Text("选择聊天默认使用的模型。这里会影响新的聊天生成；已有会话仍保留当时的模型记录。")
            .font(.footnote)
            .foregroundStyle(AmberTheme.muted)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 2)
    }

    private var chatSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "聊天")
            AmberFormGroup {
                if chatModelOptions.isEmpty {
                    ModelDefaultStaticRow(
                        systemImage: "cpu",
                        iconColor: AmberTheme.accent,
                        title: "聊天模型",
                        subtitle: "先在服务商详情自动获取或手动添加模型",
                        value: "未添加",
                        valueStyle: AmberTheme.accentAmber
                    )
                } else {
                    ModelDefaultMenuRow(
                        systemImage: "cpu",
                        iconColor: AmberTheme.accent,
                        title: "聊天模型",
                        subtitle: "来自已启用服务商的聊天模型",
                        value: currentChatModel
                    ) {
                        ForEach(chatModelOptions) { option in
                            Button(option.menuTitle) {
                                sharedSettings.selectChatModelAsDefault(option.id)
                                sharedSettings.syncLegacySettingsStoreForCurrentChat(settingsStore)
                            }
                        }
                    }
                }
                ModelDefaultsDivider()
                voiceModelRow
            }

            ModelDefaultsNote(modelListNote)
        }
    }

    private var voiceModelRow: some View {
        let options = modelOptions(type: .chat, keeping: IOSOrchestrationLaunchPolicy.parseKotlinUuid(voiceModelID))
        let target = VoiceChatTarget.resolve(in: sharedSettings.snapshot, selectedID: voiceModelID)
        let selected = options.first { $0.id == voiceModelID && $0.id == target?.model.id.description() }
        let follow = IOSAppLocalization.string("跟随聊天模型", defaultValue: "跟随聊天模型")
        return ModelDefaultMenuRow(
            systemImage: "waveform", iconColor: AmberTheme.accent,
            title: IOSAppLocalization.string("语音对话模型", defaultValue: "语音对话模型"),
            subtitle: "", value: selected?.title ?? follow,
            slot: .voice, levels: target.map { TaskModelSlot.options($0.model, $0.provider) } ?? []
        ) {
            ForEach(options) { option in
                Button(option.menuTitle) { voiceModelID = option.id }
            }
            Divider()
            Button(follow) { voiceModelID = "" }
        }
    }

    private var currentChatModel: String {
        _ = sharedSettings.revision
        guard let model = sharedSettings.snapshot.getCurrentChatModel() else {
            return "未选择"
        }
        let displayName = model.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return displayName.isEmpty ? model.modelId : displayName
    }

    private var chatModelOptions: [ModelDefaultOption] {
        _ = sharedSettings.revision
        return modelOptions(type: .chat, keeping: sharedSettings.snapshot.getCurrentChatModel()?.id)
    }

    func modelOptions(type: ModelType, keeping currentID: KotlinUuid?, requiringTools: Bool = false) -> [ModelDefaultOption] {
        _ = sharedSettings.revision
        var seen = Set<String>()
        var options: [ModelDefaultOption] = []
        for provider in sharedSettings.snapshot.providers where provider.enabled {
            if type == .chat && !ChatProviderConfiguration.supportsChatStreaming(provider) { continue }
            for model in sharedSettings.pickerModels(in: provider, keeping: currentID?.description()) where model.type == type {
                if requiringTools && !model.supportsToolCalls { continue }
                let uuid = model.id.description()
                guard seen.insert(uuid).inserted else { continue }
                let modelID = model.modelId.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !modelID.isEmpty else { continue }
                options.append(ModelDefaultOption(
                    id: uuid, providerName: provider.name, modelId: modelID,
                    displayName: model.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                ))
            }
        }
        return options
    }

    private var enabledChatProviderCount: Int {
        _ = sharedSettings.revision
        return sharedSettings.snapshot.providers.filter {
            $0.enabled && ChatProviderConfiguration.supportsChatStreaming($0)
        }.count
    }

    private var modelListNote: String {
        if enabledChatProviderCount == 0 {
            return "先添加或启用 OpenAI-compatible / Anthropic-compatible 服务商。"
        }
        if chatModelOptions.isEmpty {
            return "进入服务商详情后，可自动获取模型；获取失败时也可以手动添加 Model ID。"
        }
        guard let model = sharedSettings.snapshot.getCurrentChatModel() else {
            return "选择一个模型后，新的聊天会默认使用它。"
        }
        if chatModelOptions.contains(where: { $0.id == model.id.description() }) {
            return "新的聊天会默认使用当前选择的模型。"
        }
        return "当前保存的模型不在已启用服务商列表中，请重新选择。"
    }

    // MARK: 辅助任务 (auxiliary-task model slots)

    private var auxiliarySection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "辅助任务")
            AmberFormGroup {
                auxRow(
                    icon: "eye",
                    title: "视觉识别模型",
                    subtitle: "当前模型不支持图片时使用",
                    currentId: sharedSettings.snapshot.ocrModelId,
                    slot: .vision,
                    set: { sharedSettings.setOcrModelId($0) }
                )
                ModelDefaultsDivider()
                auxRow(
                    icon: "cursorarrow.click",
                    title: "自动化模型",
                    subtitle: "用于手机与网页自动操作",
                    currentId: IOSOrchestrationLaunchPolicy.parseKotlinUuid(automationModelID),
                    slot: .automation,
                    set: { automationModelID = $0 }
                )
                ModelDefaultsDivider()
                auxRow(
                    icon: "text.line.first.and.arrowtriangle.forward",
                    title: "标题总结模型",
                    subtitle: "总结对话标题",
                    currentId: sharedSettings.snapshot.titleModelId,
                    set: { sharedSettings.setTitleModelId($0) }
                )
                ModelDefaultsDivider()
                auxRow(
                    icon: "lightbulb",
                    title: "聊天建议模型",
                    subtitle: "生成对话建议",
                    currentId: sharedSettings.snapshot.suggestionModelId,
                    set: { sharedSettings.setSuggestionModelId($0) }
                )
                ModelDefaultsDivider()
                auxRow(
                    icon: "doc.zipper",
                    title: "压缩模型",
                    subtitle: "压缩对话历史",
                    currentId: sharedSettings.snapshot.compressModelId,
                    slot: .compression,
                    set: { sharedSettings.setCompressModelId($0) }
                )
                ModelDefaultsDivider()
                auxRow(
                    icon: "photo.on.rectangle",
                    title: "生图模型",
                    subtitle: "对话中说“画一张…”时用它出图",
                    currentId: sharedSettings.snapshot.imageGenerationModelId,
                    type: .image,
                    clearTitle: "清除（不生成图片）",
                    set: { sharedSettings.setImageGenerationModelId($0) }
                )
            }
            ModelDefaultsNote("辅助任务模型留空时会回退到当前聊天模型。「视觉识别模型」用于当前聊天模型看不了图片时，先把图片识别成文字。「生图模型」需指定一个支持图片生成的模型（如 GPT Image），留空则关闭对话内生图。")
        }
    }

    @ViewBuilder
    private func auxRow(
        icon: String,
        title: String,
        subtitle: String,
        currentId: KotlinUuid?,
        slot: TaskModelSlot? = nil,
        type: ModelType = .chat,
        clearTitle: String = "清除（回退当前聊天模型）",
        set: @escaping (String) -> Void
    ) -> some View {
        let options = modelOptions(type: type, keeping: currentId, requiringTools: slot == .automation)
        let selected = currentId.flatMap { id in
            slot != .automation || options.contains(where: { $0.id == id.description() }) ? id : nil
        }
        if options.isEmpty {
            ModelDefaultStaticRow(
                systemImage: icon,
                iconColor: AmberTheme.accent,
                title: title,
                subtitle: subtitle,
                value: slot == .automation ? "跟随聊天模型" : "未添加",
                valueStyle: AmberTheme.accentAmber
            )
        } else {
            ModelDefaultMenuRow(
                systemImage: icon,
                iconColor: AmberTheme.accent,
                title: title,
                subtitle: subtitle,
                value: selected.map(auxModelName) ?? "跟随聊天模型",
                slot: slot,
                levels: slot?.options(in: sharedSettings.snapshot, defaults: sharedSettings.defaults) ?? []
            ) {
                ForEach(options) { option in
                    Button(option.menuTitle) { set(option.id) }
                }
                Divider()
                Button(clearTitle, role: .destructive) { set("") }
            }
        }
    }

    static func levels(for id: KotlinUuid, in snapshot: Settings) -> [ComposerReasoningOption] {
        for case let model? in [snapshot.findModelById(uuid: id), snapshot.getCurrentChatModel()] {
            if let provider = ChatProviderConfiguration.provider(for: model, providers: snapshot.providers), provider.enabled {
                return TaskModelSlot.options(model, provider)
            }
        }
        return []
    }

    private func auxModelName(_ id: KotlinUuid) -> String {
        _ = sharedSettings.revision
        guard let model = sharedSettings.snapshot.findModelById(uuid: id) else { return "未设置" }
        let name = model.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? model.modelId : name
    }
}

private struct ModelDefaultMenuRow<MenuContent: View>: View {
    let systemImage: String
    let iconColor: Color
    let title: String
    let subtitle: String
    let value: String
    var slot: TaskModelSlot? = nil
    var levels: [ComposerReasoningOption] = []
    @ViewBuilder let menuContent: MenuContent

    var body: some View {
        HStack(spacing: 0) {
            Menu {
                menuContent
            } label: {
                ModelDefaultRowContent(
                    systemImage: systemImage, iconColor: iconColor, title: title,
                    subtitle: levels.isEmpty ? subtitle : value,
                    value: levels.isEmpty ? value : nil,
                    compact: !levels.isEmpty
                )
            }
            if let slot, !levels.isEmpty {
                TaskReasoningMenu(slot: slot, levels: levels)
                    .padding(.trailing, 14)
            }
        }
    }
}

private struct TaskReasoningMenu: View {
    let slot: TaskModelSlot
    let levels: [ComposerReasoningOption]
    @AppStorage private var saved: String

    init(slot: TaskModelSlot, levels: [ComposerReasoningOption]) {
        self.slot = slot
        self.levels = levels
        _saved = AppStorage(wrappedValue: slot.initial, slot.key)
    }

    var body: some View {
        let choice = slot.choice(saved, options: levels)
        let follow = IOSAppLocalization.string("跟随聊天", defaultValue: "跟随聊天")
        let name = ComposerReasoningOption(rawValue: choice)?.title ?? follow
        let label = IOSAppLocalization.formatted("思考：%@", defaultValue: "思考：%@", arguments: [name])
        Menu {
            Picker(label, selection: Binding(get: { choice }, set: { saved = $0 })) {
                Text(follow).tag(TaskModelSlot.follow)
                ForEach(levels) { level in
                    Text(level.title).tag(level.rawValue)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(label).lineLimit(1).minimumScaleFactor(0.75)
                Image(systemName: "chevron.down").font(.caption2)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(AmberTheme.accent)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(AmberTheme.accent.opacity(0.10), in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("model.reasoning." + slot.rawValue)
    }
}

private struct ModelDefaultStaticRow: View {
    let systemImage: String
    let iconColor: Color
    let title: String
    let subtitle: String
    let value: String
    var valueStyle: Color = AmberTheme.muted

    var body: some View {
        ModelDefaultRowContent(
            systemImage: systemImage,
            iconColor: iconColor,
            title: title,
            subtitle: subtitle,
            value: value,
            valueStyle: valueStyle,
            showsChevron: false
        )
    }
}

private struct ModelDefaultRowContent: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let systemImage: String
    let iconColor: Color
    let title: String
    let subtitle: String
    let value: String?
    var valueStyle: Color = AmberTheme.muted
    var showsChevron = true
    var compact = false

    var body: some View {
        HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(iconColor)
                .frame(width: 32, height: 32)
                .background(iconColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(AmberTheme.foreground)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .multilineTextAlignment(.leading)
                        .lineLimit(compact ? 1 : nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if dynamicTypeSize.isAccessibilitySize, let value {
                    Text(value)
                        .font(.subheadline)
                        .foregroundStyle(valueStyle)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !dynamicTypeSize.isAccessibilitySize, let value {
                Text(value)
                    .font(.subheadline)
                    .foregroundStyle(valueStyle)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.muted2)
            }
        }
        .frame(minHeight: 58)
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }
}

private struct ModelDefaultsDivider: View {
    var body: some View {
        Divider()
            .overlay(AmberTheme.borderSoft)
            .padding(.leading, 58)
    }
}

private struct ModelDefaultsNote: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(AmberTheme.muted)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 7)
    }
}

#Preview {
    NavigationStack {
        ModelDefaultsView(settingsStore: SettingsStore(), sharedSettings: IOSSharedSettingsStore())
    }
}

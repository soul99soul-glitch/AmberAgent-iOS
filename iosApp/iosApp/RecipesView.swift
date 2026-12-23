import SwiftUI
import Shared
import UniformTypeIdentifiers

// MARK: - Recipes 管理（Wave B2；§14.1 / §18.1）
//
// 复用 Skill 管理页的视觉结构（AmberFormGroup / AmberSectionLabel /
// amberGlass 详情），展示 active recipe：版本、description、步骤摘要、回退
// 入口。回退复用 store 的 rollback（再验所见 manifest），无 previous 时明确
// 展示不可回退状态。数据来自真实 store + registry snapshot，不用源码锚点。

private func recipeStoreBaseDirectory() -> URL {
    (try? FileManager.default.url(
        for: .documentDirectory,
        in: .userDomainMask,
        appropriateFor: nil,
        create: true
    )) ?? FileManager.default.temporaryDirectory
}

struct RecipesView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(RouterPath.self) private var router

    @State private var recipes: [IOSInstalledRecipe] = []

    var body: some View {
        ZStack {
            AmberTheme.background.ignoresSafeArea()

            ScrollView {
                VStack(spacing: 0) {
                    header
                    recipesSection
                    footnoteSection
                }
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            Task { await reload() }
        }
    }

    private var header: some View {
        HStack {
            AmberGlassCircleButton(systemImage: "chevron.left", accessibilityLabel: "返回技能", size: 44, symbolSize: 20) {
                dismiss()
            }

            Spacer()

            Text("Recipes")
                .font(.title2.weight(.bold))
                .foregroundStyle(AmberTheme.foreground)

            Spacer()

            // 占位：与技能页标题对称，保持布局稳定。
            Color.clear.frame(width: 44, height: 44)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 18)
    }

    private var recipesSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "本机 Recipes")
            AmberFormGroup {
                if recipes.isEmpty {
                    RecipeEmptyState()
                } else {
                    ForEach(Array(recipes.enumerated()), id: \.element.package.name) { index, recipe in
                        let isValid = recipeValidation(recipe).isValid
                        Button {
                            router.navigate(to: .recipeDetail(name: recipe.package.name))
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(recipe.package.name) · v\(recipe.package.version)")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(AmberTheme.foreground)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .minimumScaleFactor(0.8)
                                    if !recipe.manifest.description.isEmpty {
                                        Text(recipe.manifest.description)
                                            .font(.caption)
                                            .foregroundStyle(AmberTheme.muted)
                                            .lineLimit(2)
                                    }
                                    Text("\(recipeStatus(recipe, isValid: isValid)) · \(recipeStepsSummary(recipe))")
                                        .font(.caption2)
                                        .foregroundStyle(isValid ? AmberTheme.muted2 : AmberTheme.accentRed)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(AmberTheme.muted2)
                            }
                            .frame(minHeight: 60)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if index < recipes.count - 1 {
                            Divider().overlay(AmberTheme.borderSoft).padding(.leading, 14)
                        }
                    }
                }
            }
        }
    }

    private var footnoteSection: some View {
        Text("Recipe 是声明式工具组合；只有已启用且校验通过的 Recipe 会从下一模型轮通过 tool_search 暴露为 recipe__<名称>。")
            .font(.caption)
            .foregroundStyle(AmberTheme.muted2)
            .lineSpacing(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 7)
    }

    private func recipeStepsSummary(_ recipe: IOSInstalledRecipe) -> String {
        let steps = recipe.manifest.steps.map(\.tool)
        if steps.isEmpty { return "（无步骤）" }
        if steps.count <= 3 { return steps.joined(separator: " → ") }
        return steps.prefix(3).joined(separator: " → ") + " …（共 \(steps.count) 步）"
    }

    private func recipeValidation(_ recipe: IOSInstalledRecipe) -> IOSRecipeValidationResult {
        IOSRecipeValidator.validate(
            manifest: recipe.manifest,
            catalog: IOSDynamicToolRegistry.primitiveCatalogEntry
        )
    }

    private func recipeStatus(_ recipe: IOSInstalledRecipe, isValid: Bool) -> String {
        guard isValid else { return "校验失败 · 未暴露" }
        return recipe.isEnabled ? "已启用" : "已停用"
    }

    private func reload() async {
        recipes = IOSRecipeFileStore(baseDirectory: recipeStoreBaseDirectory()).listInstalledRecipes()
        _ = await IOSDynamicToolRegistry.shared.refresh()
    }
}

private struct RecipeEmptyState: View {
    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(AmberTheme.surface2.opacity(0.82))
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(AmberTheme.muted2)
            }
            .frame(width: 52, height: 52)

            VStack(spacing: 4) {
                Text("暂无 Recipes")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
                Text("Agent 可先用 recipe_validate 校验，再通过 recipe_import 导入；批准后从下一模型轮生效。")
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.vertical, 24)
    }
}

// MARK: - Recipe 详情（active 版本、步骤摘要、一键回退）

struct RecipeDetailView: View {
    @Environment(\.dismiss) private var dismiss

    let recipeName: String
    private let store: IOSRecipeFileStore

    @State private var manifest: IOSRecipeManifest?
    @State private var packageHash: String?
    @State private var isEnabled = false
    @State private var loadError: String?
    @State private var rollbackAvailability: IOSRecipeRollbackAvailability = .unavailable(
        "正在检查可回退版本。"
    )
    @State private var rollbackConfirmationPresented = false
    @State private var deleteConfirmationPresented = false
    @State private var pendingAlert: RecipeDetailAlert?

    init(recipeName: String) {
        let baseDirectory = recipeStoreBaseDirectory()
        self.recipeName = recipeName
        self.store = IOSRecipeFileStore(baseDirectory: baseDirectory)
    }

    var body: some View {
        ZStack {
            AmberTheme.background.ignoresSafeArea()

            ScrollView {
                VStack(spacing: 0) {
                    header
                    hero
                    descriptionSection
                    stepsSection
                    envelopeSection
                    infoSection
                    lifecycleSection
                    rollbackSection
                }
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .alert(item: $pendingAlert) { alert in
            Alert(
                title: Text(alert.title),
                message: Text(alert.message),
                dismissButton: .default(Text("知道了"))
            )
        }
        .confirmationDialog(
            "回退上一次导入",
            isPresented: $rollbackConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("确认回退", role: .destructive) {
                rollbackLastImport()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(rollbackAvailability.reason)
        }
        .confirmationDialog(
            "删除 Recipe",
            isPresented: $deleteConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("确认删除", role: .destructive) {
                deleteRecipe()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除本机 Recipe 包和它的回退版本；正在执行的调用仍使用已固定的版本完成。")
        }
        .task { loadSnapshot() }
    }

    private var header: some View {
        ZStack {
            Text("Recipe 详情")
                .font(.title2.weight(.bold))
                .foregroundStyle(AmberTheme.foreground)

            HStack {
                AmberGlassCircleButton(systemImage: "chevron.left", accessibilityLabel: "返回 Recipes", size: 44, symbolSize: 20) {
                    dismiss()
                }

                Spacer()
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 18)
    }

    private var hero: some View {
        VStack(spacing: 8) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 27, weight: .medium))
                .foregroundStyle(AmberTheme.accentAmber)
                .frame(width: 64, height: 64)
                .background(AmberTheme.accentAmber.opacity(0.13), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(AmberTheme.borderSoft, lineWidth: 0.5)
                }

            Text(recipeName)
                .font(.title3.weight(.bold))
                .foregroundStyle(AmberTheme.foreground)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .truncationMode(.tail)

            HStack(spacing: 6) {
                Circle()
                    .fill(manifest != nil && !isManifestValid
                        ? AmberTheme.accentRed
                        : (isEnabled ? AmberTheme.accent : AmberTheme.muted2))
                    .frame(width: 7, height: 7)
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 2)
        .padding(.bottom, 22)
    }

    private var descriptionSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "描述")
            Text(manifest?.description ?? "未能读取这个 Recipe；请从 Recipes 列表重新进入。")
                .font(.subheadline)
                .foregroundStyle(AmberTheme.foreground2)
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: AmberTheme.radiusXLarge, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: AmberTheme.radiusXLarge, style: .continuous)
                        .stroke(AmberTheme.borderSoft, lineWidth: 0.5)
                }
                .padding(.horizontal, 16)
        }
    }

    private var stepsSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "步骤")
            AmberFormGroup {
                let steps = manifest?.steps ?? []
                if steps.isEmpty {
                    RecipeDetailRow(title: "步骤", value: "未能读取")
                } else {
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                        RecipeDetailRow(
                            title: "\(index + 1). \(step.id)",
                            value: step.tool,
                            monospace: true
                        )
                        if index < steps.count - 1 {
                            RecipeDetailDivider()
                        }
                    }
                }
            }

            RecipeDetailFooter("步骤按顺序执行；含副作用步骤时，每次调用都会逐步骤请求批准。")
        }
    }

    private var envelopeSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "权限包络")
            AmberFormGroup {
                RecipeDetailRow(title: "效果类别", value: envelopeTitle)
            }

            RecipeDetailFooter("包络是所有步骤效果类别的保守上界；不会绕过既有审批。")
        }
    }

    private var infoSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "信息")
            AmberFormGroup {
                RecipeDetailRow(title: "版本", value: manifest?.version ?? "未读取", monospace: true)
                RecipeDetailDivider()
                RecipeDetailRow(title: "输入", value: inputsSummary, monospace: true)
                RecipeDetailDivider()
                RecipeDetailRow(title: "包哈希", value: packageHash.map { String($0.prefix(12)) } ?? "未读取", monospace: true)
            }

            RecipeDetailFooter(
                loadError
                    ?? "Recipe 本身不下载代码，只编排宿主已注册工具；具体工具仍按各自权限审批。"
            )
        }
    }

    private var rollbackSection: some View {
        VStack(spacing: 0) {
            AmberFormGroup {
                Button {
                    rollbackConfirmationPresented = true
                } label: {
                    Text("回退上一次导入")
                        .font(.body.weight(.medium))
                        .foregroundStyle(
                            rollbackAvailability.canRollback ? AmberTheme.accent : AmberTheme.muted2
                        )
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 52)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!rollbackAvailability.canRollback)
            }
            .padding(.top, 20)

            RecipeDetailFooter(rollbackAvailability.reason)
        }
    }

    private var lifecycleSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "管理")
            AmberFormGroup {
                Toggle(
                    "启用状态",
                    isOn: Binding(
                        get: { isEnabled },
                        set: { setEnabled($0) }
                    )
                )
                .toggleStyle(.switch)
                .tint(AmberTheme.accent)
                .font(.body)
                .foregroundStyle(AmberTheme.foreground)
                .disabled(manifest == nil || (!isEnabled && !isManifestValid))
                .frame(minHeight: 52)
                .padding(.horizontal, 14)
                .padding(.vertical, 4)

                RecipeDetailDivider()

                Button(role: .destructive) {
                    deleteConfirmationPresented = true
                } label: {
                    Text("删除 Recipe")
                        .font(.body.weight(.medium))
                        .foregroundStyle(AmberTheme.accentRed)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 52)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(manifest == nil)
            }

            RecipeDetailFooter(lifecycleFooterText)
        }
    }

    private var lifecycleFooterText: String {
        guard manifest != nil else {
            return loadError == nil
                ? "正在读取 Recipe，暂不可管理。"
                : "读取失败，当前不可管理；请返回刷新后重试。"
        }
        guard isManifestValid else {
            return isEnabled
                ? "校验失败，请先停用并重新导入有效版本。"
                : "校验失败，当前不可启用；请重新导入有效版本。"
        }
        return isEnabled
            ? "停用后从下一模型轮停止暴露，并保留本机安装包。"
            : "启用后从下一模型轮生效。"
    }

    private var statusText: String {
        if manifest != nil {
            if !isManifestValid { return "校验失败 · 未暴露" }
            return "\(isEnabled ? "已启用" : "已停用") v\(manifest?.version ?? "?")"
        }
        if loadError != nil {
            return "读取失败"
        }
        return "读取中"
    }

    private var inputsSummary: String {
        guard let manifest, !manifest.inputs.isEmpty else { return "无" }
        return manifest.inputs.sorted(by: { $0.key < $1.key })
            .map { "\($0.key):\($0.value.rawValue)" }
            .joined(separator: ", ")
    }

    private var envelopeTitle: String {
        guard let manifest else { return "未读取" }
        let validation = IOSRecipeValidator.validate(
            manifest: manifest,
            catalog: IOSDynamicToolRegistry.primitiveCatalogEntry
        )
        guard let envelope = validation.permissionEnvelope else { return "校验失败" }
        return IOSDynamicToolRegistry.permissionSummary(for: envelope)
    }

    private var isManifestValid: Bool {
        guard let manifest else { return false }
        return IOSRecipeValidator.validate(
            manifest: manifest,
            catalog: IOSDynamicToolRegistry.primitiveCatalogEntry
        ).isValid
    }

    private func loadSnapshot() {
        refreshRollbackAvailability()
        do {
            let package = try store.readLiveRecipe(name: recipeName)
            let decoded = try IOSRecipeManifest.decode(package.canonicalJSON)
            manifest = decoded
            packageHash = package.hash
            isEnabled = store.isRecipeEnabled(name: recipeName)
            loadError = nil
        } catch {
            manifest = nil
            packageHash = nil
            isEnabled = false
            loadError = "读取 Recipe 失败：\(error.localizedDescription)"
        }
    }

    private func refreshRollbackAvailability() {
        do {
            rollbackAvailability = try store.rollbackAvailability(name: recipeName)
        } catch {
            rollbackAvailability = .unavailable("检查可回退版本失败：\(error.localizedDescription)")
        }
    }

    private func rollbackLastImport() {
        guard case .available(let expectedManifest) = rollbackAvailability else {
            refreshRollbackAvailability()
            pendingAlert = .operationFailed("可回退版本已经失效，请刷新后重试。")
            return
        }
        do {
            // 再验所见 manifest：store 内部会核对 live hash 与槽位，更新的
            // 导入会替换槽位 → 此处 fail closed（§13.1 / §18.1）。
            _ = try store.rollbackRecipe(name: recipeName, expectedManifest: expectedManifest)
            if expectedManifest.kind == .new {
                Task { @MainActor in
                    _ = await IOSDynamicToolRegistry.shared.refresh()
                    dismiss()
                }
                return
            }
            loadSnapshot()
            Task { @MainActor in
                // 下一模型轮可见（round-boundary refresh 同源）。
                _ = await IOSDynamicToolRegistry.shared.refresh()
            }
        } catch {
            refreshRollbackAvailability()
            pendingAlert = .operationFailed(error.localizedDescription)
        }
    }

    private func setEnabled(_ enabled: Bool) {
        guard let packageHash else { return }
        do {
            _ = try store.setRecipeEnabled(
                name: recipeName,
                enabled: enabled,
                expectedHash: packageHash
            )
            isEnabled = enabled
            Task { @MainActor in
                _ = await IOSDynamicToolRegistry.shared.refresh()
            }
        } catch {
            loadSnapshot()
            pendingAlert = .operationFailed(error.localizedDescription)
        }
    }

    private func deleteRecipe() {
        guard let packageHash else { return }
        do {
            _ = try store.deleteRecipe(name: recipeName, expectedHash: packageHash)
            Task { @MainActor in
                _ = await IOSDynamicToolRegistry.shared.refresh()
                dismiss()
            }
        } catch {
            loadSnapshot()
            pendingAlert = .operationFailed(error.localizedDescription)
        }
    }
}

private struct RecipeDetailRow: View {
    let title: String
    let value: String
    var monospace = false

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.body)
                .foregroundStyle(AmberTheme.foreground)
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineLimit(2)

            Text(value)
                .font(monospace ? .system(.subheadline, design: .monospaced) : .subheadline)
                .foregroundStyle(AmberTheme.muted)
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.trailing)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(minHeight: 52)
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }
}

private struct RecipeDetailDivider: View {
    var body: some View {
        Rectangle()
            .fill(AmberTheme.borderSoft)
            .frame(height: 0.5)
            .padding(.leading, 14)
    }
}

private struct RecipeDetailFooter: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(AmberTheme.muted2)
            .lineSpacing(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 7)
    }
}

private enum RecipeDetailAlert: Identifiable {
    case operationFailed(String)

    var id: String {
        switch self {
        case .operationFailed(let message): "operationFailed-\(message)"
        }
    }

    var title: String {
        "操作失败"
    }

    var message: String {
        switch self {
        case .operationFailed(let message): message
        }
    }
}

// MARK: - Dynamic plugin center

private struct PluginNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

private struct PluginImportCandidate: Identifiable {
    let id = UUID()
    let preparation: IOSPluginPackagePreparation
    let files: [String: Data]
}

struct PluginsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(RouterPath.self) private var router

    private let store = IOSPluginFileStore(baseDirectory: recipeStoreBaseDirectory())
    @State private var plugins: [IOSInstalledPlugin] = []
    @State private var unreadablePlugins: [IOSUnreadablePlugin] = []
    @State private var isImporting = false
    @State private var pendingImport: PluginImportCandidate?
    @State private var notice: PluginNotice?

    var body: some View {
        ZStack {
            AmberTheme.background.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 0) {
                    header
                    installedSection
                    if !unreadablePlugins.isEmpty {
                        unreadableSection
                    }
                }
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .task { await reload() }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            handleImport(result)
        }
        .sheet(item: $pendingImport) { candidate in
            PluginImportPreviewSheet(candidate: candidate) {
                applyImport(candidate)
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .alert(item: $notice) { notice in
            Alert(
                title: Text(notice.title),
                message: Text(notice.message),
                dismissButton: .default(Text("知道了"))
            )
        }
    }

    private var header: some View {
        ZStack {
            Text("插件中心")
                .font(.title2.weight(.bold))
                .foregroundStyle(AmberTheme.foreground)

            HStack {
                AmberGlassCircleButton(
                    systemImage: "chevron.left",
                    accessibilityLabel: "返回技能",
                    size: 44,
                    symbolSize: 20
                ) { dismiss() }
                Spacer()
                AmberGlassIconButton(
                    systemImage: "plus",
                    accessibilityLabel: "导入插件",
                    size: 44,
                    symbolSize: 20,
                    tint: AmberTheme.accent,
                    prominent: true
                ) { isImporting = true }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 18)
    }

    private var installedSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "已安装")
            AmberFormGroup {
                if plugins.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "puzzlepiece.extension")
                            .font(.system(size: 25, weight: .medium))
                            .foregroundStyle(AmberTheme.muted2)
                        Text("暂无插件")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AmberTheme.foreground)
                        Text("点右上角导入 .amberplugin，或在对话中让 Amber 开发并安装插件。")
                            .font(.caption)
                            .foregroundStyle(AmberTheme.muted)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 24)
                } else {
                    ForEach(Array(plugins.enumerated()), id: \.element.package.manifest.id) { index, plugin in
                        Button {
                            router.navigate(to: .pluginDetail(id: plugin.package.manifest.id))
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "puzzlepiece.extension")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(pluginStatusColor(plugin))
                                    .frame(width: 32, height: 32)
                                    .background(
                                        pluginStatusColor(plugin).opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    )

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(plugin.package.manifest.name)
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(AmberTheme.foreground)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Text("v\(plugin.package.manifest.version) · \(pluginStatusText(plugin)) · \(plugin.package.tools.count) 个工具")
                                        .font(.caption)
                                        .foregroundStyle(pluginStatusColor(plugin))
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(AmberTheme.muted2)
                            }
                            .frame(minHeight: 60)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if index < plugins.count - 1 { RecipeDetailDivider() }
                    }
                }
            }
        }
    }

    private var unreadableSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "异常插件")
            AmberFormGroup {
                ForEach(Array(unreadablePlugins.enumerated()), id: \.element.id) { index, item in
                    HStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(AmberTheme.accentRed)
                            .frame(width: 32, height: 32)
                            .background(
                                AmberTheme.accentRed.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                            )

                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.id)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(AmberTheme.foreground)
                                .lineLimit(1)
                            Text(item.reason)
                                .font(.caption)
                                .foregroundStyle(AmberTheme.muted)
                                .lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Button("删除", role: .destructive) {
                            deleteUnreadable(id: item.id)
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AmberTheme.accentRed)
                        .buttonStyle(.plain)
                    }
                    .frame(minHeight: 60)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)

                    if index < unreadablePlugins.count - 1 { RecipeDetailDivider() }
                }
            }
        }
        .padding(.top, 20)
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        do {
            guard let url = try result.get().first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let prepared = try store.prepareArchive(data: Data(contentsOf: url, options: [.mappedIfSafe]))
            pendingImport = PluginImportCandidate(
                preparation: prepared.preparation,
                files: prepared.files
            )
        } catch {
            notice = PluginNotice(title: "无法预览插件", message: error.localizedDescription)
        }
    }

    private func applyImport(_ candidate: PluginImportCandidate) {
        do {
            let receipt = try store.applyPlugin(
                files: candidate.files,
                enable: true,
                expectedBaseHash: candidate.preparation.base?.hash,
                expectedCandidateHash: candidate.preparation.candidate.hash
            )
            pendingImport = nil
            Task { @MainActor in
                await reload()
                notice = PluginNotice(
                    title: receipt.changed ? "插件已导入并启用" : "插件未变化",
                    message: "从下一模型轮即可搜索和调用。"
                )
            }
        } catch {
            pendingImport = nil
            notice = PluginNotice(title: "导入失败", message: error.localizedDescription)
        }
    }

    private func deleteUnreadable(id: String) {
        do {
            _ = try store.deletePlugin(id: id)
            Task { @MainActor in await reload() }
        } catch {
            notice = PluginNotice(title: "删除失败", message: error.localizedDescription)
        }
    }

    private func reload() async {
        let inventory = store.listPluginInventory()
        plugins = inventory.installed
        unreadablePlugins = inventory.unreadable
        _ = await IOSDynamicToolRegistry.shared.refresh()
    }
}

private struct PluginImportPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let candidate: PluginImportCandidate
    let apply: () -> Void

    private var package: IOSPluginPackage { candidate.preparation.candidate }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    VStack(spacing: 5) {
                        Text(package.manifest.name)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(AmberTheme.foreground)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .truncationMode(.tail)
                        Text("\(package.manifest.id) · v\(package.manifest.version)")
                            .font(.caption.monospaced())
                            .foregroundStyle(AmberTheme.muted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    VStack(spacing: 0) {
                        RecipeDetailRow(title: "变更", value: candidate.preparation.base == nil ? "新增" : "更新")
                        RecipeDetailDivider()
                        RecipeDetailRow(
                            title: "权限",
                            value: IOSDynamicToolRegistry.permissionSummary(for: package.permissionEnvelope)
                        )
                        RecipeDetailDivider()
                        RecipeDetailRow(title: "安装后", value: "直接启用")
                    }
                    .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                    VStack(alignment: .leading, spacing: 8) {
                        Text("能力范围")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AmberTheme.foreground)
                        ForEach(permissionDiffRows, id: \.self) { row in
                            Text(row)
                                .font(.caption.monospaced())
                                .foregroundStyle(row.hasPrefix("+") ? AmberTheme.accentAmber : AmberTheme.muted)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("注册工具")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AmberTheme.foreground)
                        ForEach(package.tools, id: \.toolId) { tool in
                            Text("\(tool.toolId) · \(pluginHandlerText(tool.implementation))")
                                .font(.caption.monospaced())
                                .foregroundStyle(AmberTheme.muted)
                                .lineLimit(2)
                                .truncationMode(.middle)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
            }
            .background(AmberTheme.background.ignoresSafeArea())
            .navigationTitle("导入预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入", action: apply).fontWeight(.semibold)
                }
            }
        }
    }

    private var permissionDiffRows: [String] {
        let new = Set(pluginScopeRows(package.manifest.capabilities))
        guard let base = candidate.preparation.base else {
            return new.isEmpty ? ["无额外能力范围"] : new.sorted().map { "+ \($0)" }
        }
        let old = Set(pluginScopeRows(base.manifest.capabilities))
        let added = new.subtracting(old).sorted().map { "+ \($0)" }
        let removed = old.subtracting(new).sorted().map { "− \($0)" }
        return added + removed == [] ? ["权限范围未变化"] : added + removed
    }
}

struct PluginDetailView: View {
    @Environment(\.dismiss) private var dismiss

    let pluginId: String
    private let store: IOSPluginFileStore

    init(pluginId: String, store: IOSPluginFileStore = IOSPluginFileStore(baseDirectory: .documentsDirectory)) {
        self.pluginId = pluginId
        self.store = store
    }

    @State private var plugin: IOSInstalledPlugin?
    @State private var events: [IOSPluginEventState] = []
    @State private var existsOnDisk = false
    @State private var didLoad = false
    @State private var notice: PluginNotice?
    @State private var deleteConfirmation = false

    var body: some View {
        ZStack {
            AmberTheme.background.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 0) {
                    header
                    hero
                    identitySection
                    if plugin?.package.tools.isEmpty != true { toolsSection }
                    if !events.isEmpty { eventsSection }
                    permissionsSection
                    managementSection
                }
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .task { load() }
        .onReceive(NotificationCenter.default.publisher(for: IOSPluginFileStore.eventsChanged)) { change in
            if change.object as? URL == store.baseDirectory { load() }
        }
        .alert(item: $notice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text("知道了")))
        }
        .confirmationDialog("删除插件", isPresented: $deleteConfirmation, titleVisibility: .visible) {
            Button("确认删除", role: .destructive) { deletePlugin() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除插件文件及该插件保存的本地 KV 数据。")
        }
    }

    private var header: some View {
        ZStack {
            Text("插件详情")
                .font(.title2.weight(.bold))
                .foregroundStyle(AmberTheme.foreground)
            HStack {
                AmberGlassCircleButton(
                    systemImage: "chevron.left",
                    accessibilityLabel: "返回插件中心",
                    size: 44,
                    symbolSize: 20
                ) { dismiss() }
                Spacer()
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 18)
    }

    private var hero: some View {
        VStack(spacing: 8) {
            Image(systemName: (plugin == nil && existsOnDisk) ? "exclamationmark.triangle" : "puzzlepiece.extension")
                .font(.system(size: 27, weight: .medium))
                .foregroundStyle(heroColor)
                .frame(width: 64, height: 64)
                .background(
                    heroColor.opacity(0.13),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )
            Text(plugin?.package.manifest.name ?? pluginId)
                .font(.title3.weight(.bold))
                .foregroundStyle(AmberTheme.foreground)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .truncationMode(.tail)
            Text(plugin.map(pluginStatusText) ?? (existsOnDisk ? "文件异常" : (didLoad ? "未找到" : "读取中")))
                .font(.caption)
                .foregroundStyle(heroColor)
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 22)
    }

    private var heroColor: Color {
        if let plugin { return pluginStatusColor(plugin) }
        return existsOnDisk ? AmberTheme.accentRed : AmberTheme.muted2
    }

    private var identitySection: some View {
        pluginSection(title: "包信息") {
            RecipeDetailRow(title: "标识", value: pluginId, monospace: true)
            RecipeDetailDivider()
            RecipeDetailRow(title: "版本", value: plugin?.package.manifest.version ?? "—")
            RecipeDetailDivider()
            RecipeDetailRow(title: "包哈希", value: plugin?.package.hash ?? "—", monospace: true)
        }
    }

    private var eventsSection: some View {
        pluginSection(title: "自动执行") {
            ForEach(events) { item in
                if item.id != events.first?.id { RecipeDetailDivider() }
                Toggle(isOn: Binding(get: { item.enabled }, set: { enabled in
                    do {
                        _ = try item.change(enabled ? "enable" : "disable", args: [:], store: store)
                    } catch {
                        notice = PluginNotice(title: "操作失败", message: error.localizedDescription)
                    }
                    load()
                })) {
                    HStack {
                        Text(item.id).lineLimit(1)
                        Spacer()
                        Text(eventSummary(item)).font(.caption).foregroundStyle(AmberTheme.muted2).lineLimit(1)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .disabled(plugin?.isEnabled != true)
            }
        }
        .padding(.top, 20)
    }

    private func eventSummary(_ item: IOSPluginEventState) -> String {
        let type = switch item.event ?? item.kind {
        case "after_turn": "对话结束"
        case "on_foreground": "回到前台"
        case "conversation.archived": "对话归档"
        case "voice_call.ended": "通话结束"
        case "cron": item.cron ?? "定时"
        default: "每 \(item.intervalMinutes ?? 30) 分钟"
        }
        let result = switch item.lastResult {
        case "silent": "无变化"
        case "woke": "已触发"
        case "suppressed": "已抑制"
        case "failed": "运行失败"
        default: "待运行"
        }
        return "\(type) · \(result)"
    }

    private var toolsSection: some View {
        pluginSection(title: "工具") {
            let tools = plugin?.package.tools ?? []
            if tools.isEmpty {
                RecipeDetailRow(title: "工具", value: "未读取")
            } else {
                ForEach(Array(tools.enumerated()), id: \.element.toolId) { index, tool in
                    RecipeDetailRow(
                        title: tool.toolId,
                        value: "\(pluginHandlerText(tool.implementation)) · \(tool.effectClass.rawValue)",
                        monospace: true
                    )
                    if index < tools.count - 1 { RecipeDetailDivider() }
                }
            }
        }
        .padding(.top, 20)
    }

    private var permissionsSection: some View {
        pluginSection(title: "能力范围") {
            let rows = plugin.map { pluginScopeRows($0.package.manifest.capabilities) } ?? []
            if rows.isEmpty {
                RecipeDetailRow(title: "额外范围", value: "无")
            } else {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    RecipeDetailRow(title: "范围 \(index + 1)", value: row, monospace: true)
                    if index < rows.count - 1 { RecipeDetailDivider() }
                }
            }
        }
        .padding(.top, 20)
    }

    private var managementSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "管理")
            AmberFormGroup {
                Toggle("启用状态", isOn: Binding(
                    get: { plugin?.isEnabled ?? false },
                    set: { setEnabled($0) }
                ))
                .tint(AmberTheme.accent)
                .frame(minHeight: 52)
                .padding(.horizontal, 14)
                .disabled(plugin == nil)

                RecipeDetailDivider()
                Button(role: .destructive) { deleteConfirmation = true } label: {
                    Text("删除插件")
                        .font(.body.weight(.medium))
                        .foregroundStyle(canDelete ? AmberTheme.accentRed : AmberTheme.muted2)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 52)
                }
                .buttonStyle(.plain)
                .disabled(!canDelete)
            }
        }
        .padding(.top, 20)
    }

    private var canDelete: Bool {
        plugin != nil || existsOnDisk
    }

    private func pluginSection<Content: View>(title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: title)
            AmberFormGroup { content() }
        }
    }

    private func load() {
        let current = store.listInstalledPlugins().first { $0.package.manifest.id == pluginId }
        if current != plugin { plugin = current }
        let records = (try? store.eventStates(includeDisabled: true).filter { $0.pluginId == pluginId }) ?? []
        if records != events { events = records }
        existsOnDisk = store.pluginExists(id: pluginId)
        didLoad = true
    }

    private func setEnabled(_ enabled: Bool) {
        do {
            _ = try store.setPluginEnabled(id: pluginId, enabled: enabled, expectedHash: plugin?.package.hash)
            Task { @MainActor in
                _ = await IOSDynamicToolRegistry.shared.refresh()
                load()
            }
        } catch {
            load()
            notice = PluginNotice(title: "操作失败", message: error.localizedDescription)
        }
    }

    private func deletePlugin() {
        do {
            _ = try store.deletePlugin(id: pluginId, expectedHash: plugin?.package.hash)
            Task { @MainActor in
                _ = await IOSDynamicToolRegistry.shared.refresh()
                dismiss()
            }
        } catch {
            load()
            notice = PluginNotice(title: "删除失败", message: error.localizedDescription)
        }
    }
}

private func pluginStatusText(_ plugin: IOSInstalledPlugin) -> String {
    plugin.isEnabled ? "已启用" : "已停用"
}

private func pluginStatusColor(_ plugin: IOSInstalledPlugin) -> Color {
    plugin.isEnabled ? AmberTheme.accentGreen : AmberTheme.muted2
}

private func pluginHandlerText(_ implementation: IOSPluginToolImplementation) -> String {
    switch implementation {
    case .recipe: return "Recipe"
    case .script: return "Script"
    case .javascript: return "受限 JS"
    case .command(let source): return source.manifest.runtime.title
    case .remote(let remote): return remote.kind == .mcp ? "MCP" : "OpenAPI"
    }
}

private func pluginScopeRows(_ capabilities: IOSPluginCapabilities) -> [String] {
    var rows: [String] = []
    rows += capabilities.workspaceReadPrefixes.map { "Workspace 读取：\($0)" }
    rows += capabilities.workspaceWritePrefixes.map { "Workspace 写入：\($0)" }
    if capabilities.historyRead { rows.append("对话历史 · 只读") }
    rows += capabilities.networkDomains.map { "网络：\($0)" }
    rows += capabilities.webMountActions.map { "WebMount：\($0)" }
    rows += capabilities.localRuntimes.map(\.permissionSummary)
    return rows
}

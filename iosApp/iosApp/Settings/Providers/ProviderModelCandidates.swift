import SwiftUI
import Shared

struct ProviderModelCandidates: View {
    let store: IOSSharedSettingsStore
    let providerId: String
    let models: [Model]
    let magpie: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<ProviderModelLookupKey>()
    @State private var removing = [Model]()
    @State private var failure: String?
    @State private var synced = false

    var body: some View {
        let _ = store.revision
        let provider = store.snapshot.providers.first { $0.id.description() == providerId }
        let catalog = ProviderModelCatalog(models: models, existing: provider?.models ?? [])
        let additions = catalog.additions(selected)
        let updates = models.filter(catalog.isAdded)
        let offline = catalog.offline
        NavigationStack {
            ScrollView {
                ProviderLazyFormGroup {
                    ProviderModelGroups(groups: ProviderModelGroup.groups(ProviderModelListSupport.availableRowEntries(from: models))) { group in
                        let keys = Set(group.entries.map(\.model).filter { !catalog.isAdded($0) }.map(ProviderModelListSupport.lookupKey))
                        let all = keys.isSubset(of: selected)
                        if !keys.isEmpty {
                            Button(all ? "取消全选" : "全选") {
                                selected = all ? selected.subtracting(keys) : selected.union(keys)
                            }
                            .font(.subheadline)
                            .frame(minWidth: 44, minHeight: 44)
                            .padding(.trailing, 6)
                        } else {
                            Text("已添加").font(.caption).foregroundStyle(AmberTheme.muted)
                        }
                    } row: { model in
                        candidate(model, added: catalog.isAdded(model))
                    }
                }
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(AmberTheme.background)
            .navigationTitle("候选模型 · \(models.count)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                if magpie && (!updates.isEmpty || !offline.isEmpty) {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            if !updates.isEmpty {
                                Button("同步已有模型元数据（\(updates.count)）") {
                                    if store.syncMagpieModels(providerId: providerId, models: updates) {
                                        synced = true
                                    } else { showFailure() }
                                }
                            }
                            if !offline.isEmpty {
                                Button("清理未返回的模型（\(offline.count)）", role: .destructive) {
                                    removing = offline
                                }
                            }
                        } label: {
                            Label("管理已有模型", systemImage: "ellipsis")
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    if store.addCandidates(additions, providerId: providerId, magpie: magpie) {
                        dismiss()
                    } else { showFailure() }
                } label: {
                    Text("添加已选（\(additions.count)）").frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .disabled(additions.isEmpty || provider == nil)
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(.bar)
            }
            .tint(AmberTheme.accent)
            .confirmationDialog("移除这次未返回的 \(removing.count) 个模型？", isPresented: Binding(
                get: { !removing.isEmpty }, set: { if !$0 { removing = [] } }
            ), titleVisibility: .visible, presenting: removing) { targets in
                Button("移除 \(targets.count) 个模型", role: .destructive) {
                    if !store.removeModels(targets, providerId: providerId) { showFailure() }
                }
            } message: { _ in
                Text("可能包含手动添加的模型。")
            }
            .alert("已同步已有模型元数据", isPresented: $synced) { Button("好") {} }
            .alert("未能保存模型", isPresented: Binding(
                get: { failure != nil }, set: { if !$0 { failure = nil } }
            )) { Button("好") {} } message: { Text(failure ?? "") }
        }
    }

    private func showFailure() {
        failure = store.credentialPersistenceError ?? "请检查默认模型后重试。"
    }

    private func candidate(_ model: Model, added: Bool) -> some View {
        let key = ProviderModelListSupport.lookupKey(for: model)
        let checked = selected.contains(key)
        let name = model.displayName.isEmpty ? model.modelId : model.displayName
        return Button {
            if checked { selected.remove(key) } else { selected.insert(key) }
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.body).lineLimit(2)
                    if name != model.modelId {
                        Text(model.modelId).font(.caption).foregroundStyle(AmberTheme.muted).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if added {
                    Text("已添加").font(.caption).foregroundStyle(AmberTheme.muted)
                } else {
                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                        .font(.title3).foregroundStyle(checked ? AmberTheme.accent : AmberTheme.muted)
                }
            }
            .frame(minHeight: 44)
            .padding(.horizontal, 14).padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(added)
        .accessibilityValue(added ? "已添加" : checked ? "已选" : "未选")
    }
}

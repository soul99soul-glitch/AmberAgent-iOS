import SwiftUI
import Shared

struct ProviderModelGroup: Identifiable {
    let id: String
    let entries: [ProviderModelListRowEntry]

    var title: String {
        switch id {
        case "group": "路由组"
        case "auto": "智能路由"
        case "": "其他模型"
        default: id
        }
    }

    var initiallyExpanded: Bool { id == "group" || id.isEmpty }

    static func groups(_ entries: [ProviderModelListRowEntry]) -> [Self] {
        let buckets = Dictionary(grouping: entries) { entry in
            let id = entry.model.modelId
            return id.firstIndex(of: "/").map { String(id[..<$0]) } ?? ""
        }
        let priority = ["group": 0, "auto": 1, "": 3]
        return buckets.map { Self(id: $0.key, entries: $0.value) }.sorted {
            (priority[$0.id] ?? 2, $0.id) < (priority[$1.id] ?? 2, $1.id)
        }
    }

    static func needsHeader(_ groups: [Self]) -> Bool {
        groups.count > 1 || groups.first.map { !$0.id.isEmpty || $0.entries.count > 8 } == true
    }

    func matching(_ query: String) -> Self? {
        if query.isEmpty || title.localizedStandardContains(query) { return self }
        let matches = entries.filter {
            $0.model.modelId.localizedStandardContains(query) || $0.model.displayName.localizedStandardContains(query)
        }
        return matches.isEmpty ? nil : Self(id: id, entries: matches)
    }
}

struct ProviderModelGroups<Actions: View, Row: View>: View {
    let groups: [ProviderModelGroup]
    @ViewBuilder let actions: (ProviderModelGroup) -> Actions
    @ViewBuilder let row: (Model) -> Row
    @State private var query = ""
    @State private var toggled = Set<String>()

    var body: some View {
        let grouped = ProviderModelGroup.needsHeader(groups)
        let searchable = groups.count > 1 || (groups.first?.entries.count ?? 0) > 8
        let search = searchable ? query.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let matches = groups.compactMap { $0.matching(search) }
        if searchable {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(AmberTheme.muted)
                TextField("搜索模型或分组", text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(AmberTheme.muted)
                    }
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 12))
            .padding(8)
        }
        if matches.isEmpty {
            Text("没有匹配的模型").font(.subheadline).foregroundStyle(AmberTheme.muted).padding()
        }
        ForEach(matches) { group in
            let expanded = !grouped || !search.isEmpty || (group.initiallyExpanded != toggled.contains(group.id))
            if group.id != matches.first?.id { ProviderDetailDivider() }
            if grouped {
                HStack(spacing: 4) {
                    Button {
                        if !toggled.insert(group.id).inserted { toggled.remove(group.id) }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                .font(.caption.bold()).frame(width: 12)
                            Text(group.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                            Text("\(group.entries.count)").font(.caption.monospacedDigit())
                                .foregroundStyle(AmberTheme.muted).fixedSize()
                        }
                        .foregroundStyle(AmberTheme.foreground)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!search.isEmpty)
                    .accessibilityValue(expanded ? "已展开" : "已收起")
                    actions(group)
                }
                .padding(.leading, 14)
                .padding(.trailing, 8)
            }
            if expanded {
                ForEach(group.entries) { entry in
                    if entry.id != group.entries.first?.id { ProviderDetailDivider() }
                    row(entry.model)
                }
            }
        }
    }
}

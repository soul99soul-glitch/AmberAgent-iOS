import SwiftUI

struct DesktopGroupedModelList<Model: DesktopGroupableModel, Actions: View, Row: View>: View {
    let models: [Model]
    @ViewBuilder let actions: (DesktopModelGroup<Model>, [Model]) -> Actions
    @ViewBuilder let row: (Model) -> Row

    @State private var search = ""
    @State private var expansion: [String: Bool] = [:]

    var body: some View {
        let groups = DesktopModelGroup.groups(for: models)
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let flat = groups.count == 1 && groups[0].isFlat
        VStack(alignment: .leading, spacing: 6) {
            if models.count > 8 || groups.count > 1 || !search.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索模型名称或 ID", text: $search).textFieldStyle(.plain)
                    if !search.isEmpty {
                        Button("清除搜索", systemImage: "xmark.circle.fill") { search = "" }
                            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
            }
            if !query.isEmpty && groups.allSatisfy({ $0.matches(query).isEmpty }) {
                Text("没有匹配的模型").foregroundStyle(.secondary).padding(.vertical, 6)
            }
            ForEach(groups) { group in
                let matches = group.matches(query)
                let expanded = flat || !query.isEmpty || (expansion[group.id] ?? group.initiallyExpanded)
                if !matches.isEmpty {
                    if !flat {
                        HStack(spacing: 10) {
                            Button {
                                expansion[group.id] = !expanded
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 10, weight: .semibold)).frame(width: 10)
                                    Text(group.title).fontWeight(.medium).lineLimit(1)
                                    Spacer()
                                }.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).disabled(!query.isEmpty)
                            .accessibilityValue(expanded ? "已展开" : "已折叠")
                            actions(group, matches)
                        }
                        .padding(.horizontal, 6).frame(minHeight: 28)
                    }
                    if expanded {
                        ForEach(matches) { model in
                            row(model).padding(.leading, flat ? 0 : 16)
                        }
                    }
                }
            }
        }
    }
}

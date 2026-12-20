import Foundation

protocol DesktopGroupableModel: Identifiable {
    var modelID: String { get }
    var displayName: String { get }
}

extension DesktopModelConfiguration: DesktopGroupableModel {}
extension DesktopCatalogModel: DesktopGroupableModel {}

struct DesktopModelGroup<Model: DesktopGroupableModel>: Identifiable {
    let id: String
    let models: [Model]

    var title: String {
        switch id {
        case "group": "路由组"
        case "auto": "智能路由"
        case "": "其他模型"
        default: id
        }
    }

    var initiallyExpanded: Bool { id == "group" }
    var isFlat: Bool { id.isEmpty && models.count <= 8 }

    private var order: Int {
        switch id {
        case "group": 0
        case "auto": 1
        case "": 3
        default: 2
        }
    }

    static func groups(for models: [Model]) -> [Self] {
        let buckets = Dictionary(grouping: models) { model in
            let name = model.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let slash = name.firstIndex(of: "/") else { return "" }
            return name[..<slash].lowercased()
        }
        return buckets.map { Self(id: $0.key, models: $0.value) }
            .sorted { ($0.order, $0.id) < ($1.order, $1.id) }
    }

    func matches(_ query: String) -> [Model] {
        if query.isEmpty || title.localizedCaseInsensitiveContains(query) { return models }
        return models.filter {
            $0.modelID.localizedCaseInsensitiveContains(query) || $0.displayName.localizedCaseInsensitiveContains(query)
        }
    }
}

extension DesktopCatalogModel {
    static func initialSelection(_ models: [Self], for provider: DesktopProviderConfiguration) -> Set<String> {
        let existing = Set(provider.models.map(\.modelID))
        let defaults = provider.usesMagpie ? models.filter(\.isCustomRoutingGroup) : (existing.isEmpty ? models : [])
        return Set(defaults.map(\.id)).subtracting(existing)
    }
}

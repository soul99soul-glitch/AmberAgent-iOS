@preconcurrency import Shared

/// Read-only settings surface for features that only consume the KMP settings
/// snapshot (model pickers, Novel). Amber's `IOSSharedSettingsStore` and the
/// standalone Novel app's settings store both provide it. `revision` changes on
/// every snapshot update so observing views can refresh.
protocol IOSSettingsSnapshotSource: AnyObject {
    var snapshot: Settings { get }
    var revision: Int { get }
    var hiddenModelIDs: [String: Set<String>] { get }
}

extension IOSSettingsSnapshotSource {
    var hiddenModelIDs: [String: Set<String>] { [:] }

    func pickerModels(in provider: ProviderSetting, keeping currentID: String?) -> [Model] {
        guard let hidden = hiddenModelIDs[provider.id.description()] else { return provider.models }
        return provider.models.filter { !hidden.contains($0.modelId) || $0.id.description() == currentID }
    }
}

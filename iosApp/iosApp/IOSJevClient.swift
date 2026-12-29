import Foundation

// MARK: - Keychain helper

extension IOSCredentialSideTable {
    /// Jev API Key 的 Keychain side-table ref（TypeSafe 原生 / 历史单槽位）。
    static var jevApiKey: String { settingsPath("jev.apiKey") }

    /// 按供应商 `serviceIdentifier` 隔离的 Keychain 槽位。
    /// TypeSafe 原生（`.systemone`）沿用历史 `jev.apiKey` 槽位以兼容存量配置；
    /// 其余供应商独占 `jev.<serviceIdentifier>.apiKey`，切换供应商互不串台。
    static func jevApiKey(for style: IOSJevAPIStyle) -> String {
        switch style {
        case .systemone:
            return jevApiKey
        case .vercelGateway, .perplexityDecisions, .liquidSystemone, .geminiDecisions, .opencodeGoSystemone:
            return settingsPath("jev.\(style.serviceIdentifier).apiKey")
        }
    }
}

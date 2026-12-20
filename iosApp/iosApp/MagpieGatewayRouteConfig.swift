import Foundation
import Network
@preconcurrency import Shared

struct MagpieGatewayRouteConfig: Codable, Equatable, Sendable {
    var isMagpieGateway = true
    var lanPrimaryURL = ""
    var lanBackupURL = ""
    var publicTunnelURL = ""

    struct Node: Equatable, Sendable {
        let url: URL
        let title: String
        let isTunnel: Bool
    }

    func candidates(cellular: Bool = false) -> [Node] {
        guard isMagpieGateway else { return [] }
        let fields = [(lanPrimaryURL, "局域网主节点", false), (lanBackupURL, "局域网备节点", false),
                      (publicTunnelURL, "公网隧道", true)]
        var seen = Set<URL>()
        return fields.compactMap { raw, title, tunnel in
            guard !cellular || tunnel, let url = Self.normalize(raw), seen.insert(url).inserted else { return nil }
            return Node(url: url, title: title, isTunnel: tunnel)
        }
    }

    var validatedBaseURL: URL? {
        for field in [lanPrimaryURL, lanBackupURL, publicTunnelURL]
            where !field.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard Self.normalize(field) != nil else { return nil }
        }
        return candidates().first?.url
    }

    var normalized: Self {
        Self(isMagpieGateway: isMagpieGateway,
             lanPrimaryURL: Self.normalize(lanPrimaryURL)?.absoluteString ?? "",
             lanBackupURL: Self.normalize(lanBackupURL)?.absoluteString ?? "",
             publicTunnelURL: Self.normalize(publicTunnelURL)?.absoluteString ?? "")
    }

    var requiresKey: Bool {
        candidates().contains { !Self.loopback(Self.host($0.url)) }
    }

    private static func host(_ url: URL) -> String {
        (url.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }

    private static func loopback(_ host: String) -> Bool {
        host == "localhost" || host == "127.0.0.1" || IPv6Address(host) == IPv6Address.loopback
    }

    static func normalize(_ raw: String) -> URL? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: value, encodingInvalidCharacters: false),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let authority = value.components(separatedBy: "://").dropFirst().first?.split(separator: "/").first,
              !authority.contains("%"), !authority.hasSuffix(":"),
              (1...65535).contains(parts.port ?? 443), let url = parts.url else { return nil }
        let name = host(url)
        guard !name.isEmpty else { return nil }
        let local: Bool
        if let address = IPv4Address(name) {
            let b = address.rawValue
            local = name == "127.0.0.1" || b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1]))
                || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
                || (b[0] == 100 && (64...127).contains(b[1]))
        } else if let address = IPv6Address(name) {
            let b = address.rawValue
            local = address == .loopback || b[0] & 0xfe == 0xfc || (b[0] == 0xfe && b[1] & 0xc0 == 0x80)
        } else {
            guard name.count <= 253, name.contains(where: { $0.isLetter }),
                  name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                      (1...63).contains(label.count) && label.first != "-" && label.last != "-"
                          && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
                  }) else { return nil }
            local = name == "localhost" || name.hasSuffix(".local") || name.hasSuffix(".lan")
        }
        guard scheme == "https" || local else { return nil }
        parts.scheme = scheme
        parts.host = parts.host?.lowercased()
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        while path.hasSuffix("/v1") { path.removeLast(3) }
        parts.percentEncodedPath = path + "/v1"
        return parts.url
    }
}

/// The key stays in the existing provider credential store. Snapshot reads on
/// the chat/model picker path must not decode UserDefaults per model.
final class MagpieGatewayRoutes: @unchecked Sendable {
    static let shared = MagpieGatewayRoutes(defaults: .standard)
    private let defaults: UserDefaults
    private let storageKey = "app.amber.ios.magpieRoutes.v1"
    private let lock = NSLock()
    private var records: [String: MagpieGatewayRouteConfig]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        records = defaults.data(forKey: storageKey).flatMap {
            try? JSONDecoder().decode([String: MagpieGatewayRouteConfig].self, from: $0)
        } ?? [:]
    }

    func config(for provider: ProviderSetting) -> MagpieGatewayRouteConfig? {
        guard let openAI = provider as? ProviderSetting.OpenAI, openAI.authMode == .apiKey else { return nil }
        return lock.withLock { records[openAI.id.description()] }
    }

    func save(_ config: MagpieGatewayRouteConfig?, id: String) {
        lock.withLock {
            let value = config?.isMagpieGateway == true ? config?.normalized : nil
            guard records[id] != value else { return }
            records[id] = value
            defaults.set(try? JSONEncoder().encode(records), forKey: storageKey)
        }
    }

    func export(_ providers: [ProviderSetting]) -> [String: MagpieGatewayRouteConfig] {
        var result = [String: MagpieGatewayRouteConfig]()
        for provider in providers {
            result[provider.id.description()] = config(for: provider)
        }
        return result
    }
}

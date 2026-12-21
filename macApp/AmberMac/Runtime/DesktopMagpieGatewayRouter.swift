import AppKit
import Network

struct DesktopMagpieRoutes: Sendable {
    struct Node: Equatable, Sendable {
        let base: String
        let label: String
        let timeout: TimeInterval
    }

    let id: UUID
    let nodes: [Node]
    let key: String

    init(_ configuration: DesktopProviderConfiguration, key: String) throws {
        let config = try Self.normalized(configuration)
        id = config.id
        let token = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.contains(where: \.isNewline) else { throw DesktopRuntimeError.message("请检查 Gateway Key。") }
        self.key = token
        var seen = Set<String>()
        var available: [Node] = []
        for (base, label, timeout) in [(config.lanPrimaryURL, "局域网主节点", 0.6),
                                      (config.lanBackupURL, "局域网备节点", 0.6),
                                      (config.publicTunnelURL, "公网隧道", 2.5)] {
            guard let base, seen.insert(base).inserted else { continue }
            let local = DesktopSettings.isLoopbackEndpoint(base)
            guard local || !token.isEmpty else { continue }
            available.append(Node(base: base, label: local ? "本机" : label, timeout: timeout))
        }
        guard !available.isEmpty else { throw DesktopRuntimeError.message("连接非本机网关需填写 Gateway Key。") }
        nodes = available
    }

    static func normalized(_ config: DesktopProviderConfiguration) throws -> DesktopProviderConfiguration {
        var copy = config
        let legacy = config.lanPrimaryURL == nil && config.lanBackupURL == nil && config.publicTunnelURL == nil
        copy.isMagpieGateway = true
        copy.lanPrimaryURL = try normalize(legacy ? config.baseURL : config.lanPrimaryURL)
        copy.lanBackupURL = try normalize(config.lanBackupURL)
        copy.publicTunnelURL = try normalize(config.publicTunnelURL, tunnel: true)
        guard let first = copy.lanPrimaryURL ?? copy.lanBackupURL ?? copy.publicTunnelURL else {
            throw DesktopRuntimeError.message("请至少填写一个网关地址。")
        }
        copy.baseURL = first
        return copy
    }

    static func normalize(_ input: String?, tunnel: Bool = false) throws -> String? {
        guard let raw = input?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        guard var url = URLComponents(string: raw, encodingInvalidCharacters: false),
              let host = url.host?.lowercased(), !host.isEmpty, url.url != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              !(url.percentEncodedHost?.contains("%") ?? true), isValidHost(host),
              (1...65535).contains(url.port ?? 1),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || (!tunnel && scheme == "http" &&
                (DesktopSettings.isLoopbackEndpoint(raw) || isLocal(host))) else {
            throw DesktopRuntimeError.message("请检查网关地址，公网隧道须使用 HTTPS。")
        }
        url.scheme = scheme
        url.host = host
        var path = url.percentEncodedPath.split(separator: "/")
        while path.last == "v1" { path.removeLast() }
        url.percentEncodedPath = "/" + (path + ["v1"]).joined(separator: "/")
        guard let value = url.string else { throw DesktopRuntimeError.message("网关地址无效。") }
        return value
    }

    private static func isValidHost(_ host: String) -> Bool {
        if host.hasPrefix("[") { return IPv6Address(String(host.dropFirst().dropLast())) != nil }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            // Darwin also accepts abbreviated or zero-prefixed octets. Require unambiguous decimal IPv4.
            let octets = host.split(separator: ".", omittingEmptySubsequences: false)
            return octets.count == 4 && octets.allSatisfy { part in
                guard let byte = UInt8(part) else { return false }
                return String(byte) == part
            }
        }
        return host.utf8.count <= 253 && host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            (1...63).contains($0.utf8.count) && $0.first != "-" && $0.last != "-" &&
                $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
        }
    }

    private static func isLocal(_ host: String) -> Bool {
        if host.hasSuffix(".local") || host.hasSuffix(".lan") { return true }
        if let address = IPv4Address(host) {
            let bytes = address.rawValue
            switch (bytes[0], bytes[1]) {
            case (10, _), (172, 16...31), (192, 168), (169, 254), (100, 64...127): return true
            default: return false
            }
        }
        guard let address = IPv6Address(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) else { return false }
        let bytes = address.rawValue
        return bytes[0] & 0xfe == 0xfc || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80)
    }
}

private final class MagpieProbeDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor final class DesktopMagpieGatewayRouter {
    typealias Node = DesktopMagpieRoutes.Node
    typealias Probe = (URLRequest) async throws -> (Int, Data)
    static let shared = DesktopMagpieGatewayRouter(monitorNetwork: true)

    private struct State {
        let nodes: [Node]
        var selected: Node?
        var expires: TimeInterval = 0
        var cooldown: [String: TimeInterval] = [:]
    }
    private var states: [UUID: State] = [:]
    private var epoch = 0
    private let now: () -> TimeInterval
    private let probe: Probe
    private var monitor: NWPathMonitor?
    private var activation: NSObjectProtocol?

    init(monitorNetwork: Bool = false, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         probe: Probe? = nil) {
        self.now = now
        self.probe = probe ?? { request in
            let (data, response) = try await URLSession.shared.data(for: request, delegate: MagpieProbeDelegate())
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
        }
        if monitorNetwork {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] _ in Task { @MainActor in self?.invalidate() } }
            monitor.start(queue: .main)
            self.monitor = monitor
            activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.invalidate() }
            }
        }
    }

    func cachedStatus(for id: UUID) -> String {
        guard let state = states[id] else { return "unknown" }
        if let node = state.selected, state.expires > now() { return "connected (\(node.label))" }
        return state.nodes.allSatisfy { (state.cooldown[$0.base] ?? 0) > now() } ? "unreachable" : "unknown"
    }

    func invalidate() {
        epoch += 1
        states.removeAll()
    }

    func failed(_ base: String, id: UUID) {
        states[id]?.cooldown[base] = now() + 30
        if states[id]?.selected?.base == base { states[id]?.selected = nil }
    }

    func resolve(_ routes: DesktopMagpieRoutes, fetchModels: Bool = false, after failedBase: String? = nil)
        async throws -> (node: Node, data: Data) {
        let id = routes.id
        let startEpoch = epoch
        if states[id]?.nodes != routes.nodes { states[id] = State(nodes: routes.nodes) }
        var nodes = routes.nodes
        if let failedBase, let index = nodes.firstIndex(where: { $0.base == failedBase }) {
            nodes.removeFirst(index + 1)
        } else if !fetchModels, let state = states[id], let cached = state.selected, state.expires > now(), nodes.contains(cached) {
            return (cached, Data())
        }
        let skipCooldown = failedBase == nil && (fetchModels || nodes.allSatisfy {
            (states[id]?.cooldown[$0.base] ?? 0) > now()
        })
        for node in nodes {
            try Task.checkCancellation()
            if !skipCooldown, let until = states[id]?.cooldown[node.base], until > now() { continue }
            guard let url = URL(string: node.base + "/models") else { continue }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: node.timeout)
            if !routes.key.isEmpty { request.setValue("Bearer \(routes.key)", forHTTPHeaderField: "Authorization") }
            let status: Int
            let data: Data
            do { (status, data) = try await probe(request) }
            catch {
                try Task.checkCancellation()
                if startEpoch == epoch, states[id]?.nodes == routes.nodes { failed(node.base, id: id) }
                continue
            }
            try Task.checkCancellation()
            switch status {
            case 200:
                if startEpoch == epoch, states[id]?.nodes == routes.nodes {
                    states[id]?.selected = node
                    states[id]?.expires = now() + 30
                    states[id]?.cooldown[node.base] = nil
                }
                return (node, data)
            case 401, 403: throw DesktopRuntimeError.message("Magpie 认证失败，请检查 Gateway Key。")
            case 400, 429: throw DesktopRuntimeError.message("Magpie 拒绝了请求（HTTP \(status)）。")
            default:
                if startEpoch == epoch, states[id]?.nodes == routes.nodes { failed(node.base, id: id) }
            }
        }
        throw DesktopRuntimeError.message("无法连接 Magpie 网关，请检查地址与网络。")
    }
}

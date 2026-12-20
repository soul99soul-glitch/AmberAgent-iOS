import Foundation
import Network
import UIKit
import NIOCore
import NIOHTTP1
import NIOPosix
@preconcurrency import Shared

actor IOSMagpieGatewayRouter {
    typealias Node = MagpieGatewayRouteConfig.Node
    typealias Probe = @Sendable (URLRequest) async throws -> (Data, Int)
    struct Selection: Sendable {
        let node: Node
        let models: Data?
        let generation: Int
    }
    enum Failure: LocalizedError {
        case missingKey, unavailable, http(Int), invalidModels
        var errorDescription: String? {
            switch self {
            case .missingKey: "请填写 Gateway Key。"
            case .unavailable: "当前网络没有可用的 Magpie 线路。"
            case .http(let code): "Magpie 请求失败（HTTP \(code)）。"
            case .invalidModels: "Magpie 未返回有效的模型列表。"
            }
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static let shared: IOSMagpieGatewayRouter = {
        let monitor = NWPathMonitor()
        let router = IOSMagpieGatewayRouter(monitor: monitor)
        monitor.pathUpdateHandler = { _ in Task { await router.pathChanged() } }
        monitor.start(queue: DispatchQueue(label: "app.amber.magpie.path"))
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                                object: nil, queue: nil) { _ in
            Task { await router.invalidate() }
        }
        return router
    }()

    private struct Cache {
        var config: MagpieGatewayRouteConfig
        var active: Node?
        var expires: TimeInterval = 0
        var cooldown: [URL: TimeInterval] = [:]
    }
    private let monitor: NWPathMonitor?
    private let probe: Probe
    private let now: @Sendable () -> TimeInterval
    private var cache: [String: Cache] = [:]
    private var generation = 0
    private var cellular: Bool
    private var hasPath = false
    private var waitingForPath = [CheckedContinuation<Void, Never>]()

    init(monitor: NWPathMonitor? = nil, cellular: Bool = false,
         now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         probe: @escaping Probe = { request in
             let (data, response) = try await URLSession.shared.data(for: request, delegate: NoRedirect())
             return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
         }) {
        self.monitor = monitor
        self.cellular = cellular
        self.now = now
        self.probe = probe
    }

    private func pathChanged() {
        invalidate()
        hasPath = true
        for waiter in waitingForPath { waiter.resume() }
        waitingForPath.removeAll()
    }

    func invalidate(cellular: Bool? = nil) {
        generation += 1
        cache.removeAll()
        if let cellular { self.cellular = cellular }
    }

    private func cool(_ node: Node, id: String, generation: Int) {
        guard generation == self.generation else { return }
        cache[id]?.cooldown[node.url] = now() + 30
        if cache[id]?.active == node { cache[id]?.active = nil }
    }

    func select(id: String, config: MagpieGatewayRouteConfig, key: String,
                fetchModels: Bool = false, excluding: Set<URL> = []) async throws -> Selection {
        guard !key.isEmpty || !config.requiresKey else { throw Failure.missingKey }
        // NWPathMonitor.currentPath is initially unsatisfied even on cellular.
        if monitor != nil && !hasPath {
            await withCheckedContinuation { waitingForPath.append($0) }
        }
        try Task.checkCancellation()
        if let path = monitor?.currentPath {
            cellular = path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
                && !path.usesInterfaceType(.wiredEthernet)
        }
        let epoch = generation
        var nodes = config.candidates(cellular: cellular).filter { !excluding.contains($0.url) }
        if cache[id]?.config != config { cache[id] = Cache(config: config) }
        if !fetchModels, let state = cache[id] {
            let current = now()
            let available = nodes.filter { (state.cooldown[$0.url] ?? 0) <= current }
            // Only a fresh request may break an all-nodes cooldown.
            if !available.isEmpty || !excluding.isEmpty { nodes = available }
        }
        if let state = cache[id], let active = state.active, state.expires > now(), nodes.contains(active) {
            if !fetchModels { return Selection(node: active, models: nil, generation: epoch) }
            nodes.removeAll { $0 == active }
            nodes.insert(active, at: 0)
        }
        var lastError: Error = Failure.unavailable
        for node in nodes {
            try Task.checkCancellation()
            var request = URLRequest(url: node.url.appendingPathComponent("models"),
                                     cachePolicy: .reloadIgnoringLocalCacheData,
                                     timeoutInterval: node.isTunnel ? 2.5 : 0.6)
            if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            do {
                let (data, status) = try await probe(request)
                try Task.checkCancellation()
                guard generation == epoch else { break }
                guard status == 200 else { throw Failure.http(status) }
                if cache[id]?.config == config {
                    cache[id]?.cooldown[node.url] = nil
                    cache[id]?.active = node
                    cache[id]?.expires = now() + 30
                }
                return Selection(node: node, models: data, generation: epoch)
            } catch {
                try Task.checkCancellation()
                guard generation == epoch else { break }
                if case Failure.http(let status) = error, [400, 401, 403, 429].contains(status) { throw error }
                lastError = error
                cool(node, id: id, generation: epoch)
            }
        }
        if generation != epoch {
            return try await select(id: id, config: config, key: key, fetchModels: fetchModels, excluding: excluding)
        }
        throw lastError
    }

    static func routed<T>(
        _ provider: ProviderSetting, isolation: isolated (any Actor)? = #isolation,
        send: (ProviderSetting) async throws -> T
    ) async throws -> T {
        guard let source = provider as? ProviderSetting.OpenAI,
              let config = MagpieGatewayRoutes.shared.config(for: source) else { return try await send(provider) }
        return try await shared.perform(source, config: config, isolation: isolation) { target, progress in
            let bridge = MagpieRequestBridge(target: target, key: source.apiKey, progress: progress)
            let (listener, base) = try await bridge.start()
            defer {
                listener.close(promise: nil)
                bridge.stop()
            }
            let local = ProviderSetting.OpenAI(
                id: source.id, enabled: source.enabled, name: source.name, models: source.models,
                balanceOption: source.balanceOption, builtIn: source.builtIn,
                descriptionText: source.descriptionText, shortDescriptionText: source.shortDescriptionText,
                apiKey: "", baseUrl: base, chatCompletionsPath: source.chatCompletionsPath,
                useResponseApi: source.useResponseApi, authMode: source.authMode, brand: source.brand
            )
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await send(local)
            } onCancel: {
                bridge.stop()
            }
        }
    }

    func perform<T>(
        _ source: ProviderSetting.OpenAI, config: MagpieGatewayRouteConfig,
        isolation: isolated (any Actor)? = #isolation,
        send: (URL, ResponseProgress) async throws -> T
    ) async throws -> T {
        let id = source.id.description()
        let key = source.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        var selection = try await select(id: id, config: config, key: key)
        var tried = Set<URL>()
        while true {
            try Task.checkCancellation()
            tried.insert(selection.node.url)
            let progress = ResponseProgress()
            do {
                return try await send(selection.node.url, progress)
            } catch {
                guard !Task.isCancelled, progress.canRetry else { throw error }
                await cool(selection.node, id: id, generation: selection.generation)
                do {
                    selection = try await select(id: id, config: config, key: key, excluding: tried)
                } catch Failure.unavailable { throw error }
            }
        }
    }

    // Let the bridge report a timeout before Ktor Darwin's 60 s local request deadline.
    static let upstreamRequestTimeout: TimeInterval = 45

    final class ResponseProgress: @unchecked Sendable {
        private let lock = NSLock()
        private var status: Int?
        private var received = false
        private var failure: URLError.Code?

        func recordStatus(_ code: Int) { lock.withLock { status = code } }
        func markStarted() { lock.withLock { received = true } }
        func recordFailure(_ error: Error) { lock.withLock { failure = (error as? URLError)?.code } }
        var canRetry: Bool {
            lock.withLock {
                if let status { return [502, 503, 504].contains(status) }
                guard !received, let failure else { return false }
                return [.timedOut, .cannotConnectToHost, .cannotFindHost, .networkConnectionLost,
                        .dnsLookupFailed, .notConnectedToInternet].contains(failure)
            }
        }
    }
}

extension OpenAIKmpProvider {
    func generateRoutedText(provider: ProviderSetting.OpenAI, messages: [UIMessage],
                            params: TextGenerationParams) async throws -> MessageChunk {
        try await IOSMagpieGatewayRouter.routed(provider) { routed in
            try await self.generateText(providerSetting: routed as! ProviderSetting.OpenAI, messages: messages, params: params)
        }
    }
}

/// KMP owns request encoding, SSE decoding and tool calls. Its public API cannot
/// distinguish a disconnect before the first byte from a truncated JSON body.
/// A one-request loopback endpoint lets URLSession observe that boundary for
/// Magpie only. The destination and key are fixed before accepting any bytes.
private final class MagpieRequestBridge: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let token = "/" + UUID().uuidString
    private let target: URL
    private let key: String
    private let progress: IOSMagpieGatewayRouter.ResponseProgress
    private let lock = NSLock()
    private var upstream: URLSessionDataTask?
    private var downstream: Channel?
    private var closed = false

    init(target: URL, key: String, progress: IOSMagpieGatewayRouter.ResponseProgress) {
        self.target = target
        self.key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        self.progress = progress
    }

    func start() async throws -> (Channel, String) {
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMapThrowing {
                    try channel.pipeline.syncOperations.addHandler(Inbound(self))
                }
            }.bind(host: "127.0.0.1", port: 0).get()
        guard let port = server.localAddress?.port else {
            server.close(promise: nil)
            throw URLError(.cannotConnectToHost)
        }
        return (server, "http://127.0.0.1:\(port)\(token)/v1")
    }

    func stop() {
        lock.withLock {
            closed = true
            upstream?.cancel()
            downstream?.close(promise: nil)
            upstream = nil
            downstream = nil
        }
    }

    private final class Inbound: ChannelInboundHandler {
        typealias InboundIn = HTTPServerRequestPart
        private let owner: MagpieRequestBridge
        private var request: URLRequest?
        private var body = Data()
        init(_ owner: MagpieRequestBridge) { self.owner = owner }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data) {
            case .head(let head):
                let prefix = owner.token + "/v1/"
                guard head.method == .POST, head.uri.hasPrefix(prefix),
                      owner.claim(context.channel) else { context.close(promise: nil); return }
                var req = URLRequest(url: owner.target.appendingPathComponent(String(head.uri.dropFirst(prefix.count))))
                req.httpMethod = "POST"
                for (name, value) in head.headers where !["host", "connection", "content-length", "transfer-encoding",
                    "accept-encoding", "authorization", "cookie"].contains(name.lowercased()) {
                    req.addValue(value, forHTTPHeaderField: name)
                }
                if !owner.key.isEmpty { req.setValue("Bearer \(owner.key)", forHTTPHeaderField: "Authorization") }
                request = req
            case .body(let buffer):
                if request != nil { body.append(contentsOf: buffer.readableBytesView) }
            case .end:
                guard var request else { return }
                self.request = nil
                request.httpBody = body
                body = Data()
                owner.send(request)
            }
        }
    }

    private func claim(_ channel: Channel) -> Bool {
        lock.withLock {
            guard !closed, downstream == nil else { return false }
            downstream = channel
            return true
        }
    }

    private func send(_ request: URLRequest) {
        lock.withLock {
            guard !closed else { return }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = IOSMagpieGatewayRouter.upstreamRequestTimeout
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            let task = session.dataTask(with: request)
            upstream = task
            task.resume()
            session.finishTasksAndInvalidate()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, let channel = lock.withLock({ downstream }) else {
            completionHandler(.cancel)
            return
        }
        progress.recordStatus(http.statusCode)
        var head = HTTPResponseHead(version: .http1_1, status: HTTPResponseStatus(statusCode: http.statusCode))
        head.headers.add(name: "Connection", value: "close")
        head.headers.add(name: "Transfer-Encoding", value: "chunked")
        if let mime = http.mimeType { head.headers.add(name: "Content-Type", value: mime) }
        channel.writeAndFlush(HTTPServerResponsePart.head(head), promise: nil)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if !data.isEmpty { progress.markStarted() }
        let part = HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: data)))
        lock.withLock { downstream }?.writeAndFlush(part, promise: nil)
    }

    // CFNetwork may buffer headers and a short body without either didReceive callback.
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        if let response = metrics.transactionMetrics.last?.response as? HTTPURLResponse {
            progress.recordStatus(response.statusCode)
        }
        if metrics.transactionMetrics.contains(where: { $0.countOfResponseBodyBytesReceived > 0 }) {
            progress.markStarted()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let channel = lock.withLock({ downstream }) else { return }
        if let error {
            if task.countOfBytesReceived > 0 { progress.markStarted() }
            progress.recordFailure(error)
            channel.close(promise: nil)
        } else {
            channel.writeAndFlush(HTTPServerResponsePart.end(nil)).whenComplete { _ in channel.close(promise: nil) }
        }
    }
}

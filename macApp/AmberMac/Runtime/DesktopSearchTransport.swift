import Foundation
@preconcurrency import Shared

@MainActor enum DesktopSearchRuntime {
    static func execute(
        name: String,
        input: String,
        settings: DesktopSearchSettings,
        transport: DesktopSearchHTTPHandler? = nil
    ) async throws -> String {
        let output = try await executeOutput(name: name, input: input, settings: settings, transport: transport)
        return output.text
    }

    nonisolated static func executeTool(
        name: String,
        input: String,
        settings: DesktopSearchSettings,
        transport: DesktopSearchHTTPHandler? = nil
    ) async throws -> sending [UIMessagePart] {
        let output = try await executeOutput(name: name, input: input, settings: settings, transport: transport)
        if let metadata = output.mediaMetadataEntries {
            return [
                IosToolOutputJsonBridge.shared.mergeTextMetadata(
                    part: UIMessagePart.Text(text: output.text, metadata: nil),
                    updates: metadata
                )
            ]
        }
        return [UIMessagePart.Text(text: output.text, metadata: nil)]
    }

    static func executeOutput(
        name: String,
        input: String,
        settings: DesktopSearchSettings,
        transport: DesktopSearchHTTPHandler? = nil
    ) async throws -> DesktopSearchExecutionOutput {
        let freeHandler: DesktopFreeSearchHandler? = if transport == nil {
            { query, maxResults, t in
                try await runFreeSearchAggregator(query: query, maxResults: maxResults, transport: t)
            }
        } else {
            nil
        }

        return try await DesktopSearchEngine.execute(
            name: name,
            input: input,
            settings: settings,
            transport: transport,
            freeSearch: freeHandler
        )
    }

    private static func runFreeSearchAggregator(
        query: String,
        maxResults: Int,
        transport: DesktopSearchHTTPHandler?
    ) async throws -> [DesktopSearchHit] {
        let results = try await IOSFreeSearchAggregator.search(
            query: query,
            maxResults: maxResults,
            googleFallbackEnabled: false,
            transport: IOSURLSessionSearchHTTPTransport()
        )
        return results.map { item in
            let images: [DesktopSearchImage] = item.images.map { imgURL in
                DesktopSearchImage(
                    url: imgURL,
                    title: item.title,
                    alt: item.title,
                    sourceURL: item.url,
                    snippet: item.snippet
                )
            }
            return DesktopSearchHit(
                title: item.title,
                url: item.url,
                snippet: item.snippet,
                images: images,
                sourceService: "免费聚合搜索"
            )
        }
    }
}

// The original search executor and free-engine parsers are shared with iOS.
// Mac uses URLSession directly; no WebMount browser or private-address fallback.
@MainActor struct IOSURLSessionSearchHTTPTransport: IOSSearchHTTPTransport {
    var readingPage = false
    var allowCrossHostRedirect = true

    func send(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
        try await sendPublic(request, maximumResponseBytes: 8 * 1_024 * 1_024)
    }

    func sendPublic(_ request: URLRequest, maximumResponseBytes: Int) async throws -> (HTTPURLResponse, Data) {
        guard let url = request.url else { throw IOSSearchExecutorError.invalidURL }
        _ = try await DesktopPublicSearchURL.validate(url)
        let config = URLSessionConfiguration.ephemeral
        if readingPage {
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.urlCache = nil
        }
        let redirect = DesktopPublicSearchRedirect(
            readingPage: readingPage,
            allowedOriginHost: (readingPage && !allowCrossHostRedirect) ? url.host : nil
        )
        let session = URLSession(configuration: config, delegate: redirect, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw IOSSearchExecutorError.invalidHTTPResponse }
        return (response, try await Self.readBody(bytes, limit: maximumResponseBytes))
    }

    @concurrent nonisolated private static func readBody(_ bytes: URLSession.AsyncBytes, limit: Int) async throws -> Data {
        var data = Data()
        var chunk = [UInt8]()
        chunk.reserveCapacity(16 * 1024)
        for try await byte in bytes {
            guard data.count + chunk.count < limit else { throw IOSSearchExecutorError.responseTooLarge(limit) }
            chunk.append(byte)
            if chunk.count == 16 * 1024 {
                try Task.checkCancellation()
                data.append(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        try Task.checkCancellation()
        data.append(contentsOf: chunk)
        return data
    }

}

final class DesktopPublicSearchRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let readingPage: Bool
    private let allowedOriginHost: String?

    init(readingPage: Bool = false, allowedOriginHost: String? = nil) {
        self.readingPage = readingPage
        self.allowedOriginHost = allowedOriginHost
    }

    static func sameRegistrableHost(_ a: String, _ b: String) -> Bool {
        func norm(_ host: String) -> String {
            let lower = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return lower.hasPrefix("www.") ? String(lower.dropFirst(4)) : lower
        }
        let lhs = norm(a), rhs = norm(b)
        return !lhs.isEmpty && lhs == rhs
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
        guard let url = request.url, (try? await DesktopPublicSearchURL.validate(url)) != nil else { return nil }
        if readingPage {
            guard PageReading.safeURL(url.absoluteString) != nil, !PageReading.blockedPath(url) else { return nil }
            if let origin = allowedOriginHost {
                guard let host = url.host, Self.sameRegistrableHost(origin, host) else { return nil }
            }
            var next = URLRequest(url: url)
            next.httpShouldHandleCookies = false
            return next
        }
        return request
    }
}

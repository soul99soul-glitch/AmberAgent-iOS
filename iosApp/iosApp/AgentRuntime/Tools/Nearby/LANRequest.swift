import Foundation
import Security

final class LANRequest: NSObject, URLSessionTaskDelegate {
    private let host: String
    private let insecure: Bool

    init(host: String, insecure: Bool) {
        self.host = host
        self.insecure = insecure
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let valid = insecure || (SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess
            && SecTrustEvaluateWithError(trust, nil))
        completionHandler(valid ? .useCredential : .cancelAuthenticationChallenge, valid ? URLCredential(trust: trust) : nil)
    }

    static func method(_ args: NearbyFields) -> String {
        (args["method"] as? String ?? "GET").uppercased()
    }

    @MainActor
    static func run(_ args: NearbyFields) async throws -> NearbyFields {
        let method = method(args)
        guard ["GET","HEAD","POST","PUT","PATCH","DELETE"].contains(method),
              var parts = URLComponents(string: try args.requiredText("url")),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              parts.user == nil, parts.password == nil, let raw = parts.host,
              (1...65535).contains(parts.port ?? 80) else { throw NearbyError("无效的局域网 HTTP 请求") }
        let host = raw.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let address = try await LANAddress.resolve(host)
        parts.host = address.contains(":") ? "[\(address)]" : address
        guard let url = parts.url, url.host(percentEncoded: false)?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) == address
        else { throw NearbyError("地址格式无效") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body = args["body"] {
            guard !["GET","HEAD"].contains(method) else { throw NearbyError("只读请求不支持 body") }
            if let text = body as? String {
                request.httpBody = Data(text.utf8)
                request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
            } else {
                request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.fragmentsAllowed])
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }
        guard (request.httpBody?.count ?? 0) <= 262144 else { throw NearbyError("请求体超过 256 KiB") }
        if host != address { request.setValue(host + (parts.port.map { ":\($0)" } ?? ""), forHTTPHeaderField: "Host") }
        if let headers = args["headers"] {
            guard let headers = headers as? [String: String] else { throw NearbyError("请求头必须为字符串") }
            for (name, value) in headers {
                let lower = name.lowercased()
                guard !name.isEmpty, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
                      !["host","connection","content-length","transfer-encoding","upgrade"].contains(lower),
                      !lower.contains("method"), !lower.hasPrefix("proxy-"),
                      value.rangeOfCharacter(from: .controlCharacters) == nil else { throw NearbyError("无效或受限的请求头") }
                request.setValue(value, forHTTPHeaderField: name)
            }
        }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = args.bounded("timeout_seconds", 8, 1...20)
        let delegate = LANRequest(host: host, insecure: args["allow_insecure_tls"] as? Bool == true)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let limit = Int(args.bounded("max_bytes", 16384, 1...65536))
        try Task.checkCancellation()
        IOSLocalNetworkProbe.recordAttempt()
        let (stream, response) = try await session.bytes(for: request)
        var body = Data()
        var truncated = false
        for try await byte in stream {
            if body.count == limit { truncated = true; break }
            body.append(byte)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        var result: NearbyFields = ["ok": (200...299).contains(status), "http_status": status,
                                    "bytes_read": body.count, "truncated": truncated]
        if let text = String(data: body, encoding: .utf8) { result["body"] = text }
        else { result["body_base64"] = body.base64EncodedString() }
        return result
    }
}

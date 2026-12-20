import Foundation

// MARK: - Bridge RPC: `http` Namespace

extension DesktopPluginStore {
    func handleHTTPFetchAsyncBridgeCall(
        plugin: DesktopInstalledPlugin,
        args: [Any]
    ) async throws -> String {
        let (request, host, domains, _) = try prepareHTTPSyncBridgeCall(
            plugin: plugin, method: "fetch", args: args, activeToolEffect: nil
        )
        let response = try await httpTransport.sendWithHeaders(request: request, allowedDomains: domains)
        return try Self.pluginHTTPPayload(response, host: host)
    }

    nonisolated static func pluginHTTPPayload(_ response: DesktopPluginHTTPResponse, host: String) throws -> String {
        guard response.data.count <= maxHTTPResponseBytes else {
            throw DesktopRuntimeError.message("外部响应超过 512 KiB 上限：\(host)")
        }
        let text = String(decoding: response.data, as: UTF8.self)
        let json = (try? JSONSerialization.jsonObject(with: response.data, options: .fragmentsAllowed)) ?? NSNull()
        return try encodeJSONObject([
            "ok": (200...299).contains(response.status), "status": response.status,
            "headers": response.headers, "body": text, "text": text, "json": json
        ])
    }

    func handleHTTPSyncBridgeCall(
        plugin: DesktopInstalledPlugin,
        method: String,
        args: [Any],
        activeToolEffect: DesktopToolEffect?
    ) throws -> String {
        let (request, host, allowedDomains, timeoutSec) = try prepareHTTPSyncBridgeCall(plugin: plugin, method: method, args: args, activeToolEffect: activeToolEffect)
        return try Self.performSynchronousHTTPRequest(
            request: request,
            host: host,
            transport: httpTransport,
            allowedDomains: allowedDomains,
            timeoutSeconds: timeoutSec
        )
    }

    func prepareHTTPSyncBridgeCall(
        plugin: DesktopInstalledPlugin,
        method: String,
        args: [Any],
        activeToolEffect: DesktopToolEffect?
    ) throws -> (URLRequest, String, [String], TimeInterval) {
        guard method == "fetch" else {
            throw DesktopRuntimeError.message("未知的 http 方法：\(method)")
        }
        let urlString = (args.first as? String) ?? ""
        guard let url = URL(string: urlString),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            throw DesktopRuntimeError.message("插件仅允许访问 HTTPS 地址：\(urlString)")
        }
        try requirePermission(plugin: plugin, permission: "http:\(host)")
        let options = (args.count > 1 ? args[1] as? [String: Any] : nil) ?? [:]
        let httpMethod = ((options["method"] as? String) ?? "GET").uppercased()
        if let effect = activeToolEffect, effect == .pure {
            throw DesktopRuntimeError.message("只读计算工具（effect=pure）禁止发起外部 HTTP 请求。")
        }
        if let effect = activeToolEffect, effect == .networkRead, httpMethod != "GET" && httpMethod != "HEAD" {
            throw DesktopRuntimeError.message("只读网络工具（effect=networkRead）仅允许发起 GET/HEAD 请求，禁止 \(httpMethod) 写操作。")
        }
        let timeoutSec: TimeInterval
        if let rawTimeoutMs = options["timeoutMs"] as? Double, rawTimeoutMs.isFinite {
            timeoutSec = min(max(rawTimeoutMs / 1000.0, 1.0), 20.0)
        } else if let rawTimeoutMs = options["timeoutMs"] as? Int {
            timeoutSec = min(max(Double(rawTimeoutMs) / 1000.0, 1.0), 20.0)
        } else {
            timeoutSec = 20.0
        }
        var request = URLRequest(url: url)
        request.httpMethod = httpMethod
        request.timeoutInterval = timeoutSec
        if let headers = options["headers"] as? [String: Any] {
            for (k, v) in headers { request.setValue(String(describing: v), forHTTPHeaderField: k) }
        }
        if let bodyString = options["body"] as? String {
            request.httpBody = Data(bodyString.utf8)
        } else if let bodyObj = options["body"],
                  !(bodyObj is NSNull),
                  JSONSerialization.isValidJSONObject(bodyObj),
                  let data = try? JSONSerialization.data(withJSONObject: bodyObj) {
            request.httpBody = data
        }
        let allowedDomains = plugin.manifest.capabilities.networkDomains.filter {
            hasPermission(plugin: plugin, permission: "http:\($0)")
        }
        return (request, host, allowedDomains, timeoutSec)
    }
}

import Foundation
import Network

@MainActor
final class LANDiscovery: NSObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    private var browsers: [NetServiceBrowser] = []
    private var services: [NetService] = []
    private var failures: [String: Int] = [:]

    func run(_ args: NearbyFields) async throws -> NearbyFields {
        let declared = Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices") as? [String] ?? []
        let types = Set(args["service_types"] as? [String] ?? Array(declared.dropFirst(4)))
        guard types.isSubset(of: declared) else { throw NearbyError("只能浏览应用声明的 Bonjour 服务类型") }
        defer {
            browsers.forEach { $0.stop() }
            services.forEach { $0.stop() }
        }
        var endpoint: NearbyFields?
        if args["host"] != nil || args["port"] != nil {
            guard let number = args["port"] as? Int, let port = UInt16(exactly: number), port > 0 else {
                throw NearbyError("需要指定单个设备端口")
            }
            let ip = try await LANAddress.resolve(args.requiredText("host"))
            IOSLocalNetworkProbe.recordAttempt()
            endpoint = try await checkConnection(ip, port)
        }
        if !types.isEmpty { IOSLocalNetworkProbe.recordAttempt() }
        for type in types {
            let browser = NetServiceBrowser()
            browser.delegate = self
            browsers.append(browser)
            browser.searchForServices(ofType: type + ".", inDomain: "local.")
        }
        if !types.isEmpty {
            try await Task.sleep(for: .seconds(args.bounded("duration_seconds", 3.5, 0.5...10)))
        }
        if failures.values.contains(-65570) {
            throw NearbyError("请在系统设置中开启本地网络", code: "permission_denied")
        }
        let rows = services.map { service -> NearbyFields in
            let addresses = (service.addresses ?? []).compactMap { data in
                data.withUnsafeBytes { LANAddress.numeric($0.bindMemory(to: sockaddr.self).baseAddress) }
            }
            let txt = service.txtRecordData().map(NetService.dictionary(fromTXTRecord:)) ?? [:]
            var row: NearbyFields = ["name": service.name, "type": service.type, "domain": service.domain,
                "addresses": addresses, "txt": txt.mapValues { String(data: $0, encoding: .utf8) ?? $0.base64EncodedString() }]
            row["host"] = service.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if service.port > 0 { row["port"] = service.port }
            return row
        }
        var result: NearbyFields = ["interfaces": LANAddress.interfaces(), "services": rows, "errors": failures,
                                    "ok": failures.isEmpty || !rows.isEmpty, "truncated": services.count >= 128]
        result["connection"] = endpoint
        return result
    }

    private func checkConnection(_ ip: String, _ port: UInt16) async throws -> NearbyFields {
        let connection = NWConnection(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let (states, sink) = AsyncStream<String>.makeStream()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: sink.yield("connected")
            case .failed(let error), .waiting(let error): sink.yield(error.localizedDescription)
            default: break
            }
        }
        let start = DispatchTime.now().uptimeNanoseconds
        connection.start(queue: .main)
        let timer = Task {
            try await Task.sleep(for: .milliseconds(800))
            sink.yield("timeout")
        }
        defer { timer.cancel(); connection.cancel(); sink.finish() }
        for await state in states {
            return ["address": ip, "port": port, "connected": state == "connected", "status": state,
                    "latency_ms": (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000]
        }
        throw CancellationError()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard services.count < 128 else { return }
        services.append(service)
        service.delegate = self
        service.resolve(withTimeout: 3)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        failures["browser_\(browsers.firstIndex(of: browser) ?? 0)"] = errorDict[NetService.errorCode]?.intValue ?? -1
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        failures[sender.name + sender.type] = errorDict[NetService.errorCode]?.intValue ?? -1
    }
}

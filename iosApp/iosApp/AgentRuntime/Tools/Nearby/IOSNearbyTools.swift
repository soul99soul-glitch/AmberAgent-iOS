import Foundation
@preconcurrency import Shared

enum IOSNearbyTools {
    static let lan = ["lan_discover", "lan_request", "lan_socket"]
    static let ble = ["ble_scan", "ble_inspect", "ble_write"]
    static let names = Set(lan + ble)
    static let titles = ["lan_discover": "查找局域网设备", "lan_request": "访问局域网设备",
                         "lan_socket": "向局域网设备发送指令", "ble_scan": "查找附近的蓝牙设备",
                         "ble_inspect": "读取蓝牙设备信息", "ble_write": "向蓝牙设备发送指令"]

    static var declarations: [Tool] {
        func make(_ name: String, _ detail: String, _ schema: String) -> Tool {
            IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
                toolId: name, version: "1", description: (titles[name] ?? name) + "。" + detail,
                inputsJson: schema, effectClass: ["lan_request","lan_socket","ble_write"].contains(name) ? "sideEffect" : "networkRead")
        }
        return [
            make("lan_discover", "通过 Bonjour/mDNS 发现设备和服务，附本机 IP、网段和广播地址。默认 3.5 秒，最多 10 秒。service_types 例 _http._tcp，空数组仅查接口。可传单个 host 和 port 检查指定设备连接。",
                #"{"type":"object","properties":{"duration_seconds":{"type":"number"},"service_types":{"type":"array","items":{"type":"string"}},"host":{"type":"string"},"port":{"type":"integer"}},"additionalProperties":false}"#),
            make("lan_request", "向私有 IP 或 .local 设备发送 HTTP(S) 请求。默认 GET，body 为文本或 JSON。仅确知自签名时才选择跳过证书验证。不跟随重定向。",
                #"{"type":"object","required":["url"],"properties":{"url":{"type":"string"},"method":{"type":"string","enum":["GET","HEAD","POST","PUT","PATCH","DELETE"]},"headers":{"type":"object","additionalProperties":{"type":"string"}},"body":{"oneOf":[{"type":"string"},{"type":"object"},{"type":"array","items":{}}]},"timeout_seconds":{"type":"number"},"max_bytes":{"type":"integer"},"allow_insecure_tls":{"type":"boolean"}},"additionalProperties":false}"#),
            make("lan_socket", "向指定局域网 host 和 port 发送 payload（默认 hex）。TCP 可用 TLS，UDP 可设等回包时间。网络唤醒仅需 mac，默认本网广播端口 9，发送不等于已唤醒。",
                #"{"type":"object","required":["action"],"properties":{"action":{"type":"string","enum":["tcp_exchange","udp_send","wake_on_lan"]},"host":{"type":"string"},"port":{"type":"integer"},"mac":{"type":"string"},"payload":{"type":"string"},"encoding":{"type":"string","enum":["hex","base64","utf8"]},"use_tls":{"type":"boolean"},"allow_insecure_tls":{"type":"boolean"},"timeout_seconds":{"type":"number"},"wait_response_ms":{"type":"number"},"max_bytes":{"type":"integer"}},"additionalProperties":false}"#),
            make("ble_scan", "扫描附近 BLE 外设与广播，附已连接标准服务设备、当前蓝牙音频路由与可见 MFi 配件。默认 4 秒，范围 1–15 秒。",
                #"{"type":"object","properties":{"duration_seconds":{"type":"number"},"service_uuids":{"type":"array","items":{"type":"string"}},"name_contains":{"type":"string"}},"additionalProperties":false}"#),
            make("ble_inspect", "按扫描 UUID 或唯一名称连接。列出服务、特征和属性，默认读取标准信息和电量，可指定读取特征或订阅通知 3–15 秒。",
                #"{"type":"object","required":["peripheral_id"],"properties":{"peripheral_id":{"type":"string"},"service_uuid":{"type":"string"},"read_characteristics":{"type":"array","items":{"type":"string"}},"subscribe_characteristic_uuid":{"type":"string"},"listen_seconds":{"type":"number"}},"additionalProperties":false}"#),
            make("ble_write", "根据已知设备协议写入一个 BLE 特征（默认 hex），可先订阅 RX 再写 TX，默认等回包 2 秒，最多 10 秒。无响应写入不能确认外设执行。",
                #"{"type":"object","required":["peripheral_id","characteristic_uuid","payload"],"properties":{"peripheral_id":{"type":"string"},"service_uuid":{"type":"string"},"characteristic_uuid":{"type":"string"},"payload":{"type":"string"},"encoding":{"type":"string","enum":["hex","base64","utf8"]},"write_type":{"type":"string","enum":["auto","with_response","without_response"]},"notify_characteristic_uuid":{"type":"string"},"wait_response_seconds":{"type":"number"}},"additionalProperties":false}"#)
        ]
    }

    static func tier(_ name: String, _ input: String) -> IOSToolRiskTier {
        if name == "lan_discover" { return .l0ReadOnly }
        if name == "ble_scan" || name == "ble_inspect" { return .l1RoutineLocalWrite }
        if name == "lan_request",
           let args = try? JSONSerialization.jsonObject(with: Data(input.utf8)) as? NearbyFields,
           ["GET", "HEAD"].contains(LANRequest.method(args)) { return .l0ReadOnly }
        return .l2HighRiskExternal
    }

    static func preview(_ name: String, _ input: String) -> String {
        let args = (try? JSONSerialization.jsonObject(with: Data(input.utf8)) as? NearbyFields) ?? [:]
        var parts = ["action", "host", "mac", "peripheral_id", "service_uuid", "characteristic_uuid"].compactMap { args[$0] as? String }
        if let port = args["port"] as? Int { parts.append("端口 \(port)") }
        if name == "lan_request", let url = args["url"] as? String, let endpoint = URLComponents(string: url) {
            parts.append(LANRequest.method(args) + " " + (endpoint.host ?? "") + (endpoint.port.map { ":\($0)" } ?? ""))
        }
        if args["allow_insecure_tls"] as? Bool == true { parts.append("跳过证书验证") }
        return parts.isEmpty ? (titles[name] ?? "") : parts.joined(separator: " · ")
    }

    @MainActor
    static func execute(_ name: String, input: String) async -> String {
        do {
            try Task.checkCancellation()
            guard let args = try JSONSerialization.jsonObject(with: Data(input.utf8)) as? NearbyFields,
                  !IOSSecretArgumentRedaction.containsRedactedSecretArgument(input) else {
                throw NearbyError("请重新提供有效的设备参数")
            }
            var result: NearbyFields
            switch name {
            case "lan_discover": result = try await LANDiscovery().run(args)
            case "lan_request": result = try await LANRequest.run(args)
            case "lan_socket": result = try await LANSocket.run(args)
            case "ble_scan", "ble_inspect", "ble_write": result = try await BLESession().run(name, args)
            default: throw NearbyError("未知的设备操作")
            }
            if result["ok"] == nil { result["ok"] = true }
            return IOSWorkspaceStore.json(result)
        } catch {
            let failure = error as? NearbyError
            let code = failure?.code ?? (error is CancellationError ? "cancelled" : "device_error")
            return IOSWorkspaceStore.json(["ok": false, "error_code": code, "reason": error.localizedDescription])
        }
    }
}

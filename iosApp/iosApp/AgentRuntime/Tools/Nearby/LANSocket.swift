import Foundation
import Network

enum LANSocket {
    private enum Event: Sendable {
        case sent, received(Data, Bool), failed(NWError), timeout
    }

    @MainActor
    static func run(_ args: NearbyFields) async throws -> NearbyFields {
        let action = try args.requiredText("action")
        let wake = action == "wake_on_lan"
        let udp = action == "udp_send"
        guard wake || udp || action == "tcp_exchange",
              let port = UInt16(exactly: args["port"] as? Int ?? (wake ? 9 : 0)), port > 0 else {
            throw NearbyError("操作或端口无效")
        }
        if wake {
            let packet = try LANAddress.magicPacket(args.requiredText("mac"))
            let broadcasts = LANAddress.interfaces().compactMap { $0["broadcast"] as? String } + ["255.255.255.255"]
            let target = args["host"] as? String ?? broadcasts[0]
            guard broadcasts.contains(target) else { throw NearbyError("需要本机网络的广播地址") }
            try Task.checkCancellation()
            IOSLocalNetworkProbe.recordAttempt()
            return try broadcast(packet, target, port)
        }
        let payload = try args.devicePayload()
        let host = try args.requiredText("host")
        let address = try await LANAddress.resolve(host)
        let parameters: NWParameters
        if args["use_tls"] as? Bool == true {
            guard !udp else { throw NearbyError("UDP 不支持 TLS") }
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_tls_server_name(options.securityProtocolOptions, host)
            if args["allow_insecure_tls"] as? Bool == true {
                sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, _, complete in complete(true) }, .main)
            }
            parameters = NWParameters(tls: options)
        } else {
            parameters = udp ? .udp : .tcp
        }
        let connection = NWConnection(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port)!, using: parameters)
        let (events, sink) = AsyncStream<Event>.makeStream()
        let limit = Int(args.bounded("max_bytes", 4096, 1...65536))
        let wait = args.bounded("wait_response_ms", 0, 0...8000)
        func deadline(_ seconds: Double) -> Task<Void, Error> {
            Task {
                try await Task.sleep(for: .seconds(seconds))
                sink.yield(.timeout)
            }
        }
        var timer = deadline(args.bounded("timeout_seconds", 5, 0.2...15))
        defer { timer.cancel(); sink.finish(); connection.cancel() }
        connection.stateUpdateHandler = { state in
            if case .failed(let error) = state { sink.yield(.failed(error)) }
        }
        try Task.checkCancellation()
        IOSLocalNetworkProbe.recordAttempt()
        connection.start(queue: .main)
        connection.send(content: payload, completion: .contentProcessed { error in
            sink.yield(error.map(Event.failed) ?? .sent)
        })
        var sent = false
        var data = Data()
        var packets: [String] = []
        var timedOut = false
        eventsLoop: for await event in events {
            switch event {
            case .sent:
                sent = true
                if udp {
                    if wait == 0 { break eventsLoop }
                    timer.cancel()
                    timer = deadline(wait / 1000)
                }
            case .received(let bytes, let eof):
                data.append(bytes)
                if udp { packets.append(bytes.prefix(limit - data.count + bytes.count).nearbyHex) }
                if data.count > limit || packets.count >= 32 || (!udp && eof) { break eventsLoop }
            case .timeout:
                timedOut = true
                break eventsLoop
            case .failed(let error):
                return ["ok": false, "error_code": "socket_failed", "reason": error.localizedDescription,
                        "may_have_applied": sent]
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: limit + 1 - data.count) { bytes, _, eof, error in
                if let error { sink.yield(.failed(error)) }
                else { sink.yield(.received(bytes ?? Data(), eof)) }
            }
        }
        try Task.checkCancellation()
        var result = response(data, limit: limit)
        result["bytes_sent"] = sent ? payload.count : 0
        if udp { result["packets_hex"] = packets }
        if !sent || (!udp && timedOut && data.isEmpty) {
            result["ok"] = false
            result["error_code"] = "timeout"
            result["may_have_applied"] = sent
        } else {
            result["response_window_elapsed"] = timedOut
        }
        return result
    }

    static func response(_ data: Data, limit: Int) -> NearbyFields {
        var result = data.prefix(limit).nearbyValue
        result["utf8"] = String(data: data.prefix(limit), encoding: .utf8)
        result["truncated"] = data.count > limit
        return result
    }

    private static func broadcast(_ packet: Data, _ target: String, _ port: UInt16) throws -> NearbyFields {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var enabled: Int32 = 1
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, target, &address.sin_addr) == 1,
              setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw NearbyError("无法开启广播", code: "broadcast_unavailable")
        }
        let count = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { dest in
                packet.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, MSG_DONTWAIT, dest, socklen_t(ptr.pointee.sin_len)) }
            }
        }
        guard count == packet.count else {
            throw NearbyError("广播发送失败，请检查网络和应用的组播权限（\(errno)）", code: "broadcast_failed")
        }
        return ["bytes_sent": count, "broadcast": target, "wake_confirmed": false]
    }
}

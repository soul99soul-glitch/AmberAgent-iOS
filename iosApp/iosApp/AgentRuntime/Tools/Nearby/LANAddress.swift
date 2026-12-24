import Foundation
import Network

enum LANAddress {
    static func isPrivate(_ host: String) -> Bool {
        if let ip = IPv4Address(host) {
            let b = ip.rawValue
            return b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1]))
                || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
        }
        if let ip = IPv6Address(host) {
            let b = ip.rawValue
            return b[0] & 0xfe == 0xfc || (b[0] == 0xfe && b[1] & 0xc0 == 0x80)
        }
        return false
    }

    static func isLocalName(_ host: String) -> Bool {
        let labels = host.lowercased().split(separator: ".", omittingEmptySubsequences: false)
        return labels.count > 1 && labels.last == "local" && host.count <= 253 && labels.allSatisfy {
            (1...63).contains($0.count) && $0.first != "-" && $0.last != "-" &&
                $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    // Resolve once, then use only the vetted numeric endpoint for the actual connection.
    static func resolve(_ host: String) async throws -> String {
        guard !host.utf8.contains(0) else { throw NearbyError("无效主机名") }
        if isPrivate(host) { return host }
        guard isLocalName(host) else { throw NearbyError("仅允许私有局域网、链路本地地址或 .local 主机") }
        let (values, sink) = AsyncStream<String>.makeStream()
        DispatchQueue.global(qos: .utility).async {
            defer { sink.finish() }
            var list: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host + ".", nil, nil, &list) == 0, let list else { return }
            defer { freeaddrinfo(list) }
            var item: UnsafeMutablePointer<addrinfo>? = list
            while let info = item?.pointee {
                if let ip = numeric(info.ai_addr), isPrivate(ip) {
                    sink.yield(ip)
                    return
                }
                item = info.ai_next
            }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(4))
            sink.finish()
        }
        defer { timeout.cancel() }
        for await value in values { return value }
        try Task.checkCancellation()
        throw NearbyError("未解析到局域网地址", code: "resolution_failed")
    }

    static func numeric(_ address: UnsafePointer<sockaddr>?) -> String? {
        guard let address, [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func interfaces() -> [NearbyFields] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return [] }
        defer { freeifaddrs(list) }
        var rows: [NearbyFields] = []
        var item: UnsafeMutablePointer<ifaddrs>? = list
        while let info = item?.pointee {
            item = info.ifa_next
            let name = String(cString: info.ifa_name)
            guard name.hasPrefix("en"), info.ifa_flags & UInt32(IFF_UP) != 0,
                  let ip = numeric(info.ifa_addr), let mask = numeric(info.ifa_netmask) else { continue }
            var row: NearbyFields = ["interface": name, "ip": ip, "netmask": mask]
            if let address = IPv4Address(ip), let net = IPv4Address(mask) {
                let prefix = net.rawValue.reduce(0) { $0 + $1.nonzeroBitCount }
                let network = Data(zip(address.rawValue, net.rawValue).map { $0 & $1 })
                row["cidr"] = IPv4Address(network).map { "\($0)/\(prefix)" }
                if prefix < 31 {
                    row["broadcast"] = IPv4Address(Data(zip(network, net.rawValue).map { $0 | ~$1 }))?.debugDescription
                }
            } else if let address = IPv6Address(ip), let net = IPv6Address(mask) {
                let prefix = net.rawValue.reduce(0) { $0 + $1.nonzeroBitCount }
                row["cidr"] = IPv6Address(Data(zip(address.rawValue, net.rawValue).map { $0 & $1 })).map { "\($0)/\(prefix)" }
            }
            rows.append(row)
        }
        return rows
    }

    static func magicPacket(_ mac: String) throws -> Data {
        let parts = mac.replacingOccurrences(of: "-", with: ":").split(separator: ":", omittingEmptySubsequences: false)
        guard (parts.count == 6 && parts.allSatisfy({ $0.count == 2 })) ||
              (parts.count == 1 && mac.count == 12) else { throw NearbyError("无效的 MAC 地址") }
        let bytes = try Data(nearbyHex: parts.joined())
        guard bytes.count == 6, bytes[0] & 1 == 0, bytes.contains(where: { $0 != 0 }) else {
            throw NearbyError("需要单播 MAC 地址")
        }
        return Data(repeating: 255, count: 6) + Array(repeating: bytes, count: 16).reduce(Data(), +)
    }
}

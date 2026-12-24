import Foundation

typealias NearbyFields = [String: Any]

struct NearbyError: LocalizedError {
    let code: String
    let message: String
    var errorDescription: String? { message }
    init(_ message: String, code: String = "invalid_arguments") {
        self.code = code
        self.message = message
    }
}

extension Dictionary where Key == String, Value == Any {
    func requiredText(_ key: String) throws -> String {
        guard let value = self[key] as? String, !value.isEmpty else { throw NearbyError("缺少 \(key)") }
        return value
    }

    func bounded(_ key: String, _ fallback: Double, _ range: ClosedRange<Double>) -> Double {
        let number = (self[key] as? NSNumber)?.doubleValue ?? fallback
        return number.isFinite ? Swift.min(range.upperBound, Swift.max(range.lowerBound, number)) : fallback
    }

    func devicePayload() throws -> Data {
        let text = try requiredText("payload")
        guard text.utf8.count <= 196608 else { throw NearbyError("数据过长") }
        let bytes: Data
        switch self["encoding"] as? String ?? "hex" {
        case "utf8": bytes = Data(text.utf8)
        case "base64":
            guard let data = Data(base64Encoded: text) else { throw NearbyError("无效的 Base64") }
            bytes = data
        case "hex": bytes = try Data(nearbyHex: text)
        default: throw NearbyError("不支持的编码")
        }
        guard !bytes.isEmpty, bytes.count <= 65536 else { throw NearbyError("数据长度须为 1–65536 字节") }
        return bytes
    }
}

extension Data {
    init(nearbyHex: String) throws {
        let digits = nearbyHex.utf8.filter { ![9,10,13,32].contains($0) }
        guard !digits.isEmpty, digits.count.isMultiple(of: 2),
              digits.allSatisfy({ $0.isHexDigitASCII }) else { throw NearbyError("无效的十六进制数据") }
        self.init()
        for i in stride(from: 0, to: digits.count, by: 2) {
            let pair = String(decoding: digits[i...i+1], as: UTF8.self)
            guard let byte = UInt8(pair, radix: 16) else { throw NearbyError("无效的十六进制数据") }
            append(byte)
        }
    }

    var nearbyHex: String { map { String(format: "%02x", $0) }.joined() }

    var nearbyValue: NearbyFields {
        var result: NearbyFields = ["hex": nearbyHex, "base64": base64EncodedString(), "bytes_read": count]
        if let text = String(data: self, encoding: .utf8),
           !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            result["utf8"] = text
        }
        if (1...8).contains(count) {
            result["uint_le"] = reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        }
        return result
    }
}

private extension UInt8 {
    var isHexDigitASCII: Bool { (48...57).contains(self) || (65...70).contains(self) || (97...102).contains(self) }
}

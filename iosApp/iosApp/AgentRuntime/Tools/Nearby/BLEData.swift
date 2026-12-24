import CoreBluetooth
import Foundation

enum BLEData {
    static let companies = [
        0x0006: "Microsoft", 0x004C: "Apple", 0x0059: "Nordic Semiconductor",
        0x0075: "Samsung", 0x0087: "Garmin", 0x009E: "Bose", 0x00E0: "Google",
        0x012D: "Sony", 0x0157: "Huami", 0x018E: "Google", 0x01DA: "Logitech",
        0x027D: "Huawei", 0x02E5: "Espressif", 0x038F: "Xiaomi", 0x0B27: "Lumi (Aqara)"
    ]

    static let names = [
        "1800": "Generic Access", "1801": "Generic Attribute", "180A": "Device Information",
        "180D": "Heart Rate", "180F": "Battery", "1812": "Human Interface Device",
        "181A": "Environmental Sensing", "2A19": "Battery Level", "2A29": "Manufacturer",
        "2A24": "Model", "2A25": "Serial Number", "2A27": "Hardware", "2A26": "Firmware",
        "2A28": "Software", "2A00": "Device Name", "2A01": "Appearance",
        "2A37": "Heart Rate Measurement", "2A38": "Body Sensor Location",
        "2A6E": "Temperature", "2A6F": "Humidity", "2A6D": "Pressure"
    ]

    static func uint16(_ data: Data) -> Int? {
        guard data.count >= 2 else { return nil }
        return Int(data[data.startIndex]) | Int(data[data.startIndex + 1]) << 8
    }

    static func decoded(_ uuid: String, _ data: Data) -> NearbyFields {
        var value = data.nearbyValue
        guard let first = data.first else { return value }
        switch uuid {
        case "2A19" where first <= 100: value["battery_percent"] = first
        case "2A29","2A24","2A25","2A27","2A26","2A28","2A00":
            value["text"] = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters)
        case "2A01": value["appearance"] = uint16(data)
        case "2A38": value["body_sensor_location"] = first
        case "2A37" where data.count >= 2:
            value["heart_rate_bpm"] = first & 1 == 0 ? Int(data[data.startIndex + 1]) : uint16(data.dropFirst())
        case "2A6E": value["temperature_c"] = uint16(data).map { Double(Int16(truncatingIfNeeded: $0)) / 100 }
        case "2A6F": value["humidity_percent"] = uint16(data).map { Double($0) / 100 }
        case "2A6D" where data.count == 4:
            value["pressure_pa"] = Double(data.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }) / 10
        default: break
        }
        return value
    }

    static func uuid(_ text: String) throws -> CBUUID {
        guard UUID(uuidString: text) != nil ||
                ([4, 8].contains(text.count) && text.allSatisfy({ $0.isASCII && $0.isHexDigit })) else {
            throw NearbyError("蓝牙 UUID 格式无效")
        }
        return CBUUID(string: text)
    }

    static func writeType(_ mode: String, properties: CBCharacteristicProperties) throws -> CBCharacteristicWriteType {
        if ["auto", "with_response"].contains(mode), properties.contains(.write) { return .withResponse }
        if ["auto", "without_response"].contains(mode), properties.contains(.writeWithoutResponse) { return .withoutResponse }
        throw NearbyError("特征不支持所选写入方式")
    }

    static func properties(_ value: CBCharacteristicProperties) -> [String] {
        let flags: [(CBCharacteristicProperties, String)] = [
            (.read, "read"), (.write, "write"), (.writeWithoutResponse, "writeWithoutResponse"),
            (.notify, "notify"), (.indicate, "indicate"), (.broadcast, "broadcast"),
            (.authenticatedSignedWrites, "authenticatedSignedWrites"), (.extendedProperties, "extendedProperties")
        ]
        return flags.compactMap { value.contains($0.0) ? $0.1 : nil }
    }

    static func advertisement(_ fields: NearbyFields) -> NearbyFields {
        var result: NearbyFields = [:]
        result["local_name"] = fields[CBAdvertisementDataLocalNameKey]
        result["is_connectable"] = fields[CBAdvertisementDataIsConnectable]
        result["tx_power"] = fields[CBAdvertisementDataTxPowerLevelKey]
        result["service_uuids"] = (fields[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []).map(\.uuidString)
        result["solicited_service_uuids"] = (fields[CBAdvertisementDataSolicitedServiceUUIDsKey] as? [CBUUID] ?? []).map(\.uuidString)
        if let bytes = fields[CBAdvertisementDataManufacturerDataKey] as? Data {
            result["manufacturer_data_hex"] = bytes.nearbyHex
            if let id = uint16(bytes) {
                result["company_id"] = id
                result["manufacturer"] = companies[id]
            }
        }
        var services: [String: String] = [:]
        for (id, bytes) in fields[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:] {
            services[id.uuidString] = bytes.nearbyHex
        }
        result["service_data"] = services
        return result
    }
}

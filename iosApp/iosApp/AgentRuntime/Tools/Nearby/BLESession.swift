import AVFAudio
import CoreBluetooth
import ExternalAccessory
import Foundation

@MainActor
final class BLESession: NSObject, @preconcurrency CBCentralManagerDelegate {
    private static var recent: [UUID: Set<String>] = [:]
    private static var busy: Set<UUID> = []
    private var manager: CBCentralManager!
    private var devices: [UUID: NearbyFields] = [:]
    private var connected: [NearbyFields] = []
    private var filters: [CBUUID] = []
    private var started = false
    private var target: UUID?
    private var timer: Task<Void, Error>?
    private var completion: CheckedContinuation<Void, any Error>?
    var peripheral: CBPeripheral?
    var servicesPending = Set<ObjectIdentifier>()
    var values: [ObjectIdentifier: NearbyFields] = [:]
    var reading: CBCharacteristic?
    var queue: [CBCharacteristic] = []
    var subscription: CBCharacteristic?
    var destination: CBCharacteristic?
    var writeMode = CBCharacteristicWriteType.withResponse
    var sent = false
    var confirmed = false
    var notifications: [NearbyFields] = []
    var payload = Data()
    var writing = false
    var args: NearbyFields = [:]

    func run(_ name: String, _ arguments: NearbyFields) async throws -> NearbyFields {
        args = arguments
        writing = name == "ble_write"
        if name == "ble_scan" {
            filters = try (args["service_uuids"] as? [String] ?? []).map(BLEData.uuid)
        } else {
            let text = try args.requiredText("peripheral_id")
            let matches = Self.recent.filter { $0.value.contains(text.lowercased()) }
            guard let id = UUID(uuidString: text) ?? (matches.count == 1 ? matches.keys.first : nil) else {
                throw NearbyError("请先扫描并使用外设 UUID 或唯一名称")
            }
            if writing {
                _ = try BLEData.uuid(args.requiredText("characteristic_uuid"))
                payload = try args.devicePayload()
                _ = try BLEData.writeType(args["write_type"] as? String ?? "auto", properties: [.write, .writeWithoutResponse])
            }
            for key in ["service_uuid", "subscribe_characteristic_uuid", "notify_characteristic_uuid"] where args[key] != nil {
                _ = try BLEData.uuid(args.requiredText(key))
            }
            guard Self.busy.insert(id).inserted else { throw NearbyError("外设正忙", code: "bluetooth_busy") }
            target = id
        }
        defer {
            if let target { Self.busy.remove(target) }
            cleanup()
        }
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await withCheckedThrowingContinuation { continuation in
                    completion = continuation
                    manager = CBCentralManager(delegate: self, queue: .main,
                        options: [CBCentralManagerOptionShowPowerAlertKey: false])
                    schedule(15, timeout: true)
                }
            } onCancel: {
                Task { @MainActor in self.finish(CancellationError()) }
            }
            try Task.checkCancellation()
        } catch {
            if sent {
                return ["ok": false, "may_have_applied": true, "reason": error.localizedDescription,
                        "write_confirmed": confirmed, "notifications": notifications]
            }
            throw error
        }
        if let peripheral { return report(peripheral) }
        Self.recent = devices.mapValues { row in
            Set([row["name"], row["local_name"]].compactMap { ($0 as? String)?.lowercased() })
        }
        for row in connected {
            if let id = UUID(uuidString: row["id"] as? String ?? ""), let name = row["name"] as? String {
                Self.recent[id, default: []].insert(name.lowercased())
            }
        }
        let audio = await Task.detached {
            AVAudioSession.sharedInstance().currentRoute.outputs.compactMap { port -> [String: String]? in
                let type: String
                switch port.portType {
                case .bluetoothA2DP: type = "bluetoothA2DP"
                case .bluetoothHFP: type = "bluetoothHFP"
                case .bluetoothLE: type = "bluetoothLE"
                default: return nil
                }
                return ["name": port.portName, "port_type": type]
            }
        }.value
        let accessories = EAAccessoryManager.shared().connectedAccessories.map {
            ["name": $0.name, "manufacturer": $0.manufacturer, "model": $0.modelNumber, "firmware": $0.firmwareRevision]
        }
        return ["devices": Array(devices.values), "connected": connected, "bluetooth_audio": audio, "mfi": accessories]
    }

    func schedule(_ seconds: Double, timeout: Bool = false) {
        timer?.cancel()
        timer = Task { [weak self] in
            try await Task.sleep(for: .seconds(seconds))
            self?.finish(timeout ? NearbyError("蓝牙操作超时", code: "timeout") : nil)
        }
    }

    private func cleanup() {
        timer?.cancel()
        if manager?.isScanning == true { manager.stopScan() }
        if let peripheral {
            if let subscription, subscription.isNotifying { peripheral.setNotifyValue(false, for: subscription) }
            peripheral.delegate = nil
            manager.cancelPeripheralConnection(peripheral)
        }
        manager?.delegate = nil
    }

    func finish(_ error: Error? = nil) {
        guard let continuation = completion else { return }
        completion = nil
        timer?.cancel()
        if let error { continuation.resume(throwing: error) }
        else { continuation.resume() }
    }

    var active: Bool { completion != nil }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard active else { return }
        switch central.state {
        case .poweredOff: finish(NearbyError("请先开启蓝牙", code: "bluetooth_powered_off"))
        case .unauthorized: finish(NearbyError("请在设置中允许蓝牙", code: "bluetooth_unauthorized"))
        case .unsupported: finish(NearbyError("设备不支持蓝牙", code: "bluetooth_unsupported"))
        case .resetting, .unknown: break
        case .poweredOn:
            guard !started else { return }
            started = true
            if let target {
                guard let device = central.retrievePeripherals(withIdentifiers: [target]).first else {
                    finish(NearbyError("未找到外设，请重新扫描", code: "peripheral_not_found"))
                    return
                }
                peripheral = device
                device.delegate = self
                central.connect(device)
            } else {
                let ids = ["180F","180A","180D","1812","1800"].map { CBUUID(string: $0) }
                connected = central.retrieveConnectedPeripherals(withServices: ids).map {
                    ["name": $0.name ?? "", "id": $0.identifier.uuidString]
                }
                central.scanForPeripherals(withServices: filters.isEmpty ? nil : filters)
                schedule(args.bounded("duration_seconds", 4, 1...15))
            }
        @unknown default: finish(NearbyError("蓝牙不可用", code: "bluetooth_unsupported"))
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover device: CBPeripheral,
                        advertisementData: NearbyFields, rssi RSSI: NSNumber) {
        guard active, devices.count < 256 else { return }
        var row = BLEData.advertisement(advertisementData)
        let name = device.name ?? ""
        let local = row["local_name"] as? String ?? ""
        if let query = args["name_contains"] as? String, !query.isEmpty,
           !name.localizedCaseInsensitiveContains(query), !local.localizedCaseInsensitiveContains(query) { return }
        row["id"] = device.identifier.uuidString
        row["name"] = name.isEmpty ? local : name
        row["rssi"] = RSSI
        devices[device.identifier] = row
    }

    func centralManager(_ central: CBCentralManager, didConnect device: CBPeripheral) {
        if active { device.discoverServices(nil) }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect device: CBPeripheral, error: Error?) {
        finish(error ?? NearbyError("连接失败", code: "bluetooth_connection_failed"))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral device: CBPeripheral, error: Error?) {
        finish(error ?? NearbyError("外设已断开", code: "bluetooth_disconnected"))
    }
}

import Foundation
import CoreBluetooth

extension BLESession: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ device: CBPeripheral, didDiscoverServices error: Error?) {
        guard active else { return }
        if let error { finish(error); return }
        guard let services = device.services, !services.isEmpty else {
            finish(NearbyError("外设未提供服务", code: "no_services"))
            return
        }
        servicesPending = Set(services.map(ObjectIdentifier.init))
        for service in services { device.discoverCharacteristics(nil, for: service) }
    }

    func peripheral(_ device: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard active else { return }
        if let error { finish(error); return }
        servicesPending.remove(ObjectIdentifier(service))
        guard servicesPending.isEmpty else { return }
        do {
            let all = device.services?.flatMap { $0.characteristics ?? [] } ?? []
            func find(_ text: String) throws -> CBCharacteristic {
                let uuid = try BLEData.uuid(text)
                let scope = try (args["service_uuid"] as? String).map(BLEData.uuid)
                let matches = all.filter { $0.uuid == uuid && (scope == nil || scope == $0.service?.uuid) }
                guard matches.count == 1, let match = matches.first else {
                    throw NearbyError("特征 \(text) 不存在或不唯一，请核对服务 UUID")
                }
                return match
            }
            if let notify = args[writing ? "notify_characteristic_uuid" : "subscribe_characteristic_uuid"] as? String {
                let rx = try find(notify)
                guard !rx.properties.intersection([.notify, .indicate]).isEmpty else {
                    throw NearbyError("特征不支持通知")
                }
                subscription = rx
            }
            if writing {
                let tx = try find(args.requiredText("characteristic_uuid"))
                writeMode = try BLEData.writeType(args["write_type"] as? String ?? "auto", properties: tx.properties)
                guard payload.count <= device.maximumWriteValueLength(for: writeMode) else {
                    throw NearbyError("数据超过单次写入上限")
                }
                destination = tx
            } else if let targets = args["read_characteristics"] as? [String] {
                queue = try targets.map(find)
                guard queue.allSatisfy({ $0.properties.contains(.read) }) else { throw NearbyError("指定的特征不可读") }
            } else {
                queue = all.filter { $0.properties.contains(.read) && BLEData.names[$0.uuid.uuidString] != nil }
            }
            next(device)
        } catch { finish(error) }
    }

    private func next(_ device: CBPeripheral) {
        if !queue.isEmpty {
            let value = queue.removeFirst()
            reading = value
            device.readValue(for: value)
        } else if let subscription {
            device.setNotifyValue(true, for: subscription)
        } else if writing {
            send(device)
        } else { finish() }
    }

    func peripheral(_ device: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard active else { return }
        var value = BLEData.decoded(characteristic.uuid.uuidString, characteristic.value ?? Data())
        if let error { value = ["error": error.localizedDescription] }
        if reading === characteristic {
            values[ObjectIdentifier(characteristic)] = value
            reading = nil
            next(device)
        } else if subscription === characteristic, !writing || sent {
            if notifications.count < 128 { notifications.append(value) }
        }
    }

    func peripheral(_ device: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard active, subscription === characteristic else { return }
        guard error == nil, characteristic.isNotifying else {
            finish(error ?? NearbyError("订阅失败", code: "notify_failed"))
            return
        }
        if writing { send(device) }
        else { schedule(args.bounded("listen_seconds", 3, 0.1...15)) }
    }

    private func send(_ device: CBPeripheral) {
        guard active, !sent, let destination else { return }
        guard writeMode == .withResponse || device.canSendWriteWithoutResponse else { return }
        sent = true
        device.writeValue(payload, for: destination, type: writeMode)
        if writeMode == .withoutResponse { awaitReply() }
    }

    func peripheralIsReady(toSendWriteWithoutResponse device: CBPeripheral) {
        if subscription == nil || subscription?.isNotifying == true { send(device) }
    }

    func peripheral(_ device: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard active, destination === characteristic else { return }
        if let error { finish(error); return }
        confirmed = true
        awaitReply()
    }

    private func awaitReply() {
        if subscription != nil { schedule(args.bounded("wait_response_seconds", 2, 0.1...10)) }
        else { finish() }
    }

    func report(_ device: CBPeripheral) -> NearbyFields {
        var result: NearbyFields = ["id": device.identifier.uuidString, "name": device.name ?? ""]
        if subscription != nil {
            result["notifications"] = notifications
            result["notification_limit_reached"] = notifications.count == 128
        }
        if writing {
            result["write_confirmed"] = confirmed
            result["write_type"] = writeMode == .withResponse ? "with_response" : "without_response"
            result["bytes_sent"] = payload.count
        } else {
            result["services"] = device.services?.map { service -> NearbyFields in
                var row: NearbyFields = ["uuid": service.uuid.uuidString]
                row["name"] = BLEData.names[service.uuid.uuidString]
                row["characteristics"] = service.characteristics?.map { item -> NearbyFields in
                    var detail: NearbyFields = ["uuid": item.uuid.uuidString, "properties": BLEData.properties(item.properties)]
                    detail["name"] = BLEData.names[item.uuid.uuidString]
                    detail["value"] = values[ObjectIdentifier(item)]
                    return detail
                }
                return row
            }
        }
        return result
    }
}

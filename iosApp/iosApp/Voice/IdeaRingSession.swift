import CoreBluetooth
import Observation
import OSLog
import Speech
import UIKit

/// A restorable subscription independent of the short-lived BLE inspection tool.
@MainActor @Observable
final class IdeaRingSession: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    static let shared = IdeaRingSession()
    static let restorationID = "app.amber.ios.idearing.central"
    private static let serviceID = CBUUID(string: "BAE80001-4F05-4503-8E65-3AF1F7329D1F")
    private static let audioID = CBUUID(string: "BAE80011-4F05-4503-8E65-3AF1F7329D1F")
    private static let pausedKey = "ideaRing.manuallyDisconnected"
    private static let deviceKey = "ideaRing.deviceID"

    private static let log = Logger(subsystem: "app.amber.ios", category: "IdeaRingBLE")

    enum State: String {
        case disconnected, scanning, authorizing, connecting, services, characteristics, subscribing, ready

        // Allow a slow advertiser more than one opportunity to establish the link.
        var timeoutDuration: Duration { self == .connecting ? .seconds(35) : .seconds(15) }

        func timeoutMessage(reconnecting: Bool) -> String? {
            switch self {
            case .scanning: return "未找到设备"
            case .connecting: return reconnecting ? nil : "蓝牙建连超时"
            case .services: return "查找语音服务超时"
            case .characteristics: return "查找语音通道超时"
            case .subscribing: return "订阅语音超时"
            case .disconnected, .authorizing, .ready: return nil
            }
        }
    }

    struct ReconnectBackoff {
        private var seconds = 1
        private var backgroundAttempts = 0

        mutating func resetBackgroundAttempts() { backgroundAttempts = 0 }

        // Re-register synchronously while the OS is awake. Bound repeated failures until ready or foreground.
        mutating func allowBackgroundConnect() -> Bool {
            guard backgroundAttempts < 3 else { return false }
            backgroundAttempts += 1
            return true
        }

        mutating func nextDelay(reconnecting: Bool, active: Bool, paused: Bool) -> Duration? {
            guard reconnecting, active, !paused else { return nil }
            defer { seconds = min(seconds * 2, 16) }
            return .seconds(seconds)
        }
    }

    enum RestorationStep: Equatable { case connect, pending, services, characteristics, subscribe, ready }

    static func restorationStep(state: CBPeripheralState, hasService: Bool, hasAudio: Bool,
                                notifying: Bool) -> RestorationStep {
        if state == .connecting { return .pending }
        guard state == .connected else { return .connect }
        guard hasService else { return .services }
        guard hasAudio else { return .characteristics }
        return notifying ? .ready : .subscribe
    }

    static func canScan(manual: Bool, applicationState: UIApplication.State) -> Bool {
        manual && applicationState == .active
    }

    static func canResume(savedID: UUID?, paused: Bool) -> Bool { savedID != nil && !paused }

    static func launch(restoring identifiers: [String]?) {
        let defaults = UserDefaults.standard
        guard canResume(savedID: defaults.string(forKey: deviceKey).flatMap(UUID.init(uuidString:)),
                        paused: defaults.bool(forKey: pausedKey)) else { return }
        if identifiers?.contains(restorationID) == true || UIApplication.shared.applicationState == .background {
            IdeaRingDelivery.shared.restoreHost()
        }
        shared.resume()
    }

    private var mayResume: Bool {
        Self.canResume(savedID: savedID, paused: UserDefaults.standard.bool(forKey: Self.pausedKey))
    }

    private var backoff = ReconnectBackoff()
    let dictation = IdeaRingDictation(delivery: .shared)
    private(set) var state = State.disconnected
    private(set) var devices: [CBPeripheral] = []
    private(set) var message: String?
    private(set) var savedID = UserDefaults.standard.string(forKey: deviceKey).flatMap(UUID.init(uuidString:))
    private var central: CBCentralManager?
    private var selectedID: UUID?
    private var reconnecting = false
    private var target: CBPeripheral?
    private var audio: CBCharacteristic?
    private let battery = Battery()
    var batteryPercent: Int? { state == .ready ? battery.percent : nil }
    private var timeoutToken: UInt64 = 0
    private var timeout: Task<Void, Never>?

    static func linkReady(stage: State, poweredOn: Bool, connected: Bool, notifying: Bool) -> Bool {
        stage == .ready && poweredOn && connected && notifying
    }

    private override init() {
        super.init()
        dictation.linkReady = { [weak self] in
            guard let self else { return false }
            return Self.linkReady(stage: self.state, poweredOn: self.central?.state == .poweredOn,
                                  connected: self.target?.state == .connected, notifying: self.audio?.isNotifying == true)
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(enteredBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(resume), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func enteredBackground() {
        RingReadout.shared.waitIfNeeded()
        dictation.enteredBackground()
        if central?.isScanning == true { central?.stopScan() }
        guard mayResume else { stop(); return }
        IdeaRingDelivery.shared.rememberHost()
        if state == .connecting && !reconnecting {
            reconnecting = true
            enter(.connecting)
        }
        if state == .scanning && central?.state == .poweredOn { stop(nil, retry: true) }
        if state == .disconnected { resume() }
    }

    @objc func resume() {
        if UIApplication.shared.applicationState == .active {
            RingReadout.shared.endWait()
            IdeaRingDelivery.shared.useLiveHost()
            backoff.resetBackgroundAttempts()
        }
        if state == .ready && UIApplication.shared.applicationState == .active {
            guard dictation.linkReady() else { stop("语音通道中断", retry: true); return }
            refreshBatteryIfNeeded()
            return
        }
        guard mayResume, state == .disconnected else { return }
        start(reconnecting: true)
    }

    func start() {
        guard state == .disconnected, UIApplication.shared.applicationState == .active else { return }
        if savedID != nil { UserDefaults.standard.removeObject(forKey: Self.pausedKey) }
        start(reconnecting: false)
    }

    private func start(reconnecting: Bool) {
        guard state == .disconnected else { return }
        cancelTimeout()
        self.reconnecting = reconnecting
        message = nil
        selectedID = savedID
        if selectedID != nil { prepareConnection() }
        else { openManager() }
    }

    private func openManager() {
        state = .scanning
        Self.log.notice("Opening central, known=\(self.selectedID != nil), reconnect=\(self.reconnecting)")
        var options: [String: Any] = [CBCentralManagerOptionShowPowerAlertKey: false]
        // Never restore a temporary discovery scan.
        if selectedID != nil { options[CBCentralManagerOptionRestoreIdentifierKey] = Self.restorationID }
        central = CBCentralManager(delegate: self, queue: .main, options: options)
    }

    func disconnect() {
        UserDefaults.standard.set(true, forKey: Self.pausedKey)
        stop()
    }

    func forget() {
        UserDefaults.standard.set(true, forKey: Self.pausedKey)
        savedID = nil
        UserDefaults.standard.removeObject(forKey: Self.deviceKey)
        stop()
    }

    private func stop(_ reason: String? = nil, error: Error? = nil, retry: Bool = false) {
        if let reason {
            let cause = error as NSError?
            Self.log.error("Stopped at \(self.state.rawValue, privacy: .public): \(reason, privacy: .public), \(cause?.domain ?? "none", privacy: .public) \(cause?.code ?? 0)")
        }
        if retry, mayResume, UIApplication.shared.applicationState != .active,
           let central, central.state == .poweredOn, let target, target.identifier == savedID {
            reconnecting = true
            if target.state != .disconnected {
                // GATT discovery or subscription failed. Reconnect from didDisconnect, not a timer.
                dictation.setConnected(false, interrupted: true)
                audio = nil
                battery.clear()
                enter(.connecting)
                central.cancelPeripheralConnection(target)
                return
            }
            if backoff.allowBackgroundConnect() {
                clearPeripherals(interrupted: true)
                connectResolved(target, on: central)
                return
            }
        }
        central?.delegate = nil
        if let central, central.state == .poweredOn {
            if central.isScanning { central.stopScan() }
            if let target { central.cancelPeripheralConnection(target) }
        }
        clearPeripherals(interrupted: retry)
        central = nil
        selectedID = nil
        state = .disconnected
        message = reason
        guard retry, savedID != nil, let delay = backoff.nextDelay(
            reconnecting: reconnecting, active: UIApplication.shared.applicationState == .active,
            paused: UserDefaults.standard.bool(forKey: Self.pausedKey)
        ) else { return }
        Self.log.notice("Scheduling foreground reconnect")
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            self?.resume()
        }
    }

    private func clearPeripherals(interrupted: Bool) {
        dictation.setConnected(false, interrupted: interrupted)
        cancelTimeout()
        target?.delegate = nil
        target = nil
        audio = nil
        battery.clear()
        devices = []
    }

    private func cancelTimeout() {
        timeoutToken &+= 1
        timeout?.cancel()
        timeout = nil
    }

    private func enter(_ step: State) {
        cancelTimeout()
        state = step
        Self.log.notice("Stage \(step.rawValue, privacy: .public)")
        guard let reason = step.timeoutMessage(reconnecting: reconnecting) else { return }
        let token = timeoutToken
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: step.timeoutDuration) } catch { return }
            guard let self, !Task.isCancelled, self.timeoutToken == token, self.state == step else { return }
            self.stop(reason, retry: true)
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard central === self.central, mayResume, let savedID,
              let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
              let peripheral = peripherals.first(where: { $0.identifier == savedID }) else { return }
        selectedID = savedID
        target = peripheral
        peripheral.delegate = self
        // This callback precedes didUpdateState. Wait for poweredOn before issuing GATT requests.
        if central.state == .poweredOn { resumePeripheral(peripheral, on: central) }
    }

    private func resumePeripheral(_ peripheral: CBPeripheral, on central: CBCentralManager) {
        let service = peripheral.services?.first { $0.isPrimary && $0.uuid == Self.serviceID }
        let channel = service.flatMap(Self.audioChannel)
        target = peripheral
        peripheral.delegate = self
        switch Self.restorationStep(state: peripheral.state, hasService: service != nil,
                                    hasAudio: channel != nil, notifying: channel?.isNotifying == true) {
        case .connect: connectResolved(peripheral, on: central)
        case .pending: enter(.connecting)
        case .services:
            enter(.services)
            peripheral.discoverServices([Self.serviceID])
        case .characteristics:
            guard let service else { return }
            enter(.characteristics)
            peripheral.discoverCharacteristics(nil, for: service)
        case .subscribe:
            guard let channel else { return }
            audio = channel
            enter(.subscribing)
            peripheral.setNotifyValue(true, for: channel)
        case .ready:
            audio = channel
            markReady(peripheral)
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        Self.log.notice("Central state \(central.state.rawValue)")
        guard central.state == .poweredOn else {
            if central.state == .unknown || central.state == .resetting {
                // CoreBluetooth invalidates peripheral instances below poweredOff.
                // Keep the manager and selection, then retrieve fresh objects on poweredOn.
                clearPeripherals(interrupted: true)
                state = .scanning
                return
            }
            if central.state == .poweredOff, savedID != nil {
                clearPeripherals(interrupted: true)
                state = .scanning
                reconnecting = true
                message = "蓝牙已关闭"
                return
            }
            stop(central.state == .unauthorized ? "请允许蓝牙访问" : "蓝牙不可用")
            return
        }
        guard state == .scanning else { return }
        message = nil
        if let target, target.identifier == selectedID {
            resumePeripheral(target, on: central)
        } else if let selectedID, let known = central.retrievePeripherals(withIdentifiers: [selectedID]).first {
            connectResolved(known, on: central)
        } else {
            guard Self.canScan(manual: !reconnecting, applicationState: UIApplication.shared.applicationState) else {
                stop("暂未找到已绑定戒指", retry: true)
                return
            }
            enter(.scanning)
            for device in central.retrieveConnectedPeripherals(withServices: [Self.serviceID, CBUUID(string: "1812")]) {
                consider(device, name: device.name, on: central)
                if state != .scanning { return }
            }
            // The advertisement can list only HID, without the private audio service.
            central.scanForPeripherals(withServices: nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === self.central, central.state == .poweredOn, state == .scanning else { return }
        consider(peripheral, name: advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name, on: central)
    }

    static func matchesDevice(id: UUID, name: String?, selectedID: UUID?) -> Bool {
        if let selectedID { return id == selectedID }
        return name?.caseInsensitiveCompare("ideaRing") == .orderedSame
    }

    private func consider(_ peripheral: CBPeripheral, name: String?, on central: CBCentralManager) {
        guard Self.matchesDevice(id: peripheral.identifier, name: name, selectedID: selectedID) else { return }
        if selectedID != nil {
            connectResolved(peripheral, on: central)
        } else if !devices.contains(where: { $0.identifier == peripheral.identifier }) {
            Self.log.notice("Candidate, from scan=\(central.isScanning)")
            devices.append(peripheral)
        }
    }

    func connect(_ device: CBPeripheral) {
        guard let central, central.state == .poweredOn, state == .scanning,
              devices.contains(where: { $0 === device }) else { return }
        selectedID = device.identifier
        central.stopScan()
        central.delegate = nil
        self.central = nil
        devices = []
        prepareConnection()
    }

    // Match ble_inspect: carry only the identifier across permission UI. Resolve and
    // connect synchronously from the powered-on callback of the new central.
    private func prepareConnection() {
        enter(.authorizing)
        guard SFSpeechRecognizer.authorizationStatus() == .notDetermined else {
            startAuthorizedConnection()
            return
        }
        guard UIApplication.shared.applicationState == .active else { stop("请允许语音识别"); return }
        let token = timeoutToken
        Task { [weak self] in
            if let speech = IOSCapabilityRegistry.capabilities.first(where: { $0.id == "ios.speech.recognition" }) {
                _ = await IOSSystemPermissionCoordinator().request(speech)
            }
            guard let self, self.timeoutToken == token, self.state == .authorizing else { return }
            self.startAuthorizedConnection()
        }
    }

    private func startAuthorizedConnection() {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            stop("请允许语音识别")
            return
        }
        openManager()
    }

    private func connectResolved(_ device: CBPeripheral, on central: CBCentralManager) {
        if central.isScanning { central.stopScan() }
        target = device
        device.delegate = self
        enter(.connecting)
        Self.log.notice("Connect id suffix=\(String(device.identifier.uuidString.suffix(4)), privacy: .public), state=\(device.state.rawValue)")
        central.connect(device)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === self.central, peripheral.identifier == selectedID, state == .connecting else { return }
        target = peripheral
        peripheral.delegate = self
        enter(.services)
        peripheral.discoverServices([Self.serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if central === self.central && peripheral === target { stop("连接失败", error: error, retry: true) }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard central === self.central, peripheral === target else { return }
        stop("连接中断", error: error, retry: true)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === target else { return }
        if state == .ready {
            guard error == nil, let service = Battery.service(in: peripheral.services) else { return }
            useBatteryLevel(in: service, on: peripheral, discoverIfMissing: true)
            return
        }
        guard state == .services else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.isPrimary && $0.uuid == Self.serviceID })
        else { stop("未找到语音服务", error: error, retry: true); return }
        enter(.characteristics)
        // Enumerate only the ring service, then select the exact audio UUID locally.
        peripheral.discoverCharacteristics(nil, for: service)
    }

    static func audioChannel(in service: CBService) -> CBCharacteristic? {
        guard service.isPrimary, service.uuid == serviceID else { return nil }
        let matches = service.characteristics?.filter { $0.uuid == audioID } ?? []
        guard matches.count == 1, let channel = matches.first,
              !channel.properties.intersection([.notify, .indicate]).isEmpty else { return nil }
        return channel
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === target else { return }
        if service.uuid == Battery.serviceID {
            if state == .ready && error == nil { useBatteryLevel(in: service, on: peripheral) }
            return
        }
        guard state == .characteristics else { return }
        guard error == nil, let channel = Self.audioChannel(in: service) else {
            stop("未找到语音通道", error: error, retry: true)
            return
        }
        audio = channel
        enter(.subscribing)
        peripheral.setNotifyValue(true, for: channel)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === target, characteristic === audio else { return }
        guard error == nil, characteristic.isNotifying else { stop("订阅失败", error: error, retry: true); return }
        markReady(peripheral)
    }

    private func markReady(_ peripheral: CBPeripheral) {
        savedID = peripheral.identifier
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.deviceKey)
        UserDefaults.standard.removeObject(forKey: Self.pausedKey)
        backoff = ReconnectBackoff()
        enter(.ready)
        reconnecting = true
        dictation.setConnected(dictation.linkReady())

        // Battery discovery is optional, including when restoring an existing audio subscription.
        if let service = Battery.service(in: peripheral.services) {
            useBatteryLevel(in: service, on: peripheral, discoverIfMissing: true)
        } else {
            peripheral.discoverServices([Battery.serviceID])
        }
    }

    private func useBatteryLevel(in service: CBService, on peripheral: CBPeripheral, discoverIfMissing: Bool = false) {
        guard let level = battery.select(in: service) else {
            if discoverIfMissing { peripheral.discoverCharacteristics([Battery.levelID], for: service) }
            return
        }
        refreshBatteryIfNeeded()
        if !level.isNotifying && !level.properties.intersection([.notify, .indicate]).isEmpty {
            peripheral.setNotifyValue(true, for: level)
        }
    }

    func refreshBatteryIfNeeded() {
        guard state == .ready, let target, target.state == .connected,
              let level = battery.channel, level.properties.contains(.read) else { return }
        target.readValue(for: level)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === target, state == .ready else { return }
        guard characteristic === audio else {
            battery.update(from: characteristic, error: error)
            return
        }
        guard error == nil, let data = characteristic.value else { stop("连接中断", error: error, retry: true); return }
        if battery.consumeRingLevel(data) { return }
        dictation.receive(IdeaRingFrame(data))
    }

    @MainActor @Observable final class Battery {
        static let serviceID = CBUUID(string: "180F")
        static let levelID = CBUUID(string: "2A19")
        @ObservationIgnored private(set) var channel: CBCharacteristic?
        private(set) var percent: Int?

        static func service(in services: [CBService]?) -> CBService? {
            services?.first { $0.uuid == serviceID }
        }

        static func parse(_ data: Data?) -> Int? {
            guard let data, data.count == 1, let byte = data.first, byte <= 100 else { return nil }
            return Int(byte)
        }

        // This firmware reports battery level on the same BAE80011 subscription as voice.
        func consumeRingLevel(_ data: Data) -> Bool {
            guard data.count == 5, data.starts(with: [0, 0x2A, 0x12, 0]),
                  let byte = data.last, byte <= 100 else { return false }
            let level = Int(byte)
            if percent != level {
                percent = level
                IdeaRingSession.log.info("Battery level \(level)%")
            }
            return true
        }

        func select(in service: CBService) -> CBCharacteristic? {
            guard service.uuid == Self.serviceID else { return nil }
            channel = service.characteristics?.first { $0.uuid == Self.levelID }
            return channel
        }

        func update(from characteristic: CBCharacteristic, error: Error?) {
            guard characteristic === channel else { return }
            let value = error == nil ? Self.parse(characteristic.value) : nil
            if percent != value { percent = value }
        }

        func clear() {
            if channel != nil { channel = nil }
            if percent != nil { percent = nil }
        }
    }
}

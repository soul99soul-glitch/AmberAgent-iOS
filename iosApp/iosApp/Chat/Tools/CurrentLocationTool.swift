@preconcurrency import CoreLocation
import Foundation
#if os(iOS)
import UIKit
@preconcurrency import Shared
typealias IOSCurrentLocationProvider = CurrentLocationProvider
#else
import AppKit
typealias DesktopLocationProvider = CurrentLocationProvider
#endif

enum LocationError: Error {
    case locationPermissionDenied, locationUnavailable, locationRequestInProgress, timeout
}

@MainActor
final class CurrentLocationProvider: NSObject, @preconcurrency CLLocationManagerDelegate {
    fileprivate let manager: CLLocationManager
    private var continuation: CheckedContinuation<CLLocation, Error>?
    private var timeout: Task<Void, Never>?
    private var requestingFix = false

    init(manager: CLLocationManager = CLLocationManager()) {
        self.manager = manager
        super.init()
        manager.delegate = self
    }

    func location(precise: Bool = false) async throws -> CLLocation {
        guard continuation == nil else { throw LocationError.locationRequestInProgress }
        manager.desiredAccuracy = precise ? kCLLocationAccuracyBest : kCLLocationAccuracyKilometer
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            if manager.authorizationStatus == .notDetermined {
                startTimeout(seconds: 30)
                manager.requestWhenInUseAuthorization()
            } else {
                locationManagerDidChangeAuthorization(manager)
            }
        }
    }

    private func startTimeout(seconds: Int) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.finish(.failure(LocationError.timeout))
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard continuation != nil else { return }
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            guard !requestingFix else { return }
            requestingFix = true
            startTimeout(seconds: 8)
            manager.requestLocation()
        case .denied, .restricted:
            finish(.failure(LocationError.locationPermissionDenied))
        case .notDetermined:
            break
        @unknown default:
            finish(.failure(LocationError.locationUnavailable))
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last, location.horizontalAccuracy >= 0, CLLocationCoordinate2DIsValid(location.coordinate) else {
            finish(.failure(LocationError.locationUnavailable))
            return
        }
        finish(.success(location))
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        finish(.failure(error))
    }

    private func finish(_ result: Result<CLLocation, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        timeout = nil
        requestingFix = false
        manager.stopUpdatingLocation()
        continuation.resume(with: result)
    }
}

enum CurrentLocationTool {
    static let name = "get_current_location"
    static let description = "读取当前设备位置，用于附近搜索、导航和打车。默认近似定位，精确上车点可请求 precise。"
    static let schema = """
    {"type":"object","properties":{
        "precision":{"type":"string","enum":["approximate","precise"],"default":"approximate"},
        "include_address":{"type":"boolean","default":true},
        "refresh":{"type":"boolean","default":false}
    },"additionalProperties":false}
    """
    #if os(iOS)
    static var declaration: Tool {
        let base = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
            toolId: name, version: "1", description: description, inputsJson: schema, effectClass: "pure")
        return Tool(name: base.name, description: base.description_, parameters: base.parameters,
                    systemPrompt: base.systemPrompt, needsApproval: false, allowsAutoApproval: true,
                    mandatoryApproval: false, execute: base.execute)
    }
    #endif

    struct Options: Decodable {
        var precision: String?
        var include_address: Bool?
        var refresh: Bool?

        static func parse(_ arguments: String) -> Self? {
            if arguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return Self() }
            guard let options = try? JSONDecoder().decode(Self.self, from: Data(arguments.utf8)),
                  ["approximate", "precise"].contains(options.precision ?? "approximate") else { return nil }
            return options
        }
    }

    struct Fix {
        let location: CLLocation
        let precise: Bool
        var address: [String: String]?
        var accuracyAuthorization: CLAccuracyAuthorization = .fullAccuracy

        func validPermission(_ status: CLAuthorizationStatus, accuracy: CLAccuracyAuthorization) -> Bool {
            switch status {
            case .authorizedAlways, .authorizedWhenInUse: accuracy == accuracyAuthorization
            default: false
            }
        }

        func usable(at now: Date, precise requested: Bool) -> Bool {
            (0...60).contains(now.timeIntervalSince(location.timestamp)) && (!requested || precise)
        }

        func output(precise requested: Bool, includeAddress: Bool, cached: Bool) -> String {
            let exact = precise && requested
            let coordinate = location.coordinate
            var result: [String: Any] = [
                "ok": true, "cached": cached, "coordinateSystem": "wgs84",
                "latitude": exact ? coordinate.latitude : (coordinate.latitude * 100).rounded() / 100,
                "longitude": exact ? coordinate.longitude : (coordinate.longitude * 100).rounded() / 100,
                "accuracyMeters": exact ? location.horizontalAccuracy : max(1000, location.horizontalAccuracy),
                "precision": exact ? "precise" : "approximate",
                "timestamp": location.timestamp.ISO8601Format()
            ]
            if includeAddress, let address {
                let fields = ["country", "province", "city", "district"] + (exact ? ["street"] : [])
                var parts = [String]()
                for field in fields {
                    guard let value = address[field], !value.isEmpty else { continue }
                    result[field] = value
                    if !parts.contains(value) { parts.append(value) }
                }
                if !parts.isEmpty { result["formattedAddress"] = parts.joined() }
            }
            return json(result)
        }
    }

    @MainActor private static var cache: Fix?
    @MainActor static func execute(_ arguments: String) async -> String {
        guard let options = Options.parse(arguments) else {
            return failure("unavailable", "请检查定位参数。")
        }
        #if os(iOS)
        let provider = IOSCurrentLocationProvider()
        #else
        let provider = DesktopLocationProvider()
        #endif
        let manager = provider.manager
        let enabled = await Task.detached { CLLocationManager.locationServicesEnabled() }.value
        guard enabled else {
            cache = nil
            return failure("location_services_disabled", "请在系统设置中开启定位服务。", "disabled")
        }
        #if os(iOS)
        guard let capability = IOSCapabilityRegistry.capabilities.first(where: { $0.id == "ios.location.when_in_use" }),
              await IOSSystemPermissionCoordinator().refreshStatus(for: capability).status != .missingUsageDescription else {
            return failure("unavailable", "当前版本无法请求定位权限。")
        }
        #endif
        if let previous = cache, !previous.validPermission(manager.authorizationStatus, accuracy: manager.accuracyAuthorization) {
            cache = nil
        }
        if manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted {
            return permissionFailure(manager.authorizationStatus)
        }
        guard foreground else { return failure("unavailable", "请将 Amber 切到前台后再试。") }
        let precise = options.precision == "precise" && manager.accuracyAuthorization == .fullAccuracy
        let address = options.include_address ?? true
        do {
            var fix: Fix
            let cached: Bool
            if options.refresh != true, manager.authorizationStatus != .notDetermined,
               let cache, cache.usable(at: Date(), precise: precise) {
                fix = cache
                cached = true
            } else {
                let location = try await provider.location(precise: options.precision == "precise")
                guard validSystemTimestamp(location.timestamp, now: Date()), foreground, !Task.isCancelled else {
                    return failure("unavailable", "暂时无法获取当前位置，请稍后重试。")
                }
                fix = Fix(location: location, precise: options.precision == "precise" &&
                          manager.accuracyAuthorization == .fullAccuracy && location.horizontalAccuracy <= 100,
                          accuracyAuthorization: manager.accuracyAuthorization)
                cached = false
            }
            if address && fix.address == nil {
                let geocoder = CLGeocoder()
                let timeout = Task {
                    try await Task.sleep(for: .seconds(2))
                    geocoder.cancelGeocode()
                }
                defer { timeout.cancel() }
                if let place = try? await geocoder.reverseGeocodeLocation(fix.location).first {
                    fix.address = ["country": place.country, "province": place.administrativeArea,
                                   "city": place.locality, "district": place.subLocality,
                                   "street": place.thoroughfare].compactMapValues { $0 }
                }
            }
            guard foreground, !Task.isCancelled else { return failure("unavailable", "请在前台重试。") }
            guard fix.validPermission(manager.authorizationStatus, accuracy: manager.accuracyAuthorization) else {
                cache = nil
                return permissionFailure(manager.authorizationStatus)
            }
            if fix.location.timestamp >= (cache?.location.timestamp ?? .distantPast) { cache = fix }
            let exact = options.precision == "precise" && manager.accuracyAuthorization == .fullAccuracy
            return fix.output(precise: exact, includeAddress: address, cached: cached)
        } catch LocationError.timeout {
            return failure("timeout", "定位超时，请到信号较好的地方重试。")
        } catch {
            return permissionFailure(manager.authorizationStatus)
        }
    }

    static func validSystemTimestamp(_ timestamp: Date, now: Date) -> Bool {
        (0...300).contains(now.timeIntervalSince(timestamp))
    }

    #if os(iOS)
    static func allowsLocation(in state: UIApplication.State) -> Bool { state != .background }
    #endif

    @MainActor private static var foreground: Bool {
        #if os(iOS)
        allowsLocation(in: UIApplication.shared.applicationState)
        #else
        NSApp?.activationPolicy() != .prohibited
        #endif
    }

    static func permissionFailure(_ status: CLAuthorizationStatus) -> String {
        switch status {
        case .restricted: failure("permission_restricted", "系统限制了定位访问，请检查隐私设置。", "restricted")
        case .denied: failure("permission_denied", "请在系统设置中允许 Amber 在使用期间访问位置。", "denied")
        case .notDetermined: failure("permission_denied", "请在 Amber 中允许使用期间定位。", "not_determined")
        default: failure("unavailable", "暂时无法获取当前位置，请稍后重试。")
        }
    }

    private static func failure(_ code: String, _ message: String, _ status: String? = nil) -> String {
        var result: [String: Any] = ["ok": false, "errorCode": code, "message": message]
        result["permissionStatus"] = status
        return json(result)
    }

    private static func json(_ value: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value) else {
            return #"{"ok":false,"errorCode":"unavailable","message":"无法读取定位结果。"}"#
        }
        return String(decoding: data, as: UTF8.self)
    }
}

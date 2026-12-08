import Foundation
import Observation

/// Centralized thermal state and Low Power Mode policy so non-critical background work
/// (memory consolidation/extraction, periodic device-context uploads) backs off cleanly
/// when the device is warm (`thermalState >= .fair`) or in Low Power Mode, protecting
/// core chat 120fps responsiveness and battery life.
@MainActor
@Observable
final class IOSThermalPowerPolicy {
    static let shared = IOSThermalPowerPolicy()

    private(set) var thermalState: ProcessInfo.ThermalState
    private(set) var isLowPowerModeEnabled: Bool

    @ObservationIgnored private var observerTokens: [NSObjectProtocol] = []

    init(
        thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
        isLowPowerModeEnabled: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled,
        observeSystemNotifications: Bool = true
    ) {
        self.thermalState = thermalState
        self.isLowPowerModeEnabled = isLowPowerModeEnabled
        if observeSystemNotifications {
            installObservers()
        }
    }

    var shouldDeferBackgroundWork: Bool {
        Self.shouldDeferBackgroundWork(
            thermalState: thermalState,
            isLowPowerModeEnabled: isLowPowerModeEnabled
        )
    }

    nonisolated static func shouldDeferBackgroundWork(
        thermalState: ProcessInfo.ThermalState,
        isLowPowerModeEnabled: Bool
    ) -> Bool {
        isLowPowerModeEnabled || thermalState.rawValue >= ProcessInfo.ThermalState.fair.rawValue
    }

    nonisolated static var currentShouldDeferBackgroundWork: Bool {
        shouldDeferBackgroundWork(
            thermalState: ProcessInfo.processInfo.thermalState,
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
    }

    func update(
        thermalState: ProcessInfo.ThermalState? = nil,
        isLowPowerModeEnabled: Bool? = nil
    ) {
        if let thermalState, self.thermalState != thermalState {
            self.thermalState = thermalState
        }
        if let isLowPowerModeEnabled, self.isLowPowerModeEnabled != isLowPowerModeEnabled {
            self.isLowPowerModeEnabled = isLowPowerModeEnabled
        }
    }

    private func installObservers() {
        let center = NotificationCenter.default
        let thermalToken = center.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let next = ProcessInfo.processInfo.thermalState
            Task { @MainActor [weak self] in
                self?.update(thermalState: next)
            }
        }
        let powerToken = center.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let next = ProcessInfo.processInfo.isLowPowerModeEnabled
            Task { @MainActor [weak self] in
                self?.update(isLowPowerModeEnabled: next)
            }
        }
        observerTokens = [thermalToken, powerToken]
    }
}

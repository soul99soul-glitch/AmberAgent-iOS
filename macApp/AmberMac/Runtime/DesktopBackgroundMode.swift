import AppKit
import Foundation
import Observation
import ServiceManagement

/// 「关闭窗口后继续在菜单栏运行」and「登录时启动」.
@MainActor @Observable final class DesktopBackgroundMode {
    /// nil = follow the default: on while any scheduled task is enabled.
    private(set) var keepRunningPreference: Bool?
    private(set) var launchAtLogin = false
    private(set) var loginRequiresApproval = false
    private(set) var loginItemMessage: String?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let hasScheduledWork: @MainActor () -> Bool

    private static let silentKey = "desktop.silent-launch"
    private(set) var silentLaunch: Bool
    let startsInBackground: Bool

    func setSilentLaunch(_ value: Bool) {
        silentLaunch = value
        defaults.set(value, forKey: Self.silentKey)
    }

    private static let keepRunningKey = "desktop.keep-running-in-menu-bar"

    init(defaults: UserDefaults = .standard,
         arguments: [String] = ProcessInfo.processInfo.arguments,
         environment: [String: String] = ProcessInfo.processInfo.environment,
         hasScheduledWork: @escaping @MainActor () -> Bool) {
        let preference = defaults.bool(forKey: Self.silentKey)
        silentLaunch = preference
        startsInBackground = !arguments.contains("--show-window") &&
            (preference || arguments.contains("--headless") || arguments.contains("--background") || environment["AMBER_HEADLESS"] == "1")
        isMenuBarOnly = startsInBackground
        self.defaults = defaults
        self.hasScheduledWork = hasScheduledWork
        keepRunningPreference = defaults.object(forKey: Self.keepRunningKey) as? Bool
        refreshLoginItem()
    }

    /// The main window was closed and the app went to the menu bar. Stays set until a window is shown again, so the
    /// app never quits on its own just because the last task finished or switched itself off.
    private(set) var isMenuBarOnly = false

    var keepRunningOnClose: Bool { keepRunningPreference ?? hasScheduledWork() }
    var keepsRunning: Bool { isMenuBarOnly || keepRunningOnClose }

    func setKeepsRunning(_ value: Bool) {
        keepRunningPreference = value
        defaults.set(value, forKey: Self.keepRunningKey)
    }

    func refreshLoginItem() {
        let status = SMAppService.mainApp.status
        launchAtLogin = status == .enabled
        loginRequiresApproval = status == .requiresApproval
        loginItemMessage = loginRequiresApproval ? "需要在「系统设置 › 通用 › 登录项」中允许 Amber。" : nil
    }

    func setLaunchAtLogin(_ value: Bool) {
        do {
            if value { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            refreshLoginItem()
        } catch {
            refreshLoginItem()
            loginItemMessage = (value ? "无法设为登录时启动：" : "无法取消登录时启动：") + error.localizedDescription
        }
    }

    /// No visible regular window left: drop the Dock icon but keep the menu bar item.
    func enterMenuBarOnly() {
        isMenuBarOnly = true
        if NSApp.activationPolicy() != .accessory { NSApp.setActivationPolicy(.accessory) }
    }

    func showDockIcon() {
        isMenuBarOnly = false
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        NSApp.activate(ignoringOtherApps: true)
    }
}

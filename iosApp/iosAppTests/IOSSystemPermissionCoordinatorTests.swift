import XCTest
@testable import iosApp
#if canImport(HealthKit)
import HealthKit
#endif
#if canImport(WorkoutKit)
import WorkoutKit
#endif

@MainActor
final class IOSSystemPermissionCoordinatorTests: XCTestCase {
    func testStableHealthCapabilityPassesEntitlementPreflight() async throws {
        let coordinator = IOSSystemPermissionCoordinator()
        let health = try capability("ios.health.read")

        let result = await coordinator.refreshStatus(for: health)

        XCTAssertNotEqual(result.status, .requiresEntitlement)
        XCTAssertFalse(result.message.contains("Requires entitlement"))
    }

    #if canImport(HealthKit)
    func testHealthRequestCompletionDoesNotClaimReadAccess() throws {
        let health = try capability("ios.health.read")
        let status = IOSSystemPermissionCoordinator.healthReadPermissionStatus(for: .unnecessary)
        XCTAssertEqual(status, .authorizationRequested)
        XCTAssertFalse(IOSSystemPermissionCoordinator.canRequestInApp(for: health, systemStatus: status))
        XCTAssertEqual(IOSSystemPermissionCoordinator.healthReadPermissionStatus(for: .shouldRequest), .notDetermined)
    }
    #endif

    func testExtensionOnlyCapabilityReportsRequiresExtensionTarget() async throws {
        let coordinator = IOSSystemPermissionCoordinator()
        let callDirectory = try capability("ios.call_directory")

        let result = await coordinator.refreshStatus(for: callDirectory)

        XCTAssertEqual(result.status, .requiresExtensionTarget)
        XCTAssertTrue(result.message.contains("Call Directory Extension"))
    }

    func testUnsupportedCapabilityReportsUnavailableOnDevice() async throws {
        let coordinator = IOSSystemPermissionCoordinator()
        let smsRead = try capability("android.sms.read")

        let result = await coordinator.refreshStatus(for: smsRead)

        XCTAssertEqual(result.status, .unavailableOnDevice)
    }

    func testDirectPermissionWithUsageDescriptionDoesNotReportMissingInfoPlist() async throws {
        let coordinator = IOSSystemPermissionCoordinator()
        let camera = try capability("ios.camera.capture")

        let result = await coordinator.refreshStatus(for: camera)

        XCTAssertNotEqual(result.status, .missingUsageDescription)
    }

    func testNotificationRefreshReadsSettingsWithoutRequestingAuthorization() async throws {
        let coordinator = IOSSystemPermissionCoordinator()
        let notifications = try capability("ios.notifications.alerts")

        let result = await coordinator.refreshStatus(for: notifications)

        XCTAssertEqual(result.capabilityId, notifications.id)
        XCTAssertNotEqual(result.status, .unknown)
        XCTAssertEqual(coordinator.cachedStatus(for: notifications), result)
    }

    func testWorkoutSchedulerReportsUnavailableWithoutSupportedWatch() async throws {
        #if canImport(WorkoutKit)
        guard #available(iOS 17.0, *), !WorkoutScheduler.isSupported else { return }
        let coordinator = IOSSystemPermissionCoordinator()
        let workout = try capability("ios.workoutkit.scheduler")

        let result = await coordinator.refreshStatus(for: workout)

        XCTAssertEqual(result.status, .unavailableOnDevice)
        #endif
    }

    func testConfiguredEntitlementsMatchSourceEntitlements() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let entitlementsURL = projectRoot.appendingPathComponent("iosApp/AmberAgent.entitlements")
        let experimentalEntitlementsURL = projectRoot.appendingPathComponent("iosApp/AmberAgentExperimental.entitlements")
        let infoPlistURL = projectRoot.appendingPathComponent("iosApp/Info.plist")

        let entitlements = try plistDictionary(at: entitlementsURL)
        let experimentalEntitlements = try plistDictionary(at: experimentalEntitlementsURL)
        let infoPlist = try plistDictionary(at: infoPlistURL)
        let configured = try XCTUnwrap(
            infoPlist["AmberAgentConfiguredEntitlements"] as? [String],
            "AmberAgentConfiguredEntitlements must be an array of strings"
        )

        XCTAssertEqual(Set(entitlements.keys), Set(configured))
        let experimentalConfigured = try XCTUnwrap(
            infoPlist["AmberAgentExperimentalConfiguredEntitlements"] as? [String],
            "AmberAgentExperimentalConfiguredEntitlements must be an array of strings"
        )
        XCTAssertEqual(Set(experimentalEntitlements.keys), Set(experimentalConfigured))
    }

    private func capability(_ id: String) throws -> IOSPlatformCapability {
        try XCTUnwrap(IOSCapabilityRegistry.capabilities.first { $0.id == id })
    }

    private func plistDictionary(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        )
    }
}

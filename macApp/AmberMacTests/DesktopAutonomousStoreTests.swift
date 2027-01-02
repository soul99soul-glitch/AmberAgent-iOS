#if !AMBER_MAC_PREVIEW && canImport(Shared)
import XCTest
@preconcurrency import Shared
@testable import AmberMac

@MainActor final class DesktopAutonomousStoreTests: XCTestCase {
    func testReservationFailureSendsNothing() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.host.store.write = { data, url in
            let state = try JSONDecoder().decode(AutonomyState.self, from: data)
            if state.activeRun?.rounds.isEmpty == false { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: .atomic)
        }
        await f.enable()
        XCTAssertTrue(f.model.requests.isEmpty)
        XCTAssertNotNil(f.host.store.error)
        await f.restart()
        await f.tick()
        XCTAssertEqual(f.host.store.state.last?.reason, "unknown")
        XCTAssertTrue(f.model.requests.isEmpty)
    }

    func testUnansweredRequestConsumesBudgetOnceEvenAfterClockRollback() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(.failure("offline"))
        await f.enable()
        let spent = f.host.store.state.tokens
        XCTAssertGreaterThan(spent, 0)
        for _ in 0..<5 { f.scheduler.tick() }
        await f.restart()
        await f.tick(-86400)
        XCTAssertEqual(f.host.store.state.tokens, spent)
        XCTAssertEqual(f.model.requests.count, 1)
        try f.verifyQuiet()
    }

    func testSingleClaimPrepayRefundAndLateSettlement() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        let store = f.host.store
        let now = f.now.autonomyMillis
        try store.enable(.init(identityId:"fixture",owner:f.owner,destination:"fixture"), context:"v", now:now)
        let run = try XCTUnwrap(store.claim(now: now, calendar: f.calendar))
        XCTAssertNil(try store.claim(now: now, calendar: f.calendar))
        try store.update { $0.locks = ["cooldownMinutes": 30] }
        try store.reserve(run,index:1,digest:"one",now:now)
        XCTAssertThrowsError(try store.reserve(run,index:1,digest:"one",now:now))
        try store.dispatch(run,digest:"one",upperBound:3500,now:now)
        try store.reserve(run,index:2,digest:"two",now:now)
        try store.control(.disable, now:now)
        XCTAssertEqual(store.state.tokens,3500)
        try store.settle(run,index:1,usage:313,reasoning:true)
        try store.settle(run,index:1,usage:2,reasoning:true)
        XCTAssertEqual(store.state.tokens,313)
        XCTAssertTrue(store.state.last?.rounds.first?.reasoningUnknown == true)
        try store.enable(.init(identityId:"fixture",owner:f.owner,destination:"fixture"), context:"v2", now:now)
        XCTAssertNil(try store.claim(now:now,calendar:f.calendar))
        try store.update { $0.budget.dailyRuns = 1; $0.locks = ["dailyRuns": 1] }
        XCTAssertNil(try store.claim(now:now+3600000,calendar:f.calendar))
        let tomorrow = now + 86_400_000
        let next = try XCTUnwrap(store.claim(now:tomorrow,calendar:f.calendar))
        try store.reserve(next,index:1,digest:"next",now:tomorrow)
        XCTAssertEqual(store.state.runs,1)
        XCTAssertEqual(store.state.tokens,64000)
    }

    func testQuietSleepPauseExpiryAndLegacyReader() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.restraint = .init()
        f.restraint?.zoneId = "GMT"
        f.now.addTimeInterval(13 * 3600)
        await f.enable()
        XCTAssertTrue(f.model.requests.isEmpty)
        f.host.suspend()
        await f.tick(10 * 3600)
        XCTAssertTrue(f.model.requests.isEmpty)
        f.host.wake()
        f.scheduler.isPaused = true
        await f.tick()
        XCTAssertTrue(f.model.requests.isEmpty)
        f.model.enqueue(f.create())
        f.scheduler.isPaused = false
        await f.tick()
        XCTAssertEqual(f.model.requests.count, 1)
        XCTAssertEqual(f.host.store.state.intents.first?.status, .pending)
        await f.host.control(.disable)
        XCTAssertTrue(f.host.store.state.intents.first?.frozen == true)
        await f.tick(30 * 86400)
        XCTAssertEqual(f.host.store.state.intents.first?.status, .expired)
        let old = try await DesktopScheduleStore(directory: f.directory).load()
        XCTAssertTrue(old.tasks.isEmpty && old.unreadable.isEmpty)
        try f.verifyQuiet()
    }

    func testPairedColdStartWaitsForQuietHoursBeforeSchedulingOrContact() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        let w = f.workspace
        let defaults = w.settings.defaults
        let connection = DesktopCloudConnection(gatewayId: "fixture", name: "fixture", addrs: ["example.invalid"],
            port: 47821, fingerprint: "fixture", deviceId: "mac")
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        let tokens = DesktopCloudSelfTests.MemoryTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "fixture")
        w.cloudSelf = DesktopCloudSelfStore(settings: w.settings, searchSettings: w.searchSettings, defaults: defaults, tokens: tokens)
        XCTAssertNotNil(w.cloudSelf?.connection)
        XCTAssertNil(w.cloudSelf?.proactiveSummary)
        f.now.addTimeInterval(13 * 3600)
        f.model.enqueue(.text(#"{"result":"contact","summary":"晚安"}"#))
        await f.enable()
        f.host.setGrant(.contact, allowed: true)
        await f.tick()
        XCTAssertNil(f.host.nextDate)
        XCTAssertTrue(f.model.requests.isEmpty)
        XCTAssertTrue(w.agentNotes.listActive().isEmpty)
        f.restraint = .init()
        f.restraint?.quietHoursEnabled = false
        f.host.reconcile()
        await f.tick()
        XCTAssertEqual(f.model.requests.count, 1)
        XCTAssertEqual(w.agentNotes.listActive().count, 1)
    }

    func testConfiguredQuietHoursControlBothSchedulingAndContact() async throws {
        for enabled in [false, true] {
            let f = try await AutonomyFixture()
            defer { f.cleanup() }
            f.restraint = .init()
            f.restraint?.quietHoursEnabled = enabled
            f.restraint?.quietHoursStart = "02:00"
            f.restraint?.quietHoursEnd = "09:00"
            f.restraint?.zoneId = "GMT"
            f.now.addTimeInterval(13 * 3600)
            f.model.enqueue(.idle, .text(#"{"result":"contact","summary":"晚安"}"#))
            await f.enable()
            XCTAssertEqual(f.model.requests.count, 1)
            f.host.setGrant(.contact, allowed: true)
            try f.host.store.update { $0.nextWindow = f.now.autonomyMillis }
            await f.tick()
            XCTAssertEqual(f.workspace.agentNotes.listActive().count, 1)
            f.now.addTimeInterval(4 * 3600)
            try f.host.store.update { $0.nextWindow = f.now.autonomyMillis }
            if !enabled { f.model.enqueue(.idle) }
            await f.tick()
            XCTAssertEqual(f.model.requests.count, enabled ? 2 : 3)
            if enabled {
                XCTAssertEqual(f.calendar.component(.hour, from: try XCTUnwrap(f.host.nextDate)), 9)
            }
        }
    }

    func testFrozenIntentsRespectEarlierLockAndDeletedSourcesOnReopen() async throws {
        for deleted in [false, true] {
            let f = try await AutonomyFixture([DesktopMessage(role: .user, text: "原始事实")])
            defer { f.cleanup() }
            f.model.enqueue(.tool("history_search", #"{"query":"事实"}"#), f.create())
            await f.enable()
            f.host.setLimit("retentionDays", value: 1)
            await f.host.control(.disable)
            if deleted {
                f.workspace.conversations[0].messages = []
                f.workspace.persist(f.workspace.conversations[0])
                await f.workspace.persistence?.value
                XCTAssertEqual(f.host.store.state.intents.first?.status, .expired)
                XCTAssertEqual(f.host.store.state.intents.first?.summary, "")
            } else {
                f.now.addTimeInterval(86400)
            }
            await f.restart()
            let panel = await f.host.panel()
            XCTAssertTrue(panel.intents.isEmpty)
            let intent = try XCTUnwrap(f.host.store.state.intents.first)
            XCTAssertEqual(intent.status, .expired)
            XCTAssertTrue(intent.summary.isEmpty && intent.sourceRefs.isEmpty)
            XCTAssertEqual(f.model.requests.count, 2)
        }
    }

    func testPausedSchedulerConsumesExpiryWithoutStartingAnotherRun() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(f.create())
        await f.enable()
        f.host.setLimit("retentionDays", value: 1)
        f.scheduler.isPaused = true
        await f.tick(86400)
        XCTAssertEqual(f.host.store.state.intents.first?.status, .expired)
        XCTAssertNil(f.host.nextDate)
        XCTAssertEqual(f.model.requests.count, 1)
    }

    func testCorruptionAndFutureVersionPreserveOriginalBytes() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        let url = f.directory.appendingPathComponent("autonomy/state-v1.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var future = AutonomyState()
        future.schemaVersion = 2
        for data in [Data("invalid".utf8), try JSONEncoder().encode(future)] {
            try data.write(to: url)
            await f.restart()
            await f.enable()
            XCTAssertNotNil(f.host.store.error)
            XCTAssertEqual(try Data(contentsOf: url), data)
            XCTAssertTrue(f.model.requests.isEmpty)
        }
    }

    func testLatePreviousDayUsageCannotRefundTodaysReservation() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        let store = f.host.store
        let binding = AutonomyBinding(identityId:"fixture",owner:f.owner,destination:"fixture")
        let day = f.now.autonomyMillis
        try store.enable(binding, context:"a", now:day)
        let old = try XCTUnwrap(store.claim(now:day, calendar:f.calendar))
        try store.reserve(old,index:1,digest:"yesterday",now:day)
        try store.dispatch(old,digest:"yesterday",upperBound:3800,now:day)
        try store.control(.disable, now:day)
        let nextDay = day + 86_400_000
        try store.enable(binding, context:"b", now:nextDay)
        let current = try XCTUnwrap(store.claim(now:nextDay,calendar:f.calendar))
        try store.reserve(current,index:1,digest:"today",now:nextDay)
        try store.settle(old,index:1,usage:151,reasoning:false)
        XCTAssertEqual(store.state.tokens, 64000)
        XCTAssertEqual(store.state.last?.tokens, 151)
        XCTAssertEqual(store.state.activeRun?.run, current)
    }
}
#endif

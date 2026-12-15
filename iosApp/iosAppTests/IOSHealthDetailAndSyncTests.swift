import XCTest
@testable import iosApp

@MainActor
final class IOSHealthDetailAndSyncTests: XCTestCase {
    private var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private let fixedNow = Date(timeIntervalSince1970: 1_797_336_000) // 2026-12-15T12:00:00Z

    func testAbsoluteWristTemperatureSurvivesSyncWithoutInventingADelta() throws {
        let metrics = IOSHealthHeartVitalsDailyMetrics(sleepingWristTempC: 35.42)
        XCTAssertFalse(metrics.isEmpty)
        XCTAssertNil(metrics.sleepingWristTempDeltaC)
        let sample = IOSHealthTimestampValue(timestampIso: "2026-12-15T01:00:00Z", value: 35.42, sourceName: nil)
        let vitals = IOSHealthVitalsDetailPayload(
            bloodOxygen: [], respiratoryRate: [], sleepingWristTempC: [sample], sleepingWristTempDelta: [],
            bloodPressure: [], bloodGlucose: [], vo2Max: [], restingHeartRate: [], walkingHeartRate: []
        )
        let response = IOSHealthDetailQueryResponse(
            domain: .vitals, startDate: "2026-12-15", endDate: "2026-12-15", capturedAtEpochMs: 1,
            sleepStages: nil, heartRateSeries: nil, hrvSeries: nil, workoutsDetail: nil,
            vitals: vitals, bodyComposition: nil, nutrition: nil, activityHourly: nil
        )
        let shard = try XCTUnwrap(IOSDefaultHealthSyncDataSource.nonEmptyShard(date: response.startDate, response: response))
        let decoded = try JSONDecoder().decode(IOSHealthVitalsDetailPayload.self, from: JSONEncoder().encode(shard.payload))
        XCTAssertEqual(decoded.sleepingWristTempC, [sample])
        XCTAssertTrue(decoded.sleepingWristTempDelta.isEmpty)
    }

    func testSleepStagesAggregationComputesBreakdownAndBedWakeBounds() {
        let base = ISO8601DateFormatter().date(from: "2026-12-14T23:00:00Z")!
        let segments: [IOSHealthAggregation.RawSleepSegmentInput] = [
            .init(stage: .inBed, startDate: base, endDate: base.addingTimeInterval(30 * 60), sourceName: "Apple Watch"),
            .init(stage: .core, startDate: base.addingTimeInterval(30 * 60), endDate: base.addingTimeInterval(150 * 60), sourceName: "Apple Watch"),
            .init(stage: .deep, startDate: base.addingTimeInterval(150 * 60), endDate: base.addingTimeInterval(240 * 60), sourceName: "Apple Watch"),
            .init(stage: .awake, startDate: base.addingTimeInterval(240 * 60), endDate: base.addingTimeInterval(255 * 60), sourceName: "Apple Watch"),
            .init(stage: .rem, startDate: base.addingTimeInterval(255 * 60), endDate: base.addingTimeInterval(345 * 60), sourceName: "Apple Watch"),
        ]

        let payload = IOSHealthAggregation.aggregateSleepStages(segments: segments, timeZone: TimeZone(secondsFromGMT: 0)!)

        XCTAssertEqual(payload.segments.count, 5)
        XCTAssertEqual(payload.totals.coreMinutes, 120)
        XCTAssertEqual(payload.totals.deepMinutes, 90)
        XCTAssertEqual(payload.totals.remMinutes, 90)
        XCTAssertEqual(payload.totals.awakeMinutes, 15)
        XCTAssertEqual(payload.totals.inBedMinutes, 30)
        XCTAssertEqual(payload.totals.totalAsleepMinutes, 300)
        XCTAssertEqual(payload.totals.bedtimeIso, "2026-12-14T23:00:00Z")
        XCTAssertEqual(payload.totals.wakeTimeIso, "2026-12-15T04:45:00Z")
    }

    func testHeartRateBucketingComputesMinAvgMaxAndCount() {
        let start = ISO8601DateFormatter().date(from: "2026-12-15T08:00:00Z")!
        let samples: [IOSHealthAggregation.RawHeartRateSampleInput] = [
            .init(date: start.addingTimeInterval(60), bpm: 120),
            .init(date: start.addingTimeInterval(300), bpm: 150),
            .init(date: start.addingTimeInterval(600), bpm: 135),
            .init(date: start.addingTimeInterval(1000), bpm: 162),
        ]

        let payload = IOSHealthAggregation.bucketHeartRateSamples(
            samples: samples,
            bucketMinutes: 15,
            timeZone: TimeZone(secondsFromGMT: 0)!
        )

        XCTAssertEqual(payload.bucketMinutes, 15)
        XCTAssertEqual(payload.buckets.count, 2)
        XCTAssertEqual(payload.buckets[0].minBpm, 120)
        XCTAssertEqual(payload.buckets[0].maxBpm, 150)
        XCTAssertEqual(payload.buckets[0].avgBpm, 135)
        XCTAssertEqual(payload.buckets[0].sampleCount, 3)
        XCTAssertEqual(payload.buckets[1].avgBpm, 162)
        XCTAssertEqual(payload.buckets[1].sampleCount, 1)
    }

    func testPaceAndDateRangeParsingAndValidation() {
        XCTAssertEqual(IOSHealthAggregation.computePaceSecPerKm(durationSeconds: 1800, distanceKm: 5.0), 360)
        XCTAssertNil(IOSHealthAggregation.computePaceSecPerKm(durationSeconds: 1800, distanceKm: 0))

        let validRange = IOSHealthAggregation.resolveRange(
            days: nil,
            startDateString: "2026-12-01",
            endDateString: "2026-12-05",
            defaultDays: 7,
            maxDays: 31,
            now: fixedNow,
            calendar: utcCalendar
        )
        XCTAssertEqual(validRange?.dates.count, 5)
        XCTAssertEqual(validRange?.startDateString, "2026-12-01")
        XCTAssertEqual(validRange?.endDateString, "2026-12-05")

        XCTAssertNil(IOSHealthAggregation.resolveRange(
            days: nil,
            startDateString: "2026-12-10",
            endDateString: "2026-12-01",
            defaultDays: 7,
            maxDays: 31,
            now: fixedNow,
            calendar: utcCalendar
        ))
        XCTAssertNil(IOSHealthAggregation.parseDayString("2026-02-30", calendar: utcCalendar))
    }

    func testHealthDetailToolExecutorSerializesWorkoutAndRejectsInvalidInputs() async throws {
        let double = HealthDetailServiceDouble(
            response: IOSHealthDetailQueryResponse(
                domain: .workoutsDetail,
                startDate: "2026-12-15",
                endDate: "2026-12-15",
                capturedAtEpochMs: 1_797_336_000_000,
                sleepStages: nil,
                heartRateSeries: nil,
                hrvSeries: nil,
                workoutsDetail: IOSHealthWorkoutsDetailPayload(workouts: [
                    IOSHealthWorkoutDetailRecord(
                        id: "w-1",
                        activity: "running",
                        startedAtIso: "2026-12-15T07:00:00Z",
                        endedAtIso: "2026-12-15T07:30:00Z",
                        durationMinutes: 30,
                        energyKcal: 310,
                        distanceKm: 5.0,
                        avgHeartRateBpm: 152,
                        maxHeartRateBpm: 171,
                        minHeartRateBpm: 120,
                        avgPaceSecPerKm: 360,
                        elevationAscendedM: 35,
                        indoor: false,
                        sourceName: "Apple Watch",
                        metadata: ["HKWeatherTemperature": "12 degC"]
                    )
                ]),
                vitals: nil,
                bodyComposition: nil,
                nutrition: nil,
                activityHourly: nil
            )
        )

        let badDomain = await IOSHealthDetailToolExecutor.execute(
            input: #"{"domain":"bogus_domain"}"#,
            service: double,
            now: fixedNow,
            calendar: utcCalendar
        )
        XCTAssertTrue(badDomain.contains(#""ok":false"#))
        XCTAssertEqual(double.authCalls, 0)

        let badArg = await IOSHealthDetailToolExecutor.execute(
            input: #"{"domain":"sleep_stages","raw_sql":true}"#,
            service: double,
            now: fixedNow,
            calendar: utcCalendar
        )
        XCTAssertTrue(badArg.contains(#""ok":false"#))
        XCTAssertEqual(double.authCalls, 0)

        let output = await IOSHealthDetailToolExecutor.execute(
            input: #"{"domain":"workouts_detail","date":"2026-12-15","workout_id":"w-1"}"#,
            service: double,
            now: fixedNow,
            calendar: utcCalendar
        )
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        XCTAssertEqual(obj["ok"] as? Bool, true)
        XCTAssertEqual(obj["tool"] as? String, "health_detail_read")
        XCTAssertEqual(double.authCalls, 1)
        XCTAssertEqual(double.lastRequest?.workoutId, "w-1")
        let workoutsDetail = try XCTUnwrap(obj["workoutsDetail"] as? [String: Any])
        let workouts = try XCTUnwrap(workoutsDetail["workouts"] as? [[String: Any]])
        XCTAssertEqual(workouts.first?["avgHeartRateBpm"] as? Double, 152)
        XCTAssertEqual(workouts.first?["avgPaceSecPerKm"] as? Double, 360)
    }

    func testHealthSummaryToolSupportsCustomDateRangeAndFullCategoryPayload() async throws {
        let fullDay = IOSHealthFullDailySummary(
            date: "2026-12-15",
            capturedAtEpochMs: 1_797_336_000_000,
            timezone: "UTC",
            activity: IOSHealthActivityDailyMetrics(steps: 9_100, distanceWalkingRunningKm: 6.5, flightsClimbed: 10, activeEnergyKcal: 420),
            heartAndVitals: IOSHealthHeartVitalsDailyMetrics(restingHeartRateBpm: 55, hrvSdnnMs: 58, bloodOxygenPct: 98.5),
            sleep: IOSHealthSleepDailyMetrics(totalAsleepMinutes: 450, remMinutes: 95, coreMinutes: 260, deepMinutes: 95),
            bodyAndLifestyle: IOSHealthBodyLifestyleDailyMetrics(bodyMassKg: 68.2, waterMl: 1800, proteinGrams: 110),
            workouts: nil
        )
        let double = FullHealthSummaryServiceDouble(summary: IOSHealthAgentSummary(
            days: [IOSHealthAgentDailySummary(
                date: fixedNow,
                steps: 9_100,
                activeEnergyKilocalories: 420,
                exerciseMinutes: 40,
                sleepHours: 7.5,
                fullSummary: fullDay
            )],
            workouts: []
        ))

        let badDate = await IOSHealthAgentToolExecutor.execute(
            input: #"{"start_date":"2026-12-20","end_date":"2026-12-10"}"#,
            service: double,
            now: fixedNow,
            calendar: utcCalendar
        )
        XCTAssertTrue(badDate.contains(#""ok":false"#))
        XCTAssertEqual(double.authCalls, 0)

        let ok = await IOSHealthAgentToolExecutor.execute(
            input: #"{"start_date":"2026-12-10","end_date":"2026-12-15","include_workouts":false}"#,
            service: double,
            now: fixedNow,
            calendar: utcCalendar
        )
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(ok.utf8)) as? [String: Any])
        XCTAssertEqual(obj["ok"] as? Bool, true)
        XCTAssertEqual(double.lastStartDate, "2026-12-10")
        XCTAssertEqual(double.lastEndDate, "2026-12-15")
        let days = try XCTUnwrap(obj["days"] as? [[String: Any]])
        let first = try XCTUnwrap(days.first)
        XCTAssertNotNil(first["heart_and_vitals"])
        XCTAssertNotNil(first["sleep"])
        XCTAssertNotNil(first["body_and_lifestyle"])
    }

    func testHealthSyncSwitchDefaultsOffAndNeverUploadsWhenDisabled() async {
        let suiteName = "health-sync-off-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = IOSHealthSyncPreferenceStore(defaults: defaults)
        let dataSource = HealthSyncDataSourceDouble()
        let transport = HealthSyncTransportDouble()
        var mirroredConsent: Bool?

        let now = fixedNow
        let sync = IOSHealthSyncService(
            preferences: prefs,
            dataSource: dataSource,
            transportProvider: { transport },
            deviceInfoProvider: { .init(deviceId: "dev-1", deviceName: "iPhone", platform: "ios", appVersion: "1.0") },
            onConsentMirror: { mirroredConsent = $0 },
            nowProvider: { now },
            calendar: utcCalendar
        )

        XCTAssertFalse(sync.isSyncEnabled)
        XCTAssertEqual(mirroredConsent, false)

        let manual = await sync.syncNow(forceFull: true)
        let fg = await sync.syncIfNeeded(trigger: .foreground)
        let obs = await sync.syncIfNeeded(trigger: .observer)

        XCTAssertEqual(manual, .disabled)
        XCTAssertEqual(fg, .disabled)
        XCTAssertEqual(obs, .disabled)
        XCTAssertEqual(dataSource.summaryCalls, 0)
        XCTAssertEqual(dataSource.detailCalls, 0)
        XCTAssertEqual(transport.uploadedRequests.count, 0)
    }

    func testHealthSyncUploadsIncrementallyWhenOptedInAndDeduplicatesUnchangedShards() async {
        let suiteName = "health-sync-on-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = IOSHealthSyncPreferenceStore(defaults: defaults)
        let dataSource = HealthSyncDataSourceDouble()
        dataSource.summaries = [
            IOSHealthFullDailySummary(
                date: "2026-12-15",
                capturedAtEpochMs: 1_797_336_000_000,
                timezone: "UTC",
                activity: IOSHealthActivityDailyMetrics(steps: 8500),
                heartAndVitals: nil,
                sleep: nil,
                bodyAndLifestyle: nil,
                workouts: nil
            )
        ]
        dataSource.details = [
            IOSHealthSyncDetailShard(
                date: "2026-12-15",
                domain: IOSHealthDetailDomain.sleepStages.rawValue,
                capturedAtEpochMs: 1_797_336_000_000,
                payload: .sleepStages(IOSHealthSleepStagesPayload(
                    segments: [IOSHealthSleepSegment(stage: .deep, startIso: "2026-12-15T01:00:00Z", endIso: "2026-12-15T02:00:00Z", durationMinutes: 60, sourceName: "Apple Watch")],
                    totals: IOSHealthSleepDailyMetrics(totalAsleepMinutes: 60, deepMinutes: 60)
                ))
            )
        ]
        let transport = HealthSyncTransportDouble()
        var mirroredConsent: Bool?
        var deviceID = "dev-1"

        let now = fixedNow
        let sync = IOSHealthSyncService(
            preferences: prefs,
            dataSource: dataSource,
            transportProvider: { transport },
            deviceInfoProvider: { .init(deviceId: deviceID, deviceName: "iPhone", platform: "ios", appVersion: "1.0") },
            onConsentMirror: { mirroredConsent = $0 },
            nowProvider: { now },
            calendar: utcCalendar
        )

        sync.setSyncEnabled(true, triggerInitialSync: false)
        XCTAssertTrue(sync.isSyncEnabled)
        XCTAssertEqual(mirroredConsent, true)

        let first = await sync.syncNow(forceFull: false)
        XCTAssertEqual(first, .synced(summaries: 1, details: 1))
        XCTAssertEqual(transport.uploadedRequests.count, 1)
        XCTAssertEqual(dataSource.lastSummaryDatesCount, 90)
        XCTAssertEqual(dataSource.lastDetailDatesCount, 30)

        // Second sync with unchanged payloads skips redundant upload
        let second = await sync.syncNow(forceFull: false)
        XCTAssertEqual(second, .unchanged)
        XCTAssertEqual(transport.uploadedRequests.count, 1)

        // A new pairing has no shards, even if every local sample is unchanged.
        deviceID = "dev-2"
        let repaired = await sync.syncNow(forceFull: false)
        XCTAssertEqual(repaired, .synced(summaries: 1, details: 1))
        XCTAssertEqual(transport.uploadedRequests.last?.sourceDevice.deviceId, "dev-2")

        // Turning off blocks future syncs and clears mirrored consent
        sync.setSyncEnabled(false, triggerInitialSync: false)
        XCTAssertEqual(mirroredConsent, false)
        let afterOff = await sync.syncNow(forceFull: true)
        XCTAssertEqual(afterOff, .disabled)
        XCTAssertEqual(transport.uploadedRequests.count, 2)
    }
}

@MainActor
private final class HealthDetailServiceDouble: IOSHealthDetailProviding {
    let response: IOSHealthDetailQueryResponse
    private(set) var authCalls = 0
    private(set) var lastRequest: IOSHealthDetailQueryRequest?

    init(response: IOSHealthDetailQueryResponse) {
        self.response = response
    }

    func requestAuthorization() async throws {
        authCalls += 1
    }

    func loadDetail(request: IOSHealthDetailQueryRequest, calendar: Calendar) async throws -> IOSHealthDetailQueryResponse {
        lastRequest = request
        return response
    }
}

@MainActor
private final class FullHealthSummaryServiceDouble: IOSHealthAgentSummaryProviding {
    let summary: IOSHealthAgentSummary
    private(set) var authCalls = 0
    private(set) var lastStartDate: String?
    private(set) var lastEndDate: String?

    init(summary: IOSHealthAgentSummary) {
        self.summary = summary
    }

    func requestAuthorization() async throws {
        authCalls += 1
    }

    func loadSummary(days: Int, includeWorkouts: Bool, now: Date, calendar: Calendar) async throws -> IOSHealthAgentSummary {
        summary
    }

    func loadSummary(
        startDateString: String?,
        endDateString: String?,
        days: Int?,
        includeWorkouts: Bool,
        now: Date,
        calendar: Calendar
    ) async throws -> IOSHealthAgentSummary {
        lastStartDate = startDateString
        lastEndDate = endDateString
        return summary
    }
}

@MainActor
private final class HealthSyncDataSourceDouble: IOSHealthSyncDataSource {
    var summaries: [IOSHealthFullDailySummary] = []
    var details: [IOSHealthSyncDetailShard] = []
    private(set) var summaryCalls = 0
    private(set) var detailCalls = 0
    private(set) var lastSummaryDatesCount = 0
    private(set) var lastDetailDatesCount = 0

    func loadFullDailySummaries(
        startDay: Date,
        endDayExclusive: Date,
        dates: [Date],
        includeWorkouts: Bool,
        calendar: Calendar
    ) async throws -> [IOSHealthFullDailySummary] {
        summaryCalls += 1
        lastSummaryDatesCount = dates.count
        return summaries
    }

    func loadDetailShards(dates: [Date], calendar: Calendar) async throws -> [IOSHealthSyncDetailShard] {
        detailCalls += 1
        lastDetailDatesCount = dates.count
        return details
    }
}

private final class HealthSyncTransportDouble: IOSHealthSyncTransport, @unchecked Sendable {
    var uploadedRequests: [IOSHealthSyncRequest] = []

    func syncHealth(_ request: IOSHealthSyncRequest) async throws -> IOSHealthSyncResponse {
        uploadedRequests.append(request)
        return IOSHealthSyncResponse(
            ok: true,
            schemaVersion: 1,
            deviceId: request.sourceDevice.deviceId ?? "dev-1",
            upsertedSummaries: request.dailySummaries.count,
            upsertedDetails: request.details.count,
            skippedStaleSummaries: 0,
            skippedStaleDetails: 0,
            prunedExpiredShards: 0,
            serverTimeMs: request.capturedAtEpochMs
        )
    }

    func deleteSyncedHealth() async throws {}
}

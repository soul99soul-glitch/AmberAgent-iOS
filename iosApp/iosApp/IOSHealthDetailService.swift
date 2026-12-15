import Foundation

#if canImport(HealthKit)
import HealthKit
#endif

// MARK: - Canonical Cross-Device Health Contract Models (health-sync-contract-v1)

enum IOSHealthDetailDomain: String, CaseIterable, Codable, Equatable, Sendable {
    case sleepStages = "sleep_stages"
    case heartRateSeries = "heart_rate_series"
    case hrvSeries = "hrv_series"
    case workoutsDetail = "workouts_detail"
    case vitals = "vitals"
    case bodyComposition = "body_composition"
    case nutrition = "nutrition"
    case activityHourly = "activity_hourly"
}

enum IOSHealthSleepStage: String, Codable, Equatable, Sendable {
    case inBed = "in_bed"
    case awake = "awake"
    case rem = "rem"
    case core = "core"
    case deep = "deep"
    case asleepUnspecified = "asleep_unspecified"

    var isAsleep: Bool {
        switch self {
        case .rem, .core, .deep, .asleepUnspecified: true
        case .inBed, .awake: false
        }
    }
}

struct IOSHealthActivityDailyMetrics: Codable, Equatable, Sendable {
    var steps: Int?
    var distanceWalkingRunningKm: Double?
    var flightsClimbed: Int?
    var activeEnergyKcal: Double?
    var basalEnergyKcal: Double?
    var exerciseMinutes: Double?
    var standMinutes: Double?
    var timeInDaylightMinutes: Double?
    var workoutCount: Int?
    var workoutDurationMinutes: Double?

    var isEmpty: Bool {
        steps == nil && distanceWalkingRunningKm == nil && flightsClimbed == nil
            && activeEnergyKcal == nil && basalEnergyKcal == nil && exerciseMinutes == nil
            && standMinutes == nil && timeInDaylightMinutes == nil && workoutCount == nil
            && workoutDurationMinutes == nil
    }
}

struct IOSHealthHeartVitalsDailyMetrics: Codable, Equatable, Sendable {
    var heartRateAvgBpm: Double?
    var heartRateMinBpm: Double?
    var heartRateMaxBpm: Double?
    var restingHeartRateBpm: Double?
    var walkingHeartRateAvgBpm: Double?
    var hrvSdnnMs: Double?
    var vo2MaxMlKgMin: Double?
    var bloodOxygenPct: Double?
    var respiratoryRateBpm: Double?
    // HealthKit returns an absolute temperature. The user's baseline is not supplied.
    var sleepingWristTempC: Double?
    var sleepingWristTempDeltaC: Double?
    var bloodPressureSystolicMmHg: Double?
    var bloodPressureDiastolicMmHg: Double?
    var bloodGlucoseMgDl: Double?

    var isEmpty: Bool {
        heartRateAvgBpm == nil && heartRateMinBpm == nil && heartRateMaxBpm == nil
            && restingHeartRateBpm == nil && walkingHeartRateAvgBpm == nil && hrvSdnnMs == nil
            && vo2MaxMlKgMin == nil && bloodOxygenPct == nil && respiratoryRateBpm == nil
            && sleepingWristTempC == nil && sleepingWristTempDeltaC == nil && bloodPressureSystolicMmHg == nil
            && bloodPressureDiastolicMmHg == nil && bloodGlucoseMgDl == nil
    }
}

struct IOSHealthSleepDailyMetrics: Codable, Equatable, Sendable {
    var totalAsleepMinutes: Double?
    var inBedMinutes: Double?
    var awakeMinutes: Double?
    var remMinutes: Double?
    var coreMinutes: Double?
    var deepMinutes: Double?
    var unspecifiedAsleepMinutes: Double?
    var bedtimeIso: String?
    var wakeTimeIso: String?

    var totalAsleepHours: Double {
        (totalAsleepMinutes ?? 0) / 60.0
    }

    var isEmpty: Bool {
        totalAsleepMinutes == nil && inBedMinutes == nil && awakeMinutes == nil
            && remMinutes == nil && coreMinutes == nil && deepMinutes == nil
            && unspecifiedAsleepMinutes == nil && bedtimeIso == nil && wakeTimeIso == nil
    }
}

struct IOSHealthBodyLifestyleDailyMetrics: Codable, Equatable, Sendable {
    var bodyMassKg: Double?
    var bodyFatPct: Double?
    var bmi: Double?
    var leanBodyMassKg: Double?
    var waterMl: Double?
    var dietaryEnergyKcal: Double?
    var proteinGrams: Double?
    var carbsGrams: Double?
    var fatGrams: Double?
    var caffeineMg: Double?
    var mindfulMinutes: Double?

    var isEmpty: Bool {
        bodyMassKg == nil && bodyFatPct == nil && bmi == nil && leanBodyMassKg == nil
            && waterMl == nil && dietaryEnergyKcal == nil && proteinGrams == nil
            && carbsGrams == nil && fatGrams == nil && caffeineMg == nil && mindfulMinutes == nil
    }
}

struct IOSHealthWorkoutOverview: Codable, Equatable, Sendable {
    let id: String
    let activity: String
    let startedAtIso: String
    let endedAtIso: String
    let durationMinutes: Double
    let energyKcal: Double?
    let distanceKm: Double?
    let avgHeartRateBpm: Double?
    let maxHeartRateBpm: Double?
    let avgPaceSecPerKm: Double?
    let sourceName: String?
}

struct IOSHealthFullDailySummary: Codable, Equatable, Sendable {
    let date: String
    let capturedAtEpochMs: Int64
    let timezone: String
    let activity: IOSHealthActivityDailyMetrics?
    let heartAndVitals: IOSHealthHeartVitalsDailyMetrics?
    let sleep: IOSHealthSleepDailyMetrics?
    let bodyAndLifestyle: IOSHealthBodyLifestyleDailyMetrics?
    let workouts: [IOSHealthWorkoutOverview]?
}

// MARK: - Detail Domain Payloads

struct IOSHealthSleepSegment: Codable, Equatable, Sendable {
    let stage: IOSHealthSleepStage
    let startIso: String
    let endIso: String
    let durationMinutes: Double
    let sourceName: String?
}

struct IOSHealthSleepStagesPayload: Codable, Equatable, Sendable {
    let segments: [IOSHealthSleepSegment]
    let totals: IOSHealthSleepDailyMetrics
}

struct IOSHealthHeartRateBucket: Codable, Equatable, Sendable {
    let startIso: String
    let endIso: String
    let avgBpm: Double
    let minBpm: Double
    let maxBpm: Double
    let sampleCount: Int
}

struct IOSHealthHeartRateSeriesPayload: Codable, Equatable, Sendable {
    let bucketMinutes: Int
    let buckets: [IOSHealthHeartRateBucket]
}

struct IOSHealthHRVSample: Codable, Equatable, Sendable {
    let timestampIso: String
    let sdnnMs: Double
    let sourceName: String?
}

struct IOSHealthHRVSeriesPayload: Codable, Equatable, Sendable {
    let samples: [IOSHealthHRVSample]
}

struct IOSHealthWorkoutDetailRecord: Codable, Equatable, Sendable {
    let id: String
    let activity: String
    let startedAtIso: String
    let endedAtIso: String
    let durationMinutes: Double
    let energyKcal: Double?
    let distanceKm: Double?
    let avgHeartRateBpm: Double?
    let maxHeartRateBpm: Double?
    let minHeartRateBpm: Double?
    let avgPaceSecPerKm: Double?
    let elevationAscendedM: Double?
    let indoor: Bool?
    let sourceName: String?
    let metadata: [String: String]?
}

struct IOSHealthWorkoutsDetailPayload: Codable, Equatable, Sendable {
    let workouts: [IOSHealthWorkoutDetailRecord]
}

struct IOSHealthTimestampValue: Codable, Equatable, Sendable {
    let timestampIso: String
    let value: Double
    let sourceName: String?
}

struct IOSHealthBloodPressureSample: Codable, Equatable, Sendable {
    let timestampIso: String
    let systolicMmHg: Double
    let diastolicMmHg: Double
    let sourceName: String?
}

struct IOSHealthVitalsDetailPayload: Codable, Equatable, Sendable {
    let bloodOxygen: [IOSHealthTimestampValue]
    let respiratoryRate: [IOSHealthTimestampValue]
    let sleepingWristTempC: [IOSHealthTimestampValue]?
    let sleepingWristTempDelta: [IOSHealthTimestampValue]
    let bloodPressure: [IOSHealthBloodPressureSample]
    let bloodGlucose: [IOSHealthTimestampValue]
    let vo2Max: [IOSHealthTimestampValue]
    let restingHeartRate: [IOSHealthTimestampValue]
    let walkingHeartRate: [IOSHealthTimestampValue]
}

struct IOSHealthMetricSample: Codable, Equatable, Sendable {
    let metric: String
    let timestampIso: String
    let value: Double
    let unit: String
    let sourceName: String?
}

struct IOSHealthBodyCompositionPayload: Codable, Equatable, Sendable {
    let samples: [IOSHealthMetricSample]
}

struct IOSHealthNutritionDetailPayload: Codable, Equatable, Sendable {
    let totals: IOSHealthBodyLifestyleDailyMetrics
    let entries: [IOSHealthMetricSample]
}

struct IOSHealthActivityHourlyBucket: Codable, Equatable, Sendable {
    let hour: Int
    let startIso: String
    let steps: Int?
    let activeEnergyKcal: Double?
    let exerciseMinutes: Double?
    let distanceKm: Double?
    let flightsClimbed: Int?
    let standMinutes: Double?
}

struct IOSHealthActivityHourlyPayload: Codable, Equatable, Sendable {
    let hours: [IOSHealthActivityHourlyBucket]
}

// MARK: - Pure Date & Aggregation Utilities (Unit-Testable Without HealthKit)

enum IOSHealthAggregation {
    struct RawSleepSegmentInput: Equatable, Sendable {
        let stage: IOSHealthSleepStage
        let startDate: Date
        let endDate: Date
        let sourceName: String?
    }

    struct RawHeartRateSampleInput: Equatable, Sendable {
        let date: Date
        let bpm: Double
    }

    struct ResolvedDateRange: Equatable, Sendable {
        let startDay: Date
        let endDayExclusive: Date
        let dates: [Date]
        let startDateString: String
        let endDateString: String
    }

    static func dayString(from date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

    static func parseDayString(_ raw: String, calendar: Calendar = .current) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "-")
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1...12).contains(month), (1...31).contains(day) else {
            return nil
        }
        var comps = DateComponents()
        comps.calendar = calendar
        comps.timeZone = calendar.timeZone
        comps.year = year
        comps.month = month
        comps.day = day
        guard let date = calendar.date(from: comps) else { return nil }
        let roundtrip = calendar.dateComponents([.year, .month, .day], from: date)
        guard roundtrip.year == year, roundtrip.month == month, roundtrip.day == day else { return nil }
        return calendar.startOfDay(for: date)
    }

    static func isoString(from date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func resolveRange(
        days: Int?,
        startDateString: String?,
        endDateString: String?,
        defaultDays: Int,
        maxDays: Int,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> ResolvedDateRange? {
        let today = calendar.startOfDay(for: now)
        let resolvedStart: Date
        let resolvedEndInclusive: Date

        if startDateString != nil || endDateString != nil {
            if let s = startDateString {
                guard let parsed = parseDayString(s, calendar: calendar) else { return nil }
                resolvedStart = parsed
            } else if let e = endDateString, let parsedEnd = parseDayString(e, calendar: calendar) {
                let span = min(max(days ?? defaultDays, 1), maxDays)
                guard let computed = calendar.date(byAdding: .day, value: -(span - 1), to: parsedEnd) else { return nil }
                resolvedStart = computed
            } else {
                return nil
            }

            if let e = endDateString {
                guard let parsed = parseDayString(e, calendar: calendar) else { return nil }
                resolvedEndInclusive = parsed
            } else {
                let span = min(max(days ?? defaultDays, 1), maxDays)
                guard let computed = calendar.date(byAdding: .day, value: span - 1, to: resolvedStart) else { return nil }
                resolvedEndInclusive = min(computed, today)
            }
        } else {
            let span = min(max(days ?? defaultDays, 1), maxDays)
            guard let computedStart = calendar.date(byAdding: .day, value: -(span - 1), to: today) else { return nil }
            resolvedStart = computedStart
            resolvedEndInclusive = today
        }

        guard resolvedStart <= resolvedEndInclusive else { return nil }
        guard let endExclusive = calendar.date(byAdding: .day, value: 1, to: resolvedEndInclusive) else { return nil }

        var dates: [Date] = []
        var cursor = resolvedStart
        while cursor < endExclusive && dates.count < maxDays {
            dates.append(cursor)
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
        }
        guard !dates.isEmpty,
              let clampedEndExclusive = calendar.date(byAdding: .day, value: 1, to: dates.last!) else {
            return nil
        }
        return ResolvedDateRange(
            startDay: dates.first!,
            endDayExclusive: clampedEndExclusive,
            dates: dates,
            startDateString: dayString(from: dates.first!, calendar: calendar),
            endDateString: dayString(from: dates.last!, calendar: calendar)
        )
    }

    static func round2(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }

    static func computePaceSecPerKm(durationSeconds: Double, distanceKm: Double?) -> Double? {
        guard let distanceKm, distanceKm > 0.01, durationSeconds > 0 else { return nil }
        return round2(durationSeconds / distanceKm)
    }

    /// Aggregates raw sleep segments attributed to a calendar wake-day (samples ending on that day).
    static func aggregateSleepStages(
        segments: [RawSleepSegmentInput],
        timeZone: TimeZone = .current
    ) -> IOSHealthSleepStagesPayload {
        let sorted = segments.sorted { $0.startDate < $1.startDate }
        var inBed = 0.0
        var awake = 0.0
        var rem = 0.0
        var core = 0.0
        var deep = 0.0
        var unspecified = 0.0
        var earliest: Date?
        var latest: Date?

        let outSegments: [IOSHealthSleepSegment] = sorted.compactMap { seg in
            let minutes = seg.endDate.timeIntervalSince(seg.startDate) / 60.0
            guard minutes > 0 else { return nil }
            switch seg.stage {
            case .inBed: inBed += minutes
            case .awake: awake += minutes
            case .rem: rem += minutes
            case .core: core += minutes
            case .deep: deep += minutes
            case .asleepUnspecified: unspecified += minutes
            }
            if earliest == nil || seg.startDate < earliest! { earliest = seg.startDate }
            if latest == nil || seg.endDate > latest! { latest = seg.endDate }
            return IOSHealthSleepSegment(
                stage: seg.stage,
                startIso: isoString(from: seg.startDate, timeZone: timeZone),
                endIso: isoString(from: seg.endDate, timeZone: timeZone),
                durationMinutes: round2(minutes),
                sourceName: seg.sourceName
            )
        }

        let totalAsleep = rem + core + deep + unspecified
        let totals = IOSHealthSleepDailyMetrics(
            totalAsleepMinutes: totalAsleep > 0 ? round2(totalAsleep) : nil,
            inBedMinutes: inBed > 0 ? round2(inBed) : nil,
            awakeMinutes: awake > 0 ? round2(awake) : nil,
            remMinutes: rem > 0 ? round2(rem) : nil,
            coreMinutes: core > 0 ? round2(core) : nil,
            deepMinutes: deep > 0 ? round2(deep) : nil,
            unspecifiedAsleepMinutes: unspecified > 0 ? round2(unspecified) : nil,
            bedtimeIso: earliest.map { isoString(from: $0, timeZone: timeZone) },
            wakeTimeIso: latest.map { isoString(from: $0, timeZone: timeZone) }
        )
        return IOSHealthSleepStagesPayload(segments: outSegments, totals: totals)
    }

    /// Buckets discrete heart-rate samples into fixed minute intervals.
    static func bucketHeartRateSamples(
        samples: [RawHeartRateSampleInput],
        bucketMinutes: Int,
        timeZone: TimeZone = .current
    ) -> IOSHealthHeartRateSeriesPayload {
        let clampedBucket = min(max(bucketMinutes, 5), 60)
        let bucketSeconds = TimeInterval(clampedBucket * 60)
        var grouped: [Int64: [Double]] = [:]
        for sample in samples where sample.bpm > 0 {
            let index = Int64(floor(sample.date.timeIntervalSince1970 / bucketSeconds))
            grouped[index, default: []].append(sample.bpm)
        }
        let buckets = grouped.keys.sorted().compactMap { index -> IOSHealthHeartRateBucket? in
            guard let values = grouped[index], !values.isEmpty else { return nil }
            let start = Date(timeIntervalSince1970: TimeInterval(index) * bucketSeconds)
            let end = start.addingTimeInterval(bucketSeconds)
            let sum = values.reduce(0, +)
            return IOSHealthHeartRateBucket(
                startIso: isoString(from: start, timeZone: timeZone),
                endIso: isoString(from: end, timeZone: timeZone),
                avgBpm: round2(sum / Double(values.count)),
                minBpm: round2(values.min() ?? 0),
                maxBpm: round2(values.max() ?? 0),
                sampleCount: values.count
            )
        }
        return IOSHealthHeartRateSeriesPayload(bucketMinutes: clampedBucket, buckets: buckets)
    }

    #if canImport(HealthKit)
    static func sleepStage(from rawValue: Int) -> IOSHealthSleepStage? {
        guard let value = HKCategoryValueSleepAnalysis(rawValue: rawValue) else { return nil }
        switch value {
        case .inBed: return .inBed
        case .awake: return .awake
        case .asleepREM: return .rem
        case .asleepCore: return .core
        case .asleepDeep: return .deep
        case .asleepUnspecified: return .asleepUnspecified
        @unknown default: return .asleepUnspecified
        }
    }

    static func activityName(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .walking: "walking"
        case .running: "running"
        case .cycling: "cycling"
        case .swimming: "swimming"
        case .hiking: "hiking"
        case .traditionalStrengthTraining: "strength_training"
        case .functionalStrengthTraining: "functional_strength_training"
        case .coreTraining: "core_training"
        case .yoga: "yoga"
        case .pilates: "pilates"
        case .highIntensityIntervalTraining: "hiit"
        case .elliptical: "elliptical"
        case .rowing: "rowing"
        case .badminton: "badminton"
        case .basketball: "basketball"
        case .tennis: "tennis"
        case .tableTennis: "table_tennis"
        case .soccer: "soccer"
        case .cooldown: "cooldown"
        case .socialDance, .cardioDance: "dance"
        default: "workout_\(type.rawValue)"
        }
    }
    #endif
}

// MARK: - Detail Query Service Protocol & HealthKit Implementation

struct IOSHealthDetailQueryRequest: Equatable, Sendable {
    let domain: IOSHealthDetailDomain
    let startDay: Date
    let endDayExclusive: Date
    let startDateString: String
    let endDateString: String
    let workoutId: String?
    let bucketMinutes: Int
    let limit: Int
}

struct IOSHealthDetailQueryResponse: Codable, Equatable, Sendable {
    let domain: IOSHealthDetailDomain
    let startDate: String
    let endDate: String
    let capturedAtEpochMs: Int64
    let sleepStages: IOSHealthSleepStagesPayload?
    let heartRateSeries: IOSHealthHeartRateSeriesPayload?
    let hrvSeries: IOSHealthHRVSeriesPayload?
    let workoutsDetail: IOSHealthWorkoutsDetailPayload?
    let vitals: IOSHealthVitalsDetailPayload?
    let bodyComposition: IOSHealthBodyCompositionPayload?
    let nutrition: IOSHealthNutritionDetailPayload?
    let activityHourly: IOSHealthActivityHourlyPayload?
}

@MainActor
protocol IOSHealthDetailProviding: AnyObject {
    func requestAuthorization() async throws
    func loadDetail(
        request: IOSHealthDetailQueryRequest,
        calendar: Calendar
    ) async throws -> IOSHealthDetailQueryResponse
}

@MainActor
final class IOSHealthDetailService: IOSHealthDetailProviding {
    #if canImport(HealthKit)
    private let store: HKHealthStore

    init(store: HKHealthStore = HKHealthStore()) {
        self.store = store
    }
    #else
    init() {}
    #endif

    func requestAuthorization() async throws {
        #if canImport(HealthKit)
        guard HKHealthStore.isHealthDataAvailable() else { throw IOSHealthSummaryError.unavailable }
        try await store.requestAuthorization(toShare: [], read: IOSHealthSummaryReadTypes.allReadTypes)
        #else
        throw IOSHealthSummaryError.unavailable
        #endif
    }

    func loadDetail(
        request: IOSHealthDetailQueryRequest,
        calendar: Calendar = .current
    ) async throws -> IOSHealthDetailQueryResponse {
        #if canImport(HealthKit)
        guard HKHealthStore.isHealthDataAvailable() else { throw IOSHealthSummaryError.unavailable }
        let capturedAtMs = Int64((Date().timeIntervalSince1970 * 1_000).rounded())

        switch request.domain {
        case .sleepStages:
            let payload = await loadSleepStages(start: request.startDay, end: request.endDayExclusive, calendar: calendar)
            return IOSHealthDetailQueryResponse(
                domain: .sleepStages, startDate: request.startDateString, endDate: request.endDateString,
                capturedAtEpochMs: capturedAtMs, sleepStages: payload,
                heartRateSeries: nil, hrvSeries: nil, workoutsDetail: nil, vitals: nil,
                bodyComposition: nil, nutrition: nil, activityHourly: nil
            )

        case .heartRateSeries:
            let payload = await loadHeartRateSeries(
                start: request.startDay, end: request.endDayExclusive,
                bucketMinutes: request.bucketMinutes, calendar: calendar
            )
            return IOSHealthDetailQueryResponse(
                domain: .heartRateSeries, startDate: request.startDateString, endDate: request.endDateString,
                capturedAtEpochMs: capturedAtMs, sleepStages: nil,
                heartRateSeries: payload, hrvSeries: nil, workoutsDetail: nil, vitals: nil,
                bodyComposition: nil, nutrition: nil, activityHourly: nil
            )

        case .hrvSeries:
            let payload = await loadHRVSeries(
                start: request.startDay, end: request.endDayExclusive,
                limit: request.limit, calendar: calendar
            )
            return IOSHealthDetailQueryResponse(
                domain: .hrvSeries, startDate: request.startDateString, endDate: request.endDateString,
                capturedAtEpochMs: capturedAtMs, sleepStages: nil,
                heartRateSeries: nil, hrvSeries: payload, workoutsDetail: nil, vitals: nil,
                bodyComposition: nil, nutrition: nil, activityHourly: nil
            )

        case .workoutsDetail:
            let payload = await loadWorkoutsDetail(
                start: request.startDay, end: request.endDayExclusive,
                workoutId: request.workoutId, limit: request.limit, calendar: calendar
            )
            return IOSHealthDetailQueryResponse(
                domain: .workoutsDetail, startDate: request.startDateString, endDate: request.endDateString,
                capturedAtEpochMs: capturedAtMs, sleepStages: nil,
                heartRateSeries: nil, hrvSeries: nil, workoutsDetail: payload, vitals: nil,
                bodyComposition: nil, nutrition: nil, activityHourly: nil
            )

        case .vitals:
            let payload = await loadVitalsDetail(
                start: request.startDay, end: request.endDayExclusive,
                limit: request.limit, calendar: calendar
            )
            return IOSHealthDetailQueryResponse(
                domain: .vitals, startDate: request.startDateString, endDate: request.endDateString,
                capturedAtEpochMs: capturedAtMs, sleepStages: nil,
                heartRateSeries: nil, hrvSeries: nil, workoutsDetail: nil, vitals: payload,
                bodyComposition: nil, nutrition: nil, activityHourly: nil
            )

        case .bodyComposition:
            let payload = await loadBodyComposition(
                start: request.startDay, end: request.endDayExclusive,
                limit: request.limit, calendar: calendar
            )
            return IOSHealthDetailQueryResponse(
                domain: .bodyComposition, startDate: request.startDateString, endDate: request.endDateString,
                capturedAtEpochMs: capturedAtMs, sleepStages: nil,
                heartRateSeries: nil, hrvSeries: nil, workoutsDetail: nil, vitals: nil,
                bodyComposition: payload, nutrition: nil, activityHourly: nil
            )

        case .nutrition:
            let payload = await loadNutritionDetail(
                start: request.startDay, end: request.endDayExclusive,
                limit: request.limit, calendar: calendar
            )
            return IOSHealthDetailQueryResponse(
                domain: .nutrition, startDate: request.startDateString, endDate: request.endDateString,
                capturedAtEpochMs: capturedAtMs, sleepStages: nil,
                heartRateSeries: nil, hrvSeries: nil, workoutsDetail: nil, vitals: nil,
                bodyComposition: nil, nutrition: payload, activityHourly: nil
            )

        case .activityHourly:
            let payload = await loadActivityHourly(
                start: request.startDay, end: request.endDayExclusive, calendar: calendar
            )
            return IOSHealthDetailQueryResponse(
                domain: .activityHourly, startDate: request.startDateString, endDate: request.endDateString,
                capturedAtEpochMs: capturedAtMs, sleepStages: nil,
                heartRateSeries: nil, hrvSeries: nil, workoutsDetail: nil, vitals: nil,
                bodyComposition: nil, nutrition: nil, activityHourly: payload
            )
        }
        #else
        throw IOSHealthSummaryError.unavailable
        #endif
    }

    #if canImport(HealthKit)
    // MARK: HealthKit Safe Query Primitives (Unauthorized / No-Data Degrades Cleanly)

    private func safeQuantitySamples(
        identifier: HKQuantityTypeIdentifier,
        start: Date,
        end: Date,
        limit: Int = HKObjectQueryNoLimit,
        ascending: Bool = true
    ) async -> [HKQuantitySample] {
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else { return [] }
        return await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [.strictStartDate])
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: ascending)
            let query = HKSampleQuery(
                sampleType: type,
                predicate: predicate,
                limit: limit,
                sortDescriptors: [sort]
            ) { _, samples, error in
                if error != nil {
                    continuation.resume(returning: [])
                } else {
                    continuation.resume(returning: (samples as? [HKQuantitySample]) ?? [])
                }
            }
            store.execute(query)
        }
    }

    private func safeCategorySamples(
        identifier: HKCategoryTypeIdentifier,
        start: Date,
        end: Date,
        options: HKQueryOptions = [],
        limit: Int = HKObjectQueryNoLimit
    ) async -> [HKCategorySample] {
        guard let type = HKCategoryType.categoryType(forIdentifier: identifier) else { return [] }
        return await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: options)
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)
            let query = HKSampleQuery(
                sampleType: type,
                predicate: predicate,
                limit: limit,
                sortDescriptors: [sort]
            ) { _, samples, error in
                if error != nil {
                    continuation.resume(returning: [])
                } else {
                    continuation.resume(returning: (samples as? [HKCategorySample]) ?? [])
                }
            }
            store.execute(query)
        }
    }

    private func safeHourlyCumulative(
        identifier: HKQuantityTypeIdentifier,
        unit: HKUnit,
        start: Date,
        end: Date
    ) async -> [Date: Double] {
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else { return [:] }
        return await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [.strictStartDate])
            let query = HKStatisticsCollectionQuery(
                quantityType: type,
                quantitySamplePredicate: predicate,
                options: [.cumulativeSum],
                anchorDate: start,
                intervalComponents: DateComponents(hour: 1)
            )
            query.initialResultsHandler = { _, collection, error in
                guard error == nil, let collection else {
                    continuation.resume(returning: [:])
                    return
                }
                var values: [Date: Double] = [:]
                collection.enumerateStatistics(from: start, to: end) { stats, _ in
                    guard stats.startDate < end,
                          let sum = stats.sumQuantity()?.doubleValue(for: unit) else { return }
                    values[stats.startDate] = sum
                }
                continuation.resume(returning: values)
            }
            store.execute(query)
        }
    }

    // MARK: Domain Implementations

    private func loadSleepStages(start: Date, end: Date, calendar: Calendar) async -> IOSHealthSleepStagesPayload {
        // Look back 12 hours to capture overnight sleep sessions that began the prior evening
        // and attribute by wake/end date within [start, end).
        let lookbackStart = calendar.date(byAdding: .hour, value: -12, to: start) ?? start
        let samples = await safeCategorySamples(identifier: .sleepAnalysis, start: lookbackStart, end: end, options: [])
        let inputs: [IOSHealthAggregation.RawSleepSegmentInput] = samples.compactMap { sample in
            guard sample.endDate >= start, sample.endDate < end,
                  let stage = IOSHealthAggregation.sleepStage(from: sample.value) else {
                return nil
            }
            return IOSHealthAggregation.RawSleepSegmentInput(
                stage: stage,
                startDate: sample.startDate,
                endDate: sample.endDate,
                sourceName: sample.sourceRevision.source.name
            )
        }
        return IOSHealthAggregation.aggregateSleepStages(segments: inputs, timeZone: calendar.timeZone)
    }

    private func loadHeartRateSeries(
        start: Date,
        end: Date,
        bucketMinutes: Int,
        calendar: Calendar
    ) async -> IOSHealthHeartRateSeriesPayload {
        let bpmUnit = HKUnit.count().unitDivided(by: .minute())
        let samples = await safeQuantitySamples(identifier: .heartRate, start: start, end: end, ascending: true)
        let inputs = samples.map {
            IOSHealthAggregation.RawHeartRateSampleInput(
                date: $0.startDate,
                bpm: $0.quantity.doubleValue(for: bpmUnit)
            )
        }
        return IOSHealthAggregation.bucketHeartRateSamples(
            samples: inputs,
            bucketMinutes: bucketMinutes,
            timeZone: calendar.timeZone
        )
    }

    private func loadHRVSeries(
        start: Date,
        end: Date,
        limit: Int,
        calendar: Calendar
    ) async -> IOSHealthHRVSeriesPayload {
        let msUnit = HKUnit.secondUnit(with: .milli)
        let samples = await safeQuantitySamples(
            identifier: .heartRateVariabilitySDNN,
            start: start,
            end: end,
            limit: limit,
            ascending: true
        )
        let items = samples.map { sample in
            IOSHealthHRVSample(
                timestampIso: IOSHealthAggregation.isoString(from: sample.startDate, timeZone: calendar.timeZone),
                sdnnMs: IOSHealthAggregation.round2(sample.quantity.doubleValue(for: msUnit)),
                sourceName: sample.sourceRevision.source.name
            )
        }
        return IOSHealthHRVSeriesPayload(samples: items)
    }

    private func loadWorkoutsDetail(
        start: Date,
        end: Date,
        workoutId: String?,
        limit: Int,
        calendar: Calendar
    ) async -> IOSHealthWorkoutsDetailPayload {
        let workouts: [HKWorkout] = await withCheckedContinuation { continuation in
            let predicate: NSPredicate
            if let workoutId, let uuid = UUID(uuidString: workoutId) {
                predicate = HKQuery.predicateForObject(with: uuid)
            } else {
                predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [.strictStartDate])
            }
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
            let query = HKSampleQuery(
                sampleType: HKObjectType.workoutType(),
                predicate: predicate,
                limit: workoutId != nil ? 1 : limit,
                sortDescriptors: [sort]
            ) { _, samples, error in
                if error != nil {
                    continuation.resume(returning: [])
                } else {
                    continuation.resume(returning: (samples as? [HKWorkout]) ?? [])
                }
            }
            store.execute(query)
        }

        let bpmUnit = HKUnit.count().unitDivided(by: .minute())
        let hrType = HKQuantityType.quantityType(forIdentifier: .heartRate)
        let energyType = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned)

        let records = workouts.map { workout -> IOSHealthWorkoutDetailRecord in
            let hrStats = hrType.flatMap { workout.statistics(for: $0) }
            let avgHR = (hrStats?.averageQuantity()?.doubleValue(for: bpmUnit)).map(IOSHealthAggregation.round2)
            let maxHR = (hrStats?.maximumQuantity()?.doubleValue(for: bpmUnit)).map(IOSHealthAggregation.round2)
            let minHR = (hrStats?.minimumQuantity()?.doubleValue(for: bpmUnit)).map(IOSHealthAggregation.round2)
            let energy = (energyType.flatMap { workout.statistics(for: $0)?.sumQuantity()?.doubleValue(for: .kilocalorie()) }
                ?? workout.totalEnergyBurned?.doubleValue(for: .kilocalorie()))
                .map(IOSHealthAggregation.round2)
            let distanceKm = (workout.totalDistance?.doubleValue(for: .meterUnit(with: .kilo)))
                .map(IOSHealthAggregation.round2)
            let pace = IOSHealthAggregation.computePaceSecPerKm(
                durationSeconds: workout.duration,
                distanceKm: distanceKm
            )
            let elevation = ((workout.metadata?[HKMetadataKeyElevationAscended] as? HKQuantity)?
                .doubleValue(for: .meter()))
                .map(IOSHealthAggregation.round2)
            let indoor = (workout.metadata?[HKMetadataKeyIndoorWorkout] as? NSNumber)?.boolValue
            let serializedMeta = Self.sanitizeMetadata(workout.metadata)

            return IOSHealthWorkoutDetailRecord(
                id: workout.uuid.uuidString,
                activity: IOSHealthAggregation.activityName(workout.workoutActivityType),
                startedAtIso: IOSHealthAggregation.isoString(from: workout.startDate, timeZone: calendar.timeZone),
                endedAtIso: IOSHealthAggregation.isoString(from: workout.endDate, timeZone: calendar.timeZone),
                durationMinutes: IOSHealthAggregation.round2(workout.duration / 60.0),
                energyKcal: energy,
                distanceKm: distanceKm,
                avgHeartRateBpm: avgHR,
                maxHeartRateBpm: maxHR,
                minHeartRateBpm: minHR,
                avgPaceSecPerKm: pace,
                elevationAscendedM: elevation,
                indoor: indoor,
                sourceName: workout.sourceRevision.source.name,
                metadata: serializedMeta.isEmpty ? nil : serializedMeta
            )
        }
        return IOSHealthWorkoutsDetailPayload(workouts: records)
    }

    private func loadVitalsDetail(
        start: Date,
        end: Date,
        limit: Int,
        calendar: Calendar
    ) async -> IOSHealthVitalsDetailPayload {
        let bpmUnit = HKUnit.count().unitDivided(by: .minute())
        let vo2Unit = HKUnit.literUnit(with: .milli)
            .unitDivided(by: HKUnit.gramUnit(with: .kilo).unitMultiplied(by: .minute()))
        let glucoseUnit = HKUnit.gramUnit(with: .milli).unitDivided(by: .literUnit(with: .deci))

        async let spo2Samples = safeQuantitySamples(identifier: .oxygenSaturation, start: start, end: end, limit: limit)
        async let respSamples = safeQuantitySamples(identifier: .respiratoryRate, start: start, end: end, limit: limit)
        async let tempSamples = safeQuantitySamples(identifier: .appleSleepingWristTemperature, start: start, end: end, limit: limit)
        async let sysSamples = safeQuantitySamples(identifier: .bloodPressureSystolic, start: start, end: end, limit: limit)
        async let diaSamples = safeQuantitySamples(identifier: .bloodPressureDiastolic, start: start, end: end, limit: limit)
        async let glucoseSamples = safeQuantitySamples(identifier: .bloodGlucose, start: start, end: end, limit: limit)
        async let vo2Samples = safeQuantitySamples(identifier: .vo2Max, start: start, end: end, limit: limit)
        async let restHRSamples = safeQuantitySamples(identifier: .restingHeartRate, start: start, end: end, limit: limit)
        async let walkHRSamples = safeQuantitySamples(identifier: .walkingHeartRateAverage, start: start, end: end, limit: limit)

        let (spo2, resp, temp, sys, dia, glucose, vo2, restHR, walkHR) = await (
            spo2Samples, respSamples, tempSamples, sysSamples, diaSamples, glucoseSamples, vo2Samples, restHRSamples, walkHRSamples
        )

        let tz = calendar.timeZone
        let diaByTime = Dictionary(grouping: dia) { Int64($0.startDate.timeIntervalSince1970) }
        let bpSamples: [IOSHealthBloodPressureSample] = sys.compactMap { s in
            let tsKey = Int64(s.startDate.timeIntervalSince1970)
            guard let matchingDia = diaByTime[tsKey]?.first else { return nil }
            return IOSHealthBloodPressureSample(
                timestampIso: IOSHealthAggregation.isoString(from: s.startDate, timeZone: tz),
                systolicMmHg: IOSHealthAggregation.round2(s.quantity.doubleValue(for: .millimeterOfMercury())),
                diastolicMmHg: IOSHealthAggregation.round2(matchingDia.quantity.doubleValue(for: .millimeterOfMercury())),
                sourceName: s.sourceRevision.source.name
            )
        }

        return IOSHealthVitalsDetailPayload(
            bloodOxygen: spo2.map {
                IOSHealthTimestampValue(
                    timestampIso: IOSHealthAggregation.isoString(from: $0.startDate, timeZone: tz),
                    value: IOSHealthAggregation.round2($0.quantity.doubleValue(for: .percent()) * 100.0),
                    sourceName: $0.sourceRevision.source.name
                )
            },
            respiratoryRate: resp.map {
                IOSHealthTimestampValue(
                    timestampIso: IOSHealthAggregation.isoString(from: $0.startDate, timeZone: tz),
                    value: IOSHealthAggregation.round2($0.quantity.doubleValue(for: bpmUnit)),
                    sourceName: $0.sourceRevision.source.name
                )
            },
            sleepingWristTempC: temp.map {
                IOSHealthTimestampValue(
                    timestampIso: IOSHealthAggregation.isoString(from: $0.startDate, timeZone: tz),
                    value: IOSHealthAggregation.round2($0.quantity.doubleValue(for: .degreeCelsius())),
                    sourceName: $0.sourceRevision.source.name
                )
            },
            sleepingWristTempDelta: [],
            bloodPressure: bpSamples,
            bloodGlucose: glucose.map {
                IOSHealthTimestampValue(
                    timestampIso: IOSHealthAggregation.isoString(from: $0.startDate, timeZone: tz),
                    value: IOSHealthAggregation.round2($0.quantity.doubleValue(for: glucoseUnit)),
                    sourceName: $0.sourceRevision.source.name
                )
            },
            vo2Max: vo2.map {
                IOSHealthTimestampValue(
                    timestampIso: IOSHealthAggregation.isoString(from: $0.startDate, timeZone: tz),
                    value: IOSHealthAggregation.round2($0.quantity.doubleValue(for: vo2Unit)),
                    sourceName: $0.sourceRevision.source.name
                )
            },
            restingHeartRate: restHR.map {
                IOSHealthTimestampValue(
                    timestampIso: IOSHealthAggregation.isoString(from: $0.startDate, timeZone: tz),
                    value: IOSHealthAggregation.round2($0.quantity.doubleValue(for: bpmUnit)),
                    sourceName: $0.sourceRevision.source.name
                )
            },
            walkingHeartRate: walkHR.map {
                IOSHealthTimestampValue(
                    timestampIso: IOSHealthAggregation.isoString(from: $0.startDate, timeZone: tz),
                    value: IOSHealthAggregation.round2($0.quantity.doubleValue(for: bpmUnit)),
                    sourceName: $0.sourceRevision.source.name
                )
            }
        )
    }

    private func loadBodyComposition(
        start: Date,
        end: Date,
        limit: Int,
        calendar: Calendar
    ) async -> IOSHealthBodyCompositionPayload {
        async let mass = safeQuantitySamples(identifier: .bodyMass, start: start, end: end, limit: limit)
        async let fat = safeQuantitySamples(identifier: .bodyFatPercentage, start: start, end: end, limit: limit)
        async let bmi = safeQuantitySamples(identifier: .bodyMassIndex, start: start, end: end, limit: limit)
        async let lean = safeQuantitySamples(identifier: .leanBodyMass, start: start, end: end, limit: limit)

        let (massS, fatS, bmiS, leanS) = await (mass, fat, bmi, lean)
        let tz = calendar.timeZone
        var items: [IOSHealthMetricSample] = []
        items += massS.map {
            IOSHealthMetricSample(
                metric: "body_mass_kg",
                timestampIso: IOSHealthAggregation.isoString(from: $0.startDate, timeZone: tz),
                value: IOSHealthAggregation.round2($0.quantity.doubleValue(for: .gramUnit(with: .kilo))),
                unit: "kg",
                sourceName: $0.sourceRevision.source.name
            )
        }
        items += fatS.map {
            IOSHealthMetricSample(
                metric: "body_fat_pct",
                timestampIso: IOSHealthAggregation.isoString(from: $0.startDate, timeZone: tz),
                value: IOSHealthAggregation.round2($0.quantity.doubleValue(for: .percent()) * 100.0),
                unit: "%",
                sourceName: $0.sourceRevision.source.name
            )
        }
        items += bmiS.map {
            IOSHealthMetricSample(
                metric: "bmi",
                timestampIso: IOSHealthAggregation.isoString(from: $0.startDate, timeZone: tz),
                value: IOSHealthAggregation.round2($0.quantity.doubleValue(for: .count())),
                unit: "count",
                sourceName: $0.sourceRevision.source.name
            )
        }
        items += leanS.map {
            IOSHealthMetricSample(
                metric: "lean_body_mass_kg",
                timestampIso: IOSHealthAggregation.isoString(from: $0.startDate, timeZone: tz),
                value: IOSHealthAggregation.round2($0.quantity.doubleValue(for: .gramUnit(with: .kilo))),
                unit: "kg",
                sourceName: $0.sourceRevision.source.name
            )
        }
        items.sort { $0.timestampIso < $1.timestampIso }
        return IOSHealthBodyCompositionPayload(samples: Array(items.prefix(limit)))
    }

    private func loadNutritionDetail(
        start: Date,
        end: Date,
        limit: Int,
        calendar: Calendar
    ) async -> IOSHealthNutritionDetailPayload {
        async let water = safeQuantitySamples(identifier: .dietaryWater, start: start, end: end, limit: limit)
        async let energy = safeQuantitySamples(identifier: .dietaryEnergyConsumed, start: start, end: end, limit: limit)
        async let protein = safeQuantitySamples(identifier: .dietaryProtein, start: start, end: end, limit: limit)
        async let carbs = safeQuantitySamples(identifier: .dietaryCarbohydrates, start: start, end: end, limit: limit)
        async let fat = safeQuantitySamples(identifier: .dietaryFatTotal, start: start, end: end, limit: limit)
        async let caffeine = safeQuantitySamples(identifier: .dietaryCaffeine, start: start, end: end, limit: limit)
        async let mindful = safeCategorySamples(identifier: .mindfulSession, start: start, end: end, options: [.strictStartDate], limit: limit)

        let (waterS, energyS, proteinS, carbsS, fatS, caffeineS, mindfulS) = await (
            water, energy, protein, carbs, fat, caffeine, mindful
        )
        let tz = calendar.timeZone
        var entries: [IOSHealthMetricSample] = []

        func sumAndAppend(
            _ samples: [HKQuantitySample],
            metric: String,
            unit: HKUnit,
            unitLabel: String
        ) -> Double? {
            guard !samples.isEmpty else { return nil }
            var total = 0.0
            for s in samples {
                let v = s.quantity.doubleValue(for: unit)
                total += v
                entries.append(IOSHealthMetricSample(
                    metric: metric,
                    timestampIso: IOSHealthAggregation.isoString(from: s.startDate, timeZone: tz),
                    value: IOSHealthAggregation.round2(v),
                    unit: unitLabel,
                    sourceName: s.sourceRevision.source.name
                ))
            }
            return IOSHealthAggregation.round2(total)
        }

        let waterMl = sumAndAppend(waterS, metric: "dietary_water_ml", unit: .literUnit(with: .milli), unitLabel: "mL")
        let energyKcal = sumAndAppend(energyS, metric: "dietary_energy_kcal", unit: .kilocalorie(), unitLabel: "kcal")
        let proteinG = sumAndAppend(proteinS, metric: "dietary_protein_g", unit: .gram(), unitLabel: "g")
        let carbsG = sumAndAppend(carbsS, metric: "dietary_carbs_g", unit: .gram(), unitLabel: "g")
        let fatG = sumAndAppend(fatS, metric: "dietary_fat_g", unit: .gram(), unitLabel: "g")
        let caffeineMg = sumAndAppend(caffeineS, metric: "dietary_caffeine_mg", unit: .gramUnit(with: .milli), unitLabel: "mg")

        let mindfulMins: Double? = mindfulS.isEmpty ? nil : IOSHealthAggregation.round2(
            mindfulS.reduce(0.0) { acc, sample in
                let mins = max(0, sample.endDate.timeIntervalSince(sample.startDate) / 60.0)
                entries.append(IOSHealthMetricSample(
                    metric: "mindful_minutes",
                    timestampIso: IOSHealthAggregation.isoString(from: sample.startDate, timeZone: tz),
                    value: IOSHealthAggregation.round2(mins),
                    unit: "min",
                    sourceName: sample.sourceRevision.source.name
                ))
                return acc + mins
            }
        )

        entries.sort { $0.timestampIso < $1.timestampIso }
        let totals = IOSHealthBodyLifestyleDailyMetrics(
            waterMl: waterMl,
            dietaryEnergyKcal: energyKcal,
            proteinGrams: proteinG,
            carbsGrams: carbsG,
            fatGrams: fatG,
            caffeineMg: caffeineMg,
            mindfulMinutes: mindfulMins
        )
        return IOSHealthNutritionDetailPayload(totals: totals, entries: Array(entries.prefix(limit)))
    }

    private func loadActivityHourly(
        start: Date,
        end: Date,
        calendar: Calendar
    ) async -> IOSHealthActivityHourlyPayload {
        async let steps = safeHourlyCumulative(identifier: .stepCount, unit: .count(), start: start, end: end)
        async let energy = safeHourlyCumulative(identifier: .activeEnergyBurned, unit: .kilocalorie(), start: start, end: end)
        async let exercise = safeHourlyCumulative(identifier: .appleExerciseTime, unit: .minute(), start: start, end: end)
        async let distance = safeHourlyCumulative(identifier: .distanceWalkingRunning, unit: .meterUnit(with: .kilo), start: start, end: end)
        async let flights = safeHourlyCumulative(identifier: .flightsClimbed, unit: .count(), start: start, end: end)
        async let stand = safeHourlyCumulative(identifier: .appleStandTime, unit: .minute(), start: start, end: end)

        let (stepMap, energyMap, exMap, distMap, flightMap, standMap) = await (
            steps, energy, exercise, distance, flights, stand
        )
        let allHours = Set(stepMap.keys)
            .union(energyMap.keys)
            .union(exMap.keys)
            .union(distMap.keys)
            .union(flightMap.keys)
            .union(standMap.keys)
            .sorted()

        let buckets = allHours.map { hourStart in
            IOSHealthActivityHourlyBucket(
                hour: calendar.component(.hour, from: hourStart),
                startIso: IOSHealthAggregation.isoString(from: hourStart, timeZone: calendar.timeZone),
                steps: stepMap[hourStart].map { Int($0.rounded()) },
                activeEnergyKcal: energyMap[hourStart].map(IOSHealthAggregation.round2),
                exerciseMinutes: exMap[hourStart].map(IOSHealthAggregation.round2),
                distanceKm: distMap[hourStart].map(IOSHealthAggregation.round2),
                flightsClimbed: flightMap[hourStart].map { Int($0.rounded()) },
                standMinutes: standMap[hourStart].map(IOSHealthAggregation.round2)
            )
        }
        return IOSHealthActivityHourlyPayload(hours: buckets)
    }

    private static func sanitizeMetadata(_ raw: [String: Any]?) -> [String: String] {
        guard let raw else { return [:] }
        var result: [String: String] = [:]
        for (key, value) in raw {
            if let str = value as? String {
                result[key] = String(str.prefix(120))
            } else if let num = value as? NSNumber {
                result[key] = num.stringValue
            } else if let qty = value as? HKQuantity {
                result[key] = String(describing: qty).prefix(80).description
            }
            if result.count >= 16 { break }
        }
        return result
    }
    #endif
}

// MARK: - health_detail_read Agent Tool Executor

@MainActor
enum IOSHealthDetailToolExecutor {
    private static let allowedKeys: Set<String> = [
        "domain", "date", "start_date", "end_date", "workout_id", "bucket_minutes", "limit"
    ]

    private struct Arguments: Decodable {
        let domain: String
        let date: String?
        let startDate: String?
        let endDate: String?
        let workoutId: String?
        let bucketMinutes: Int?
        let limit: Int?

        enum CodingKeys: String, CodingKey {
            case domain
            case date
            case startDate = "start_date"
            case endDate = "end_date"
            case workoutId = "workout_id"
            case bucketMinutes = "bucket_minutes"
            case limit
        }
    }

    static func execute(
        input: String,
        service: any IOSHealthDetailProviding = IOSHealthDetailService(),
        now: Date = Date(),
        calendar: Calendar = .current
    ) async -> String {
        guard let data = input.data(using: .utf8),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return failure("参数无效；请提供 domain 及可选的 date / start_date / end_date / workout_id / bucket_minutes / limit。")
        }
        object.removeValue(forKey: "display_title")
        guard Set(object.keys).isSubset(of: allowedKeys) else {
            return failure("参数包含未声明字段；仅支持 domain、date、start_date、end_date、workout_id、bucket_minutes、limit。")
        }
        guard let arguments = try? JSONDecoder().decode(Arguments.self, from: data) else {
            return failure("参数类型无效；domain 与日期必须为字符串，bucket_minutes 与 limit 必须为整数。")
        }
        guard let domain = IOSHealthDetailDomain(rawValue: arguments.domain.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return failure("不支持的 domain：\(arguments.domain)。可选值：\(IOSHealthDetailDomain.allCases.map(\.rawValue).joined(separator: ", "))。")
        }

        let resolvedStart = arguments.startDate ?? arguments.date
        let resolvedEnd = arguments.endDate ?? arguments.date
        guard let range = IOSHealthAggregation.resolveRange(
            days: 1,
            startDateString: resolvedStart,
            endDateString: resolvedEnd,
            defaultDays: 1,
            maxDays: 31,
            now: now,
            calendar: calendar
        ) else {
            return failure("日期格式无效或起止范围不合法；请使用 YYYY-MM-DD 格式且结束日期不早于开始日期。")
        }

        let bucketMinutes = min(max(arguments.bucketMinutes ?? 15, 5), 60)
        let limit = min(max(arguments.limit ?? 50, 1), 200)
        let request = IOSHealthDetailQueryRequest(
            domain: domain,
            startDay: range.startDay,
            endDayExclusive: range.endDayExclusive,
            startDateString: range.startDateString,
            endDateString: range.endDateString,
            workoutId: arguments.workoutId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            bucketMinutes: bucketMinutes,
            limit: limit
        )

        do {
            try await service.requestAuthorization()
            try Task.checkCancellation()
            let response = try await service.loadDetail(request: request, calendar: calendar)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let responseData = try encoder.encode(response)
            guard var dict = try JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
                return failure("无法序列化健康明细。")
            }
            dict["ok"] = true
            dict["tool"] = IOSHealthAgentToolCatalog.detailToolName
            dict["privacy"] = "user_authorized_health_data"
            return json(dict)
        } catch {
            return failure(error.localizedDescription)
        }
    }

    private static func failure(_ reason: String) -> String {
        json(["ok": false, "tool": IOSHealthAgentToolCatalog.detailToolName, "reason": reason])
    }

    private static func json(_ payload: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return #"{"ok":false,"tool":"health_detail_read","reason":"无法编码健康明细。"}"#
        }
        return String(decoding: data, as: UTF8.self)
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

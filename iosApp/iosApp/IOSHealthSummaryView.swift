import Foundation
import SwiftUI

#if canImport(HealthKit)
import HealthKit
#endif

/// 与 `health_summary_read` / `health_detail_read` 工具保持单一数据源，确保权限页、健康摘要页与 Agent 查询请求同一组 HealthKit 类型。
enum IOSHealthSummaryReadTypes {
    static let localizedDataNames: [String] = [
        "活动与体能训练",
        "心率、HRV 与体征",
        "睡眠分期",
        "身体指标与营养正念"
    ]

    static let localizedSummary = "活动与体能训练、心率与体征、睡眠分期、身体指标与营养正念"

    #if canImport(HealthKit)
    static let quantityIdentifiers: [HKQuantityTypeIdentifier] = [
        // 1. 活动
        .stepCount,
        .distanceWalkingRunning,
        .flightsClimbed,
        .activeEnergyBurned,
        .basalEnergyBurned,
        .appleExerciseTime,
        .appleStandTime,
        .timeInDaylight,
        // 2. 心脏与体征
        .heartRate,
        .restingHeartRate,
        .walkingHeartRateAverage,
        .heartRateVariabilitySDNN,
        .vo2Max,
        .oxygenSaturation,
        .respiratoryRate,
        .appleSleepingWristTemperature,
        .bloodPressureSystolic,
        .bloodPressureDiastolic,
        .bloodGlucose,
        // 4. 身体与生活
        .bodyMass,
        .bodyFatPercentage,
        .bodyMassIndex,
        .leanBodyMass,
        .dietaryWater,
        .dietaryEnergyConsumed,
        .dietaryProtein,
        .dietaryCarbohydrates,
        .dietaryFatTotal,
        .dietaryCaffeine,
    ]

    static let categoryIdentifiers: [HKCategoryTypeIdentifier] = [
        // 3. 睡眠
        .sleepAnalysis,
        // 4. 正念
        .mindfulSession,
    ]

    static var allReadTypes: Set<HKObjectType> {
        var types: Set<HKObjectType> = [HKObjectType.workoutType()]
        quantityIdentifiers.compactMap(HKQuantityType.quantityType(forIdentifier:)).forEach { types.insert($0) }
        categoryIdentifiers.compactMap(HKCategoryType.categoryType(forIdentifier:)).forEach { types.insert($0) }
        return types
    }

    static var observerSampleTypes: [HKSampleType] {
        var types: [HKSampleType] = [HKObjectType.workoutType()]
        [
            HKQuantityTypeIdentifier.stepCount,
            .heartRate,
            .heartRateVariabilitySDNN,
            .bodyMass,
            .dietaryEnergyConsumed,
        ].compactMap(HKQuantityType.quantityType(forIdentifier:)).forEach { types.append($0) }
        if let sleep = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis) {
            types.append(sleep)
        }
        return types
    }
    #endif
}

struct IOSHealthDailySteps: Identifiable, Equatable {
    let date: Date
    let stepCount: Double

    var id: Date { date }
}

struct IOSHealthStepSummary: Equatable {
    let days: [IOSHealthDailySteps]

    var todayStepCount: Double { days.last?.stepCount ?? 0 }
    var hasData: Bool { days.contains { $0.stepCount > 0 } }
}

enum IOSHealthAuthorizationRequirement: Equatable {
    case notConfigured
    case unavailable
    case shouldRequest
    case queryReady
}

@MainActor
protocol IOSHealthSummaryProviding: AnyObject {
    func authorizationRequirement() async throws -> IOSHealthAuthorizationRequirement
    func requestAuthorization() async throws
    func loadStepSummary(now: Date, calendar: Calendar) async throws -> IOSHealthStepSummary
}

@MainActor
final class IOSHealthSummaryService: IOSHealthSummaryProviding {
    private let isConfigured: Bool

    #if canImport(HealthKit)
    private let store: HKHealthStore

    init(store: HKHealthStore = HKHealthStore(), isConfigured: Bool? = nil) {
        self.store = store
        self.isConfigured = isConfigured ?? Self.currentTargetHasHealthKitEntitlementMirror()
    }
    #else
    init(isConfigured: Bool? = nil) {
        self.isConfigured = isConfigured ?? Self.currentTargetHasHealthKitEntitlementMirror()
    }
    #endif

    func authorizationRequirement() async throws -> IOSHealthAuthorizationRequirement {
        guard isConfigured else { return .notConfigured }
        #if canImport(HealthKit)
        let readTypes = IOSHealthSummaryReadTypes.allReadTypes
        guard HKHealthStore.isHealthDataAvailable(), !readTypes.isEmpty else {
            return .unavailable
        }

        return try await withCheckedThrowingContinuation { continuation in
            store.getRequestStatusForAuthorization(toShare: [], read: readTypes) { status, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                switch status {
                case .shouldRequest:
                    continuation.resume(returning: .shouldRequest)
                case .unnecessary, .unknown:
                    continuation.resume(returning: .queryReady)
                @unknown default:
                    continuation.resume(returning: .queryReady)
                }
            }
        }
        #else
        return .unavailable
        #endif
    }

    func requestAuthorization() async throws {
        guard isConfigured else { throw IOSHealthSummaryError.notConfigured }
        #if canImport(HealthKit)
        let readTypes = IOSHealthSummaryReadTypes.allReadTypes
        guard HKHealthStore.isHealthDataAvailable(), !readTypes.isEmpty else {
            throw IOSHealthSummaryError.unavailable
        }
        try await store.requestAuthorization(toShare: [], read: readTypes)
        #else
        throw IOSHealthSummaryError.unavailable
        #endif
    }

    func loadStepSummary(now: Date = Date(), calendar: Calendar = .current) async throws -> IOSHealthStepSummary {
        guard isConfigured else { throw IOSHealthSummaryError.notConfigured }
        #if canImport(HealthKit)
        guard HKHealthStore.isHealthDataAvailable(), let stepType else {
            throw IOSHealthSummaryError.unavailable
        }

        let today = calendar.startOfDay(for: now)
        guard let start = calendar.date(byAdding: .day, value: -6, to: today),
              let end = calendar.date(byAdding: .day, value: 1, to: today) else {
            throw IOSHealthSummaryError.invalidDateRange
        }

        let totals: [Date: Double] = try await withCheckedThrowingContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(
                withStart: start,
                end: end,
                options: [.strictStartDate]
            )
            let query = HKStatisticsCollectionQuery(
                quantityType: stepType,
                quantitySamplePredicate: predicate,
                options: [.cumulativeSum],
                anchorDate: today,
                intervalComponents: DateComponents(day: 1)
            )
            query.initialResultsHandler = { _, collection, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let collection else {
                    continuation.resume(returning: [:])
                    return
                }

                var result: [Date: Double] = [:]
                collection.enumerateStatistics(from: start, to: end) { statistics, _ in
                    let day = calendar.startOfDay(for: statistics.startDate)
                    guard day < end else { return }
                    result[day] = statistics.sumQuantity()?.doubleValue(for: .count()) ?? 0
                }
                continuation.resume(returning: result)
            }
            store.execute(query)
        }

        let days = (-6 ... 0).compactMap { offset -> IOSHealthDailySteps? in
            guard let date = calendar.date(byAdding: .day, value: offset, to: today) else { return nil }
            return IOSHealthDailySteps(date: date, stepCount: totals[date] ?? 0)
        }
        return IOSHealthStepSummary(days: days)
        #else
        throw IOSHealthSummaryError.unavailable
        #endif
    }

    #if canImport(HealthKit)
    private var stepType: HKQuantityType? {
        HKQuantityType.quantityType(forIdentifier: .stepCount)
    }
    #endif

    static func currentTargetHasHealthKitEntitlementMirror(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> Bool {
        let key = bundleIdentifier?.hasSuffix(".experimental-gpl") == true
            ? "AmberAgentExperimentalConfiguredEntitlements"
            : "AmberAgentConfiguredEntitlements"
        let configured = infoDictionary?[key] as? [String] ?? []
        return configured.contains("com.apple.developer.healthkit")
    }
}

struct IOSHealthAgentDailySummary: Equatable {
    let date: Date
    let steps: Double
    let activeEnergyKilocalories: Double
    let exerciseMinutes: Double
    let sleepHours: Double
    let fullSummary: IOSHealthFullDailySummary?

    init(
        date: Date,
        steps: Double,
        activeEnergyKilocalories: Double,
        exerciseMinutes: Double,
        sleepHours: Double,
        fullSummary: IOSHealthFullDailySummary? = nil
    ) {
        self.date = date
        self.steps = steps
        self.activeEnergyKilocalories = activeEnergyKilocalories
        self.exerciseMinutes = exerciseMinutes
        self.sleepHours = sleepHours
        self.fullSummary = fullSummary
    }
}

struct IOSHealthAgentWorkoutSummary: Equatable {
    let id: String?
    let activity: String
    let startedAt: Date
    let endedAt: Date?
    let durationMinutes: Double
    let energyKilocalories: Double?
    let distanceKilometers: Double?
    let avgHeartRateBpm: Double?
    let maxHeartRateBpm: Double?
    let avgPaceSecPerKm: Double?
    let sourceName: String?

    init(
        id: String? = nil,
        activity: String,
        startedAt: Date,
        endedAt: Date? = nil,
        durationMinutes: Double,
        energyKilocalories: Double?,
        distanceKilometers: Double?,
        avgHeartRateBpm: Double? = nil,
        maxHeartRateBpm: Double? = nil,
        avgPaceSecPerKm: Double? = nil,
        sourceName: String? = nil
    ) {
        self.id = id
        self.activity = activity
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationMinutes = durationMinutes
        self.energyKilocalories = energyKilocalories
        self.distanceKilometers = distanceKilometers
        self.avgHeartRateBpm = avgHeartRateBpm
        self.maxHeartRateBpm = maxHeartRateBpm
        self.avgPaceSecPerKm = avgPaceSecPerKm
        self.sourceName = sourceName
    }
}

struct IOSHealthAgentSummary: Equatable {
    let days: [IOSHealthAgentDailySummary]
    let workouts: [IOSHealthAgentWorkoutSummary]
}

@MainActor
protocol IOSHealthAgentSummaryProviding: AnyObject {
    func requestAuthorization() async throws
    func loadSummary(days: Int, includeWorkouts: Bool, now: Date, calendar: Calendar) async throws -> IOSHealthAgentSummary
    func loadSummary(
        startDateString: String?,
        endDateString: String?,
        days: Int?,
        includeWorkouts: Bool,
        now: Date,
        calendar: Calendar
    ) async throws -> IOSHealthAgentSummary
}

extension IOSHealthAgentSummaryProviding {
    func loadSummary(
        startDateString: String?,
        endDateString: String?,
        days: Int?,
        includeWorkouts: Bool,
        now: Date,
        calendar: Calendar
    ) async throws -> IOSHealthAgentSummary {
        let resolvedDays = min(max(days ?? 7, 1), 365)
        return try await loadSummary(days: resolvedDays, includeWorkouts: includeWorkouts, now: now, calendar: calendar)
    }
}

@MainActor
final class IOSHealthAgentSummaryService: IOSHealthAgentSummaryProviding {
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
        try await store.requestAuthorization(toShare: [], read: readTypes)
        #else
        throw IOSHealthSummaryError.unavailable
        #endif
    }

    func loadSummary(
        days: Int,
        includeWorkouts: Bool,
        now: Date = Date(),
        calendar: Calendar = .current
    ) async throws -> IOSHealthAgentSummary {
        try await loadSummary(
            startDateString: nil,
            endDateString: nil,
            days: days,
            includeWorkouts: includeWorkouts,
            now: now,
            calendar: calendar
        )
    }

    func loadSummary(
        startDateString: String?,
        endDateString: String?,
        days: Int?,
        includeWorkouts: Bool,
        now: Date = Date(),
        calendar: Calendar = .current
    ) async throws -> IOSHealthAgentSummary {
        #if canImport(HealthKit)
        guard HKHealthStore.isHealthDataAvailable() else { throw IOSHealthSummaryError.unavailable }
        guard let range = IOSHealthAggregation.resolveRange(
            days: days,
            startDateString: startDateString,
            endDateString: endDateString,
            defaultDays: 7,
            maxDays: 365,
            now: now,
            calendar: calendar
        ) else {
            throw IOSHealthSummaryError.invalidDateRange
        }

        let fullDays = try await loadFullDailySummaries(
            startDay: range.startDay,
            endDayExclusive: range.endDayExclusive,
            dates: range.dates,
            includeWorkouts: includeWorkouts,
            calendar: calendar
        )

        let workoutSummaries: [IOSHealthAgentWorkoutSummary] = includeWorkouts
            ? await recentWorkouts(start: range.startDay, end: range.endDayExclusive, limit: 50)
            : []

        let dailySummaries = zip(range.dates, fullDays).map { date, full in
            IOSHealthAgentDailySummary(
                date: date,
                steps: Double(full.activity?.steps ?? 0),
                activeEnergyKilocalories: full.activity?.activeEnergyKcal ?? 0,
                exerciseMinutes: full.activity?.exerciseMinutes ?? 0,
                sleepHours: full.sleep?.totalAsleepHours ?? 0,
                fullSummary: full
            )
        }
        return IOSHealthAgentSummary(days: dailySummaries, workouts: workoutSummaries)
        #else
        throw IOSHealthSummaryError.unavailable
        #endif
    }

    func loadFullDailySummaries(
        startDay: Date,
        endDayExclusive: Date,
        dates: [Date],
        includeWorkouts: Bool,
        calendar: Calendar = .current
    ) async throws -> [IOSHealthFullDailySummary] {
        #if canImport(HealthKit)
        guard HKHealthStore.isHealthDataAvailable() else { throw IOSHealthSummaryError.unavailable }
        let anchor = startDay
        let bpmUnit = HKUnit.count().unitDivided(by: .minute())
        let msUnit = HKUnit.secondUnit(with: .milli)
        let vo2Unit = HKUnit.literUnit(with: .milli)
            .unitDivided(by: HKUnit.gramUnit(with: .kilo).unitMultiplied(by: .minute()))
        let glucoseUnit = HKUnit.gramUnit(with: .milli).unitDivided(by: .literUnit(with: .deci))

        // Activity cumulative daily queries
        async let stepsQ = safeDailyCumulative(.stepCount, unit: .count(), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let distanceQ = safeDailyCumulative(.distanceWalkingRunning, unit: .meterUnit(with: .kilo), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let flightsQ = safeDailyCumulative(.flightsClimbed, unit: .count(), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let activeEnergyQ = safeDailyCumulative(.activeEnergyBurned, unit: .kilocalorie(), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let basalEnergyQ = safeDailyCumulative(.basalEnergyBurned, unit: .kilocalorie(), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let exerciseQ = safeDailyCumulative(.appleExerciseTime, unit: .minute(), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let standQ = safeDailyCumulative(.appleStandTime, unit: .minute(), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let daylightQ = safeDailyCumulative(.timeInDaylight, unit: .minute(), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)

        // Heart & Vitals discrete daily stats
        async let hrStatsQ = safeDailyDiscreteMinAvgMax(.heartRate, unit: bpmUnit, start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let restHRQ = safeDailyDiscreteAvg(.restingHeartRate, unit: bpmUnit, start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let walkHRQ = safeDailyDiscreteAvg(.walkingHeartRateAverage, unit: bpmUnit, start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let hrvQ = safeDailyDiscreteAvg(.heartRateVariabilitySDNN, unit: msUnit, start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let vo2Q = safeDailyDiscreteAvg(.vo2Max, unit: vo2Unit, start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let spo2Q = safeDailyDiscreteAvg(.oxygenSaturation, unit: .percent(), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let respQ = safeDailyDiscreteAvg(.respiratoryRate, unit: bpmUnit, start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let wristTempQ = safeDailyDiscreteAvg(.appleSleepingWristTemperature, unit: .degreeCelsius(), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let bpSysQ = safeDailyDiscreteAvg(.bloodPressureSystolic, unit: .millimeterOfMercury(), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let bpDiaQ = safeDailyDiscreteAvg(.bloodPressureDiastolic, unit: .millimeterOfMercury(), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let glucoseQ = safeDailyDiscreteAvg(.bloodGlucose, unit: glucoseUnit, start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)

        // Sleep stages per wake day
        async let sleepMapQ = safeDailySleepMetrics(start: startDay, end: endDayExclusive, calendar: calendar)

        // Body & Lifestyle
        async let bodyMassQ = safeDailyDiscreteAvg(.bodyMass, unit: .gramUnit(with: .kilo), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let bodyFatQ = safeDailyDiscreteAvg(.bodyFatPercentage, unit: .percent(), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let bmiQ = safeDailyDiscreteAvg(.bodyMassIndex, unit: .count(), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let leanMassQ = safeDailyDiscreteAvg(.leanBodyMass, unit: .gramUnit(with: .kilo), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let waterQ = safeDailyCumulative(.dietaryWater, unit: .literUnit(with: .milli), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let dietaryEnergyQ = safeDailyCumulative(.dietaryEnergyConsumed, unit: .kilocalorie(), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let proteinQ = safeDailyCumulative(.dietaryProtein, unit: .gram(), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let carbsQ = safeDailyCumulative(.dietaryCarbohydrates, unit: .gram(), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let fatQ = safeDailyCumulative(.dietaryFatTotal, unit: .gram(), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let caffeineQ = safeDailyCumulative(.dietaryCaffeine, unit: .gramUnit(with: .milli), start: startDay, end: endDayExclusive, anchor: anchor, calendar: calendar)
        async let mindfulQ = safeDailyMindfulMinutes(start: startDay, end: endDayExclusive, calendar: calendar)

        // Workouts per day
        async let workoutsByDayQ = includeWorkouts
            ? safeWorkoutsByDay(start: startDay, end: endDayExclusive, calendar: calendar)
            : [:]

        let (steps, distance, flights, activeEnergy, basalEnergy, exercise, stand, daylight) = await (
            stepsQ, distanceQ, flightsQ, activeEnergyQ, basalEnergyQ, exerciseQ, standQ, daylightQ
        )
        let (hrStats, restHR, walkHR, hrv, vo2, spo2, resp, wristTemp, bpSys, bpDia, glucose) = await (
            hrStatsQ, restHRQ, walkHRQ, hrvQ, vo2Q, spo2Q, respQ, wristTempQ, bpSysQ, bpDiaQ, glucoseQ
        )
        let sleepMap = await sleepMapQ
        let (bodyMass, bodyFat, bmi, leanMass, water, dietaryEnergy, protein, carbs, fat, caffeine, mindful) = await (
            bodyMassQ, bodyFatQ, bmiQ, leanMassQ, waterQ, dietaryEnergyQ, proteinQ, carbsQ, fatQ, caffeineQ, mindfulQ
        )
        let workoutsByDay = await workoutsByDayQ

        let capturedAtMs = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
        let tzId = calendar.timeZone.identifier

        return dates.map { rawDate in
            let day = calendar.startOfDay(for: rawDate)
            let dayWorkouts = workoutsByDay[day]
            let workoutCount = dayWorkouts.map(\.count)
            let workoutDuration = dayWorkouts.map { list in
                IOSHealthAggregation.round2(list.reduce(0.0) { $0 + $1.durationMinutes })
            }

            let activity = IOSHealthActivityDailyMetrics(
                steps: steps[day].map { Int($0.rounded()) },
                distanceWalkingRunningKm: distance[day].map(IOSHealthAggregation.round2),
                flightsClimbed: flights[day].map { Int($0.rounded()) },
                activeEnergyKcal: activeEnergy[day].map(IOSHealthAggregation.round2),
                basalEnergyKcal: basalEnergy[day].map(IOSHealthAggregation.round2),
                exerciseMinutes: exercise[day].map(IOSHealthAggregation.round2),
                standMinutes: stand[day].map(IOSHealthAggregation.round2),
                timeInDaylightMinutes: daylight[day].map(IOSHealthAggregation.round2),
                workoutCount: workoutCount,
                workoutDurationMinutes: workoutDuration
            )

            let hr = hrStats[day]
            let heartAndVitals = IOSHealthHeartVitalsDailyMetrics(
                heartRateAvgBpm: hr?.avg.map(IOSHealthAggregation.round2),
                heartRateMinBpm: hr?.min.map(IOSHealthAggregation.round2),
                heartRateMaxBpm: hr?.max.map(IOSHealthAggregation.round2),
                restingHeartRateBpm: restHR[day].map(IOSHealthAggregation.round2),
                walkingHeartRateAvgBpm: walkHR[day].map(IOSHealthAggregation.round2),
                hrvSdnnMs: hrv[day].map(IOSHealthAggregation.round2),
                vo2MaxMlKgMin: vo2[day].map(IOSHealthAggregation.round2),
                bloodOxygenPct: spo2[day].map { IOSHealthAggregation.round2($0 * 100.0) },
                respiratoryRateBpm: resp[day].map(IOSHealthAggregation.round2),
                sleepingWristTempDeltaC: wristTemp[day].map(IOSHealthAggregation.round2),
                bloodPressureSystolicMmHg: bpSys[day].map(IOSHealthAggregation.round2),
                bloodPressureDiastolicMmHg: bpDia[day].map(IOSHealthAggregation.round2),
                bloodGlucoseMgDl: glucose[day].map(IOSHealthAggregation.round2)
            )

            let sleep = sleepMap[day]

            let bodyAndLifestyle = IOSHealthBodyLifestyleDailyMetrics(
                bodyMassKg: bodyMass[day].map(IOSHealthAggregation.round2),
                bodyFatPct: bodyFat[day].map { IOSHealthAggregation.round2($0 * 100.0) },
                bmi: bmi[day].map(IOSHealthAggregation.round2),
                leanBodyMassKg: leanMass[day].map(IOSHealthAggregation.round2),
                waterMl: water[day].map(IOSHealthAggregation.round2),
                dietaryEnergyKcal: dietaryEnergy[day].map(IOSHealthAggregation.round2),
                proteinGrams: protein[day].map(IOSHealthAggregation.round2),
                carbsGrams: carbs[day].map(IOSHealthAggregation.round2),
                fatGrams: fat[day].map(IOSHealthAggregation.round2),
                caffeineMg: caffeine[day].map(IOSHealthAggregation.round2),
                mindfulMinutes: mindful[day].map(IOSHealthAggregation.round2)
            )

            return IOSHealthFullDailySummary(
                date: IOSHealthAggregation.dayString(from: day, calendar: calendar),
                capturedAtEpochMs: capturedAtMs,
                timezone: tzId,
                activity: activity.isEmpty ? nil : activity,
                heartAndVitals: heartAndVitals.isEmpty ? nil : heartAndVitals,
                sleep: sleep?.isEmpty == false ? sleep : nil,
                bodyAndLifestyle: bodyAndLifestyle.isEmpty ? nil : bodyAndLifestyle,
                workouts: dayWorkouts?.isEmpty == false ? dayWorkouts : nil
            )
        }
        #else
        throw IOSHealthSummaryError.unavailable
        #endif
    }

    #if canImport(HealthKit)
    private var readTypes: Set<HKObjectType> {
        IOSHealthSummaryReadTypes.allReadTypes
    }

    private struct MinAvgMax {
        let min: Double?
        let avg: Double?
        let max: Double?
    }

    private func safeDailyCumulative(
        _ identifier: HKQuantityTypeIdentifier,
        unit: HKUnit,
        start: Date,
        end: Date,
        anchor: Date,
        calendar: Calendar
    ) async -> [Date: Double] {
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else { return [:] }
        return await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [.strictStartDate])
            let query = HKStatisticsCollectionQuery(
                quantityType: type,
                quantitySamplePredicate: predicate,
                options: [.cumulativeSum],
                anchorDate: anchor,
                intervalComponents: DateComponents(day: 1)
            )
            query.initialResultsHandler = { _, collection, error in
                guard error == nil, let collection else {
                    continuation.resume(returning: [:])
                    return
                }
                var values: [Date: Double] = [:]
                collection.enumerateStatistics(from: start, to: end) { statistics, _ in
                    let day = calendar.startOfDay(for: statistics.startDate)
                    guard day < end,
                          let sum = statistics.sumQuantity()?.doubleValue(for: unit) else { return }
                    values[day] = sum
                }
                continuation.resume(returning: values)
            }
            store.execute(query)
        }
    }

    private func safeDailyDiscreteAvg(
        _ identifier: HKQuantityTypeIdentifier,
        unit: HKUnit,
        start: Date,
        end: Date,
        anchor: Date,
        calendar: Calendar
    ) async -> [Date: Double] {
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else { return [:] }
        return await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [.strictStartDate])
            let query = HKStatisticsCollectionQuery(
                quantityType: type,
                quantitySamplePredicate: predicate,
                options: [.discreteAverage],
                anchorDate: anchor,
                intervalComponents: DateComponents(day: 1)
            )
            query.initialResultsHandler = { _, collection, error in
                guard error == nil, let collection else {
                    continuation.resume(returning: [:])
                    return
                }
                var values: [Date: Double] = [:]
                collection.enumerateStatistics(from: start, to: end) { statistics, _ in
                    let day = calendar.startOfDay(for: statistics.startDate)
                    guard day < end,
                          let avg = statistics.averageQuantity()?.doubleValue(for: unit) else { return }
                    values[day] = avg
                }
                continuation.resume(returning: values)
            }
            store.execute(query)
        }
    }

    private func safeDailyDiscreteMinAvgMax(
        _ identifier: HKQuantityTypeIdentifier,
        unit: HKUnit,
        start: Date,
        end: Date,
        anchor: Date,
        calendar: Calendar
    ) async -> [Date: MinAvgMax] {
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else { return [:] }
        return await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [.strictStartDate])
            let query = HKStatisticsCollectionQuery(
                quantityType: type,
                quantitySamplePredicate: predicate,
                options: [.discreteAverage, .discreteMin, .discreteMax],
                anchorDate: anchor,
                intervalComponents: DateComponents(day: 1)
            )
            query.initialResultsHandler = { _, collection, error in
                guard error == nil, let collection else {
                    continuation.resume(returning: [:])
                    return
                }
                var values: [Date: MinAvgMax] = [:]
                collection.enumerateStatistics(from: start, to: end) { statistics, _ in
                    let day = calendar.startOfDay(for: statistics.startDate)
                    guard day < end else { return }
                    let minV = statistics.minimumQuantity()?.doubleValue(for: unit)
                    let avgV = statistics.averageQuantity()?.doubleValue(for: unit)
                    let maxV = statistics.maximumQuantity()?.doubleValue(for: unit)
                    if minV != nil || avgV != nil || maxV != nil {
                        values[day] = MinAvgMax(min: minV, avg: avgV, max: maxV)
                    }
                }
                continuation.resume(returning: values)
            }
            store.execute(query)
        }
    }

    private func safeDailySleepMetrics(
        start: Date,
        end: Date,
        calendar: Calendar
    ) async -> [Date: IOSHealthSleepDailyMetrics] {
        guard let type = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis) else { return [:] }
        let lookback = calendar.date(byAdding: .hour, value: -12, to: start) ?? start
        let samples: [HKCategorySample] = await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(withStart: lookback, end: end, options: [])
            let query = HKSampleQuery(
                sampleType: type,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: nil
            ) { _, samples, error in
                if error != nil {
                    continuation.resume(returning: [])
                } else {
                    continuation.resume(returning: (samples as? [HKCategorySample]) ?? [])
                }
            }
            store.execute(query)
        }
        var grouped: [Date: [IOSHealthAggregation.RawSleepSegmentInput]] = [:]
        for sample in samples {
            guard sample.endDate >= start, sample.endDate < end,
                  let stage = IOSHealthAggregation.sleepStage(from: sample.value) else { continue }
            let wakeDay = calendar.startOfDay(for: sample.endDate)
            grouped[wakeDay, default: []].append(IOSHealthAggregation.RawSleepSegmentInput(
                stage: stage,
                startDate: sample.startDate,
                endDate: sample.endDate,
                sourceName: sample.sourceRevision.source.name
            ))
        }
        var result: [Date: IOSHealthSleepDailyMetrics] = [:]
        for (day, segments) in grouped {
            let payload = IOSHealthAggregation.aggregateSleepStages(segments: segments, timeZone: calendar.timeZone)
            if !payload.totals.isEmpty {
                result[day] = payload.totals
            }
        }
        return result
    }

    private func safeDailyMindfulMinutes(
        start: Date,
        end: Date,
        calendar: Calendar
    ) async -> [Date: Double] {
        guard let type = HKCategoryType.categoryType(forIdentifier: .mindfulSession) else { return [:] }
        let samples: [HKCategorySample] = await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [.strictStartDate])
            let query = HKSampleQuery(
                sampleType: type,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: nil
            ) { _, samples, error in
                if error != nil {
                    continuation.resume(returning: [])
                } else {
                    continuation.resume(returning: (samples as? [HKCategorySample]) ?? [])
                }
            }
            store.execute(query)
        }
        var minutesByDay: [Date: Double] = [:]
        for sample in samples {
            let day = calendar.startOfDay(for: sample.startDate)
            let mins = max(0, sample.endDate.timeIntervalSince(sample.startDate) / 60.0)
            if mins > 0 {
                minutesByDay[day, default: 0] += mins
            }
        }
        return minutesByDay
    }

    private func safeWorkoutsByDay(
        start: Date,
        end: Date,
        calendar: Calendar
    ) async -> [Date: [IOSHealthWorkoutOverview]] {
        let list = await recentWorkouts(start: start, end: end, limit: 200)
        var byDay: [Date: [IOSHealthWorkoutOverview]] = [:]
        for workout in list {
            let day = calendar.startOfDay(for: workout.startedAt)
            let overview = IOSHealthWorkoutOverview(
                id: workout.id ?? UUID().uuidString,
                activity: workout.activity,
                startedAtIso: IOSHealthAggregation.isoString(from: workout.startedAt, timeZone: calendar.timeZone),
                endedAtIso: IOSHealthAggregation.isoString(
                    from: workout.endedAt ?? workout.startedAt.addingTimeInterval(workout.durationMinutes * 60),
                    timeZone: calendar.timeZone
                ),
                durationMinutes: IOSHealthAggregation.round2(workout.durationMinutes),
                energyKcal: workout.energyKilocalories.map(IOSHealthAggregation.round2),
                distanceKm: workout.distanceKilometers.map(IOSHealthAggregation.round2),
                avgHeartRateBpm: workout.avgHeartRateBpm.map(IOSHealthAggregation.round2),
                maxHeartRateBpm: workout.maxHeartRateBpm.map(IOSHealthAggregation.round2),
                avgPaceSecPerKm: workout.avgPaceSecPerKm,
                sourceName: workout.sourceName
            )
            byDay[day, default: []].append(overview)
        }
        return byDay
    }

    private func recentWorkouts(start: Date, end: Date, limit: Int) async -> [IOSHealthAgentWorkoutSummary] {
        let samples: [HKWorkout] = await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [.strictStartDate])
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
            let query = HKSampleQuery(
                sampleType: HKObjectType.workoutType(),
                predicate: predicate,
                limit: limit,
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

        return samples.map { workout in
            let hrStats = hrType.flatMap { workout.statistics(for: $0) }
            let energy = energyType.flatMap { workout.statistics(for: $0)?.sumQuantity()?.doubleValue(for: .kilocalorie()) }
                ?? workout.totalEnergyBurned?.doubleValue(for: .kilocalorie())
            let distanceKm = workout.totalDistance?.doubleValue(for: .meterUnit(with: .kilo))
            let pace = IOSHealthAggregation.computePaceSecPerKm(durationSeconds: workout.duration, distanceKm: distanceKm)
            return IOSHealthAgentWorkoutSummary(
                id: workout.uuid.uuidString,
                activity: IOSHealthAggregation.activityName(workout.workoutActivityType),
                startedAt: workout.startDate,
                endedAt: workout.endDate,
                durationMinutes: workout.duration / 60,
                energyKilocalories: energy,
                distanceKilometers: distanceKm,
                avgHeartRateBpm: hrStats?.averageQuantity()?.doubleValue(for: bpmUnit),
                maxHeartRateBpm: hrStats?.maximumQuantity()?.doubleValue(for: bpmUnit),
                avgPaceSecPerKm: pace,
                sourceName: workout.sourceRevision.source.name
            )
        }
    }
    #endif
}

enum IOSHealthAgentToolCatalog {
    static let toolName = "health_summary_read"
    static let detailToolName = "health_detail_read"
    static let toolNames: Set<String> = [toolName, detailToolName]
}

@MainActor
enum IOSHealthAgentToolExecutor {
    private static let allowedKeys: Set<String> = [
        "days", "start_date", "end_date", "include_workouts"
    ]

    private struct Arguments: Decodable {
        let days: Int?
        let startDate: String?
        let endDate: String?
        let includeWorkouts: Bool?

        enum CodingKeys: String, CodingKey {
            case days
            case startDate = "start_date"
            case endDate = "end_date"
            case includeWorkouts = "include_workouts"
        }
    }

    static func execute(
        input: String,
        service: any IOSHealthAgentSummaryProviding = IOSHealthAgentSummaryService(),
        now: Date = Date(),
        calendar: Calendar = .current
    ) async -> String {
        guard let data = input.data(using: .utf8),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return failure("参数无效；只支持 days、start_date、end_date 与 include_workouts。")
        }
        object.removeValue(forKey: "display_title")
        guard Set(object.keys).isSubset(of: allowedKeys) else {
            return failure("参数无效；只支持 days、start_date、end_date 与 include_workouts。")
        }
        guard let arguments = try? JSONDecoder().decode(Arguments.self, from: data) else {
            return failure("参数类型无效；days 必须是整数，start_date/end_date 必须是 YYYY-MM-DD 字符串，include_workouts 必须是布尔值。")
        }
        if arguments.startDate != nil || arguments.endDate != nil {
            guard IOSHealthAggregation.resolveRange(
                days: arguments.days,
                startDateString: arguments.startDate,
                endDateString: arguments.endDate,
                defaultDays: 7,
                maxDays: 365,
                now: now,
                calendar: calendar
            ) != nil else {
                return failure("日期格式无效或范围不合法；请使用 YYYY-MM-DD 且结束日期不早于开始日期。")
            }
        }
        let days = arguments.days.map { min(max($0, 1), 365) }
        let includeWorkouts = arguments.includeWorkouts ?? true
        do {
            try await service.requestAuthorization()
            try Task.checkCancellation()
            let summary = try await service.loadSummary(
                startDateString: arguments.startDate,
                endDateString: arguments.endDate,
                days: days,
                includeWorkouts: includeWorkouts,
                now: now,
                calendar: calendar
            )
            let formatter = ISO8601DateFormatter()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]

            let dayPayloads: [[String: Any]] = summary.days.map { day in
                var entry: [String: Any] = [
                    "date": formatter.string(from: day.date),
                    "day": IOSHealthAggregation.dayString(from: day.date, calendar: calendar),
                    "steps": Int(day.steps.rounded()),
                    "active_energy_kcal": day.activeEnergyKilocalories,
                    "exercise_minutes": day.exerciseMinutes,
                    "sleep_hours": day.sleepHours,
                ]
                if let full = day.fullSummary,
                   let fullData = try? encoder.encode(full),
                   let fullDict = try? JSONSerialization.jsonObject(with: fullData) as? [String: Any] {
                    if let activity = fullDict["activity"] { entry["activity"] = activity }
                    if let heart = fullDict["heartAndVitals"] { entry["heart_and_vitals"] = heart }
                    if let sleep = fullDict["sleep"] { entry["sleep"] = sleep }
                    if let body = fullDict["bodyAndLifestyle"] { entry["body_and_lifestyle"] = body }
                }
                return entry
            }

            let workoutPayloads: [[String: Any]] = summary.workouts.map { workout in
                var value: [String: Any] = [
                    "activity": workout.activity,
                    "started_at": formatter.string(from: workout.startedAt),
                    "duration_minutes": IOSHealthAggregation.round2(workout.durationMinutes),
                ]
                workout.id.map { value["id"] = $0 }
                workout.endedAt.map { value["ended_at"] = formatter.string(from: $0) }
                workout.energyKilocalories.map { value["energy_kcal"] = IOSHealthAggregation.round2($0) }
                workout.distanceKilometers.map { value["distance_km"] = IOSHealthAggregation.round2($0) }
                workout.avgHeartRateBpm.map { value["avg_heart_rate_bpm"] = IOSHealthAggregation.round2($0) }
                workout.maxHeartRateBpm.map { value["max_heart_rate_bpm"] = IOSHealthAggregation.round2($0) }
                workout.avgPaceSecPerKm.map { value["avg_pace_sec_per_km"] = $0 }
                workout.sourceName.map { value["source_name"] = $0 }
                return value
            }

            return json([
                "ok": true,
                "tool": IOSHealthAgentToolCatalog.toolName,
                "privacy": "user_authorized_health_data",
                "days": dayPayloads,
                "workouts": workoutPayloads,
            ])
        } catch {
            return failure(error.localizedDescription)
        }
    }

    private static func failure(_ reason: String) -> String {
        json(["ok": false, "tool": IOSHealthAgentToolCatalog.toolName, "reason": reason])
    }

    private static func json(_ payload: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return #"{"ok":false,"tool":"health_summary_read","reason":"无法编码健康摘要。"}"#
        }
        return String(decoding: data, as: UTF8.self)
    }
}

enum IOSHealthSummaryError: LocalizedError {
    case notConfigured
    case unavailable
    case invalidDateRange

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            "此构建未配置 HealthKit。"
        case .unavailable:
            "当前设备无法使用健康数据。"
        case .invalidDateRange:
            "无法生成请求的日期范围。"
        }
    }
}

@MainActor
@Observable
final class IOSHealthSummaryViewModel {
    enum State: Equatable {
        case loading
        case notConfigured
        case permissionRequired
        case unavailable
        case empty(IOSHealthStepSummary)
        case loaded(IOSHealthStepSummary)
        case failed(String)
    }

    private(set) var state: State = .loading
    private(set) var isRequesting = false
    @ObservationIgnored private let service: any IOSHealthSummaryProviding
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let calendar: Calendar

    init(
        service: any IOSHealthSummaryProviding = IOSHealthSummaryService(),
        now: @escaping () -> Date = Date.init,
        calendar: Calendar = .current
    ) {
        self.service = service
        self.now = now
        self.calendar = calendar
    }

    func load() async {
        state = .loading
        do {
            switch try await service.authorizationRequirement() {
            case .notConfigured:
                state = .notConfigured
            case .unavailable:
                state = .unavailable
            case .shouldRequest:
                state = .permissionRequired
            case .queryReady:
                try await loadSummary()
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func requestAccess() async {
        guard !isRequesting else { return }
        isRequesting = true
        state = .loading
        defer { isRequesting = false }

        do {
            try await service.requestAuthorization()
            try await loadSummary()
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func loadSummary() async throws {
        let summary = try await service.loadStepSummary(now: now(), calendar: calendar)
        state = summary.hasData ? .loaded(summary) : .empty(summary)
    }
}

@MainActor
struct IOSHealthSummaryView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var model: IOSHealthSummaryViewModel
    @State private var syncService: IOSHealthSyncService

    init(
        model: IOSHealthSummaryViewModel = IOSHealthSummaryViewModel(),
        syncService: IOSHealthSyncService = .shared
    ) {
        _model = State(initialValue: model)
        _syncService = State(initialValue: syncService)
    }

    var body: some View {
        ZStack {
            AmberTheme.background.ignoresSafeArea()

            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(spacing: 0) {
                        privacySection
                        cloudSyncSection
                        stateSection
                    }
                    .padding(.bottom, 36)
                }
                .scrollIndicators(.hidden)
                .refreshable { await model.load() }
            }
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .task { await model.load() }
    }

    private var header: some View {
        HStack {
            AmberGlassCircleButton(systemImage: "chevron.left", accessibilityLabel: "返回设置", size: 44, symbolSize: 20) {
                dismiss()
            }
            Spacer()
            Text("健康摘要")
                .font(.title2.weight(.bold))
                .foregroundStyle(AmberTheme.foreground)
            Spacer()
            Color.clear.frame(width: 44, height: 44)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 18)
    }

    private var privacySection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "隐私")
            AmberFormGroup {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(AmberTheme.accent)
                        .frame(width: 28, height: 28)
                    Text("可授权读取\(IOSHealthSummaryReadTypes.localizedSummary)，用于本页摘要和对话分析。含健康数据的会话不会进入 Amber 同步备份。")
                        .font(.subheadline)
                        .foregroundStyle(AmberTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
            }
        }
    }

    private var cloudSyncSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "跨端同步")
            AmberFormGroup {
                VStack(spacing: 0) {
                    Toggle(isOn: Binding(
                        get: { syncService.isSyncEnabled },
                        set: { syncService.setSyncEnabled($0) }
                    )) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("同步健康数据到 Amber 云端")
                                .font(.body.weight(.medium))
                                .foregroundStyle(AmberTheme.foreground)
                            Text("默认关闭。开启后增量同步近 90 天概览与近 30 天细节，供各端与云端助手读取。")
                                .font(.caption)
                                .foregroundStyle(AmberTheme.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .tint(AmberTheme.accent)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)

                    if syncService.isSyncEnabled {
                        Divider()
                            .padding(.leading, 14)
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                if syncService.isSyncing {
                                    Text("正在增量同步…")
                                        .font(.caption)
                                        .foregroundStyle(AmberTheme.muted)
                                } else if let err = syncService.lastSyncError {
                                    Text(err)
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                        .fixedSize(horizontal: false, vertical: true)
                                } else if let last = syncService.lastSyncedAt {
                                    Text("上次同步：\(last.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption)
                                        .foregroundStyle(AmberTheme.muted)
                                } else {
                                    Text("等待首次同步")
                                        .font(.caption)
                                        .foregroundStyle(AmberTheme.muted)
                                }
                            }
                            Spacer()
                            Button {
                                Task { _ = await syncService.syncNow(forceFull: false) }
                            } label: {
                                if syncService.isSyncing {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Text("立即同步")
                                        .font(.subheadline.weight(.medium))
                                }
                            }
                            .buttonStyle(.bordered)
                            .tint(AmberTheme.accent)
                            .disabled(syncService.isSyncing)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var stateSection: some View {
        switch model.state {
        case .loading:
            statusCard(title: "正在读取健康摘要", message: "步数只在本机查询。", systemImage: "heart.text.clipboard") {
                ProgressView().tint(AmberTheme.accent)
            }
        case .notConfigured:
            statusCard(title: "此构建未启用健康摘要", message: "请使用支持 Apple 健康的 Amber 版本。", systemImage: "heart.slash", action: nil)
        case .permissionRequired:
            statusCard(title: "连接 Apple 健康", message: "授权后可读取\(IOSHealthSummaryReadTypes.localizedSummary)。", systemImage: "heart.text.clipboard") {
                Button("允许读取健康数据") {
                    Task { await model.requestAccess() }
                }
                .buttonStyle(.borderedProminent)
                .tint(AmberTheme.accent)
                .disabled(model.isRequesting)
            }
        case .unavailable:
            statusCard(title: "此设备不支持健康数据", message: "请在支持 Apple 健康的 iPhone 上使用。", systemImage: "heart.slash", action: nil)
        case .empty:
            statusCard(title: "暂时没有可读取的步数", message: "可能是近 7 日没有记录，或尚未允许 Amber 读取步数。可在“健康”App 的头像 → App → Amber 中检查授权。", systemImage: "figure.walk", action: nil)
        case .loaded(let summary):
            summarySection(summary)
        case .failed(let message):
            statusCard(title: "无法读取健康摘要", message: message, systemImage: "exclamationmark.triangle") {
                Button("重试") { Task { await model.load() } }
                    .buttonStyle(.bordered)
                    .tint(AmberTheme.accent)
            }
        }
    }

    private func summarySection(_ summary: IOSHealthStepSummary) -> some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "步数")
            AmberFormGroup {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("今天")
                            .font(.subheadline)
                            .foregroundStyle(AmberTheme.muted)
                        Text(summary.todayStepCount, format: .number.precision(.fractionLength(0)))
                            .font(.system(.largeTitle, design: .rounded, weight: .bold))
                            .foregroundStyle(AmberTheme.foreground)
                            .contentTransition(.numericText())
                        Text("步")
                            .font(.caption)
                            .foregroundStyle(AmberTheme.muted)
                    }
                    IOSHealthWeekChart(days: summary.days)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
            }
        }
    }

    private func statusCard<Action: View>(
        title: String,
        message: String,
        systemImage: String,
        @ViewBuilder action: () -> Action
    ) -> some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "状态")
            AmberFormGroup {
                VStack(spacing: 12) {
                    Image(systemName: systemImage)
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(AmberTheme.accent)
                    VStack(spacing: 5) {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(AmberTheme.foreground)
                            .multilineTextAlignment(.center)
                        Text(message)
                            .font(.subheadline)
                            .foregroundStyle(AmberTheme.muted)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    action()
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 20)
                .padding(.vertical, 22)
            }
        }
    }

    private func statusCard(
        title: String,
        message: String,
        systemImage: String,
        action: (() -> Void)?
    ) -> some View {
        statusCard(title: title, message: message, systemImage: systemImage) {
            if let action {
                Button("继续", action: action)
            }
        }
    }
}

private struct IOSHealthWeekChart: View {
    let days: [IOSHealthDailySteps]

    private var peak: Double {
        Swift.max(days.map(\.stepCount).max() ?? 0, 1)
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            ForEach(days) { day in
                VStack(spacing: 6) {
                    Spacer(minLength: 0)
                    Capsule(style: .continuous)
                        .fill(AmberTheme.accent.gradient)
                        .frame(height: Swift.max(4, 68 * day.stepCount / peak))
                    Text(weekday(for: day.date))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(AmberTheme.muted)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(weekday(for: day.date))，\(Int(day.stepCount.rounded())) 步")
            }
        }
        .frame(minHeight: 92)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("近 7 日步数")
    }

    private func weekday(for date: Date) -> String {
        date.formatted(
            .dateTime
                .weekday(.narrow)
                .locale(IOSAppLanguagePreference.selected().resolvedLocale())
        )
    }
}

import CryptoKit
import Foundation
import Observation
import UIKit

#if canImport(HealthKit)
import HealthKit
#endif

// MARK: - Opt-in Preference Store (Default OFF)

@MainActor
final class IOSHealthSyncPreferenceStore {
    static let shared = IOSHealthSyncPreferenceStore()

    private static let enabledKey = "ios.health.cloudSync.enabled.v1"
    private static let lastSyncedAtMsKey = "ios.health.cloudSync.lastSyncedAtMs.v1"
    private static let syncedDeviceKey = "ios.health.cloudSync.syncedDevice.v1"
    private static let shardHashesKey = "ios.health.cloudSync.shardHashes.v1"

    private let defaults: UserDefaults
    var onChanged: (@MainActor (Bool) -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isSyncEnabled: Bool {
        get { defaults.bool(forKey: Self.enabledKey) }
        set {
            let old = defaults.bool(forKey: Self.enabledKey)
            guard old != newValue else { return }
            defaults.set(newValue, forKey: Self.enabledKey)
            onChanged?(newValue)
        }
    }

    var lastSyncedAtMs: Int64? {
        get {
            let raw = defaults.object(forKey: Self.lastSyncedAtMsKey) as? NSNumber
            return raw?.int64Value
        }
        set {
            if let newValue {
                defaults.set(NSNumber(value: newValue), forKey: Self.lastSyncedAtMsKey)
            } else {
                defaults.removeObject(forKey: Self.lastSyncedAtMsKey)
            }
        }
    }

    var syncedDeviceID: String? {
        get { defaults.string(forKey: Self.syncedDeviceKey) }
        set { defaults.set(newValue, forKey: Self.syncedDeviceKey) }
    }

    var shardHashes: [String: String] {
        get { (defaults.dictionary(forKey: Self.shardHashesKey) as? [String: String]) ?? [:] }
        set { defaults.set(newValue, forKey: Self.shardHashesKey) }
    }

    func clearSyncCursor() {
        defaults.removeObject(forKey: Self.syncedDeviceKey)
        defaults.removeObject(forKey: Self.shardHashesKey)
        defaults.removeObject(forKey: Self.lastSyncedAtMsKey)
    }
}

// MARK: - Wire DTOs (Aligned with docs/architecture/health-sync-contract-v1.md)

struct IOSHealthSyncSourceDevice: Codable, Equatable, Sendable {
    let deviceId: String?
    let deviceName: String
    let platform: String
    let appVersion: String
}

enum IOSHealthDetailPayloadEnvelope: Equatable, Sendable, Encodable {
    case sleepStages(IOSHealthSleepStagesPayload)
    case heartRateSeries(IOSHealthHeartRateSeriesPayload)
    case hrvSeries(IOSHealthHRVSeriesPayload)
    case workoutsDetail(IOSHealthWorkoutsDetailPayload)
    case vitals(IOSHealthVitalsDetailPayload)
    case bodyComposition(IOSHealthBodyCompositionPayload)
    case nutrition(IOSHealthNutritionDetailPayload)
    case activityHourly(IOSHealthActivityHourlyPayload)

    func encode(to encoder: Encoder) throws {
        switch self {
        case .sleepStages(let value): try value.encode(to: encoder)
        case .heartRateSeries(let value): try value.encode(to: encoder)
        case .hrvSeries(let value): try value.encode(to: encoder)
        case .workoutsDetail(let value): try value.encode(to: encoder)
        case .vitals(let value): try value.encode(to: encoder)
        case .bodyComposition(let value): try value.encode(to: encoder)
        case .nutrition(let value): try value.encode(to: encoder)
        case .activityHourly(let value): try value.encode(to: encoder)
        }
    }
}

struct IOSHealthSyncDetailShard: Equatable, Sendable, Encodable {
    let date: String
    let domain: String
    let capturedAtEpochMs: Int64
    let payload: IOSHealthDetailPayloadEnvelope
}

struct IOSHealthSyncRequest: Equatable, Sendable, Encodable {
    let schemaVersion: Int
    let sourceDevice: IOSHealthSyncSourceDevice
    let capturedAtEpochMs: Int64
    let timezone: String
    let dailySummaries: [IOSHealthFullDailySummary]
    let details: [IOSHealthSyncDetailShard]
}

struct IOSHealthSyncResponse: Codable, Equatable, Sendable {
    let ok: Bool
    let schemaVersion: Int
    let deviceId: String
    let upsertedSummaries: Int
    let upsertedDetails: Int
    let skippedStaleSummaries: Int
    let skippedStaleDetails: Int
    let prunedExpiredShards: Int
    let serverTimeMs: Int64
}

protocol IOSHealthSyncTransport: Sendable {
    func syncHealth(_ request: IOSHealthSyncRequest) async throws -> IOSHealthSyncResponse
    func deleteSyncedHealth() async throws
}

extension MacGatewayClient: IOSHealthSyncTransport {
    func syncHealth(_ request: IOSHealthSyncRequest) async throws -> IOSHealthSyncResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = try encoder.encode(request)
        let data = try await sendData("POST", "/v2/health/sync", bodyData: body, slow: true)
        return try JSONDecoder().decode(IOSHealthSyncResponse.self, from: data)
    }

    func deleteSyncedHealth() async throws {
        _ = try await sendData("DELETE", "/v2/health/sync")
    }
}

// MARK: - Incremental Health Sync Coordinator

enum IOSHealthSyncTrigger: Equatable, Sendable {
    case foreground
    case observer
    case manual
    case toggleEnabled
}

enum IOSHealthSyncOutcome: Equatable, Sendable {
    case disabled
    case notPaired
    case throttled
    case unchanged
    case synced(summaries: Int, details: Int)
    case failed(String)
}

@MainActor
protocol IOSHealthSyncDataSource: AnyObject {
    func loadFullDailySummaries(
        startDay: Date,
        endDayExclusive: Date,
        dates: [Date],
        includeWorkouts: Bool,
        calendar: Calendar
    ) async throws -> [IOSHealthFullDailySummary]

    func loadDetailShards(
        dates: [Date],
        calendar: Calendar
    ) async throws -> [IOSHealthSyncDetailShard]
}

@MainActor
final class IOSDefaultHealthSyncDataSource: IOSHealthSyncDataSource {
    private let summaryService: IOSHealthAgentSummaryService
    private let detailService: IOSHealthDetailService

    init(
        summaryService: IOSHealthAgentSummaryService = IOSHealthAgentSummaryService(),
        detailService: IOSHealthDetailService = IOSHealthDetailService()
    ) {
        self.summaryService = summaryService
        self.detailService = detailService
    }

    func loadFullDailySummaries(
        startDay: Date,
        endDayExclusive: Date,
        dates: [Date],
        includeWorkouts: Bool,
        calendar: Calendar
    ) async throws -> [IOSHealthFullDailySummary] {
        try await summaryService.loadFullDailySummaries(
            startDay: startDay,
            endDayExclusive: endDayExclusive,
            dates: dates,
            includeWorkouts: includeWorkouts,
            calendar: calendar
        )
    }

    func loadDetailShards(
        dates: [Date],
        calendar: Calendar
    ) async throws -> [IOSHealthSyncDetailShard] {
        var shards: [IOSHealthSyncDetailShard] = []
        for day in dates {
            try Task.checkCancellation()
            guard let nextDay = calendar.date(byAdding: .day, value: 1, to: day) else { continue }
            let dayStr = IOSHealthAggregation.dayString(from: day, calendar: calendar)
            for domain in IOSHealthDetailDomain.allCases {
                let req = IOSHealthDetailQueryRequest(
                    domain: domain,
                    startDay: day,
                    endDayExclusive: nextDay,
                    startDateString: dayStr,
                    endDateString: dayStr,
                    workoutId: nil,
                    bucketMinutes: 15,
                    limit: 100
                )
                guard let resp = try? await detailService.loadDetail(request: req, calendar: calendar) else {
                    continue
                }
                if let shard = Self.nonEmptyShard(date: dayStr, response: resp) {
                    shards.append(shard)
                }
            }
        }
        return shards
    }

    static func nonEmptyShard(date: String, response: IOSHealthDetailQueryResponse) -> IOSHealthSyncDetailShard? {
        switch response.domain {
        case .sleepStages:
            guard let p = response.sleepStages, !p.segments.isEmpty else { return nil }
            return IOSHealthSyncDetailShard(date: date, domain: response.domain.rawValue, capturedAtEpochMs: response.capturedAtEpochMs, payload: .sleepStages(p))
        case .heartRateSeries:
            guard let p = response.heartRateSeries, !p.buckets.isEmpty else { return nil }
            return IOSHealthSyncDetailShard(date: date, domain: response.domain.rawValue, capturedAtEpochMs: response.capturedAtEpochMs, payload: .heartRateSeries(p))
        case .hrvSeries:
            guard let p = response.hrvSeries, !p.samples.isEmpty else { return nil }
            return IOSHealthSyncDetailShard(date: date, domain: response.domain.rawValue, capturedAtEpochMs: response.capturedAtEpochMs, payload: .hrvSeries(p))
        case .workoutsDetail:
            guard let p = response.workoutsDetail, !p.workouts.isEmpty else { return nil }
            return IOSHealthSyncDetailShard(date: date, domain: response.domain.rawValue, capturedAtEpochMs: response.capturedAtEpochMs, payload: .workoutsDetail(p))
        case .vitals:
            guard let p = response.vitals else { return nil }
            let hasAny = !p.bloodOxygen.isEmpty || !p.respiratoryRate.isEmpty
                || p.sleepingWristTempC?.isEmpty == false || !p.sleepingWristTempDelta.isEmpty
                || !p.bloodPressure.isEmpty || !p.bloodGlucose.isEmpty || !p.vo2Max.isEmpty
                || !p.restingHeartRate.isEmpty || !p.walkingHeartRate.isEmpty
            guard hasAny else { return nil }
            return IOSHealthSyncDetailShard(date: date, domain: response.domain.rawValue, capturedAtEpochMs: response.capturedAtEpochMs, payload: .vitals(p))
        case .bodyComposition:
            guard let p = response.bodyComposition, !p.samples.isEmpty else { return nil }
            return IOSHealthSyncDetailShard(date: date, domain: response.domain.rawValue, capturedAtEpochMs: response.capturedAtEpochMs, payload: .bodyComposition(p))
        case .nutrition:
            guard let p = response.nutrition, !p.entries.isEmpty || !p.totals.isEmpty else { return nil }
            return IOSHealthSyncDetailShard(date: date, domain: response.domain.rawValue, capturedAtEpochMs: response.capturedAtEpochMs, payload: .nutrition(p))
        case .activityHourly:
            guard let p = response.activityHourly, !p.hours.isEmpty else { return nil }
            return IOSHealthSyncDetailShard(date: date, domain: response.domain.rawValue, capturedAtEpochMs: response.capturedAtEpochMs, payload: .activityHourly(p))
        }
    }
}

@MainActor
@Observable
final class IOSHealthSyncService {
    static let shared = IOSHealthSyncService()

    static let summaryRetentionDays = 90
    static let detailRetentionDays = 30
    static let foregroundThrottleSeconds: TimeInterval = 900
    static let observerThrottleSeconds: TimeInterval = 300
    static let maxSummariesPerBatch = 30
    static let maxDetailsPerBatch = 60

    private(set) var isSyncEnabled: Bool
    private(set) var isSyncing = false
    private(set) var lastSyncedAt: Date?
    private(set) var lastSyncError: String?
    private(set) var lastUpsertedSummaries = 0
    private(set) var lastUpsertedDetails = 0

    @ObservationIgnored private let preferences: IOSHealthSyncPreferenceStore
    @ObservationIgnored private let dataSource: any IOSHealthSyncDataSource
    @ObservationIgnored private let transportProvider: @MainActor () -> (any IOSHealthSyncTransport)?
    @ObservationIgnored private let deviceInfoProvider: @MainActor () -> IOSHealthSyncSourceDevice
    @ObservationIgnored private let onConsentMirror: @MainActor (Bool) -> Void
    @ObservationIgnored private let nowProvider: @Sendable () -> Date
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private var activeSyncTask: Task<IOSHealthSyncOutcome, Never>?
    @ObservationIgnored private var lastAttemptAt: Date?

    #if canImport(HealthKit)
    @ObservationIgnored private let healthStore: HKHealthStore
    @ObservationIgnored private var observerQueries: [HKObserverQuery] = []
    #endif

    init(
        preferences: IOSHealthSyncPreferenceStore = .shared,
        dataSource: (any IOSHealthSyncDataSource)? = nil,
        transportProvider: (@MainActor () -> (any IOSHealthSyncTransport)?)? = nil,
        deviceInfoProvider: (@MainActor () -> IOSHealthSyncSourceDevice)? = nil,
        onConsentMirror: (@MainActor (Bool) -> Void)? = nil,
        nowProvider: @escaping @Sendable () -> Date = Date.init,
        calendar: Calendar = .current
    ) {
        self.preferences = preferences
        self.dataSource = dataSource ?? IOSDefaultHealthSyncDataSource()
        self.transportProvider = transportProvider ?? { MacGatewayStore.shared.client }
        self.deviceInfoProvider = deviceInfoProvider ?? {
            IOSHealthSyncSourceDevice(
                deviceId: MacGatewayStore.shared.connection?.deviceId,
                deviceName: UIDevice.current.name,
                platform: "ios",
                appVersion: (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0"
            )
        }
        self.onConsentMirror = onConsentMirror ?? { enabled in
            MacGatewayStore.shared.deviceToolConsent.health = enabled
        }
        self.nowProvider = nowProvider
        self.calendar = calendar
        self.isSyncEnabled = preferences.isSyncEnabled
        self.onConsentMirror(preferences.isSyncEnabled)
        if let ms = preferences.lastSyncedAtMs, ms > 0 {
            self.lastSyncedAt = Date(timeIntervalSince1970: Double(ms) / 1_000.0)
        }
        #if canImport(HealthKit)
        self.healthStore = HKHealthStore()
        #endif
    }

    func setSyncEnabled(_ enabled: Bool, triggerInitialSync: Bool = true) {
        preferences.isSyncEnabled = enabled
        isSyncEnabled = enabled
        onConsentMirror(enabled)
        lastSyncError = nil
        if enabled {
            startHealthObserversIfNeeded()
            if triggerInitialSync {
                Task { @MainActor [weak self] in
                    _ = await self?.syncIfNeeded(trigger: .toggleEnabled)
                }
            }
        } else {
            stopHealthObservers()
            activeSyncTask?.cancel()
            activeSyncTask = nil
            isSyncing = false
        }
    }

    func startHealthObserversIfNeeded() {
        guard preferences.isSyncEnabled else { return }
        #if canImport(HealthKit)
        guard HKHealthStore.isHealthDataAvailable(), observerQueries.isEmpty else { return }
        let observedTypes = IOSHealthSummaryReadTypes.observerSampleTypes
        for sampleType in observedTypes {
            let query = HKObserverQuery(sampleType: sampleType, predicate: nil) { [weak self] _, completionHandler, error in
                defer { completionHandler() }
                guard error == nil else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.preferences.isSyncEnabled else { return }
                    _ = await self.syncIfNeeded(trigger: .observer)
                }
            }
            healthStore.execute(query)
            observerQueries.append(query)
            healthStore.enableBackgroundDelivery(for: sampleType, frequency: .hourly) { _, _ in }
        }
        #endif
    }

    func stopHealthObservers() {
        #if canImport(HealthKit)
        for query in observerQueries {
            healthStore.stop(query)
        }
        observerQueries.removeAll()
        #endif
    }

    @discardableResult
    func syncNow(forceFull: Bool = true) async -> IOSHealthSyncOutcome {
        await syncIfNeeded(trigger: .manual, forceFull: forceFull)
    }

    @discardableResult
    func syncIfNeeded(
        trigger: IOSHealthSyncTrigger,
        forceFull: Bool = false
    ) async -> IOSHealthSyncOutcome {
        // Hard privacy invariant: NEVER read or upload when opt-in switch is OFF.
        guard preferences.isSyncEnabled else {
            isSyncEnabled = false
            return .disabled
        }
        startHealthObserversIfNeeded()

        guard let transport = transportProvider() else {
            if trigger == .manual {
                lastSyncError = "尚未配对 Amber 云端，无法同步健康数据。"
            }
            return .notPaired
        }

        let now = nowProvider()
        if trigger == .foreground, let last = lastAttemptAt,
           now.timeIntervalSince(last) < Self.foregroundThrottleSeconds {
            return .throttled
        }
        if trigger == .observer, let last = lastAttemptAt,
           now.timeIntervalSince(last) < Self.observerThrottleSeconds {
            return .throttled
        }

        if let existing = activeSyncTask {
            return await existing.value
        }

        let sourceDevice = deviceInfoProvider()
        let task = Task { @MainActor [weak self] () -> IOSHealthSyncOutcome in
            guard let self else { return .disabled }
            return await self.performSync(transport: transport, sourceDevice: sourceDevice, now: now, forceFull: forceFull)
        }
        activeSyncTask = task
        let outcome = await task.value
        if activeSyncTask == task {
            activeSyncTask = nil
            isSyncing = false
        }
        return outcome
    }

    private func performSync(
        transport: any IOSHealthSyncTransport,
        sourceDevice: IOSHealthSyncSourceDevice,
        now: Date,
        forceFull: Bool
    ) async -> IOSHealthSyncOutcome {
        guard preferences.isSyncEnabled else { return .disabled }
        isSyncing = true
        lastSyncError = nil
        lastAttemptAt = now

        guard let summaryRange = IOSHealthAggregation.resolveRange(
            days: Self.summaryRetentionDays,
            startDateString: nil,
            endDateString: nil,
            defaultDays: Self.summaryRetentionDays,
            maxDays: Self.summaryRetentionDays,
            now: now,
            calendar: calendar
        ),
        let detailRange = IOSHealthAggregation.resolveRange(
            days: Self.detailRetentionDays,
            startDateString: nil,
            endDateString: nil,
            defaultDays: Self.detailRetentionDays,
            maxDays: Self.detailRetentionDays,
            now: now,
            calendar: calendar
        ) else {
            let msg = "无法计算同步日期区间。"
            lastSyncError = msg
            return .failed(msg)
        }

        do {
            try Task.checkCancellation()
            let allSummaries = try await dataSource.loadFullDailySummaries(
                startDay: summaryRange.startDay,
                endDayExclusive: summaryRange.endDayExclusive,
                dates: summaryRange.dates,
                includeWorkouts: true,
                calendar: calendar
            )
            guard preferences.isSyncEnabled else { return .disabled }

            let allDetails = try await dataSource.loadDetailShards(
                dates: detailRange.dates,
                calendar: calendar
            )
            guard preferences.isSyncEnabled else { return .disabled }

            try Task.checkCancellation()
            let sameSource = preferences.syncedDeviceID == sourceDevice.deviceId
            var storedHashes = forceFull || !sameSource ? [:] : preferences.shardHashes
            var pendingSummaries: [(key: String, hash: String, item: IOSHealthFullDailySummary)] = []
            var pendingDetails: [(key: String, hash: String, item: IOSHealthSyncDetailShard)] = []

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]

            for summary in allSummaries where Self.hasAnyMetric(summary) {
                let key = "summary:\(summary.date)"
                let hash = Self.stableContentHash(for: summary, encoder: encoder)
                if storedHashes[key] != hash {
                    pendingSummaries.append((key, hash, summary))
                }
            }
            for shard in allDetails {
                let key = "detail:\(shard.date):\(shard.domain)"
                let hash = Self.stableContentHash(for: shard, encoder: encoder)
                if storedHashes[key] != hash {
                    pendingDetails.append((key, hash, shard))
                }
            }

            if pendingSummaries.isEmpty && pendingDetails.isEmpty {
                let syncedMs = Int64((now.timeIntervalSince1970 * 1_000).rounded())
                preferences.lastSyncedAtMs = syncedMs
                lastSyncedAt = now
                lastUpsertedSummaries = 0
                lastUpsertedDetails = 0
                return .unchanged
            }

            let capturedAtMs = Int64((now.timeIntervalSince1970 * 1_000).rounded())
            let tzId = calendar.timeZone.identifier

            var totalUpsertedSummaries = 0
            var totalUpsertedDetails = 0

            // Batch upload to keep each HTTP request well within the 4 MiB server limit.
            var sIdx = 0
            var dIdx = 0
            while sIdx < pendingSummaries.count || dIdx < pendingDetails.count {
                try Task.checkCancellation()
                guard preferences.isSyncEnabled else { return .disabled }

                let sEnd = min(sIdx + Self.maxSummariesPerBatch, pendingSummaries.count)
                let dEnd = min(dIdx + Self.maxDetailsPerBatch, pendingDetails.count)
                let sBatch = Array(pendingSummaries[sIdx..<sEnd])
                let dBatch = Array(pendingDetails[dIdx..<dEnd])

                let request = IOSHealthSyncRequest(
                    schemaVersion: 1,
                    sourceDevice: sourceDevice,
                    capturedAtEpochMs: capturedAtMs,
                    timezone: tzId,
                    dailySummaries: sBatch.map(\.item),
                    details: dBatch.map(\.item)
                )
                guard deviceInfoProvider().deviceId == sourceDevice.deviceId else { return .notPaired }
                let response = try await transport.syncHealth(request)
                try Task.checkCancellation()
                totalUpsertedSummaries += response.upsertedSummaries
                totalUpsertedDetails += response.upsertedDetails

                for entry in sBatch { storedHashes[entry.key] = entry.hash }
                for entry in dBatch { storedHashes[entry.key] = entry.hash }
                sIdx = sEnd
                dIdx = dEnd
            }

            // Prune hash cursor entries outside the 90-day window.
            let validSummaryKeys = Set(summaryRange.dates.map { "summary:\(IOSHealthAggregation.dayString(from: $0, calendar: calendar))" })
            let validDetailPrefixSet = Set(detailRange.dates.map { "detail:\(IOSHealthAggregation.dayString(from: $0, calendar: calendar)):" })
            let prunedHashes = storedHashes.filter { key, _ in
                if key.hasPrefix("summary:") { return validSummaryKeys.contains(key) }
                return validDetailPrefixSet.contains { key.hasPrefix($0) }
            }
            preferences.shardHashes = prunedHashes
            preferences.syncedDeviceID = sourceDevice.deviceId
            preferences.lastSyncedAtMs = capturedAtMs
            lastSyncedAt = now
            lastUpsertedSummaries = totalUpsertedSummaries
            lastUpsertedDetails = totalUpsertedDetails
            return .synced(summaries: totalUpsertedSummaries, details: totalUpsertedDetails)
        } catch is CancellationError {
            return .disabled
        } catch {
            guard !Task.isCancelled else { return .disabled }
            let msg = error.localizedDescription
            lastSyncError = msg
            return .failed(msg)
        }
    }

    static func hasAnyMetric(_ summary: IOSHealthFullDailySummary) -> Bool {
        if let a = summary.activity, !a.isEmpty { return true }
        if let h = summary.heartAndVitals, !h.isEmpty { return true }
        if let s = summary.sleep, !s.isEmpty { return true }
        if let b = summary.bodyAndLifestyle, !b.isEmpty { return true }
        if let w = summary.workouts, !w.isEmpty { return true }
        return false
    }

    private static func stableContentHash(for summary: IOSHealthFullDailySummary, encoder: JSONEncoder) -> String {
        let normalized = IOSHealthFullDailySummary(
            date: summary.date,
            capturedAtEpochMs: 0,
            timezone: summary.timezone,
            activity: summary.activity,
            heartAndVitals: summary.heartAndVitals,
            sleep: summary.sleep,
            bodyAndLifestyle: summary.bodyAndLifestyle,
            workouts: summary.workouts
        )
        let data = (try? encoder.encode(normalized)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func stableContentHash(for shard: IOSHealthSyncDetailShard, encoder: JSONEncoder) -> String {
        let normalized = IOSHealthSyncDetailShard(
            date: shard.date,
            domain: shard.domain,
            capturedAtEpochMs: 0,
            payload: shard.payload
        )
        let data = (try? encoder.encode(normalized)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

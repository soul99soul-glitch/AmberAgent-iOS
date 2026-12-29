import Foundation
import UIKit

// MARK: - Metrics store（上限 7 天 / 5 MiB，可清除）

enum IOSJevMetricsStore {
    private static let legacyDefaultsKey = "app.amber.ios.jevMetrics.v1"
    private static let storageFileName = "jev-metrics.v1.json"
    private static let maxAgeSeconds: TimeInterval = 7 * 24 * 60 * 60
    private static let maxBytes = 5 * 1_024 * 1_024
    private static let maxCount = 2_000
    private static let flushInterval: TimeInterval = 5
    private static let flushCount = 50

    private static var defaults: UserDefaults { .standard }
    private static let ioQueue = DispatchQueue(label: "app.amber.ios.jev-metrics-io", qos: .utility)

    static var storageFileURL: URL {
        URL.applicationSupportDirectory.appendingPathComponent(storageFileName, isDirectory: false)
    }

    /// load→append→set 的读改写必须原子，否则并发 shadow 判断互相覆盖丢记录。
    private static let lock = NSLock()
    nonisolated(unsafe) private static var memoryRecords: [IOSJevMetricsRecord]?
    nonisolated(unsafe) private static var unflushedCount = 0
    nonisolated(unsafe) private static var pendingFlush: DispatchWorkItem?
    nonisolated(unsafe) private static var isInBackground = false
    nonisolated(unsafe) private static var lastFlushRanOnMainThreadForTesting: Bool?
    nonisolated(unsafe) private static let backgroundObserver: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: UIApplication.didEnterBackgroundNotification,
        object: nil,
        queue: nil
    ) { _ in
        lock.lock()
        isInBackground = true
        let snapshot = takeFlushSnapshotLocked()
        lock.unlock()
        if let snapshot {
            writeSnapshotToDisk(snapshot)
        }
    }
    nonisolated(unsafe) private static let foregroundObserver: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: UIApplication.willEnterForegroundNotification,
        object: nil,
        queue: nil
    ) { _ in
        lock.lock()
        defer { lock.unlock() }
        isInBackground = false
    }

    static var lastFlushRanOnMainThread: Bool? {
        lock.lock()
        defer { lock.unlock() }
        return lastFlushRanOnMainThreadForTesting
    }

    /// 协调器创建时即注册，确保在首条 late 指标出现前已接收后台通知。
    static func startObservingLifecycle() {
        _ = backgroundObserver
        _ = foregroundObserver
    }

    static func setApplicationBackgroundState(_ background: Bool) {
        startObservingLifecycle()
        lock.lock()
        isInBackground = background
        let snapshot = background ? takeFlushSnapshotLocked() : nil
        lock.unlock()
        if let snapshot {
            ioQueue.async {
                writeSnapshotToDisk(snapshot)
            }
        }
    }

    static func load(now: Date = Date()) -> [IOSJevMetricsRecord] {
        _ = backgroundObserver
        _ = foregroundObserver
        lock.lock()
        defer { lock.unlock() }
        return loadLocked(now: now)
    }

    private static func loadLocked(now: Date) -> [IOSJevMetricsRecord] {
        if memoryRecords == nil {
            let fileURL = storageFileURL
            if FileManager.default.fileExists(atPath: fileURL.path),
               let data = try? Data(contentsOf: fileURL),
               let records = try? JSONDecoder().decode([IOSJevMetricsRecord].self, from: data) {
                memoryRecords = records
                if defaults.object(forKey: legacyDefaultsKey) != nil {
                    defaults.removeObject(forKey: legacyDefaultsKey)
                }
            } else if let legacyData = defaults.data(forKey: legacyDefaultsKey),
                      let records = try? JSONDecoder().decode([IOSJevMetricsRecord].self, from: legacyData) {
                // One-time migration out of UserDefaults.standard to stop polluting cfprefsd.
                memoryRecords = records
                defaults.removeObject(forKey: legacyDefaultsKey)
                ioQueue.async {
                    writeSnapshotToDisk(records)
                }
            } else {
                memoryRecords = []
            }
        }
        let cutoff = now.addingTimeInterval(-maxAgeSeconds)
        return (memoryRecords ?? []).filter { $0.timestamp >= cutoff }
    }

    static func append(_ record: IOSJevMetricsRecord, now: Date = Date()) {
        _ = backgroundObserver
        _ = foregroundObserver
        lock.lock()
        var records = loadLocked(now: now)
        records.append(record)
        records = records.filter { $0.timestamp >= now.addingTimeInterval(-maxAgeSeconds) }
        if records.count > maxCount {
            records = Array(records.suffix(maxCount))
        }
        memoryRecords = records
        unflushedCount += 1
        let immediateSnapshot: [IOSJevMetricsRecord]?
        if isInBackground || unflushedCount >= flushCount {
            immediateSnapshot = takeFlushSnapshotLocked()
        } else {
            immediateSnapshot = nil
            if pendingFlush == nil {
                let item = DispatchWorkItem { flushAsyncOnIOQueue() }
                pendingFlush = item
                ioQueue.asyncAfter(deadline: .now() + flushInterval, execute: item)
            }
        }
        lock.unlock()
        if let immediateSnapshot {
            ioQueue.async {
                writeSnapshotToDisk(immediateSnapshot)
            }
        }
    }

    /// Synchronously drains pending writes on the dedicated background I/O queue (never writes to UserDefaults).
    static func flush() {
        lock.lock()
        let snapshot = takeFlushSnapshotLocked()
        lock.unlock()
        ioQueue.sync {
            if let snapshot {
                writeSnapshotToDisk(snapshot)
            }
        }
    }

    private static func flushAsyncOnIOQueue() {
        lock.lock()
        let snapshot = takeFlushSnapshotLocked()
        lock.unlock()
        if let snapshot {
            writeSnapshotToDisk(snapshot)
        }
    }

    private static func takeFlushSnapshotLocked() -> [IOSJevMetricsRecord]? {
        pendingFlush?.cancel()
        pendingFlush = nil
        guard unflushedCount > 0, let records = memoryRecords else { return nil }
        unflushedCount = 0
        return records
    }

    private static func writeSnapshotToDisk(_ initialRecords: [IOSJevMetricsRecord]) {
        var records = initialRecords
        let encoder = JSONEncoder()
        var data = try? encoder.encode(records)
        while let bytes = data, bytes.count > maxBytes, records.count > 1 {
            records.removeFirst(max(1, records.count / 2))
            data = try? encoder.encode(records)
        }
        guard let data, data.count <= maxBytes else { return }
        let url = storageFileURL
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: [.atomic])
            lock.lock()
            lastFlushRanOnMainThreadForTesting = Thread.isMainThread
            if memoryRecords?.count == initialRecords.count, records.count < initialRecords.count {
                memoryRecords = records
            }
            lock.unlock()
        } catch {
            // Non-fatal telemetry write failure; keep memory buffer intact.
        }
    }

    static func clear() {
        _ = backgroundObserver
        _ = foregroundObserver
        lock.lock()
        pendingFlush?.cancel()
        pendingFlush = nil
        memoryRecords = []
        unflushedCount = 0
        lastFlushRanOnMainThreadForTesting = nil
        lock.unlock()
        defaults.removeObject(forKey: legacyDefaultsKey)
        let url = storageFileURL
        ioQueue.sync {
            try? FileManager.default.removeItem(at: url)
        }
    }

    struct UseCaseSummary: Equatable {
        var useCase: IOSJevUseCase
        var total: Int
        /// nil 表示尚无可比较的基线/建议，UI 不应显示成 0%。
        var differenceRate: Double?
        var waitP50Ms: Int?
        var waitP95Ms: Int?
        /// shadow 答案在 active 等待预算内返回的比例；nil 表示暂无 shadow 样本。
        var withinActiveWaitRate: Double?
        var completionRate: Double?
        var exposureRatio: Double?
        var newToolUseRate: Double?
        var rereadAfterHideRate: Double?
        var childSucceeded: Int?
        var childFailed: Int?
        var childTimedOut: Int?
        var fallbackReasons: [String: Int]
    }

    static func useCaseSummaries(now: Date = Date()) -> [UseCaseSummary] {
        let records = load(now: now)
        return IOSJevUseCase.allCases.map { useCase in
            let numericRecords = records.filter { $0.useCase == useCase && $0.outcome != "connection_test" }
            let group = numericRecords.filter { $0.outcome != "summary" }
            let comparable = group.filter { $0.suggestedTop1 != nil && $0.keywordTop1 != nil }
            let differences = comparable.filter { $0.suggestedTop1 != $0.keywordTop1 }.count
            let numericDifferences = numericRecords.compactMap { $0.numbers?["difference"] }
            let overlaps = numericRecords.compactMap { $0.numbers?["overlap_ratio"] }
            let projections = numericRecords.filter { $0.outcome == "summary" }
            let hidden = projections.compactMap { $0.numbers?["hidden_characters"] }.reduce(0, +)
            let original = projections.compactMap { $0.numbers?["original_characters"] }.reduce(0, +)
            let shadowHidden = numericRecords.compactMap { $0.numbers?["shadow_hidden_characters"] }.reduce(0, +)
            let shadowOriginal = numericRecords.compactMap { $0.numbers?["shadow_original_characters"] }.reduce(0, +)
            let completions = projections.compactMap { $0.numbers?["web_completed"] }
            let exposureRatios = projections.compactMap { $0.numbers?["exposure_ratio"] }
            let nextToolUses = projections.compactMap { $0.numbers?["next_step_new_tool_used"] }
            var latestProjectionByRun: [String: IOSJevMetricsRecord] = [:]
            for record in projections where record.numbers?["hidden_blocks"] != nil {
                if let runId = record.runId { latestProjectionByRun[runId] = record }
            }
            let hiddenBlockCount = latestProjectionByRun.values.compactMap { $0.numbers?["hidden_blocks"] }.reduce(0, +)
            let rereadCount = latestProjectionByRun.values.compactMap { $0.numbers?["reread_after_hide_count"] }.reduce(0, +)
            let childSuccesses = projections.compactMap { $0.numbers?["child_succeeded"] }
            let childFailures = projections.compactMap { $0.numbers?["child_failed"] }
            let childTimeouts = projections.compactMap { $0.numbers?["child_timed_out"] }
            let hasChildOutcomes = !childSuccesses.isEmpty || !childFailures.isEmpty || !childTimeouts.isEmpty
            let differenceRate: Double?
            if !comparable.isEmpty {
                differenceRate = Double(differences) / Double(comparable.count)
            } else if !numericDifferences.isEmpty {
                differenceRate = numericDifferences.reduce(0, +) / Double(numericDifferences.count)
            } else if !overlaps.isEmpty {
                differenceRate = 1 - overlaps.reduce(0, +) / Double(overlaps.count)
            } else if original > 0 {
                differenceRate = hidden / original
            } else if shadowOriginal > 0 {
                differenceRate = shadowHidden / shadowOriginal
            } else {
                differenceRate = nil
            }
            let activeWaitFits = group.compactMap { $0.numbers?["within_active_wait_budget"] }
            let waits = group.compactMap(\.waitedMs).sorted()
            func percentile(_ fraction: Double) -> Int? {
                guard !waits.isEmpty else { return nil }
                return waits[Int((Double(waits.count - 1) * fraction).rounded(.up))]
            }
            var reasons: [String: Int] = [:]
            for record in group where record.outcome == "skipped" || record.outcome == "error" || record.outcome == "late" || record.outcome == "shadow_dropped" {
                reasons[record.reason ?? record.outcome, default: 0] += 1
            }
            for record in projections where record.numbers?["business_fallback"] == 1 || record.numbers?["handback"] == 1 {
                reasons[record.reason ?? "business_fallback", default: 0] += 1
            }
            return UseCaseSummary(
                useCase: useCase,
                total: group.count,
                differenceRate: differenceRate,
                waitP50Ms: percentile(0.5),
                waitP95Ms: percentile(0.95),
                withinActiveWaitRate: activeWaitFits.isEmpty ? nil : activeWaitFits.reduce(0, +) / Double(activeWaitFits.count),
                completionRate: completions.isEmpty ? nil : completions.reduce(0, +) / Double(completions.count),
                exposureRatio: exposureRatios.isEmpty ? nil : exposureRatios.reduce(0, +) / Double(exposureRatios.count),
                newToolUseRate: nextToolUses.isEmpty ? nil : nextToolUses.reduce(0, +) / Double(nextToolUses.count),
                rereadAfterHideRate: hiddenBlockCount > 0 ? rereadCount / hiddenBlockCount : nil,
                childSucceeded: hasChildOutcomes ? Int(childSuccesses.reduce(0, +)) : nil,
                childFailed: hasChildOutcomes ? Int(childFailures.reduce(0, +)) : nil,
                childTimedOut: hasChildOutcomes ? Int(childTimeouts.reduce(0, +)) : nil,
                fallbackReasons: reasons
            )
        }
    }

    typealias RunSummary = IOSJevRunSummary

    /// 端到端数字以 summary 行保存；全用途 off 时保持零 Jev 指标。
    static func appendRunNumbers(runId: String, numbers: [String: Double], now: Date = Date()) {
        let settings = IOSSharedSettingsStore.loadPersistedJevSettings()
        let enabled = IOSJevUseCase.allCases.contains { settings.effectiveMode(for: $0) != .off }
        guard enabled || load(now: now).contains(where: { $0.runId == runId && $0.outcome != "summary" }) else { return }
        append(IOSJevMetricsRecord(
            timestamp: now, useCase: .toolDiscovery, mode: .off, modelVersion: "",
            outcome: "summary", latencyMs: 0, requestBytes: 0, responseBytes: 0,
            inputTokens: nil, outputTokens: nil, reason: nil,
            runId: runId, numbers: numbers
        ), now: now)
    }

    static func runSummary(runId: String, now: Date = Date()) -> RunSummary {
        let records = load(now: now).filter { $0.runId == runId }
        func latestNumber(_ key: String) -> Int? {
            records.reversed().compactMap { $0.numbers?[key] }.first.map(Int.init)
        }
        return RunSummary(
            decisions: records.filter { ["applied", "observed", "late"].contains($0.outcome) }.count,
            memorySelected: latestNumber("memory_selected"),
            memoryInjectionHits: latestNumber("memory_injection_hits"),
            hiddenCharacters: latestNumber("hidden_characters"),
            selectedModelId: records.reversed().compactMap { $0.ids?["selected_model_id"] }.first,
            firstVisibleDeltaMs: latestNumber("first_visible_delta_ms"),
            modelSteps: latestNumber("model_steps"),
            cacheHitRatio: records.reversed().compactMap { $0.numbers?["cache_hit_ratio"] }.first
        )
    }

    struct Summary: Equatable {
        var todayRequests: Int
        var todayRequestBytes: Int
        var last24hApplied: Int
        var last24hFallback: Int
        /// 最近一次 error/skipped 记录的原因码（runtime_status 诊断面）。
        var lastErrorReason: String?
    }

    static func summary(now: Date = Date()) -> Summary {
        let records = load(now: now).filter { $0.outcome != "connection_test" && $0.outcome != "summary" }
        let dayStart = Calendar.current.startOfDay(for: now)
        let today = records.filter { $0.timestamp >= dayStart }
        let last24h = records.filter { $0.timestamp >= now.addingTimeInterval(-24 * 60 * 60) }
        // 回退/跳过 = 未应用的判断（skipped / error）——失败回退是主要回退形态。
        let lastErrorReason = last24h.reversed().first(where: {
            ($0.outcome == "error" || $0.outcome == "skipped") && $0.reason?.isEmpty == false
        })?.reason
        return Summary(
            todayRequests: today.count,
            todayRequestBytes: today.reduce(0) { $0 + $1.requestBytes },
            last24hApplied: last24h.filter { $0.outcome == "applied" }.count,
            last24hFallback: last24h.filter { $0.outcome != "applied" && $0.outcome != "observed" }.count,
            lastErrorReason: lastErrorReason
        )
    }
}

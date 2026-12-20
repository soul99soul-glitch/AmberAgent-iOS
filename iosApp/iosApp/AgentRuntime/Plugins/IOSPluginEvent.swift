import Foundation
import JavaScriptCore

struct IOSPluginQuietHours: Codable, Equatable, Sendable {
    let start: String
    let end: String

    static func minutes(_ text: String) -> Int? {
        guard text.range(of: #"^(?:[01][0-9]|2[0-3]):[0-5][0-9]$"#, options: .regularExpression) != nil,
              let hour = Int(text.prefix(2)), let minute = Int(text.suffix(2)) else { return nil }
        return hour * 60 + minute
    }

    func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
        guard let a = Self.minutes(start), let b = Self.minutes(end) else { return false }
        let t = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
        return a <= b ? (a..<b).contains(t) : t >= a || t < b
    }
}

/// Five local calendar fields. Skip whole days for sparse schedules (including Feb 29).
struct IOSPluginCron {
    private let fields: [Set<Int>]
    private let eitherDay: Bool

    init?(_ text: String) {
        let parts = text.lowercased().split(whereSeparator: \.isWhitespace)
        guard parts.count == 5 else { return nil }
        var fields: [Set<Int>] = []
        for (part, limits) in zip(parts, [0...59, 0...23, 1...31, 1...12, 0...7]) {
            func number(_ token: Substring) -> Int? {
                if token.allSatisfy({ $0.isASCII && $0.isNumber }) { return Int(token) }
                if fields.count == 3 {
                    return ["jan","feb","mar","apr","may","jun","jul","aug","sep","oct","nov","dec"]
                        .firstIndex(of: String(token)).map { $0 + 1 }
                }
                if fields.count == 4 {
                    return ["sun","mon","tue","wed","thu","fri","sat"].firstIndex(of: String(token))
                }
                return nil
            }
            var values = Set<Int>()
            for item in part.split(separator: ",", omittingEmptySubsequences: false) {
                let pair = item.split(separator: "/", omittingEmptySubsequences: false)
                guard pair.count <= 2, let step = pair.count == 2 ? Int(pair[1]) : 1,
                      step > 0, step <= 60 else { return nil }
                let range: ClosedRange<Int>
                if pair[0] == "*" {
                    range = limits
                } else {
                    let ends = pair[0].split(separator: "-", omittingEmptySubsequences: false)
                    guard ends.count <= 2, let first = number(ends[0]), let last = number(ends[ends.count - 1]),
                          limits.contains(first), limits.contains(last), first <= last else { return nil }
                    range = first...(ends.count == 1 && pair.count == 2 ? limits.upperBound : last)
                }
                values.formUnion(stride(from: range.lowerBound, through: range.upperBound, by: step))
            }
            fields.append(values)
        }
        if fields[4].remove(7) != nil { fields[4].insert(0) }
        self.fields = fields
        eitherDay = !parts[2].hasPrefix("*") && !parts[4].hasPrefix("*")
    }

    // Count minutes per matching day, avoiding a loop over every missed cron tick.
    func count(from start: Date, through end: Date) -> Int {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        var day = cal.startOfDay(for: start)
        var count = 0
        while day <= end, let tomorrow = cal.date(byAdding: .day, value: 1, to: day) {
            if matches(day, calendar: cal) {
                if day >= start && tomorrow <= end && tomorrow.timeIntervalSince(day) == 86400 {
                    count += fields[0].count * fields[1].count
                } else {
                    var minute = max(start, day)
                    while minute < tomorrow && minute <= end {
                        if fields[0].contains(cal.component(.minute, from: minute)),
                           fields[1].contains(cal.component(.hour, from: minute)) { count += 1 }
                        minute.addTimeInterval(60)
                    }
                }
            }
            day = tomorrow
        }
        return max(1, count)
    }

    private func matches(_ day: Date, calendar: Calendar) -> Bool {
        let dom = fields[2].contains(calendar.component(.day, from: day))
        let dow = fields[4].contains(calendar.component(.weekday, from: day) - 1)
        return fields[3].contains(calendar.component(.month, from: day)) && (eitherDay ? dom || dow : dom && dow)
    }

    func next(after date: Date, calendar: Calendar = .current) -> Date? {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = calendar.timeZone
        let calendar = local
        var day = calendar.startOfDay(for: date)
        for _ in 0...366 * 8 {
            if matches(day, calendar: calendar) {
                let current = calendar.isDate(day, inSameDayAs: date)
                let hour = current ? calendar.component(.hour, from: date) : -1
                let minute = calendar.component(.minute, from: date)
                for h in fields[1].sorted() where h >= hour {
                    for m in fields[0].sorted() where h > hour || m > minute {
                        if let time = calendar.date(bySettingHour: h, minute: m, second: 0, of: day, matchingPolicy: .strict),
                           calendar.isDate(time, inSameDayAs: day), time > date { return time }
                    }
                }
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return nil
    }
}

struct IOSPluginEvent: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let kind: String?
    let event: String?
    var intervalMinutes: Int?
    var cron: String?
    let entry: String?
    let handler: String?
    let input: [String: IOSRecipeJSONValue]?
    var enabled: Bool?
    var quietHours: IOSPluginQuietHours?
    var cooldownMinutes: Int?
    let timeoutMs: Int?
    var missedPolicy: String?
    let subagent: IOSPluginSubagent?

    var timeout: Int { timeoutMs ?? (event == nil ? 5000 : 3000) }

    func issues(path: String, hook: Bool) -> [String] {
        var errors: [String] = []
        if id.isEmpty || id.contains(where: { !$0.isASCII || !($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) {
            errors.append("\(path).id 必须匹配 [a-zA-Z0-9_-]+")
        }
        if hook {
            if !["after_turn", "on_foreground", "conversation.archived", "voice_call.ended"].contains(event ?? "") {
                errors.append("\(path).event 无效")
            }
            if kind != nil { errors.append("\(path).kind 钩子不支持周期") }
            if intervalMinutes != nil { errors.append("\(path).intervalMinutes 钩子不支持周期") }
            if cron != nil { errors.append("\(path).cron 钩子不支持周期") }
        } else {
            if event != nil { errors.append("\(path).event 仅适用于 hooks") }
            switch kind {
            case "interval", "heartbeat":
                let interval = intervalMinutes ?? (kind == "heartbeat" ? 30 : 0)
                if interval < 5 || (kind == "interval" && interval > 10080) || interval > Int(Int64.max / 120_000) {
                    errors.append("\(path).intervalMinutes " + (kind == "interval" ? "应为 5...10080" : "应为至少 5 的有效分钟数"))
                }
                if cron != nil { errors.append("\(path).cron 仅适用于 cron") }
            case "cron":
                if IOSPluginCron(cron ?? "")?.next(after: Date()) == nil {
                    errors.append("\(path).cron 需要有效的本地五段 cron")
                }
                if intervalMinutes != nil { errors.append("\(path).intervalMinutes 不适用于 cron") }
            default: errors.append("\(path).kind 必须为 interval、heartbeat 或 cron")
            }
        }
        if let missedPolicy, hook || !["coalesce", "skip"].contains(missedPolicy) {
            errors.append("\(path).missedPolicy 仅触发器支持 coalesce 或 skip")
        }
        if let subagent { errors += subagent.issues(path: "\(path).subagent") }
        if let quietHours {
            if IOSPluginQuietHours.minutes(quietHours.start) == nil { errors.append("\(path).quietHours.start 需要 HH:mm") }
            if IOSPluginQuietHours.minutes(quietHours.end) == nil { errors.append("\(path).quietHours.end 需要 HH:mm") }
        }
        if (cooldownMinutes ?? 15) < 0 { errors.append("\(path).cooldownMinutes 不得小于 0") }
        if !(1...(hook ? 5000 : 10000)).contains(timeout) { errors.append("\(path).timeoutMs 超出范围") }
        return errors
    }

    func scriptPath(_ tools: [IOSPluginToolManifest]) -> String? {
        if let entry { return entry }
        if let tool = tools.first(where: { $0.name == handler }) { return tool.script }
        return "index.js"
    }

    // Standalone entries and JS tools are function bodies. Root handlers are named exports.
    func body(_ source: String) -> String {
        guard entry == nil, let handler else { return source }
        return """
        const module = {exports:{}}, exports = module.exports;
        \(source)
        return (module.exports["\(handler)"] ?? \(handler))(input, context);
        """
    }
}

extension IOSPluginManifest {
    var events: [IOSPluginEvent] { (triggers ?? []) + (hooks ?? []) }

    /// Check the wrapper without evaluating candidate code or exposing any host capability.
    func validateEventSyntax(files: [String: Data]) throws {
        guard !events.isEmpty, let context = JSGlobalContextCreate(nil) else { return }
        defer { JSGlobalContextRelease(context) }
        for (key, items) in [("triggers", triggers ?? []), ("hooks", hooks ?? [])] {
            for (index, item) in items.enumerated() {
                guard let file = item.scriptPath(tools), let data = files[file] else { continue }
                let source = String(decoding: data, as: UTF8.self)
                let body = file == "index.js" ? item.body(source) : source
                let script = JSStringCreateWithUTF8CString("(function(input,context){'use strict';\n\(body)\n})")
                defer { JSStringRelease(script) }
                guard JSCheckScriptSyntax(context, script, nil, 1, nil) else {
                    let field = item.entry == nil ? "handler" : "entry"
                    throw IOSPluginFileStoreError.invalidManifest("plugin.json.\(key)[\(index)].\(field) \(file) 语法错误")
                }
            }
        }
    }

    func eventIssues(scripts: [String: String]) -> [String] {
        var errors: [String] = []
        if tools.isEmpty && events.isEmpty { errors.append("plugin.json.tools/triggers/hooks 至少一项非空") }
        var ids = Set<String>()
        for (key, items) in [("triggers", triggers ?? []), ("hooks", hooks ?? [])] {
            if items.count > 5 { errors.append("plugin.json.\(key) 最多 5 项") }
            for (i, item) in items.enumerated() {
                let path = "plugin.json.\(key)[\(i)]"
                errors += item.issues(path: path, hook: key == "hooks")
                if !ids.insert(item.id).inserted { errors.append("\(path).id 重复") }
                let field = item.entry == nil ? "handler" : "entry"
                guard (item.entry == nil) != (item.handler == nil),
                      let file = item.scriptPath(tools), IOSPluginValidator.isCanonicalPackagePath(file),
                      file.hasSuffix(".js"), let source = scripts[file], !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    errors.append("\(path).\(field) 需要一个存在的 JS entry 或 handler")
                    continue
                }
                if file == "index.js", let handler = item.handler {
                    guard handler.range(of: #"^[a-zA-Z_$][a-zA-Z0-9_$]*$"#, options: .regularExpression) != nil,
                          source.range(of: #"(?:function\s+|(?:const|var|let)\s+|exports\.)"# + NSRegularExpression.escapedPattern(for: handler) + #"\s*(?:\(|=)"#, options: .regularExpression) != nil else {
                        errors.append("\(path).handler 在 index.js 中找不到函数")
                        continue
                    }
                }
            }
        }
        return errors
    }
}

struct IOSPluginEventState: Codable, Equatable, Identifiable, Sendable {
    let pluginId: String
    let hash: String
    let kind: String?
    let event: String?
    let id: String
    var missedPolicy: String?
    var revision = UUID()
    var enabled: Bool
    var intervalMinutes: Int?
    var cron: String?
    var quietHours: IOSPluginQuietHours?
    var cooldownMinutes: Int
    var lastRunAtMs: Int64?
    var lastWakeAtMs: Int64?
    var lastDedupeKey: String?
    var lastResult: String?
    var reason: String?
    var consecutiveFailures = 0
    var nextRunAtMs: Int64?
    var backoffUntilMs: Int64?
    var lastTurnId: String?

    init(pluginId: String, hash: String, item: IOSPluginEvent, now: Date, previous: Self?) {
        self.pluginId = pluginId
        self.hash = hash
        id = item.id
        kind = item.kind
        missedPolicy = item.missedPolicy
        event = item.event
        enabled = item.enabled ?? true
        intervalMinutes = item.intervalMinutes ?? (item.kind == "heartbeat" ? 30 : nil)
        cron = item.cron
        quietHours = item.quietHours
        cooldownMinutes = item.cooldownMinutes ?? 15
        lastWakeAtMs = previous?.lastWakeAtMs
        lastDedupeKey = previous?.lastDedupeKey
        nextRunAtMs = enabled ? next(after: now)?.pluginMs : nil
    }

    func effective(_ original: IOSPluginEvent) -> IOSPluginEvent {
        var item = original
        item.enabled = enabled
        item.missedPolicy = missedPolicy
        item.intervalMinutes = intervalMinutes
        item.cron = cron
        item.quietHours = quietHours
        item.cooldownMinutes = cooldownMinutes
        return item
    }

    // Persisted schedule fields remain authoritative even if the package cannot be read.
    private func next(after date: Date) -> Date? {
        guard event == nil else { return nil }
        if kind == "cron" { return IOSPluginCron(cron ?? "")?.next(after: date) }
        return date.addingTimeInterval(Double(intervalMinutes ?? 30) * 60)
    }

    // Foreground timers have a one-second scheduling floor. A late delivery coalesces all due slots.
    func dueSlots(at now: Date) -> (scheduled: Int64, count: Int, future: Int64)? {
        guard event == nil, let due = nextRunAtMs, due <= now.pluginMs else { return nil }
        if kind != "cron" {
            let period = Int64(intervalMinutes ?? 30) * 60_000
            let count = (now.pluginMs - due) / period + 1
            return (due, Int(count), due + count * period)
        }
        let start = Date(timeIntervalSince1970: Double(due) / 1000)
        guard let cron = IOSPluginCron(cron ?? ""), let future = cron.next(after: now) else { return nil }
        return (due, cron.count(from: start, through: now), future.pluginMs)
    }

    mutating func resetSchedule(at date: Date) {
        revision = UUID()
        consecutiveFailures = 0
        backoffUntilMs = nil
        nextRunAtMs = enabled ? next(after: date)?.pluginMs : nil
    }

    mutating func finish(_ result: String, reason: String?, at date: Date) {
        lastResult = result
        self.reason = reason
        lastRunAtMs = date.pluginMs
        consecutiveFailures = result == "failed" ? consecutiveFailures + 1 : 0
        let planned = next(after: date)
        nextRunAtMs = planned?.pluginMs
        backoffUntilMs = nil
        if consecutiveFailures >= 3 {
            let base = planned?.timeIntervalSince(date) ?? 60
            let delay = min(86400, base * pow(2.0, Double(min(consecutiveFailures - 2, 16))))
            let backoffDate = date.addingTimeInterval(delay)
            backoffUntilMs = backoffDate.pluginMs
            if let planned, backoffDate > planned {
                nextRunAtMs = kind == "cron" ? next(after: backoffDate)?.pluginMs : backoffUntilMs
            }
        }
    }
}

extension Date {
    var pluginMs: Int64 { Int64(timeIntervalSince1970 * 1000) }
}

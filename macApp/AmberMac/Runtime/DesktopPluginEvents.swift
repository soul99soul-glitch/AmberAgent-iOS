import Foundation
import JavaScriptCore

struct DesktopPluginCron {
    private let fields: [Set<Int>]
    private let eitherDay: Bool

    init?(_ expression: String) {
        let parts = expression.split(whereSeparator: \.isWhitespace)
        guard parts.count == 5 else { return nil }
        let bounds = [0...59, 0...23, 1...31, 1...12, 0...7]
        var parsed = [Set<Int>]()
        for (index, part) in parts.enumerated() {
            let range = bounds[index]
            func number(_ token: Substring) -> Int? {
                if index == 3, let month = ["JAN","FEB","MAR","APR","MAY","JUN","JUL","AUG","SEP","OCT","NOV","DEC"]
                    .firstIndex(of: token.uppercased()) { return month + 1 }
                if index == 4, let weekday = ["SUN","MON","TUE","WED","THU","FRI","SAT"]
                    .firstIndex(of: token.uppercased()) { return weekday }
                return token.first == "+" ? nil : Int(token)
            }
            var values = Set<Int>()
            for item in part.split(separator: ",", omittingEmptySubsequences: false) {
                let step = item.split(separator: "/", omittingEmptySubsequences: false)
                guard (1...2).contains(step.count) else { return nil }
                let strideBy = step.count == 1 ? 1 : Int(step[1]) ?? 0
                guard strideBy > 0, strideBy <= range.count else { return nil }
                var first = range.lowerBound, last = range.upperBound
                if step[0] != "*" {
                    let pair = step[0].split(separator: "-", omittingEmptySubsequences: false)
                    guard (1...2).contains(pair.count), let a = number(pair[0]), range.contains(a),
                          let b = number(pair.last!), range.contains(b), a <= b else { return nil }
                    first = a
                    last = pair.count == 1 && step.count == 2 ? range.upperBound : b
                }
                for value in stride(from: first, through: last, by: strideBy) {
                    values.insert(index == 4 && value == 7 ? 0 : value)
                }
            }
            parsed.append(values)
        }
        fields = parsed
        eitherDay = !parts[2].hasPrefix("*") && !parts[4].hasPrefix("*")
    }

    private func matches(_ day: Date, calendar: Calendar) -> Bool {
        let dom = fields[2].contains(calendar.component(.day, from: day))
        let dow = fields[4].contains(calendar.component(.weekday, from: day) - 1)
        return fields[3].contains(calendar.component(.month, from: day)) && (eitherDay ? dom || dow : dom && dow)
    }

    // Count local wall-clock slots by day. A long sleep must not enqueue one job per minute.
    func missed(from due: Date, through now: Date, calendar: Calendar) -> Int {
        var count = 0
        var day = calendar.startOfDay(for: due)
        while day <= now, let tomorrow = calendar.date(byAdding: .day, value: 1, to: day) {
            if matches(day, calendar: calendar) {
                if day > due && tomorrow <= now && tomorrow.timeIntervalSince(day) == 86400 {
                    count += fields[0].count * fields[1].count
                } else {
                    for hour in fields[1] {
                        for minute in fields[0] {
                            if let slot = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day,
                                matchingPolicy: .strict), slot >= due && slot <= now && slot < tomorrow { count += 1 }
                        }
                    }
                }
            }
            day = tomorrow
        }
        return max(1, count)
    }

    func next(after date: Date, calendar: Calendar = .current) -> Date? {
        var day = calendar.startOfDay(for: date)
        let hours = fields[1].sorted(), minutes = fields[0].sorted()
        // Eight years also covers a leap-day rule spanning a non-leap century.
        for _ in 0...2922 {
            if matches(day, calendar: calendar) {
                let today = calendar.isDate(day, inSameDayAs: date)
                let hour = today ? calendar.component(.hour, from: date) : -1
                let minute = today ? calendar.component(.minute, from: date) : -1
                for h in hours where h >= hour {
                    for m in minutes where h > hour || m > minute {
                        if let candidate = calendar.date(bySettingHour: h, minute: m, second: 0, of: day,
                            matchingPolicy: .strict), calendar.isDate(candidate, inSameDayAs: day), candidate > date {
                            return candidate
                        }
                    }
                }
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return nil
    }
}

struct DesktopPluginQuietHours: Codable, Equatable, Sendable {
    let start: String
    let end: String

    func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
        let time = String(format: "%02d:%02d", calendar.component(.hour, from: date), calendar.component(.minute, from: date))
        return start <= end ? start <= time && time < end : time >= start || time < end
    }
}

struct DesktopPluginEvent: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var kind: String?
    var intervalMinutes: Int?
    var cron: String?
    let event: String?
    let handler: String?
    let entry: String?
    let input: [String: DesktopRecipeJSONValue]?
    var enabled: Bool?
    var quietHours: DesktopPluginQuietHours?
    var cooldownMinutes: Int?
    let timeoutMs: Int?
    let subagent: DesktopPluginSubagent?
    var missedPolicy: String?

    var timeout: Int { timeoutMs ?? (event == nil ? 5000 : 3000) }

    func next(after date: Date, calendar: Calendar = .current) -> Date? {
        if event != nil { return nil }
        if kind == "cron" { return DesktopPluginCron(cron ?? "")?.next(after: date, calendar: calendar) }
        return date.addingTimeInterval(Double(intervalMinutes ?? 30) * 60)
    }

    func validate(path: String, hook: Bool) throws {
        func require(_ ok: Bool, _ field: String, _ requirement: String) throws {
            if !ok { throw DesktopRuntimeError.message("\(path).\(field) \(requirement)") }
        }
        try require(id.range(of: #"^[a-zA-Z0-9_-]+\z"#, options: .regularExpression) != nil, "id", "须匹配 [a-zA-Z0-9_-]+")
        try require(entry != nil || handler != nil, "entry", "需要 entry 或 handler")
        if let entry {
            try require(DesktopPluginManifest.isValidRelativeAssetPath(entry) && entry.hasSuffix(".js"), "entry", "须为包内 .js 相对路径")
        }
        if let handler {
            try require(handler.range(of: #"^[a-zA-Z_$][a-zA-Z0-9_$]*\z"#, options: .regularExpression) != nil, "handler", "须为函数名")
        }
        try subagent?.validate(path: path + ".subagent")
        if let missedPolicy {
            try require(!hook && ["skip", "coalesce"].contains(missedPolicy), "missedPolicy", "触发器仅支持 coalesce 或 skip")
        }
        let limit = hook ? 5000 : 10000
        try require((1...limit).contains(timeout), "timeoutMs", "须为 1…\(limit)")
        try require((cooldownMinutes ?? 15) >= 0, "cooldownMinutes", "不能小于 0")
        if let quietHours {
            for (field, time) in [("start", quietHours.start), ("end", quietHours.end)] {
                try require(time.range(of: #"^([01][0-9]|2[0-3]):[0-5][0-9]\z"#, options: .regularExpression) != nil,
                            "quietHours." + field, "须为本地时间 HH:mm")
            }
        }
        if hook {
            try require(["after_turn", "on_foreground", "conversation.archived", "voice_call.ended"].contains(event ?? ""),
                        "event", "仅支持 after_turn、on_foreground、conversation.archived、voice_call.ended")
            try require(kind == nil && intervalMinutes == nil && cron == nil, "kind", "钩子不能声明定时规则")
        } else {
            try require(event == nil, "event", "触发器不能声明钩子事件")
            switch kind {
            case "interval", "heartbeat":
                try require((5...10080).contains(intervalMinutes ?? (kind == "interval" ? 0 : 30)), "intervalMinutes", "须为 5…10080")
                try require(cron == nil, "cron", "不能与 interval 或 heartbeat 混用")
            case "cron":
                try require(intervalMinutes == nil, "intervalMinutes", "不能与 cron 混用")
                try require(DesktopPluginCron(cron ?? "")?.next(after: Date()) != nil, "cron", "须为有效的本地五段 cron")
            default: try require(false, "kind", "仅支持 interval、cron、heartbeat")
            }
        }
    }
}

extension DesktopPluginManifest {
    var events: [DesktopPluginEvent] { triggers + hooks }

    func validateEvents() throws {
        var seen = Set<String>()
        for (name, entries) in [("triggers", triggers), ("hooks", hooks)] {
            guard entries.count <= 5 else { throw DesktopRuntimeError.message("\(name) 最多 5 项") }
            for (i, item) in entries.enumerated() {
                let path = "\(name)[\(i)]"
                try item.validate(path: path, hook: name == "hooks")
                guard seen.insert(item.id).inserted else { throw DesktopRuntimeError.message("\(path).id 重复") }
            }
        }
    }

    // Validate syntax without evaluating untrusted top-level JS during preview or approval.
    func eventScripts(in folder: URL, mainSource: String) throws -> [String: String] {
        var result = [String: String]()
        guard !events.isEmpty, let context = JSContext() else { return result }
        for (index, item) in events.enumerated() {
            let path = index < triggers.count ? "triggers[\(index)]" : "hooks[\(index - triggers.count)]"
            let tool = tools.first { $0.name == item.handler }
            let source: String
            if let file = item.entry ?? (tool == nil ? "index.js" : nil) {
                do { source = try DesktopPluginStore.readPluginScript(file, in: folder) }
                catch { throw DesktopRuntimeError.message("\(path).\(item.entry == nil ? "handler" : "entry") 无法读取 \(file)") }
            } else {
                source = mainSource
            }
            let script: String
            if item.entry != nil {
                script = "function __amberEvent(input, context) {\n" + source + "\n}"
            } else {
                let name = tool?.entry ?? item.handler ?? ""
                let escaped = NSRegularExpression.escapedPattern(for: name)
                let declaration = #"(?m)(?:^|[;}])\s*(?:function\s+\#(escaped)\s*\(|(?:(?:var|let|const)\s+|(?:module\.)?exports\.|globalThis\.)\#(escaped)\s*=\s*(?:function\b|\([^)]*\)\s*=>|\w+\s*=>))"#
                guard name.range(of: #"^[a-zA-Z_$][a-zA-Z0-9_$]*\z"#, options: .regularExpression) != nil,
                      source.range(of: declaration, options: .regularExpression) != nil else {
                    throw DesktopRuntimeError.message("\(path).handler 找不到函数 \(name)")
                }
                script = """
                function __amberEvent(input, context) {
                    const module = { exports: {} }, exports = module.exports;
                    \(source)
                    return (typeof \(name) === 'function' ? \(name) : module.exports['\(name)'])(input, context);
                }
                """
            }
            let js = JSStringCreateWithUTF8CString(script)!
            defer { JSStringRelease(js) }
            guard JSCheckScriptSyntax(context.jsGlobalContextRef, js, nil, 1, nil) else {
                throw DesktopRuntimeError.message("\(path).\(item.entry == nil ? "handler" : "entry") JS 语法错误")
            }
            result[item.id] = script
        }
        return result
    }
}

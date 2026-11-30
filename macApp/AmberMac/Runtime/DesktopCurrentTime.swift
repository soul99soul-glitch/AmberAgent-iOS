import Foundation

/// Per-turn transient `<current_time>` injection and resident `get_time_info` tool helpers.
///
/// Injection happens strictly at request-construction time on the trailing user turn:
/// - Stored conversation messages and UI transcripts are never mutated.
/// - The turn-invariant system prefix stays unchanged so provider prefix caching remains intact.
enum DesktopCurrentTime {
    static let toolName = "get_time_info"

    private static let chineseWeekdays = ["星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六"]
    private static let englishWeekdays = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]

    static let toolDeclaration = DesktopToolDeclaration(
        name: toolName,
        description: "获取本机当前日期、时间、星期、时区与时间戳；只读，免审批，问时间/日期时优先直接调用而无需联网搜索。",
        parametersJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#,
        needsApproval: false
    )

    /// Formats `<current_time>YYYY-MM-DD HH:mm 星期X (时区, UTC±HH:MM)</current_time>`.
    static func tag(now: Date = Date(), timeZone: TimeZone = .current) -> String {
        let components = resolvedComponents(now: now, timeZone: timeZone)
        let dateTime = String(
            format: "%04d-%02d-%02d %02d:%02d",
            components.year, components.month, components.day, components.hour, components.minute
        )
        return "<current_time>\(dateTime) \(components.weekdayZH) (\(components.timeZoneID), UTC\(components.utcOffset))</current_time>"
    }

    /// Transiently prepends `<current_time>...</current_time>\n\n` to the last `.user` message in a request array.
    /// Does not modify stored messages or system prompts.
    static func inject(
        into messages: [DesktopMessage],
        enabled: Bool,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> [DesktopMessage] {
        guard enabled, let lastUserIndex = messages.lastIndex(where: { $0.role == .user }) else {
            return messages
        }
        let prefix = tag(now: now, timeZone: timeZone) + "\n\n"
        var updated = messages
        var target = updated[lastUserIndex]
        target.text = prefix + target.text
        if let canonical = target.canonicalJSON,
           let data = canonical.data(using: .utf8),
           var document = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           var parts = document["parts"] as? [[String: Any]] {
            parts.insert(["type": "text", "text": prefix], at: 0)
            document["parts"] = parts
            if let encoded = try? JSONSerialization.data(withJSONObject: document) {
                target.canonicalJSON = String(decoding: encoded, as: UTF8.self)
            }
        }
        if !target.parts.isEmpty {
            target.parts.insert(.text(prefix), at: 0)
        }
        updated[lastUserIndex] = target
        return updated
    }

    /// JSON payload returned by the resident `get_time_info` tool (matches Android `TimeTool.kt`).
    static func toolOutputJSON(now: Date = Date(), timeZone: TimeZone = .current) throws -> String {
        let c = resolvedComponents(now: now, timeZone: timeZone)
        let dateStr = String(format: "%04d-%02d-%02d", c.year, c.month, c.day)
        let timeStr = String(format: "%02d:%02d:%02d", c.hour, c.minute, c.second)
        let datetimeStr = "\(dateStr)T\(timeStr)\(c.utcOffset)"
        let payload: [String: Any] = [
            "year": c.year,
            "month": c.month,
            "day": c.day,
            "weekday": c.weekdayZH,
            "weekday_en": c.weekdayEN,
            "weekday_index": c.isoWeekdayIndex,
            "date": dateStr,
            "time": timeStr,
            "datetime": datetimeStr,
            "timezone": c.timeZoneID,
            "utc_offset": c.utcOffset,
            "timestamp_ms": Int64((now.timeIntervalSince1970 * 1_000).rounded())
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private struct ResolvedComponents {
        let year: Int
        let month: Int
        let day: Int
        let hour: Int
        let minute: Int
        let second: Int
        let weekdayZH: String
        let weekdayEN: String
        let isoWeekdayIndex: Int
        let timeZoneID: String
        let utcOffset: String
    }

    private static func resolvedComponents(now: Date, timeZone: TimeZone) -> ResolvedComponents {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: now)
        let weekdayRaw = comps.weekday ?? 1 // 1 = Sunday ... 7 = Saturday
        let idx = max(0, min(6, weekdayRaw - 1))
        let isoWeekday = weekdayRaw == 1 ? 7 : (weekdayRaw - 1) // 1 = Monday ... 7 = Sunday

        let offsetSeconds = timeZone.secondsFromGMT(for: now)
        let sign = offsetSeconds >= 0 ? "+" : "-"
        let absSeconds = abs(offsetSeconds)
        let offsetHours = absSeconds / 3600
        let offsetMinutes = (absSeconds % 3600) / 60
        let utcOffset = String(format: "%@%02d:%02d", sign, offsetHours, offsetMinutes)

        return ResolvedComponents(
            year: comps.year ?? 1970,
            month: comps.month ?? 1,
            day: comps.day ?? 1,
            hour: comps.hour ?? 0,
            minute: comps.minute ?? 0,
            second: comps.second ?? 0,
            weekdayZH: chineseWeekdays[idx],
            weekdayEN: englishWeekdays[idx],
            isoWeekdayIndex: isoWeekday,
            timeZoneID: timeZone.identifier,
            utcOffset: utcOffset
        )
    }
}

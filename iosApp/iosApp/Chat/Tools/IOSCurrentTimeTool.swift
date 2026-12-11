import Foundation
@preconcurrency import Shared

// MARK: - Per-Turn Time Injection Settings

enum IOSCurrentTimeInjectionSettings {
    nonisolated static let defaultsKey = IOSDisplayPreferenceKeys.injectCurrentTimePerTurn

    nonisolated static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: defaultsKey) != nil else {
            return true
        }
        return defaults.bool(forKey: defaultsKey)
    }

    nonisolated static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: defaultsKey)
    }
}

// MARK: - Current Time Formatter & Transient Request Injector

enum IOSCurrentTimeFormatter {
    private nonisolated static let chineseWeekdays = [
        "星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六",
    ]

    nonisolated static func utcOffsetString(for timeZone: TimeZone, at date: Date) -> String {
        let totalSeconds = timeZone.secondsFromGMT(for: date)
        let sign = totalSeconds >= 0 ? "+" : "-"
        let absSeconds = abs(totalSeconds)
        let hours = absSeconds / 3600
        let minutes = (absSeconds % 3600) / 60
        return String(format: "UTC%@%02d:%02d", sign, hours, minutes)
    }

    nonisolated static func weekdayString(for date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let weekdayIndex = calendar.component(.weekday, from: date) - 1
        guard chineseWeekdays.indices.contains(weekdayIndex) else { return "" }
        return chineseWeekdays[weekdayIndex]
    }

    /// Formats `YYYY-MM-DD HH:mm 星期X (TimeZoneID, UTC±HH:MM)`.
    nonisolated static func formattedDisplay(
        date: Date = Date(),
        timeZone: TimeZone = .current
    ) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let datePart = String(
            format: "%04d-%02d-%02d %02d:%02d",
            comps.year ?? 1970,
            comps.month ?? 1,
            comps.day ?? 1,
            comps.hour ?? 0,
            comps.minute ?? 0
        )
        let weekday = weekdayString(for: date, timeZone: timeZone)
        let offset = utcOffsetString(for: timeZone, at: date)
        return "\(datePart) \(weekday) (\(timeZone.identifier), \(offset))"
    }

    nonisolated static func iso8601String(
        date: Date = Date(),
        timeZone: TimeZone = .current
    ) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    nonisolated static func dateOnlyString(
        date: Date = Date(),
        timeZone: TimeZone = .current
    ) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            comps.year ?? 1970,
            comps.month ?? 1,
            comps.day ?? 1
        )
    }

    nonisolated static func timeWithSecondsString(
        date: Date = Date(),
        timeZone: TimeZone = .current
    ) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let comps = calendar.dateComponents([.hour, .minute, .second], from: date)
        return String(
            format: "%02d:%02d:%02d",
            comps.hour ?? 0,
            comps.minute ?? 0,
            comps.second ?? 0
        )
    }

    nonisolated static func tagText(
        date: Date = Date(),
        timeZone: TimeZone = .current
    ) -> String {
        "<current_time>\(formattedDisplay(date: date, timeZone: timeZone))</current_time>"
    }
}

enum IOSCurrentTimeContextInjector {
    private nonisolated static let metadataKey = "amber_request_current_time"
    /// Transiently prepends `<current_time>...</current_time>\n\n` to the latest user message
    /// at request-building time only:
    /// - Never mutates persisted chat history UI.
    /// - Never touches system prompt or earlier historical turns, preserving prompt prefix cache.
    nonisolated static func injectingCurrentTime(
        into messages: [UIMessage],
        enabled: Bool = IOSCurrentTimeInjectionSettings.isEnabled(),
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> [UIMessage] {
        guard enabled else { return messages }
        guard let targetIndex = messages.lastIndex(where: { $0.role == MessageRole.user }) else {
            return messages
        }
        let target = messages[targetIndex]
        let alreadyHasCurrentTime = target.parts.contains { part in
            guard let textPart = part as? UIMessagePart.Text else { return false }
            if IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: metadataKey) == "1" {
                return true
            }
            return IosToolOutputJsonBridge.shared.metadataString(
                part: textPart,
                key: SoulPromptV2Catalog.shared.DYNAMIC_ENVELOPE_METADATA_KEY
            ) == SoulPromptV2Catalog.shared.DYNAMIC_ENVELOPE_METADATA_VALUE
                && textPart.text.contains("<current_time>")
        }
        if alreadyHasCurrentTime {
            return messages
        }
        let timeTagPart = IosToolOutputJsonBridge.shared.mergeTextMetadata(
            part: UIMessagePart.Text(
                text: "\(IOSCurrentTimeFormatter.tagText(date: now, timeZone: timeZone))\n\n",
                metadata: nil
            ),
            updates: [metadataKey: "1"]
        )
        var updated = messages
        updated[targetIndex] = UIMessage(
            id: target.id,
            role: target.role,
            parts: [timeTagPart] + target.parts,
            annotations: target.annotations,
            createdAt: target.createdAt,
            finishedAt: target.finishedAt,
            modelId: target.modelId,
            usage: target.usage,
            translation: target.translation
        )
        return updated
    }
}

// MARK: - Resident Approval-Free Current Time Tool

enum IOSCurrentTimeToolCatalog {
    nonisolated static let toolName = "get_current_time"
    nonisolated static let aliasToolName = "current_time"
    nonisolated static let supportedToolNames: Set<String> = [toolName, aliasToolName]

    nonisolated static var declarations: [Tool] {
        [toolName, aliasToolName].map(declaration(named:))
    }

    private nonisolated static func declaration(named name: String) -> Tool {
        let schema = """
        {
          "type": "object",
          "properties": {
            "timezone": {
              "type": "string",
              "description": "Optional IANA timezone identifier (e.g. Asia/Shanghai, America/New_York, UTC). Defaults to the user's current local device timezone."
            }
          },
          "additionalProperties": false
        }
        """
        let base = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
            toolId: name,
            version: "1",
            description: "Get the accurate current local date, time, weekday, timezone, and UTC offset from the device clock without searching the web. Optionally specify an IANA timezone.",
            inputsJson: schema,
            effectClass: "pure"
        )
        return Tool(
            name: base.name,
            description: base.description_,
            parameters: base.parameters,
            systemPrompt: base.systemPrompt,
            needsApproval: false,
            allowsAutoApproval: true,
            mandatoryApproval: false,
            execute: base.execute
        )
    }
}

enum IOSCurrentTimeToolService {
    nonisolated static func execute(
        arguments: String,
        now: Date = Date(),
        defaultTimeZone: TimeZone = .current
    ) -> String {
        let args = ChatToolCallParsing.jsonObject(arguments) ?? [:]
        let requestedTZ = ((args["timezone"] as? String) ?? (args["time_zone"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let resolvedTimeZone: TimeZone
        if let requestedTZ, !requestedTZ.isEmpty {
            if let tz = TimeZone(identifier: requestedTZ) {
                resolvedTimeZone = tz
            } else if let tz = TimeZone(abbreviation: requestedTZ.uppercased()) {
                resolvedTimeZone = tz
            } else {
                return json([
                    "ok": false,
                    "error": "invalid_timezone",
                    "timezone": requestedTZ,
                    "message": "无法识别的时区：\(requestedTZ)。请使用标准 IANA 时区名（如 Asia/Shanghai、America/New_York、UTC）。",
                ])
            }
        } else {
            resolvedTimeZone = defaultTimeZone
        }

        let payload: [String: Any] = [
            "ok": true,
            "iso8601": IOSCurrentTimeFormatter.iso8601String(date: now, timeZone: resolvedTimeZone),
            "formatted": IOSCurrentTimeFormatter.formattedDisplay(date: now, timeZone: resolvedTimeZone),
            "date": IOSCurrentTimeFormatter.dateOnlyString(date: now, timeZone: resolvedTimeZone),
            "time": IOSCurrentTimeFormatter.timeWithSecondsString(date: now, timeZone: resolvedTimeZone),
            "weekday": IOSCurrentTimeFormatter.weekdayString(for: now, timeZone: resolvedTimeZone),
            "timezone": resolvedTimeZone.identifier,
            "utc_offset": IOSCurrentTimeFormatter.utcOffsetString(for: resolvedTimeZone, at: now),
            "unix_timestamp_ms": Int64((now.timeIntervalSince1970 * 1_000).rounded()),
        ]
        return json(payload)
    }

    private nonisolated static func json(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.sortedKeys, .withoutEscapingSlashes]
              ),
              let encoded = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"error":"encoding_failed"}"#
        }
        return encoded
    }
}
